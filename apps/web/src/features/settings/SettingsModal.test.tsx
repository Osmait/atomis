// @vitest-environment jsdom
import {
	cleanup,
	fireEvent,
	render,
	screen,
	within,
} from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { DEFAULT_APPEARANCE } from "../../shared/stores/appearance.js";
import { SettingsModal } from "./SettingsModal.js";

vi.mock("../../shared/lib/fonts.js", () => ({
	APP_SIZES: [13],
	DEFAULT_FONT: "jetbrains",
	DEFAULT_SIZE: 13,
	detectAvailableFonts: () => new Set(["jetbrains"]),
	fontStack: () => "monospace",
	isAppSize: (size: number) => size === 13,
	MONO_FONTS: [
		{
			id: "jetbrains",
			label: "JetBrains Mono",
			family: "JetBrains Mono",
			bundled: true,
		},
	],
}));

afterEach(cleanup);

function renderModal(
	overrides: Partial<React.ComponentProps<typeof SettingsModal>> = {},
): ReturnType<typeof render> {
	return render(
		<SettingsModal
			defaultTemplate="zig"
			font={DEFAULT_APPEARANCE.font}
			fontSize={DEFAULT_APPEARANCE.fontSize}
			leader={DEFAULT_APPEARANCE.leader}
			onClose={vi.fn()}
			onDefaultTemplate={vi.fn()}
			onFont={vi.fn()}
			onLeader={vi.fn()}
			onPreview={vi.fn()}
			onSize={vi.fn()}
			onTheme={vi.fn()}
			onValueFmt={vi.fn()}
			previewTheme={undefined}
			theme={DEFAULT_APPEARANCE.theme}
			toggles={[]}
			valueFmt="dec"
			{...overrides}
		/>,
	);
}

describe("SettingsModal focus", () => {
	it("takes focus on open and gives it back on close", () => {
		const editor = document.createElement("textarea");
		document.body.append(editor);
		editor.focus();

		const { unmount } = renderModal();
		expect(screen.getByRole("dialog").getAttribute("aria-modal")).toBe("true");
		expect(document.activeElement).toBe(screen.getByRole("tab", { name: "Run" }));

		unmount();
		expect(document.activeElement).toBe(editor);
		editor.remove();
	});

	it("falls back when what had focus is gone by the time it closes", () => {
		const palette = document.createElement("input");
		document.body.append(palette);
		palette.focus();
		const focusFallback = vi.fn();

		const { unmount } = renderModal({ focusFallback });
		palette.remove();
		unmount();
		expect(focusFallback).toHaveBeenCalledOnce();
	});

	it("keeps Tab inside the dialog", () => {
		renderModal();
		const close = screen.getByTitle("Close");
		const last = screen.getByRole("button", { name: "chr" });

		last.focus();
		fireEvent.keyDown(window, { key: "Tab" });
		expect(document.activeElement).toBe(close);

		fireEvent.keyDown(window, { key: "Tab", shiftKey: true });
		expect(document.activeElement).toBe(last);
	});

	it("leaves the keyboard to a dialog opened over it", () => {
		const onClose = vi.fn();
		renderModal({ onClose });
		const palette = document.createElement("div");
		palette.setAttribute("role", "dialog");
		const input = document.createElement("input");
		palette.append(input);
		document.body.append(palette);
		input.focus();

		fireEvent.keyDown(window, { key: "Tab" });
		expect(document.activeElement).toBe(input);
		fireEvent.keyDown(window, { key: "Escape" });
		expect(onClose).not.toHaveBeenCalled();
		palette.remove();
	});
});

describe("SettingsModal state for assistive tech", () => {
	it("exposes toggles as switches and choices as pressed buttons", () => {
		renderModal({
			toggles: [
				{ label: "Sandbox", hint: "", group: "run", on: true, act: vi.fn() },
				{ label: "Auto Run", hint: "", group: "run", on: false, act: vi.fn() },
			],
		});

		expect(
			screen.getByRole("switch", { name: "Sandbox" }).getAttribute("aria-checked"),
		).toBe("true");
		expect(
			screen.getByRole("switch", { name: "Auto Run" }).getAttribute("aria-checked"),
		).toBe("false");
		expect(
			screen.getByRole("button", { name: "dec" }).getAttribute("aria-pressed"),
		).toBe("true");
		expect(
			screen.getByRole("button", { name: "hex" }).getAttribute("aria-pressed"),
		).toBe("false");

		fireEvent.click(screen.getByRole("tab", { name: "Appearance" }));
		expect(
			screen.getByRole("button", { name: "13" }).getAttribute("aria-pressed"),
		).toBe("true");
		expect(
			screen
				.getByRole("button", { name: "JetBrains Mono" })
				.getAttribute("aria-pressed"),
		).toBe("true");
	});
});

describe("SettingsModal default template", () => {
	it("lists every template, marks the current one, and reports changes", () => {
		const onDefaultTemplate = vi.fn();
		render(
			<SettingsModal
				defaultTemplate="zig"
				font={DEFAULT_APPEARANCE.font}
				fontSize={DEFAULT_APPEARANCE.fontSize}
				leader={DEFAULT_APPEARANCE.leader}
				onClose={vi.fn()}
				onDefaultTemplate={onDefaultTemplate}
				onFont={vi.fn()}
				onLeader={vi.fn()}
				onPreview={vi.fn()}
				onSize={vi.fn()}
				onTheme={vi.fn()}
				onValueFmt={vi.fn()}
				previewTheme={undefined}
				theme={DEFAULT_APPEARANCE.theme}
				toggles={[]}
				valueFmt="dec"
			/>,
		);

		fireEvent.click(screen.getByRole("tab", { name: "Editor" }));
		const group = screen.getByRole("group", { name: "Default template" });
		expect(within(group).getAllByRole("button")).toHaveLength(7);
		expect(
			within(group).getByTitle("Start new workspaces with Zig").getAttribute(
				"aria-pressed",
			),
		).toBe("true");
		expect(screen.getByText("main.rs")).toBeTruthy();

		fireEvent.click(within(group).getByTitle("Start new workspaces with Rust"));
		expect(onDefaultTemplate).toHaveBeenCalledWith("rust");
	});
});
