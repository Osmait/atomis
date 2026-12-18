import type * as MonacoApi from "monaco-editor";

/**
 * Standalone Monaco opens no other resource on its own: go to definition
 * (F12, Ctrl+Click) into another project file returned nothing and did
 * nothing. The opener hands the target to the app, which selects that
 * file's tab and moves the cursor.
 *
 * Monaco's registry is global and the editor can mount again (a workspace
 * switch remounts it), so the previous opener goes before the next.
 */
let installed: MonacoApi.IDisposable | undefined;

export function installEditorOpener(
	monaco: typeof MonacoApi,
	open: (uri: string, line: number, column: number) => boolean,
): void {
	installed?.dispose();
	installed = monaco.editor.registerEditorOpener({
		openCodeEditor: (_source, resource, selectionOrPosition) => {
			const at = targetPosition(selectionOrPosition);
			return open(resource.toString(), at.line, at.column);
		},
	});
}

/** Where to put the cursor: a selection's start, a position, or the top. */
export function targetPosition(
	selectionOrPosition: MonacoApi.IRange | MonacoApi.IPosition | undefined,
): { line: number; column: number } {
	if (!selectionOrPosition) return { line: 1, column: 1 };
	if ("startLineNumber" in selectionOrPosition)
		return {
			line: selectionOrPosition.startLineNumber,
			column: selectionOrPosition.startColumn,
		};
	return { line: selectionOrPosition.lineNumber, column: selectionOrPosition.column };
}
