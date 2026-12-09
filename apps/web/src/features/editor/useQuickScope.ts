import { useEffect, useRef, useState } from "react";
import type * as MonacoApi from "monaco-editor";
import { charMatchPositions } from "../../shared/lib/quickScope.js";
import type { CursorStore } from "../../shared/stores/cursor.js";

interface QuickScopeOptions {
	/**
	 * The mounted editor, as state: the shell has none on its first renders,
	 * and a ref filling in later would re-run nothing — the keys would go
	 * unheard until vim's mode next changed.
	 */
	editor: MonacoApi.editor.IStandaloneCodeEditor | undefined;
	/** Followed by subscription, not by re-rendering whoever holds it. */
	cursor: CursorStore;
	vimEnabled: boolean;
	vimModeLabel: string;
	activePath: string;
}

type Phase =
	| { kind: "idle" }
	| { kind: "awaiting" }
	| { kind: "active"; char: string };

/**
 * clever-f for f/F/t/T: nothing shows while the motion awaits its
 * character; once it is typed, every occurrence of THAT character on the
 * line stays highlighted so `;`/`,` repeats are visible. Any other key
 * clears the overlay; insert mode never arms it.
 */
export function useQuickScope(options: QuickScopeOptions): void {
	const { editor, cursor, vimEnabled, vimModeLabel, activePath } = options;
	const [phase, setPhase] = useState<Phase>({ kind: "idle" });
	const phaseRef = useRef<Phase>(phase);
	phaseRef.current = phase;
	/** The overlay, drawn on the editor it was made for. */
	const decorationsRef = useRef<
		| {
				editor: MonacoApi.editor.IStandaloneCodeEditor;
				collection: MonacoApi.editor.IEditorDecorationsCollection;
		  }
		| undefined
	>(undefined);

	useEffect(() => {
		if (!editor) return;
		const armed = vimEnabled && vimModeLabel === "NORMAL";
		const listener = editor.onKeyDown((event) => {
			const key = event.browserEvent.key;
			const plain =
				!event.browserEvent.ctrlKey &&
				!event.browserEvent.metaKey &&
				!event.browserEvent.altKey;
			const current = phaseRef.current;
			if (!armed || !plain) {
				if (current.kind !== "idle") setPhase({ kind: "idle" });
				return;
			}
			if (current.kind === "awaiting") {
				setPhase(
					key.length === 1
						? { kind: "active", char: key }
						: { kind: "idle" },
				);
				return;
			}
			if (key === "f" || key === "t" || key === "F" || key === "T") {
				setPhase({ kind: "awaiting" });
				return;
			}
			if (current.kind === "active" && (key === ";" || key === ","))
				return;
			if (current.kind !== "idle") setPhase({ kind: "idle" });
		});
		return () => listener.dispose();
	}, [editor, vimEnabled, vimModeLabel]);

	useEffect(() => {
		if (!editor) return;
		if (decorationsRef.current?.editor !== editor)
			decorationsRef.current = {
				editor,
				collection: editor.createDecorationsCollection(),
			};
		const decorations = decorationsRef.current.collection;
		if (phase.kind !== "active" || !vimEnabled || vimModeLabel !== "NORMAL") {
			decorations.set([]);
			return;
		}
		const { char } = phase;
		// Every match but the one under the caret, redrawn as the caret moves.
		const paint = (): void => {
			const model = editor.getModel();
			const position = cursor.get();
			if (!model || position.line > model.getLineCount()) {
				decorations.set([]);
				return;
			}
			decorations.set(
				charMatchPositions(model.getLinesContent(), char)
					.filter(
						(match) =>
							match.line !== position.line || match.column !== position.column,
					)
					.map((match) => ({
						range: {
							startLineNumber: match.line,
							startColumn: match.column,
							endLineNumber: match.line,
							endColumn: match.column + 1,
						} as MonacoApi.Range,
						options: { inlineClassName: "qs-match" },
					})),
			);
		};
		paint();
		return cursor.subscribe(paint);
	}, [activePath, cursor, editor, phase, vimEnabled, vimModeLabel]);
}
