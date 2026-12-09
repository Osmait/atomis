// @vitest-environment jsdom
import { cleanup, renderHook } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { Monaco } from "@monaco-editor/react";
import { useActiveFileInLsp } from "./useActiveFileInLsp.js";

afterEach(() => {
	cleanup();
	vi.useRealTimers();
});

const monacoRef = {
	current: {
		editor: { getModel: (uri: { value: string }) => ({ uri }) },
		Uri: { parse: (value: string) => ({ value }) },
	} as object as Monaco,
};

describe("useActiveFileInLsp", () => {
	it("opens a file once per switch, not once per edit", () => {
		vi.useFakeTimers();
		const openInLsp = vi.fn();
		const main = { path: "main.py", uri: "file:///ws/src/main.py", source: "a" };
		const rendered = renderHook(
			({ file }) => useActiveFileInLsp(file, monacoRef, openInLsp, "s1"),
			{ initialProps: { file: main } },
		);
		vi.runAllTimers();
		expect(openInLsp).toHaveBeenCalledTimes(1);
		// Every keystroke replaces the file object: same file, no new open
		// — for a language whose client has closed, each one was a socket.
		for (const source of ["ab", "abc", "abcd"]) {
			rendered.rerender({ file: { ...main, source } });
			vi.runAllTimers();
		}
		expect(openInLsp).toHaveBeenCalledTimes(1);
		// Switching files opens the new one.
		rendered.rerender({
			file: { path: "util.py", uri: "file:///ws/src/util.py", source: "" },
		});
		vi.runAllTimers();
		expect(openInLsp).toHaveBeenCalledTimes(2);
		expect(openInLsp.mock.calls[1]?.[0]).toBe("util.py");
	});

	it("opens the file again in a new session that kept it", () => {
		vi.useFakeTimers();
		const openInLsp = vi.fn();
		const main = { path: "main.py", uri: "file:///ws/src/main.py" };
		const rendered = renderHook(
			({ sessionId }) => useActiveFileInLsp(main, monacoRef, openInLsp, sessionId),
			{ initialProps: { sessionId: "s1" } },
		);
		vi.runAllTimers();
		expect(openInLsp).toHaveBeenCalledTimes(1);
		// A failed switch away and back: a new session, the same file and
		// URI, and the last session's language clients disposed.
		rendered.rerender({ sessionId: "s2" });
		vi.runAllTimers();
		expect(openInLsp).toHaveBeenCalledTimes(2);
		expect(openInLsp.mock.calls[1]?.[0]).toBe("main.py");
	});
});
