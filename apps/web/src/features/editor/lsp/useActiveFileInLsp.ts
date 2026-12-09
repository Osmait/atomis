import { useEffect } from "react";
import type * as MonacoApi from "monaco-editor";
import type { Monaco } from "@monaco-editor/react";

/**
 * Opens the active file in its language server when the editor switches to
 * it. Keyed on the file's path and URI, not the file: an edit replaces the
 * file object, and an effect on it ran on every keystroke — each run built
 * a new client, and a socket, for a language whose server had gone.
 */
export function useActiveFileInLsp(
	file: { path: string; uri: string } | undefined,
	monacoRef: React.RefObject<Monaco | undefined>,
	openInLsp: (path: string, model: MonacoApi.editor.ITextModel) => void,
): void {
	const path = file?.path;
	const uri = file?.uri;
	useEffect(() => {
		if (path === undefined || uri === undefined) return;
		const timer = setTimeout(() => {
			const monaco = monacoRef.current;
			if (!monaco) return;
			const model = monaco.editor.getModel(monaco.Uri.parse(uri));
			if (model) openInLsp(path, model);
		}, 0);
		return () => clearTimeout(timer);
	}, [path, uri, monacoRef, openInLsp]);
}
