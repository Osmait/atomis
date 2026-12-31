// tslive-instrument: the Atomis source instrumenter for TypeScript and
// JavaScript. Mirrors the runzig/rustlive/golive contract — parse one file
// with the repo's TypeScript compiler API, record probe insertion points for
// simple const/let/var declarations (top level included: module bodies are
// executable) and source markers for direct console statements, then splice
// the calls into the ORIGINAL text so the generated copy keeps every
// character and the exact newline count. The runtime globals are installed
// by `node --import`, so no import is added to user files.
import { readFileSync, statSync, writeFileSync } from "node:fs";
import ts from "typescript-ast";

const MAX_SOURCE_BYTES = 1024 * 1024;

const LOG_TARGETS = new Map([
	["log", 1],
	["info", 1],
	["debug", 1],
	["trace", 2],
	["warn", 2],
	["error", 2],
]);

function fnv1a64(input) {
	let hash = 0xcbf29ce484222325n;
	for (const byte of Buffer.from(input, "utf8")) {
		hash ^= BigInt(byte);
		hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
	}
	return hash.toString(16).padStart(16, "0");
}

function probeId(uri, range, name) {
	const key = `tslive-v1|${uri}|${range.startByte}-${range.endByte}|${name}`;
	return fnv1a64(key) + fnv1a64(`${key}|2`);
}

