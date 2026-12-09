// @vitest-environment jsdom
import { act, cleanup, renderHook } from "@testing-library/react";
import type * as MonacoApi from "monaco-editor";
import { afterEach, expect, it, vi } from "vitest";
import { createCursorStore } from "../../shared/stores/cursor.js";
import { useQuickScope } from "./useQuickScope.js";

afterEach(cleanup);

type KeyListener = (event: { browserEvent: KeyboardEvent }) => void;

/** Just enough of an editor: its key listeners, a model, an overlay. */
function fakeEditor(lines: string[]) {
	const listeners = new Set<KeyListener>();
	const overlay = { set: vi.fn() };
	const editor = {
		onKeyDown: (listener: KeyListener) => {
			listeners.add(listener);
			return { dispose: () => listeners.delete(listener) };
		},
		createDecorationsCollection: () => overlay,
		getModel: () => ({
			getLineCount: () => lines.length,
			getLinesContent: () => lines,
		}),
	};
	const press = (key: string): void => {
		for (const listener of listeners)
			listener({ browserEvent: new KeyboardEvent("keydown", { key }) });
	};
	return {
		editor: editor as object as MonacoApi.editor.IStandaloneCodeEditor,
		listeners,
		overlay,
		press,
	};
}

it("hears f/t once the editor mounts after the first render", () => {
	const cursor = createCursorStore({ line: 1, column: 1 });
	const fake = fakeEditor(["abcabc"]);
	const rendered = renderHook(
		({ editor }: { editor: MonacoApi.editor.IStandaloneCodeEditor | undefined }) =>
			useQuickScope({
				editor,
				cursor,
				vimEnabled: true,
				vimModeLabel: "NORMAL",
				activePath: "main.zig",
			}),
		{
			initialProps: {
				editor: undefined as MonacoApi.editor.IStandaloneCodeEditor | undefined,
			},
		},
	);
	// The shell has no session, so no editor, on its first renders.
	rendered.rerender({ editor: fake.editor });
	expect(fake.listeners.size).toBe(1);
	act(() => fake.press("f"));
	act(() => fake.press("c"));
	const ranges = fake.overlay.set.mock.lastCall?.[0] as { range: MonacoApi.IRange }[];
	expect(ranges.map(({ range }) => range.startColumn)).toEqual([3, 6]);
	// The caret moves onto one of them: that one is no longer marked.
	act(() => cursor.set({ line: 1, column: 3 }));
	const after = fake.overlay.set.mock.lastCall?.[0] as { range: MonacoApi.IRange }[];
	expect(after.map(({ range }) => range.startColumn)).toEqual([6]);

	// A new editor takes over; the old one is let go.
	const next = fakeEditor(["xyz"]);
	rendered.rerender({ editor: next.editor });
	expect(fake.listeners.size).toBe(0);
	expect(next.listeners.size).toBe(1);
});
