/**
 * Pure LSP wire helpers: coordinate conversion between LSP (0-based) and
 * Monaco (1-based), payload normalization, and canned answers for the
 * server→client requests Atomis supports. `LspClient` stays in charge of
 * sockets, providers and Monaco objects.
 */
/** What can actually travel over the JSON-RPC socket. */
export type JsonValue =
	| string
	| number
	| boolean
	| null
	| JsonValue[]
	| { [key: string]: JsonValue };

/**
 * Assert a wire value into the shape a handler expects. The intermediate
 * `object` step keeps the assertion legal from the `JsonValue` union without
 * reaching for `unknown`/`any`.
 */
export function asShape<T>(value: JsonValue | null | undefined): T {
	return value as object as T;
}

export interface RpcMessage {
	jsonrpc?: string;
	id?: number | string | null;
	method?: string;
	params?: JsonValue;
	result?: JsonValue;
	error?: { code?: number; message?: string };
}

export interface LspPosition {
	line: number;
	character: number;
}

export interface LspRange {
	start: LspPosition;
	end: LspPosition;
}

export interface LspTextEdit {
	range: LspRange;
	newText: string;
}

export interface LspDiagnostic {
	range: LspRange;
	message: string;
	severity?: number;
	code?: string | number;
	source?: string;
	/** Opaque to the client; a server may need it back for a quick fix. */
	data?: JsonValue;
	tags?: number[];
	relatedInformation?: JsonValue;
}

export interface LspLocation {
	uri: string;
	range: LspRange;
}

/** `textDocument/definition` may answer with links instead of locations. */
export interface LspLocationLink {
	targetUri: string;
	targetRange: LspRange;
	targetSelectionRange?: LspRange;
}

export interface LspCommand {
	title: string;
	command: string;
	arguments?: JsonValue[];
}

export interface LspWorkspaceEdit {
	changes?: Record<string, LspTextEdit[]>;
	documentChanges?: JsonValue[];
}

/** A definition or references answer, whatever its shape, as locations. */
export function toLocations(
	response: LspLocation | LspLocationLink | (LspLocation | LspLocationLink)[] | null,
): LspLocation[] {
	if (!response) return [];
	return (Array.isArray(response) ? response : [response]).map((item) =>
		"targetUri" in item
			? { uri: item.targetUri, range: item.targetSelectionRange ?? item.targetRange }
			: item,
	);
}

/**
 * A workspace edit's text edits, per document. `documentChanges` may also
 * create, rename or delete files: that is not an edit to apply to models,
 * so the whole edit is refused (undefined) rather than half applied.
 */
export function workspaceEditsByUri(
	edit: LspWorkspaceEdit | null | undefined,
): Map<string, LspTextEdit[]> | undefined {
	const byUri = new Map<string, LspTextEdit[]>();
	if (!edit) return byUri;
	if (edit.documentChanges) {
		for (const change of edit.documentChanges) {
			const documentEdit = asShape<{
				kind?: string;
				textDocument?: { uri?: string };
				edits?: LspTextEdit[];
			}>(change);
			if (documentEdit.kind || !documentEdit.textDocument?.uri) return undefined;
			const uri = documentEdit.textDocument.uri;
			byUri.set(uri, [...(byUri.get(uri) ?? []), ...(documentEdit.edits ?? [])]);
		}
		return byUri;
	}
	for (const [uri, edits] of Object.entries(edit.changes ?? {}))
		byUri.set(uri, [...(byUri.get(uri) ?? []), ...edits]);
	return byUri;
}

/**
 * A client-side command a server names in a completion or code action:
 * the Monaco action that does the same, or undefined for one only the
 * server can run. VS Code clients implement these locally, so servers
 * never list them in `executeCommandProvider`.
 */
export function clientCommand(command: string): string | undefined {
	if (command.endsWith("triggerParameterHints")) return "editor.action.triggerParameterHints";
	if (command.endsWith("triggerSuggest")) return "editor.action.triggerSuggest";
	return undefined;
}

export function toMonacoPosition(position: LspPosition): {
	lineNumber: number;
	column: number;
} {
	return { lineNumber: position.line + 1, column: position.character + 1 };
}

export function toMonacoRange(range: LspRange): {
	startLineNumber: number;
	startColumn: number;
	endLineNumber: number;
	endColumn: number;
} {
	return {
		startLineNumber: range.start.line + 1,
		startColumn: range.start.character + 1,
		endLineNumber: range.end.line + 1,
		endColumn: range.end.character + 1,
	};
}

export function fromMonacoBounds(
	startLineNumber: number,
	startColumn: number,
	endLineNumber: number,
	endColumn: number,
): LspRange {
	return {
		start: { line: startLineNumber - 1, character: startColumn - 1 },
		end: { line: endLineNumber - 1, character: endColumn - 1 },
	};
}

/** LSP DiagnosticSeverity (1–4) → the protocol's severity name. */
export function lspSeverityName(
	severity?: number,
): "error" | "warning" | "information" | "hint" {
	return severity === 2
		? "warning"
		: severity === 3
			? "information"
			: severity === 4
				? "hint"
				: "error";
}

/** Hover contents in any LSP shape → Monaco markdown strings. */
export function normalizeHoverContents(
	contents: JsonValue | undefined,
): { value: string }[] {
	const raw = Array.isArray(contents) ? contents : [contents];
	return raw.filter(Boolean).map((entry) => {
		if (typeof entry === "string") return { value: entry };
		const value = asShape<{ value?: string; language?: string }>(entry);
		return {
			value: value.language
				? `\`\`\`${value.language}\n${value.value ?? ""}\n\`\`\``
				: (value.value ?? ""),
		};
	});
}

/** Completion insert text: textEdit wins, then insertText, then the label. */
export function completionInsertText(item: {
	label: string;
	insertText?: string;
	textEdit?: LspTextEdit;
}): string {
	return item.textEdit?.newText ?? item.insertText ?? item.label;
}

/**
 * Result for a server→client request. `workspace/configuration` gets one
 * empty section per requested item; anything else nulls. `workspace/applyEdit`
 * is answered by the client itself, which owns the models it edits.
 */
export function answerServerRequest(
	method: string | undefined,
	params: JsonValue | undefined,
): JsonValue {
	if (method === "workspace/configuration")
		return (asShape<{ items?: JsonValue[] }>(params)?.items ?? []).map(
			() => ({}),
		);
	return null;
}
