// @vitest-environment jsdom
import { cleanup, render, screen } from "@testing-library/react";
import { createRef } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { act } from "react";
import { StatusBar } from "./StatusBar.js";
import { createCursorStore } from "../shared/stores/cursor.js";

afterEach(cleanup);

function renderBar(
	overrides: Partial<React.ComponentProps<typeof StatusBar>> = {},
) {
	render(
		<StatusBar
			activePath="main.zig"
			cursor={createCursorStore({ line: 4, column: 7 })}
			degradedMessages={[]}
			focusZone="editor"
			leaderPending={false}
			peers={1}
			runState="succeeded"
			timingLabel="zig · utf-8"
			valuesCount={3}
			vimModeLabel="NORMAL"
			vimStatusRef={createRef<HTMLDivElement>()}
			workspaceName="scratch"
			onWorkspace={() => {}}
			{...overrides}
		/>,
	);
}

describe("StatusBar", () => {
	it("shows the vim mode, path, values and cursor", () => {
		renderBar();
		expect(screen.getByText("NORMAL").className).toContain("mode-normal");
		expect(screen.getByText("src/main.zig")).toBeTruthy();
		expect(screen.getByText("+3")).toBeTruthy();
		expect(screen.getByText("4:7")).toBeTruthy();
		expect(screen.getByText("ready").className).toContain("state-succeeded");
	});

	it("follows the caret without its owner re-rendering", () => {
		const cursor = createCursorStore({ line: 1, column: 1 });
		let shellRenders = 0;
		function Shell(): React.JSX.Element {
			shellRenders += 1;
			return (
				<StatusBar
					activePath="main.zig"
					cursor={cursor}
					degradedMessages={[]}
					focusZone="editor"
					leaderPending={false}
					peers={1}
					runState="succeeded"
					timingLabel="zig · utf-8"
					valuesCount={3}
					vimModeLabel="NORMAL"
					vimStatusRef={createRef<HTMLDivElement>()}
					workspaceName="scratch"
					onWorkspace={() => {}}
				/>
			);
		}
		render(<Shell />);
		act(() => cursor.set({ line: 12, column: 3 }));
		expect(screen.getByText("12:3")).toBeTruthy();
		// The shell held the caret in its state: every move re-rendered the
		// whole app to change these two numbers.
		expect(shellRenders).toBe(1);
	});

	it("prioritizes LEADER over the zone and the zone over vim", () => {
		renderBar({ leaderPending: true, focusZone: "tree" });
		expect(screen.getByText("LEADER").className).toContain("mode-zone");
		cleanup();
		renderBar({ focusZone: "tree" });
		expect(screen.getByText("TREE")).toBeTruthy();
		cleanup();
		renderBar({ focusZone: "term" });
		expect(screen.getByText("TERMINAL")).toBeTruthy();
	});

	it("surfaces degraded toolchain messages", () => {
		renderBar({
			degradedMessages: ["rust: cargo no encontrado", "rust-analyzer ausente"],
		});
		expect(
			screen.getByText("rust: cargo no encontrado · rust-analyzer ausente"),
		).toBeTruthy();
	});
});
