// @vitest-environment jsdom
import { act, cleanup, renderHook } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { useVim } from "./useVim.js";

vi.mock("monaco-vim", () => ({
	initVimMode: vi.fn(() => ({ dispose: vi.fn() })),
	StatusBar: class {
		setMode(): void {}
	},
	VimMode: { Vim: {} },
}));

afterEach(cleanup);

test("toggling vim mode leaves focus where it is (Settings stays open)", () => {
	const focus = vi.fn();
	const editorRef = { current: { focus } as never };
	const { result } = renderHook(() => useVim({ editorRef }));
	act(() => result.current.changeVimMode(!result.current.vimEnabled));
	expect(focus).not.toHaveBeenCalled();
});
