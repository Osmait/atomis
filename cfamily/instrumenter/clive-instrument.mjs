// clive-instrument: the Atomis source instrumenter for C and C++. Parses
// the file with clang's JSON AST dump, then splices probe/log calls into the
// ORIGINAL text preserving the newline count.
//
// The system headers come from a precompiled header that the server makes
// (`--pch`): clang writes only what is not in it, so the dump stays small
// and every type is known. Without one they are EMPTY STUBS. Then clang's
// recovery keeps many VarDecls with their names and byte offsets, but not
// `size_t n = 3;` nor a `for` over a std::vector, and prints to std::cout
// are found in the text. The
// probe runtime is injected at compile time with `-include`, so user files
// never gain imports. Parse diagnostics are left to the real compile step,
// which sees the true headers.
import { spawnSync } from "node:child_process";
import {
	existsSync,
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

const newlines = (text) => (text.match(/\n/g) ?? []).length;

/** What a name can be to have a value that a marker can show. */
const VARIABLE_KINDS = new Set(["VarDecl", "ParmVarDecl", "BindingDecl"]);

/** The nodes whose first child is their leftmost operand. */
const LEFTMOST_KINDS = new Set([
	"ParenExpr",
	"ImplicitCastExpr",
	"CStyleCastExpr",
	"UnaryOperator",
	"BinaryOperator",
	"CompoundAssignOperator",
	"MemberExpr",
	"ArraySubscriptExpr",
	"ExprWithCleanups",
	"MaterializeTemporaryExpr",
]);

/** The parts of a node that are written in the file. clang adds copies: a
 * template once more for each set of types that it is used with, and a
 * lambda once more as the class of its closure (inside of the expression,
 * or beside the variable). A probe of a copy goes to the same place as the
 * one of the original, which then has its value taken several times for
 * each pass. */
function writtenChildren(node) {
	const children = (node?.inner ?? []).filter(
		(child) => !child?.definitionData?.isLambda,
	);
	if (!node?.kind) return children;
	if (node.kind !== "FunctionTemplateDecl" && node.kind !== "ClassTemplateDecl")
		return children;
	const pattern = children.findIndex((child) =>
		/^(?:Function|CXXMethod|CXXConstructor|CXXDestructor|CXXConversion|CXXDeductionGuide|CXXRecord)Decl$/.test(
			child?.kind ?? "",
		),
	);
	return pattern < 0 ? children : children.slice(0, pattern + 1);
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

/** How the server compiles every program: clang refuses a precompiled
 * header that was built with another one. As `thread_args` of run.rs. */
export const THREAD_ARGS = process.platform === "linux" ? ["-pthread"] : [];

/** clang's tree of a file, or undefined when it gave none. */
function dumpTree(inputPath, lang, headers) {
	const cpp = lang === "cpp";
	const result = spawnSync(
		cpp ? "clang++" : "clang",
		[
			"-x",
			cpp ? "c++" : "c",
			`-std=${cpp ? "c++20" : "gnu17"}`,
			...headers,
			"-Wno-everything",
			"-ferror-limit=0",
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
		return { dump: JSON.parse(result.stdout), stderr: result.stderr };
	} catch {
		return { stderr: result.stderr ?? "" };
	}
}

/** The tree with the real headers of `pch`, or with stubs: `real` tells. */
function parse(source, { inputPath, lang, pch }) {
	if (pch && existsSync(pch)) {
		const { dump, stderr } = dumpTree(inputPath, lang, [...THREAD_ARGS, "-include-pch", pch]);
		if (dump) return { dump, real: true };
		// A header of the system changed under it. Without its stamp the
		// server makes it again for the next run.
		if (/PCH file|precompiled (header|file)/.test(stderr))
			rmSync(`${pch}.toolchain`, { force: true });
	}
	const stubDir = makeStubs(source);
	try {
		const stubs = ["-nostdinc", "-nostdinc++", "-isystem", stubDir];
		return { dump: dumpTree(inputPath, lang, stubs).dump, real: false };
	} finally {
		rmSync(stubDir, { recursive: true, force: true });
	}
}

/** The children of a node that are statements of their own, with a `;` of
 * their own at the end: the ones of a block, and the body of an `if`, a
 * loop or a label that has no block. */
function ownStatements(node) {
	const children = node.inner ?? [];
	switch (node.kind) {
		case "CompoundStmt":
			return children;
		case "IfStmt":
			return children.slice(1 + Number(node.hasInit ?? false) + Number(node.hasVar ?? false));
		case "DoStmt":
			return children.slice(0, 1);
		case "ForStmt":
		case "WhileStmt":
		case "CXXForRangeStmt":
		case "CaseStmt":
		case "DefaultStmt":
		case "LabelStmt":
		case "AttributedStmt":
			return children.slice(-1);
		default:
			return [];
	}
}

/** The nodes in which a declaration is still there after its statement. */
const DECLARING_KINDS = new Set(["CompoundStmt", "CaseStmt", "DefaultStmt", "LabelStmt"]);

export function instrument(source, options) {
	const { inputPath, uri, lang, autoInspect, manualIds, fileId } = options;
	// Exact generated forms only: merely mentioning the runtime in a comment
	// must not silently turn instrumentation off.
	if (
		source.includes(' __atomis_probe("') ||
		source.includes(' __atomis_probe_ref("') ||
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

	const { dump, real } = parse(source, options);
	// Unparseable source: run without probes; the real compile reports.
	if (!dump) return { generated: source, probes: [] };
	resolveLocations(dump);

	// Names the program gives its own meaning to: a print rewritten to the
	// runtime's must be the library's. System headers are precompiled or
	// empty stubs, so every declaration clang reports came from the program.
	const programNames = programDeclaredNames(dump);
	for (const match of source.matchAll(/^[ \t]*#[ \t]*define[ \t]+(\w+)/gm))
		programNames.add(match[1]);

	const probes = [];
	const insertions = [];
	const loops = [];
	const loopRanges = [];
	const markedStatements = new Set();
	const skipDeclStmts = new Set();
	const headerDecls = new Set();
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
	const inInput = () => state.file === inputPath;

	const sourceLineOf = () => state.line;

	const probed = new Set();
	const recordProbe = (varDecl, statementEnd, reason) => {
		const loc = track(varDecl.loc) ?? {};
		if (probed.has(loc.offset)) return;
		probed.add(loc.offset);
		const line = sourceLineOf();
		const column = typeof loc.col === "number" ? loc.col : 1;
		const startByte = typeof loc.offset === "number" ? loc.offset : 0;
		const name = varDecl.name;
		const endByte = startByte + name.length;
		const id = probeId(uri, startByte, endByte, name);
		// A type from a stubbed header is unknown to this pass: clang marks
		// the declaration invalid and recovers its type as `int`, so a
		// `pthread_mutex_t[2]` would look like an `int[2]`.
		const typed = lang === "c" && !varDecl.isInvalid;
		const written = varDecl.type?.qualType;
		// With the real headers a `uint8_t[4]` is one too. Not in a register:
		// such an array has no address.
		const arrayType =
			typed && varDecl.storageClass !== "register"
				? (scalarArrayType(written) ??
					(real && /^[^()*[\]]+\[\d+\]$/.test(written) ? written : undefined))
				: undefined;
		if (typed && !arrayType && varDecl.storageClass === "register" && /\]$/.test(written))
			reason ??= "no address";
		const active = !reason && (autoInspect || manualIds.includes(id));
		const probe = lang === "cpp" && /&$/.test(written ?? "") ? "__atomis_probe_ref" : "__atomis_probe";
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
				text: charsType
					? ` __atomis_probe_chars("${id}", ${line}, ${column}, "${name}", "${charsType}", ${name});`
					: arrayType
						? ` __atomis_probe_array("${id}", ${line}, ${column}, "${name}", "${arrayType}", ${name});`
						: ` ${probe}("${id}", ${line}, ${column}, "${name}", ${name});`,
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

	// The variable a loop's header is about: the leftmost operand, through
	// casts, unary operators, members and indexing down to a plain name —
	// `queue` in `queue.left > 0`, as in the other languages. The first name
	// anywhere used to be taken: the `j` of a loop inside a `do` body, which
	// is not in scope at the print, or a function, which has no value. A
	// call gives none, nor does a name the header writes with its namespace,
	// which on its own is no name at all.
	const conditionVariable = (expression) => {
		let node = expression;
		while (node?.kind && node.kind !== "DeclRefExpr") {
			if (node.kind === "CXXOperatorCallExpr") node = node.inner?.[1];
			else if (LEFTMOST_KINDS.has(node.kind)) node = node.inner?.[0];
			else return "";
		}
		const { kind, name } = node?.referencedDecl ?? {};
		const { begin, end } = node?.range ?? {};
		if (!name || !VARIABLE_KINDS.has(kind)) return "";
		if (begin?.expansionLoc || typeof begin?.offset !== "number") return "";
		return byteSlice(begin.offset, end.offset + (end.tokLen ?? 0)) === name ? name : "";
	};

	// Where each loop keeps what its passes change. clang writes `{}` for a
	// part that is not there.
	const headerVariable = (node) => {
		const parts = node.inner ?? [];
		if (node.kind === "DoStmt") return conditionVariable(parts[1]);
		if (node.kind === "WhileStmt") return conditionVariable(parts[0]);
		if (node.kind !== "ForStmt") return "";
		const [init, , condition, increment] = parts;
		return (
			conditionVariable(init) ||
			conditionVariable(condition) ||
			conditionVariable(increment)
		);
	};

	// The last statement of `({ … })` is its value, and a marker after it
	// would be the value then.
	const valueStatements = new Set();

	const visit = (node, parent) => {
		if (!node || typeof node !== "object" || !node.kind) {
			track(node?.loc);
			for (const child of writtenChildren(node)) visit(child, parent);
			return;
		}
		const range = rangeOf(node);
		track(node.loc);
		const inMain = inInput();

		if (node.kind === "StmtExpr") {
			const value = node.inner?.[0]?.inner?.at(-1);
			if (value) valueStatements.add(value);
		}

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
			for (const child of writtenChildren(node)) visit(child, node);
			if (constLambda) constDepth -= 1;
			loops.length = depth;
			return;
		}

		if (
			node.constexpr === true &&
			/^(?:Function|CXXMethod|CXXConstructor|CXXDestructor|CXXConversion)Decl$/.test(
				node.kind,
			)
		) {
			constDepth += 1;
			for (const child of writtenChildren(node)) visit(child, node);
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
				for (const inner of child.inner ?? []) headerDecls.add(inner);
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
			const variable =
				(node.kind === "CXXForRangeStmt" ? names.at(-1) : names[0]) ??
				headerVariable(node);
			const meta = {
				line: range?.beginLine ?? sourceLineOf(),
				column: range?.beginCol ?? 1,
				variable,
			};
			loops.push(meta);
			if (inMain && range)
				loopRanges.push({ ...meta, begin: range.begin, end: range.end });
			for (const child of writtenChildren(node)) visit(child, node);
			loops.pop();
			return;
		}

		// A name declared again inside the loop is not the loop's any more,
		// up to the end of its block.
		if (node.kind === "CompoundStmt") {
			const loop = loops.at(-1);
			const variable = loop?.variable;
			for (const child of writtenChildren(node)) visit(child, node);
			if (loop) loop.variable = variable;
			return;
		}
		if (
			node.kind.endsWith("Decl") &&
			node.name &&
			node.name === loops.at(-1)?.variable &&
			!headerDecls.has(node) &&
			!headerDecls.has(parent)
		)
			loops.at(-1).variable = "";

		if (
			node.kind === "DeclStmt" &&
			inMain &&
			range &&
			// Its type may be a macro (`bool` of <stdbool.h>): only the
			// name and the end have to be written here.
			!node.range.end.expansionLoc &&
			DECLARING_KINDS.has(parent?.kind) &&
			// Where clang only guesses what a statement is, its end may be
			// in the middle of it.
			byteSlice(range.end - 1, range.end) === ";" &&
			!skipDeclStmts.has(node)
		) {
			const varDecls = (node.inner ?? []).filter(
				(child) => child?.kind === "VarDecl",
			);
			if (varDecls.some((decl) => decl.loc?.expansionLoc)) {
				// `DECL(count);`
			} else if (varDecls.length === 1 && varDecls[0].name) {
				// clang ≤18 drops the recovered initializer of an unknown-type
				// VarDecl from the JSON dump entirely (newer clangs keep a
				// RecoveryExpr and the init marker), so fall back to the
				// statement text to tell `T x = …;` from `T x;` — including
				// C++ direct-initialization `Foo x(5);`.
				const afterName = byteSlice(varDecls[0].loc?.offset ?? range.begin, range.end);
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
			parent &&
			ownStatements(parent).includes(node) &&
			!valueStatements.has(node) &&
			// A comma marker can only extend an expression, never a control
			// statement (e.g. a try/catch containing cout/cerr further inside).
			/(?:Expr|Operator|ExprWithCleanups)$/.test(node.kind) &&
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
			// `std::cout.rdbuf(…)` prints nothing, and what a marker does to
			// the stream may not be done before the next such call.
			else if (/^(?:std\s*::\s*)?c(?:out|err)\s*\.\s*(?!(?:write|put)\b)/.test(text)) fd = 0;
			if (fd && !markedStatements.has(range.begin)) {
				markedStatements.add(range.begin);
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

		for (const child of writtenChildren(node)) visit(child, node);
	};
	visit(dump, undefined);

	// Statements built on stream objects from stubbed headers (std::cout,
	// std::cerr) vanish from the recovered AST, so they are found in the text
	// and get their marker via the same comma operator, before the semicolon
	// that ends them.
	const byteAt = byteOffsets(source);
	for (const found of real ? [] : streamStatements(source)) {
		if (!found.qualified && programNames.has(found.name)) continue;
		const { byte: begin, line, column } = byteAt(found.begin);
		if (markedStatements.has(begin)) continue;
		const end = begin + Buffer.byteLength(source.slice(found.begin, found.end), "utf8");
		// The loop's variable is only a name here when the loop is in the
		// same function: a lambda or a local class between the two has not
		// captured it.
		const inScope = begin - Buffer.byteLength(source.slice(found.scope, found.begin), "utf8");
		const enclosing = loopRanges
			.filter((loop) => loop.begin <= begin && loop.end >= end && loop.begin >= inScope)
			.at(-1);
		const fd = found.name === "cerr" ? 2 : 1;
		insertions.push({
			offset: end,
			text: enclosing?.variable
				? `, __atomis_log_loop(${fd}, ${fileId}, ${line}, ${column}, ${enclosing.line}, ${enclosing.column}, "${enclosing.variable}", ${enclosing.variable})`
				: `, __atomis_log(${fd}, ${fileId}, ${line}, ${column})`,
		});
	}

	// From the end back; at one offset the later text is spliced first and
	// ends up after the rest, except a `first` one, which stays last.
	insertions.sort(
		(left, right) =>
			right.offset - left.offset ||
			Number(right.first ?? false) - Number(left.first ?? false),
	);
	const pieces = [];
	let at = 0;
	for (const item of insertions.reverse()) {
		if (item.offset > sourceBytes.length) continue;
		pieces.push(sourceBytes.subarray(at, item.offset), Buffer.from(item.text, "utf8"));
		at = item.offset;
	}
	pieces.push(sourceBytes.subarray(at));
	const generated = Buffer.concat(pieces).toString("utf8");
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

/** The index of the last character of the literal (raw strings too) or the
 * comment that starts at `index`; `index` itself when none does, and -1 when
 * it never ends. The `'` of `1'000` separates digits and starts nothing. */
function skipLiteral(text, index) {
	const char = text[index];
	if (char === "/" && text[index + 1] === "/") {
		const end = text.indexOf("\n", index);
		return end < 0 ? text.length - 1 : end;
	}
	if (char === "/" && text[index + 1] === "*") {
		const end = text.indexOf("*/", index + 2);
		return end < 0 ? -1 : end + 1;
	}
	if (char !== '"' && char !== "'") return index;
	if (char === "'" && /(?:^|[^\w'])\d[\w.']*$/.test(text.slice(Math.max(0, index - 64), index)))
		return index;
	const raw =
		char === '"' && text[index - 1] === "R"
			? /^"([^ ()\\\t\v\f\n]{0,16})\(/.exec(text.slice(index, index + 20))
			: null;
	if (raw) {
		const end = text.indexOf(`)${raw[1]}"`, index + raw[0].length);
		return end < 0 ? -1 : end + raw[1].length + 1;
	}
	for (let at = index + 1; at < text.length; at++) {
		if (text[at] === "\\") at += 1;
		else if (text[at] === char) return at;
	}
	return -1;
}

/** The index of the parenthesis closing the one at `open`; -1 if none. */
function closingParen(text, open) {
	let depth = 0;
	for (let index = open; index < text.length; index++) {
		if (text[index] === "(") depth += 1;
		else if (text[index] === ")") {
			depth -= 1;
			if (depth === 0) return index;
		} else {
			index = skipLiteral(text, index);
			if (index < 0) return -1;
		}
	}
	return -1;
}

/** The index of the semicolon that ends the statement at `begin`; -1 when a
 * bracket it did not open closes first. */
function statementEnd(text, begin) {
	let depth = 0;
	for (let index = begin; index < text.length; index++) {
		const char = text[index];
		if (char === ";" && depth === 0) return index;
		if ("([{".includes(char)) depth += 1;
		else if (")]}".includes(char)) {
			depth -= 1;
			if (depth < 0) return -1;
		} else {
			index = skipLiteral(text, index);
			if (index < 0) return -1;
		}
	}
	return -1;
}

/** Turns indexes of the text, each past the one before, into clang's terms:
 * the byte of the file, the line, and the column in bytes. */
function byteOffsets(source) {
	let [at, byte, line, lineByte] = [0, 0, 1, 0];
	return (index) => {
		const between = source.slice(at, index);
		const newline = between.lastIndexOf("\n");
		if (newline >= 0) {
			line += newlines(between);
			lineByte = byte + Buffer.byteLength(between.slice(0, newline + 1), "utf8");
		}
		byte += Buffer.byteLength(between, "utf8");
		at = index;
		return { byte, line, column: byte - lineByte + 1 };
	};
}

/** What may come before a statement: another one, a block, a label or the
 * header of an `if` or a loop. After anything else (`return`, `=`, `,`) the
 * text is a part of a statement. */
const BEFORE_STATEMENT = new Set(["", ";", "{", "}", ")", ":", "else", "do"]);
const BEFORE_BLOCK = new Set(["", ";", "{", "}", ":", "else", "do", "try"]);

/** The statements of the text that begin with `cout <<` or `cerr <<`. One in
 * a string, a comment or a `#define` is the program's data, not its code.
 * `scope` is where the innermost lambda or class around it opens, or 0. */
export function streamStatements(source) {
	const found = [];
	const scopes = [];
	const parens = [];
	let previous = "";
	let beforeParen = "";
	let lineStart = true;
	for (let index = 0; index < source.length; index++) {
		const char = source[index];
		if (char === "\n") {
			lineStart = true;
			continue;
		}
		if (/\s/.test(char)) continue;
		if (lineStart && char === "#") {
			// To the end of the directive, over the lines it goes on in.
			do {
				index = source.indexOf("\n", index + 1);
				if (index < 0) return found;
			} while (/\\\r?$/.test(source.slice(index - 2, index)));
			continue;
		}
		lineStart = false;
		const literalEnd = skipLiteral(source, index);
		if (literalEnd < 0) return found;
		if (literalEnd > index) {
			if (char !== "/") previous = "literal";
			index = literalEnd;
			// The newline of a `//` comment ends it.
			lineStart = source[index] === "\n";
			continue;
		}
		const word = /^\w+/.exec(source.slice(index, index + 128))?.[0];
		if (word) {
			if (BEFORE_STATEMENT.has(previous)) {
				const stream = /^(std\s*::\s*)?(cout|cerr)\s*<</.exec(source.slice(index, index + 64));
				const end = stream ? statementEnd(source, index) : -1;
				if (end >= 0)
					found.push({
						begin: index,
						end,
						name: stream[2],
						qualified: Boolean(stream[1]),
						scope: scopes.findLast((scope) => scope.own)?.begin ?? 0,
					});
			}
			previous = word;
			index += word.length - 1;
			continue;
		}
		if (char === "(") parens.push(previous);
		else if (char === ")") beforeParen = parens.pop() ?? "";
		else if (char === "{") {
			// A plain block follows a statement or a header; `[…](…) {`,
			// `-> int {` and `struct Name {` open a scope of their own.
			const plain =
				previous === ")" ? beforeParen !== "]" : BEFORE_BLOCK.has(previous);
			scopes.push({ begin: index, own: !plain });
		} else if (char === "}") scopes.pop();
		previous = char;
		if (source.startsWith("::", index)) {
			previous = "::";
			index += 1;
		}
	}
	return found;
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
		else if (arg === "--pch") options.pch = next();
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
		pch: options.pch,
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
