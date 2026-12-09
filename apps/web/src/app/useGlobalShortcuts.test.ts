// @vitest-environment jsdom
import { cleanup, renderHook } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { useGlobalShortcuts } from "./useGlobalShortcuts.js";

afterEach(() => {
	cleanup();
	vi.restoreAllMocks();
	document.body.replaceChildren();
});

function mount(paletteOpen = false) {
	const options = {
		paletteOpenRef: { current: paletteOpen },
		closePalette: vi.fn(),
		run: vi.fn(),
		toggleZen: vi.fn(),
		toggleTree: vi.fn(),
		toggleTerm: vi.fn(),
		openPalette: vi.fn(),
		formatDocument: vi.fn(),
		toggleDrawer: vi.fn(),
		toggleSettings: vi.fn(),
		setValueFmtIndex: vi.fn(),
	};
	renderHook(() => useGlobalShortcuts(options));
	return options;
}

function press(
	target: EventTarget,
	key: string,
	modifiers?: { ctrlKey?: boolean; metaKey?: boolean },
): KeyboardEvent {
	const event = new KeyboardEvent("keydown", {
		key,
		bubbles: true,
		cancelable: true,
		...(modifiers ?? { ctrlKey: true }),
	});
	target.dispatchEvent(event);
	return event;
}

function platform(name: string): void {
	vi.spyOn(navigator, "platform", "get").mockReturnValue(name);
}

describe("useGlobalShortcuts", () => {
	it("runs on Ctrl+Enter and opens the palette on Ctrl+K", () => {
		platform("Linux x86_64");
		const options = mount();
		expect(press(document.body, "Enter").defaultPrevented).toBe(true);
		press(document.body, "k");
		expect(options.run).toHaveBeenCalledOnce();
		expect(options.openPalette).toHaveBeenCalledOnce();
	});

	it("leaves the palette its own chords, except Escape", () => {
		platform("Linux x86_64");
		const options = mount(true);
		const enter = press(document.body, "Enter");
		expect(options.run).not.toHaveBeenCalled();
		expect(enter.defaultPrevented).toBe(false);
		press(document.body, "Escape", {});
		expect(options.closePalette).toHaveBeenCalledOnce();
	});

	it("leaves letter chords to plain text fields but not to Monaco", () => {
		platform("Linux x86_64");
		const options = mount();
		const input = document.createElement("input");
		const textarea = document.createElement("textarea");
		const monaco = document.createElement("div");
		monaco.className = "monaco-editor";
		const monacoInput = document.createElement("textarea");
		monaco.append(monacoInput);
		document.body.append(input, textarea, monaco);

		for (const field of [input, textarea])
			for (const key of ["k", "b", "t", "j", "s"])
				expect(press(field, key).defaultPrevented).toBe(false);
		expect(options.openPalette).not.toHaveBeenCalled();
		expect(options.toggleTree).not.toHaveBeenCalled();
		expect(options.formatDocument).not.toHaveBeenCalled();

		press(monacoInput, "k");
		expect(options.openPalette).toHaveBeenCalledOnce();
		// Running from the Input panel is still a chord away.
		press(textarea, "Enter");
		expect(options.run).toHaveBeenCalledOnce();
	});

	it("treats contenteditable as a text field", () => {
		platform("Linux x86_64");
		const options = mount();
		const editable = document.createElement("div");
		editable.contentEditable = "true";
		// jsdom does not compute isContentEditable from the attribute.
		Object.defineProperty(editable, "isContentEditable", { value: true });
		document.body.append(editable);
		press(editable, "b");
		expect(options.toggleTree).not.toHaveBeenCalled();
	});

	it("uses only ⌘ on Apple platforms, leaving Ctrl to text editing", () => {
		platform("MacIntel");
		const options = mount();
		expect(press(document.body, "k").defaultPrevented).toBe(false);
		expect(options.openPalette).not.toHaveBeenCalled();
		press(document.body, "k", { metaKey: true });
		expect(options.openPalette).toHaveBeenCalledOnce();
	});
});