export function instrument(source, uri, autoInspect, manualIds, fileId) {
	// Exact generated forms only: a user merely mentioning atomis_log in a
	// comment must not silently turn instrumentation off.
	if (
		source.includes("; __atomis_probe(") ||
		source.includes("; __atomis_log(") ||
		source.includes("; __atomis_log_loop(") ||
		source.includes(", __atomis_log(")
	) {
		return { generated: source, probes: [], parseDiagnostics: [] };
	}
	const scriptKind = uri.endsWith(".tsx")
		? ts.ScriptKind.TSX
		: uri.endsWith(".jsx")
			? ts.ScriptKind.JSX
			: uri.endsWith(".js") || uri.endsWith(".mjs") || uri.endsWith(".cjs")
				? ts.ScriptKind.JS
				: ts.ScriptKind.TS;
	const sourceFile = ts.createSourceFile(
		"input.ts",
		source,
		ts.ScriptTarget.Latest,
		true,
		scriptKind,
	);
	const parseErrors = sourceFile.parseDiagnostics ?? [];
	if (parseErrors.length) {
		return {
			generated: undefined,
			probes: [],
			parseDiagnostics: parseErrors.map((diagnostic) => {
				const at = sourceFile.getLineAndCharacterOfPosition(
					diagnostic.start ?? 0,
				);
				return {
					message: ts.flattenDiagnosticMessageText(
						diagnostic.messageText,
						" ",
					),
					line: at.line + 1,
					column: at.character + 1,
				};
			}),
		};
	}

	const manual = new Set(manualIds);
	const probes = [];
	const insertions = [];
	// The loops around the node being visited, the innermost last.
	const loops = [];

	const position = (pos) => {
		const at = sourceFile.getLineAndCharacterOfPosition(pos);
		return { line: at.line + 1, column: at.character + 1 };
	};

	// A statement may be the whole body of an `if`, `else` or loop. A marker
	// appended after it as `; marker;` would then land outside that body —
	// after an `if` with an `else` that is a syntax error, after a loop it
	// runs once with the loop's variable gone — so such a statement is
	// wrapped in braces with its marker.
	const STATEMENT_LISTS = new Set([
		ts.SyntaxKind.Block,
		ts.SyntaxKind.SourceFile,
		ts.SyntaxKind.CaseClause,
		ts.SyntaxKind.DefaultClause,
		ts.SyntaxKind.ModuleBlock,
	]);
	const appendStatement = (statement, text) => {
		if (statement.parent && STATEMENT_LISTS.has(statement.parent.kind)) {
			insertions.push({ offset: statement.end, text: `; ${text}` });
			return;
		}
		insertions.push({ offset: statement.getStart(sourceFile), text: "{" });
		insertions.push({ offset: statement.end, text: `; ${text}}` });
	};

	const recordProbe = (nameNode, statement, reason) => {
		const statementEnd = statement.end;
		const start = nameNode.getStart(sourceFile);
		const startAt = position(start);
		const endAt = position(nameNode.end);
		const range = {
			startLine: startAt.line,
			startColumn: startAt.column,
			endLine: endAt.line,
			endColumn: endAt.column,
			startByte: start,
			endByte: nameNode.end,
		};
		const name = nameNode.getText(sourceFile);
		const id = probeId(uri, range, name);
		const active = !reason && (autoInspect || manual.has(id));
		if (active)
			appendStatement(
				statement,
				`__atomis_probe(${JSON.stringify(id)}, ${range.startLine}, ${range.startColumn}, ${JSON.stringify(name)}, ${name});`,
			);
		probes.push({
			probeId: id,
			name,
			supported: !reason,
			...(reason ? { reason } : {}),
			originalRange: range,
			...(active ? { insertionByte: statementEnd } : {}),
			mode: autoInspect ? "auto" : "manual",
		});
	};

	// The variable a `while` condition is about: the leftmost operand,
	// through negation, parentheses and member access down to the receiver
	// — `queue` in `queue.length > 0`. The first identifier anywhere used
	// to be taken, so `this.running` became a bare `running` that does not
	// exist. Only a plain name qualifies: `this`, a call or a literal give
	// none.
	const conditionVariable = (expression) => {
		let node = expression;
		for (;;) {
			if (
				ts.isParenthesizedExpression(node) ||
				ts.isNonNullExpression(node) ||
				ts.isAsExpression(node) ||
				ts.isPropertyAccessExpression(node) ||
				ts.isElementAccessExpression(node)
			)
				node = node.expression;
			else if (ts.isPrefixUnaryExpression(node) || ts.isPostfixUnaryExpression(node))
				node = node.operand;
			else if (ts.isBinaryExpression(node)) node = node.left;
			else break;
		}
		return ts.isIdentifier(node) ? node.getText(sourceFile) : "";
	};

	const consoleFd = (call) =>
		ts.isPropertyAccessExpression(call.expression) &&
		ts.isIdentifier(call.expression.expression) &&
		call.expression.expression.getText(sourceFile) === "console"
			? LOG_TARGETS.get(call.expression.name.getText(sourceFile))
			: undefined;

	const loopVariable = (node) => {
		if (
			(ts.isForOfStatement(node) || ts.isForInStatement(node)) &&
			ts.isVariableDeclarationList(node.initializer)
		) {
			const declaration = node.initializer.declarations[0];
			if (declaration && ts.isIdentifier(declaration.name))
				return declaration.name.getText(sourceFile);
		}
		if (ts.isForStatement(node) && node.initializer) {
			if (ts.isVariableDeclarationList(node.initializer)) {
				const declaration = node.initializer.declarations[0];
				if (declaration && ts.isIdentifier(declaration.name))
					return declaration.name.getText(sourceFile);
			}
		}
		if (
			(ts.isWhileStatement(node) || ts.isDoStatement(node)) &&
			node.expression
		)
			return conditionVariable(node.expression);
		return "";
	};

	// The names a node declares for what is inside of it, each found once.
	const declaredIn = new Map();
	const declaredNames = (scope) => {
		const known = declaredIn.get(scope);
		if (known) return known;
		const names = new Set();
		const bind = (name) => {
			if (!name) return;
			if (ts.isIdentifier(name)) names.add(name.text);
			else
				for (const element of name.elements)
					if (ts.isBindingElement(element)) bind(element.name);
		};
		const bindList = (list) => {
			for (const declaration of list.declarations) bind(declaration.name);
		};
		const bindStatements = (statements) => {
			for (const statement of statements) {
				// A `var` is of its function, and in a loop of the same
				// function it is the loop's own variable.
				if (
					ts.isVariableStatement(statement) &&
					statement.declarationList.flags & ts.NodeFlags.BlockScoped
				)
					bindList(statement.declarationList);
				else if (
					ts.isFunctionDeclaration(statement) ||
					ts.isClassDeclaration(statement) ||
					ts.isEnumDeclaration(statement)
				)
					bind(statement.name);
			}
		};
		// The `var`s of a function, wherever they are in it.
		const bindVars = (node) => {
			if (ts.isFunctionLike(node) || ts.isClassStaticBlockDeclaration(node)) return;
			if (
				ts.isVariableDeclarationList(node) &&
				!(node.flags & ts.NodeFlags.BlockScoped)
			)
				bindList(node);
			ts.forEachChild(node, bindVars);
		};
		if (ts.isBlock(scope) || ts.isModuleBlock(scope)) bindStatements(scope.statements);
		else if (ts.isCaseBlock(scope))
			for (const clause of scope.clauses) bindStatements(clause.statements);
		else if (ts.isCatchClause(scope)) bind(scope.variableDeclaration?.name);
		else if (
			(ts.isForStatement(scope) || ts.isForOfStatement(scope) || ts.isForInStatement(scope)) &&
			scope.initializer &&
			ts.isVariableDeclarationList(scope.initializer) &&
			scope.initializer.flags & ts.NodeFlags.BlockScoped
		)
			bindList(scope.initializer);
		else if (ts.isClassLike(scope)) bind(scope.name);
		else if (ts.isClassStaticBlockDeclaration(scope)) ts.forEachChild(scope, bindVars);
		else if (ts.isFunctionLike(scope)) {
			if (ts.isFunctionExpression(scope)) bind(scope.name);
			if (!ts.isArrowFunction(scope)) names.add("arguments");
			for (const parameter of scope.parameters) bind(parameter.name);
			if (scope.body) ts.forEachChild(scope.body, bindVars);
		}
		declaredIn.set(scope, names);
		return names;
	};

	// Whether `variable` is, where `node` is, still the one of the loop: a
	// declaration of the same name between the two hides it. A marker that
	// reads the name then shows another value, or throws a ReferenceError
	// when that declaration comes after it.
	const readsLoopVariable = (node, loop) => {
		for (let at = node.parent; at && at !== loop.node; at = at.parent)
			if (declaredNames(at).has(loop.variable)) return false;
		return true;
	};

	const visit = (node) => {
		if (
			ts.isForStatement(node) ||
			ts.isForOfStatement(node) ||
			ts.isForInStatement(node) ||
			ts.isWhileStatement(node) ||
			ts.isDoStatement(node)
		) {
			const at = position(node.getStart(sourceFile));
			// The body of a `do` runs before its condition, whose variable
			// may not be there yet; its read must never throw.
			const variable = loopVariable(node);
			const conditional = ts.isWhileStatement(node) || ts.isDoStatement(node);
			// Only the body is in the loop: the list of a `for … of` and the
			// start of a `for` run when its variable is not there yet.
			ts.forEachChild(node, (child) => {
				if (child !== node.statement) visit(child);
			});
			loops.push({
				node,
				line: at.line,
				column: at.column,
				variable,
				value: variable && conditional
					? `(() => { try { return ${variable}; } catch { return void 0; } })()`
					: variable,
			});
			visit(node.statement);
			loops.pop();
			return;
		}

		if (ts.isVariableStatement(node)) {
			const declarations = node.declarationList.declarations;
			if (declarations.length === 1) {
				const declaration = declarations[0];
				if (ts.isIdentifier(declaration.name)) {
					if (declaration.initializer)
						recordProbe(declaration.name, node, "");
					else
						recordProbe(
							declaration.name,
							node,
							"declaration without initializer",
						);
				} else recordProbe(declaration.name, node, "destructuring pattern");
			} else if (declarations[0])
				recordProbe(declarations[0].name, node, "multiple declaration");
		}

		if (
			ts.isExpressionStatement(node) &&
			ts.isCallExpression(node.expression) &&
			consoleFd(node.expression) !== undefined
		) {
			const fd = consoleFd(node.expression);
			const at = position(node.getStart(sourceFile));
			const enclosing = loops.at(-1);
			if (enclosing?.variable && readsLoopVariable(node, enclosing))
				appendStatement(
					node,
					`__atomis_log_loop(${fd}, ${fileId}, ${at.line}, ${at.column}, ${enclosing.line}, ${enclosing.column}, ${JSON.stringify(enclosing.variable)}, ${enclosing.value});`,
				);
			else
				appendStatement(node, `__atomis_log(${fd}, ${fileId}, ${at.line}, ${at.column});`);
		}

		// `xs.forEach(x => console.log(x))`: the call is an arrow's concise
		// body, not a statement — the marker rides a comma expression so the
		// arrow still returns what it returned.
		if (
			ts.isCallExpression(node) &&
			consoleFd(node) !== undefined &&
			node.parent &&
			ts.isArrowFunction(node.parent) &&
			node.parent.body === node
		) {
			const fd = consoleFd(node);
			const at = position(node.getStart(sourceFile));
			insertions.push({ offset: node.getStart(sourceFile), text: "(" });
			insertions.push({
				offset: node.end,
				text: `, __atomis_log(${fd}, ${fileId}, ${at.line}, ${at.column}))`,
			});
		}

		ts.forEachChild(node, visit);
	};
	ts.forEachChild(sourceFile, visit);

	// In one pass from the start: one at a time, each moved the rest of the
	// file. At one offset, the last one that was made goes first.
	insertions.reverse().sort((left, right) => left.offset - right.offset);
	const parts = [];
	let done = 0;
	for (const item of insertions) {
		parts.push(source.slice(done, item.offset), item.text);
		done = item.offset;
	}
	const generated = parts.join("") + source.slice(done);
	const newlines = (text) => (text.match(/\n/g) ?? []).length;
	if (newlines(source) !== newlines(generated))
		return {
			generated: undefined,
			probes: [],
			parseDiagnostics: [
				{
					message: "instrumentation would change the line count",
					line: 1,
					column: 1,
				},
			],
		};
	return { generated, probes, parseDiagnostics: [] };
}

