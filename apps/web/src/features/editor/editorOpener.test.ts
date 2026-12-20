import { describe, expect, it } from "vitest";
import type * as MonacoApi from "monaco-editor";
import { installEditorOpener, targetPosition } from "./editorOpener.js";

type Opener = MonacoApi.editor.ICodeEditorOpener;

function fakeMonaco() {
	const live: Opener[] = [];
	const monaco = {
		editor: {
			registerEditorOpener: (opener: Opener) => {
				live.push(opener);
				return { dispose: () => live.splice(live.indexOf(opener), 1) };
			},
		},
	} as object as typeof MonacoApi;
	return { monaco, live };
}

describe("installEditorOpener", () => {
	it("hands another file's target to the app, at the selection start", () => {
		const { monaco, live } = fakeMonaco();
		const opened: [string, number, number][] = [];
		installEditorOpener(monaco, (uri, line, column) => {
			opened.push([uri, line, column]);
			return uri.endsWith("util.zig");
		});
		const handled = live[0]!.openCodeEditor(
			{} as MonacoApi.editor.ICodeEditor,
			{ toString: () => "file:///ws/src/util.zig" } as MonacoApi.Uri,
			{ startLineNumber: 4, startColumn: 5, endLineNumber: 4, endColumn: 9 },
		);
		expect(handled).toBe(true);
		expect(opened).toEqual([["file:///ws/src/util.zig", 4, 5]]);
	});

	it("keeps one opener however often the editor mounts", () => {
		const { monaco, live } = fakeMonaco();
		installEditorOpener(monaco, () => false);
		installEditorOpener(monaco, () => true);
		expect(live).toHaveLength(1);
	});
});

describe("targetPosition", () => {
	it("reads a position, and defaults to the top", () => {
		expect(targetPosition({ lineNumber: 2, column: 3 })).toEqual({ line: 2, column: 3 });
		expect(targetPosition(undefined)).toEqual({ line: 1, column: 1 });
	});
});
