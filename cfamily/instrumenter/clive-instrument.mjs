// clive-instrument: the Atomis source instrumenter for C and C++. Parses
// the file with clang's JSON AST dump using EMPTY STUBS for system includes
// (only the syntactic shape is needed, and clang's recovery keeps VarDecls
// with names and byte offsets even when types are unknown), then splices
// probe/log calls into the ORIGINAL text preserving the newline count. The
// probe runtime is injected at compile time with `-include`, so user files
// never gain imports. Parse diagnostics are left to the real compile step,
// which sees the true headers.
import { spawnSync } from "node:child_process";
import {
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const MAX_SOURCE_BYTES = 1024 * 1024;

function fnv1a64(input) {
	let hash = 0xcbf29ce484222325n;
	for (const byte of Buffer.from(input, "utf8")) {
		hash ^= BigInt(byte);
		hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
	}
	return hash.toString(16).padStart(16, "0");
}

function probeId(uri, startByte, endByte, name) {
	const key = `clive-v1|${uri}|${startByte}-${endByte}|${name}`;
	return fnv1a64(key) + fnv1a64(`${key}|2`);
}

/** A fixed-size, one-dimensional array of numbers, as clang prints its
 * type (`int[4]`, `const unsigned long[2]`), or undefined. `_Generic` sees
 * such an array as a bare pointer and has no preview for it, so C probes
 * it with its own macro. Plain `char` arrays are strings: they keep the
 * ordinary probe, which shows them as text. */
export function scalarArrayType(qualType) {
	const match =
		/^((?:(?:const|volatile) )*(?:(?:signed|unsigned) )?(_Bool|bool|char|short|int|long|long long|float|double|long double))\[(\d+)\]$/.exec(
			qualType ?? "",
		);
	if (!match) return undefined;
	const [, element, base] = match;
	if (base === "char" && !/\b(?:signed|unsigned) /.test(element))
		return undefined;
	return qualType;
}

/** A fixed-size array of plain `char` (`char[8]`, `const char[3]`), or
 * undefined. It previews as text, but bounded by its length: `_Generic` sees
 * a bare `char *`, and a full array has no NUL to stop the string probe. */
export function charArrayType(qualType) {
	// Not volatile: the bounded reader takes `const char *`, and reading a
	// volatile object through it is undefined. Those keep the plain probe.
	return /^(?:const )?char\[\d+\]$/.test(qualType ?? "")
		? qualType
		: undefined;
}

function makeStubs(source) {
	const stubDir = mkdtempSync(join(tmpdir(), "atomis-stubs-"));
	for (const match of source.matchAll(/^\s*#\s*include\s*<([^>]+)>/gm)) {
		const header = match[1];
		if (header.includes("..")) continue;
		const target = join(stubDir, header);
		mkdirSync(dirname(target), { recursive: true });
		writeFileSync(target, "");
	}
	return stubDir;
}

export function instrument(source, options) {
	const { inputPath, uri, lang, autoInspect, manualIds, fileId } = options;
	// Exact generated forms only: merely mentioning the runtime in a comment
	// must not silently turn instrumentation off.
	if (
		source.includes(' __atomis_probe("') ||
		source.includes(' __atomis_probe_array("') ||
		source.includes(' __atomis_probe_chars("') ||
		source.includes(", __atomis_log(") ||
		source.includes(", __atomis_log_loop(") ||
		source.includes(", __atomis_log_held(") ||
		source.includes(", __atomis_log_loop_held(")
	)
		return { generated: source, probes: [] };
	// Clang's offsets are BYTES of the file; JavaScript strings index UTF-16
	// units. One non-ASCII character before an insertion point used to shift
	// every later splice into the middle of a token.
	const sourceBytes = Buffer.from(source, "utf8");
	const byteSlice = (begin, end) =>
		sourceBytes.subarray(begin, end).toString("utf8");

	const stubDir = makeStubs(source);
	let dump;
	try {
		const clang = lang === "cpp" ? "clang++" : "clang";
		const result = spawnSync(
			clang,
			[
				"-x",
				lang === "cpp" ? "c++" : "c",
				`-std=${lang === "cpp" ? "c++20" : "gnu17"}`,
				"-nostdinc",
				"-nostdinc++",
				"-isystem",
				stubDir,
				"-Wno-everything",
				"-fsyntax-only",
				"-Xclang",
				"-ast-dump=json",
				inputPath,
			],
			{
				cwd: dirname(inputPath),
				encoding: "utf8",
				maxBuffer: 128 * 1024 * 1024,
			},
		);
		try {
			dump = JSON.parse(result.stdout);
		} catch {
			// Unparseable source: run without probes; the real compile reports.
			return { generated: source, probes: [] };
		}
	} finally {
		rmSync(stubDir, { recursive: true, force: true });
	}
	resolveLocations(dump);

	// Names the program gives its own meaning to: a print rewritten to the
	// runtime's must be the library's. System headers are empty stubs here,
	// so every declaration clang reports came from the program.
	const programNames = programDeclaredNames(dump);
	for (const match of source.matchAll(/^[ \t]*#[ \t]*define[ \t]+(\w+)/gm))
		programNames.add(match[1]);

	const probes = [];
	const insertions = [];
	const loops = [];
	const loopRanges = [];
	const markedLines = new Set();
	const markedStatements = new Set();
	const skipDeclStmts = new Set();
	const state = { file: "", line: 0 };
	// Inside a constexpr/consteval function (or a lambda declared so): the
	// runtime does I/O, and a call to it there turns a valid constant
	// expression into a compile error.
	let constDepth = 0;

	const track = (location) => {
		if (!location || typeof location !== "object") return undefined;
		const spot = location.spellingLoc ?? location;
		if (typeof spot.file === "string") state.file = spot.file;
		if (typeof spot.line === "number") state.line = spot.line;
		return spot;
	};
	const inInput = () =>
		state.file === inputPath || state.file.endsWith(`/${options.inputName}`);

	const sourceLineOf = () => state.line;

	const recordProbe = (varDecl, statementEnd, reason) => {
		const loc = track(varDecl.loc) ?? {};
		const line = sourceLineOf();
		const column = typeof loc.col === "number" ? loc.col : 1;
		const startByte = typeof loc.offset === "number" ? loc.offset : 0;
		const name = varDecl.name;
		const endByte = startByte + name.length;
		const id = probeId(uri, startByte, endByte, name);
		const active =
			!reason && (autoInspect || manualIds.includes(id));
		// A type from a stubbed header is unknown to this pass: clang marks
		// the declaration invalid and recovers its type as `int`, so a
		// `pthread_mutex_t[2]` would look like an `int[2]`.
		const typed = lang === "c" && !varDecl.isInvalid;
		const arrayType = typed
			? scalarArrayType(varDecl.type?.qualType)
			: undefined;
		// A typedef'd buffer (`typedef char name_t[8]`) is still a char
		// array; it keeps its own name in the preview.
		const charsType =
			typed &&
			charArrayType(varDecl.type?.desugaredQualType ?? varDecl.type?.qualType)
				? varDecl.type.qualType
				: undefined;
		if (active)
			insertions.push({
				offset: statementEnd,
				text: arrayType
					? ` __atomis_probe_array("${id}", ${line}, ${column}, "${name}", "${arrayType}", ${name});`
					: charsType
						? ` __atomis_probe_chars("${id}", ${line}, ${column}, "${name}", "${charsType}", ${name});`
						: ` __atomis_probe("${id}", ${line}, ${column}, "${name}", ${name});`,
			});
		probes.push({
			probeId: id,
			name,
			supported: !reason,
			...(reason ? { reason } : {}),
			originalRange: {
				startLine: line,
				startColumn: column,
				endLine: line,
				endColumn: column + name.length,
				startByte,
				endByte,
			},
			...(active ? { insertionByte: statementEnd } : {}),
			mode: autoInspect ? "auto" : "manual",
		});
	};

	const rangeOf = (node) => {
		const begin = track(node.range?.begin);
		const beginLine = sourceLineOf();
		const end = track(node.range?.end);
		if (
			typeof begin?.offset !== "number" ||
			typeof end?.offset !== "number"
		)
			return undefined;
		return {
			begin: begin.offset,
			beginLine,
			beginCol: typeof begin.col === "number" ? begin.col : 1,
			end: end.offset + (end.tokLen ?? 0),
			// Either end written by a macro: the spelling offsets point into
			// the `#define` (or into a macro argument), and a splice there
			// rewrites every expansion, or the argument list, instead of
			// this one statement.
			macro: Boolean(
				node.range?.begin?.expansionLoc || node.range?.end?.expansionLoc,
			),
		};
	};

	const firstDeclRefName = (node) => {
		if (node?.kind === "DeclRefExpr" && node.referencedDecl?.name)
			return node.referencedDecl.name;
		for (const child of node?.inner ?? []) {
			const found = firstDeclRefName(child);
			if (found) return found;
		}
		return "";
	};

	const visit = (node, parent) => {
		if (!node || typeof node !== "object" || !node.kind) {
			track(node?.loc);
			for (const child of node?.inner ?? []) visit(child, parent);
			return;
		}
		const range = rangeOf(node);
		track(node.loc);
		const inMain = inInput();

		if (node.kind === "IfStmt" || node.kind === "SwitchStmt") {
			// C++17 `if (init; cond)` / `switch (init; cond)`: the DeclStmt
			// lives in the header parentheses; a probe spliced after it lands
			// inside them and nothing compiles.
			for (const child of node.inner ?? []) {
				if (child?.kind === "DeclStmt") skipDeclStmts.add(child);
			}
		}

		if (node.kind === "LambdaExpr" || node.kind === "CXXRecordDecl") {
			// A lambda (or local class) body must not inherit the enclosing
			// loop: a loop marker in there references a variable the closure
			// never captured ("cannot be implicitly captured").
			const depth = loops.length;
			loops.push({ line: 0, column: 0, variable: "" });
			// clang flags every lambda's operator() constexpr when it could
			// be, so only an explicit `constexpr`/`consteval` between the
			// introducer and the body makes it a const context.
			const body = node.kind === "LambdaExpr" ? node.inner?.at(-1) : undefined;
			const bodyBegin = body?.range?.begin?.offset;
			const constLambda =
				range &&
				typeof bodyBegin === "number" &&
				/\bconst(?:expr|eval)\b/.test(byteSlice(range.begin, bodyBegin));
			if (constLambda) constDepth += 1;
			for (const child of node.inner ?? []) visit(child, node);
			if (constLambda) constDepth -= 1;
			loops.length = depth;
			return;
		}

		if (
			node.constexpr === true &&
			!parent?.definitionData?.isLambda &&
			/^(?:Function|CXXMethod|CXXConstructor|CXXDestructor|CXXConversion)Decl$/.test(
				node.kind,
			)
		) {
			constDepth += 1;
			for (const child of node.inner ?? []) visit(child, node);
			constDepth -= 1;
			return;
		}

		if (
			node.kind === "ForStmt" ||
			node.kind === "WhileStmt" ||
			node.kind === "DoStmt" ||
			node.kind === "CXXForRangeStmt"
		) {
			const names = [];
			for (const child of node.inner ?? []) {
				if (child?.kind !== "DeclStmt") continue;
				skipDeclStmts.add(child);
				// clang's implicit __range1/__begin1/__end1 are not names the
				// user can write: referencing one does not compile.
				const decl = (child.inner ?? []).find(
					(inner) =>
						(inner?.kind === "VarDecl" && inner.name && !inner.isImplicit) ||
						inner?.kind === "DecompositionDecl",
				);
				const name =
					decl?.kind === "DecompositionDecl"
						? decl.inner?.find((binding) => binding?.kind === "BindingDecl")
								?.name
						: decl?.name;
				if (name) names.push(name);
			}
			// A range-for's own variable is declared after any init-statement
			// (`for (int i = 0; auto x : v)`); it is the one each pass changes.
			let variable =
				(node.kind === "CXXForRangeStmt" ? names.at(-1) : names[0]) ?? "";
			if (!variable && node.kind !== "CXXForRangeStmt")
				variable = firstDeclRefName(node.inner?.[0]);
			const meta = {
				line: range?.beginLine ?? sourceLineOf(),
				column: range?.beginCol ?? 1,
				variable,
			};
			loops.push(meta);
			if (inMain && range)
				loopRanges.push({
					...meta,
					beginLine: meta.line,
					endLine: sourceLineOf(),
				});
			for (const child of node.inner ?? []) visit(child, node);
			loops.pop();
			return;
		}

		if (
			node.kind === "DeclStmt" &&
			inMain &&
			range &&
			!range.macro &&
			!skipDeclStmts.has(node)
		) {
			const varDecls = (node.inner ?? []).filter(
				(child) => child?.kind === "VarDecl",
			);
			if (varDecls.length === 1 && varDecls[0].name) {
				// clang ≤18 drops the recovered initializer of an unknown-type
				// VarDecl from the JSON dump entirely (newer clangs keep a
				// RecoveryExpr and the init marker), so fall back to the
				// statement text to tell `T x = …;` from `T x;` — including
				// C++ direct-initialization `Foo x(5);`.
				const statementText = byteSlice(range.begin, range.end);
				const afterName = statementText.slice(
					statementText.indexOf(varDecls[0].name),
				);
				const initialized =
					varDecls[0].init !== undefined || /[={(]/.test(afterName);
				if (constDepth > 0)
					recordProbe(varDecls[0], range.end, "const context");
				else if (initialized) recordProbe(varDecls[0], range.end, undefined);
				else
					recordProbe(
						varDecls[0],
						range.end,
						"declaration without initializer",
					);
			} else if (varDecls.length > 1 && varDecls[0]?.name)
				recordProbe(varDecls[0], range.end, "multiple declaration");
		}

		if (
			parent?.kind === "CompoundStmt" &&
			// A comma marker can only extend an expression, never a control
			// statement (e.g. a try/catch containing cout/cerr further inside).
			(node.kind.endsWith("Expr") || node.kind.endsWith("Operator")) &&
			inMain &&
			range &&
			!range.macro &&
			constDepth === 0
		) {
			const text = byteSlice(range.begin, range.end);
			let fd = 0;
			if (/\bcerr\b/.test(text) || /fprintf\s*\(\s*stderr/.test(text))
				fd = 2;
			else if (/\bcout\b|\bprintf\s*\(|\bputs\s*\(/.test(text)) fd = 1;
			const held = heldPrint(text, programNames);
			if (held) fd = held.fd;
			// clang dumps a lambda's body twice (under the LambdaExpr and
			// under its closure class): one marker per statement, and a held
			// print's lock released once.
			if (fd && !markedStatements.has(range.begin)) {
				markedStatements.add(range.begin);
				markedLines.add(range.beginLine);
				const enclosing = loops.at(-1);
				const suffix = held ? "_held" : "";
				const marker =
					enclosing?.variable
						? `, __atomis_log_loop${suffix}(${fd}, ${fileId}, ${range.beginLine}, ${range.beginCol}, ${enclosing.line}, ${enclosing.column}, "${enclosing.variable}", ${enclosing.variable})`
						: `, __atomis_log${suffix}(${fd}, ${fileId}, ${range.beginLine}, ${range.beginCol})`;
				insertions.push({ offset: range.end, text: marker });
				if (held) {
					// `printf` → `__atomis_printf_held`, as two insertions
					// around the name. The prefix goes in first, so anything
					// else at the same offset (a probe closing the statement
					// before) still lands ahead of it.
					insertions.push({ offset: range.begin, text: "__atomis_", first: true });
					insertions.push({ offset: range.begin + held.name.length, text: "_held" });
				}
			}
		}

		for (const child of node.inner ?? []) visit(child, node);
	};
	visit(dump, undefined);

	// Statements built on stream objects from stubbed headers (std::cout,
	// std::cerr) vanish from the recovered AST, so single-line stream
	// statements are matched textually and get their marker via the same
	// comma-operator insertion before the closing semicolon. Byte offsets,
	// like everything else, and never inside a raw string or a comment —
	// splicing there rewrites the user's DATA, not their code.
	{
		const unsafe = linesInsideStringsOrComments(source);
		const lines = source.split("\n");
		let byteOffset = 0;
		for (const [index, lineText] of lines.entries()) {
			const lineNumber = index + 1;
			const lineBytes = Buffer.byteLength(lineText, "utf8");
			const match =
				/^(\s*)(?:std\s*::\s*)?(cout|cerr)\s*<<.*;\s*$/.exec(lineText);
			if (match && !markedLines.has(lineNumber) && !unsafe.has(lineNumber)) {
				const fd = match[2] === "cerr" ? 2 : 1;
				const semicolon = lineText.lastIndexOf(";");
				const semicolonByte = Buffer.byteLength(
					lineText.slice(0, semicolon),
					"utf8",
				);
				const enclosing = loopRanges
					.filter(
						(loop) =>
							loop.beginLine <= lineNumber && loop.endLine >= lineNumber,
					)
					.at(-1);
				const marker = enclosing?.variable
					? `, __atomis_log_loop(${fd}, ${fileId}, ${lineNumber}, ${(match[1]?.length ?? 0) + 1}, ${enclosing.line}, ${enclosing.column}, "${enclosing.variable}", ${enclosing.variable})`
					: `, __atomis_log(${fd}, ${fileId}, ${lineNumber}, ${(match[1]?.length ?? 0) + 1})`;
				insertions.push({ offset: byteOffset + semicolonByte, text: marker });
			}
			byteOffset += lineBytes + 1;
		}
	}

	// From the end back; at one offset the later text is spliced first and
	// ends up after the rest, except a `first` one, which stays last.
	insertions.sort(
		(left, right) =>
			right.offset - left.offset ||
			Number(right.first ?? false) - Number(left.first ?? false),
	);
	let generatedBytes = sourceBytes;
	for (const item of insertions)
		if (item.offset <= generatedBytes.length)
			generatedBytes = Buffer.concat([
				generatedBytes.subarray(0, item.offset),
				Buffer.from(item.text, "utf8"),
				generatedBytes.subarray(item.offset),
			]);
	const generated = generatedBytes.toString("utf8");
	const newlines = (text) => (text.match(/\n/g) ?? []).length;
	if (newlines(source) !== newlines(generated))
		return { generated: source, probes: [] };
	return { generated, probes };
}

/** Gives every location in clang's JSON dump its own `file` and `line`.
 * clang writes them only when they differ from the location it wrote last,
 * in document order — a macro's spelling location and its expansion
 * location alike, so after `__ATOMIC_ACQUIRE` (spelled in `<built-in>`,
 * expanded in the input) the input's name is on the expansion. Reading
 * spelling locations alone, in the walk's own order, left the file at
 * `<built-in>` for the rest of the function, and every later probe was
 * dropped as not the input's. Resolved here in the order clang wrote them,
 * each location reads on its own. */
function resolveLocations(dump) {
	const last = { file: "", line: 0 };
	const bare = (location) => {
		if (!location || typeof location !== "object") return;
		if (typeof location.file === "string") last.file = location.file;
		if (typeof location.line === "number") last.line = location.line;
		// An invalid location is written as `{}` and moves nothing.
		if (typeof location.offset !== "number") return;
		location.file = last.file;
		location.line = last.line;
	};
	const located = (location) => {
		if (!location || typeof location !== "object") return;
		if (location.spellingLoc || location.expansionLoc) {
			bare(location.spellingLoc);
			bare(location.expansionLoc);
		} else bare(location);
	};
	const walk = (value) => {
		if (Array.isArray(value)) {
			for (const item of value) walk(item);
			return;
		}
		if (!value || typeof value !== "object") return;
		for (const [key, child] of Object.entries(value)) {
			if (key === "loc") located(child);
			else if (key === "range") {
				located(child?.begin);
				located(child?.end);
			} else walk(child);
		}
	};
	walk(dump);
}

/** Every name the program declares (functions, variables, parameters,
 * members), as clang reports them. */
function programDeclaredNames(dump) {
	const names = new Set();
	const stack = [dump];
	while (stack.length > 0) {
		const node = stack.pop();
		if (!node || typeof node !== "object") continue;
		if (
			typeof node.kind === "string" &&
			node.kind.endsWith("Decl") &&
			!node.isImplicit &&
			typeof node.name === "string"
		)
			names.add(node.name);
		for (const child of node.inner ?? []) stack.push(child);
	}
	return names;
}

const HELD_STREAMS = { stdout: 1, stderr: 2 };

/** A statement that is exactly one library print call the runtime can make
 * atomic with its marker: `printf(…)`, `puts(…)` or `fprintf(stdout|stderr,
 * …)`, the call closing at the statement's end. Returns its name and fd, or
 * undefined for anything else (`std::printf`, `x = printf(…)`, two prints
 * joined by a comma, a name the program declares or `#define`s), which keeps
 * the plain marker after it. */
export function heldPrint(text, programNames = new Set()) {
	const match = /^(printf|puts|fprintf)\s*\(/.exec(text);
	if (!match || programNames.has(match[1])) return undefined;
	const open = match[0].length - 1;
	if (closingParen(text, open) !== text.length - 1) return undefined;
	if (match[1] !== "fprintf") return { name: match[1], fd: 1 };
	const stream = /^\(\s*(stdout|stderr)\s*,/.exec(text.slice(open));
	if (!stream || programNames.has(stream[1])) return undefined;
	return { name: match[1], fd: HELD_STREAMS[stream[1]] };
}

/** The index of the parenthesis closing the one at `open`, skipping string
 * and character literals (raw strings too) and comments; -1 if none. */
function closingParen(text, open) {
	let depth = 0;
	for (let index = open; index < text.length; index++) {
		const char = text[index];
		if (char === "(") depth += 1;
		else if (char === ")") {
			depth -= 1;
			if (depth === 0) return index;
		} else if (text.startsWith("//", index)) {
			const end = text.indexOf("\n", index);
			if (end < 0) return -1;
			index = end;
		} else if (text.startsWith("/*", index)) {
			const end = text.indexOf("*/", index + 2);
			if (end < 0) return -1;
			index = end + 1;
		} else if (char === '"' || char === "'") {
			const raw =
				char === '"' && text[index - 1] === "R"
					? /^"([^ ()\\\t\v\f\n]{0,16})\(/.exec(text.slice(index))
					: null;
			if (raw) {
				const end = text.indexOf(`)${raw[1]}"`, index + raw[0].length);
				if (end < 0) return -1;
				index = end + raw[1].length + 1;
				continue;
			}
			index += 1;
			while (index < text.length && text[index] !== char) {
				if (text[index] === "\\") index += 1;
				index += 1;
			}
			if (index >= text.length) return -1;
		}
	}
	return -1;
}

// Which lines BEGIN inside a raw string, a regular string that a line
// continuation carried over, a block comment, or a `#define` continued from
// the line before. The textual cout pass must not touch those: `std::cout <<
// x;` inside R"( … )" is content, and inside a macro body it would be
// spliced into every expansion.
function linesInsideStringsOrComments(source) {
	const unsafe = new Set();
	let line = 1;
	let mode = "code"; // code | block_comment | line_comment | string | char | raw
	let rawDelimiter = "";
	let lineStart = true;
	let directive = false;
	for (let index = 0; index < source.length; index++) {
		const char = source[index];
		if (char === "\n") {
			line += 1;
			const continued = /\\\r?$/.test(source.slice(Math.max(0, index - 2), index));
			if (mode === "line_comment") mode = "code";
			else if (mode === "string" || mode === "char") mode = "code"; // unterminated: clang would reject anyway
			directive &&= continued;
			if (mode !== "code" || directive) unsafe.add(line);
			lineStart = true;
			continue;
		}
		if (lineStart && mode === "code" && char === "#") directive = true;
		if (char !== " " && char !== "\t") lineStart = false;
		switch (mode) {
			case "code": {
				const pair = source.slice(index, index + 2);
				if (pair === "//") mode = "line_comment";
				else if (pair === "/*") mode = "block_comment";
				else if (char === '"') {
					const raw = /^R"([^ ()\\\t\v\f\n]{0,16})\(/.exec(
						source.slice(index - 1, index + 20),
					);
					if (source[index - 1] === "R" && raw) {
						mode = "raw";
						rawDelimiter = `)${raw[1]}"`;
						index += raw[1].length + 1;
					} else mode = "string";
				} else if (char === "'") mode = "char";
				break;
			}
			case "block_comment":
				if (source.slice(index, index + 2) === "*/") {
					mode = "code";
					index += 1;
				}
				break;
			case "string":
			case "char": {
				if (char === "\\") index += 1;
				else if (char === '"' && mode === "string") mode = "code";
				else if (char === "'" && mode === "char") mode = "code";
				break;
			}
			case "raw":
				if (source.startsWith(rawDelimiter, index)) {
					mode = "code";
					index += rawDelimiter.length - 1;
				}
				break;
			default:
				break;
		}
	}
	return unsafe;
}

export function render(result, output, sourceMap, version) {
	return JSON.stringify({
		protocolVersion: 1,
		documentVersion: version,
		generatedPath: output,
		sourceMapPath: sourceMap,
		probes: result.probes,
		parseDiagnostics: [],
	});
}

export function runCli(argv) {
	const options = {
		uri: "file:///main.c",
		version: 1,
		fileId: 0,
		autoInspect: true,
		manual: [],
		lang: "c",
	};
	for (let index = 0; index < argv.length; index++) {
		const arg = argv[index];
		const next = () => argv[++index];
		if (arg === "--no-auto-inspect") options.autoInspect = false;
		else if (arg === "--entry") continue;
		else if (arg === "--lang") options.lang = next() === "cpp" ? "cpp" : "c";
		else if (arg === "--input") options.input = next();
		else if (arg === "--output") options.output = next();
		else if (arg === "--source-map") options.sourceMap = next();
		else if (arg === "--uri") options.uri = next() ?? options.uri;
		else if (arg === "--version") options.version = Number(next() ?? 1);
		else if (arg === "--file-id") options.fileId = Number(next() ?? 0);
		else if (arg === "--manual") options.manual.push(next() ?? "");
		else {
			process.stderr.write(`clive-instrument: invalid argument: ${arg}\n`);
			return 1;
		}
	}
	if (!options.input || !options.output || !options.sourceMap) {
		process.stderr.write(
			"clive-instrument: missing --input/--output/--source-map\n",
		);
		return 1;
	}
	if (statSync(options.input).size > MAX_SOURCE_BYTES) {
		process.stderr.write(
			`clive-instrument: ${options.input} exceeds 1 MiB\n`,
		);
		return 1;
	}
	const source = readFileSync(options.input, "utf8");
	const result = instrument(source, {
		inputPath: options.input,
		inputName: options.input.split("/").at(-1) ?? options.input,
		uri: options.uri,
		lang: options.lang,
		autoInspect: options.autoInspect,
		manualIds: options.manual,
		fileId: options.fileId,
	});
	const payload = render(
		result,
		options.output,
		options.sourceMap,
		options.version,
	);
	writeFileSync(options.output, result.generated, { mode: 0o600 });
	writeFileSync(options.sourceMap, payload, { mode: 0o600 });
	process.stdout.write(`${payload}\n`);
	return 0;
}

if (import.meta.url === `file://${process.argv[1]}`)
	process.exit(runCli(process.argv.slice(2)));