export function render(result, output, sourceMap, version) {
	const payload = {
		protocolVersion: 1,
		documentVersion: version,
		...(result.generated !== undefined
			? { generatedPath: output, sourceMapPath: sourceMap }
			: {}),
		probes: result.probes,
		parseDiagnostics: result.parseDiagnostics.map((diagnostic) => ({
			message: diagnostic.message,
			severity: "error",
			line: diagnostic.line,
			column: diagnostic.column,
		})),
	};
	return JSON.stringify(payload);
}

export function runCli(argv) {
	const options = {
		uri: "file:///main.ts",
		version: 1,
		fileId: 0,
		autoInspect: true,
		manual: [],
	};
	for (let index = 0; index < argv.length; index++) {
		const arg = argv[index];
		const next = () => argv[++index];
		if (arg === "--no-auto-inspect") options.autoInspect = false;
		else if (arg === "--entry") continue;
		else if (arg === "--input") options.input = next();
		else if (arg === "--output") options.output = next();
		else if (arg === "--source-map") options.sourceMap = next();
		else if (arg === "--uri") options.uri = next() ?? options.uri;
		else if (arg === "--version") options.version = Number(next() ?? 1);
		else if (arg === "--file-id") options.fileId = Number(next() ?? 0);
		else if (arg === "--manual") options.manual.push(next() ?? "");
		else {
			process.stderr.write(`tslive-instrument: invalid argument: ${arg}\n`);
			return 1;
		}
	}
	if (!options.input || !options.output || !options.sourceMap) {
		process.stderr.write(
			"tslive-instrument: missing --input/--output/--source-map\n",
		);
		return 1;
	}
	if (statSync(options.input).size > MAX_SOURCE_BYTES) {
		process.stderr.write(`tslive-instrument: ${options.input} exceeds 1 MiB\n`);
		return 1;
	}
	const source = readFileSync(options.input, "utf8");
	const result = instrument(
		source,
		options.uri,
		options.autoInspect,
		options.manual,
		options.fileId,
	);
	const json = render(result, options.output, options.sourceMap, options.version);
	if (result.generated !== undefined) {
		writeFileSync(options.output, result.generated, { mode: 0o600 });
		writeFileSync(options.sourceMap, json, { mode: 0o600 });
	}
	process.stdout.write(`${json}\n`);
	return 0;
}

if (import.meta.url === `file://${process.argv[1]}`)
	process.exit(runCli(process.argv.slice(2)));
