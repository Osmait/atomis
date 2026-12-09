// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { groupOutput } from "../../shared/lib/terminalFolds.js";
import type { TerminalEntry } from "../../shared/types.js";
import { Terminal } from "./Terminal.js";
import { sanitizeTerminalText } from "../../shared/lib/ansi.js";

// Counted, still real: how many lines were rendered again.
vi.mock("../../shared/lib/ansi.js", async (importOriginal) => {
	const actual = await importOriginal<typeof import("../../shared/lib/ansi.js")>();
	return { ...actual, sanitizeTerminalText: vi.fn(actual.sanitizeTerminalText) };
});

afterEach(cleanup);

const entry = (
	chunk: string,
	receivedAt: number,
	line?: number,
): TerminalEntry => ({
	stream: "stdout",
	category: "program",
	chunk,
	receivedAt,
	...(line !== undefined
		? {
				sourceLocation: {
					path: "src/main.zig",
					line,
					column: 5,
					executionIndex: 1,
				},
			}
		: {}),
});

function renderTerminal(
	overrides: Partial<React.ComponentProps<typeof Terminal>> = {},
) {
	const handlers = {
		onTab: vi.fn(),
		onDock: vi.fn(),
		onToggleMax: vi.fn(),
		onToggleDrawer: vi.fn(),
		onOpenDrawer: vi.fn(),
		onClearOutput: vi.fn(),
		onCloseTerm: vi.fn(),
		onToggleFold: vi.fn(),
		onProblemJump: vi.fn(),
		onEntryClick: vi.fn(),
		onEntryHover: vi.fn(),
		onEntryLeave: vi.fn(),
	};
	const output = overrides.output ?? [entry("hola\n", 100, 3)];
	const props: React.ComponentProps<typeof Terminal> = {
		active: false,
		allProblems: [],
		busy: false,
		caseTone: () => "",
		depsBusy: false,
		depsCount: 0,
		depsPanel: <div data-testid="deps-stub" />,
		inputLines: "",
		inputPanel: <div data-testid="input-stub" />,
		httpPanel: <div data-testid="http-stub" />,
		dockEffective: "right",
		drawer: false,
		drawerScore: "0",
		entryFile: "main.zig",
		focused: false,
		lspLabel: "zls connected",
		narrow: false,
		openFolds: new Set(),
		output,
		outputRows: groupOutput(output),
		probesLabel: "4 / 4",
		runCommand: "zig build run",
		runStateLabel: "ready",
		stageLabel: "running…",
		tab: "output",
		termMax: false,
		termTone: "ok",
		testCommand: "zig test",
		tests: [],
		testsLabel: "—",
		testsTone: "",
		toolchainLabel: "0.16.0",
		...handlers,
		...overrides,
	};
	const view = render(<Terminal {...props} />);
	/** Re-renders the SAME instance with a new buffer, as streaming does. */
	const rerenderOutput = (next: TerminalEntry[]): void =>
		view.rerender(
			<Terminal {...props} output={next} outputRows={groupOutput(next)} />,
		);
	return { ...handlers, rerenderOutput };
}

describe("Terminal", () => {
	it("renders again only the lines that changed", () => {
		const output = Array.from({ length: 200 }, (_, index) => ({
			...entry(`line ${index}\n`, 100 + index, 3 + (index % 2)),
			seq: index + 1,
		}));
		const props = { output, outputRows: groupOutput(output, { loops: false }) };
		const view = render(<TerminalHarness {...props} onEntryClick={vi.fn()} />);
		vi.mocked(sanitizeTerminalText).mockClear();
		// A new chunk arrives, and the shell — re-rendering — hands down a
		// fresh closure for every handler, as it does on every keystroke.
		const next = [...output, { ...entry("fresh\n", 400), seq: 201 }];
		const onEntryClick = vi.fn();
		view.rerender(
			<TerminalHarness
				onEntryClick={onEntryClick}
				output={next}
				outputRows={groupOutput(next, { loops: false })}
			/>,
		);
		expect(vi.mocked(sanitizeTerminalText)).toHaveBeenCalledTimes(1);
		// A line that did not re-render still calls the newest handler.
		fireEvent.click(screen.getByText("line 0", { selector: "pre" }));
		expect(onEntryClick).toHaveBeenCalledWith(expect.objectContaining({ line: 3 }));
	});

	it("prints the prompt and the output with provenance affordances", () => {
		const handlers = renderTerminal();
		expect(screen.getByText("zig build run")).toBeTruthy();
		const line = screen.getByText("hola", { selector: "pre" });
		expect(line.closest(".output-entry")?.className).toContain("has-source");
		fireEvent.click(line.closest(".output-entry") as HTMLElement);
		expect(handlers.onEntryClick).toHaveBeenCalledWith(
			expect.objectContaining({ line: 3 }),
		);
		fireEvent.mouseLeave(line.closest(".output-entry") as HTMLElement);
		expect(handlers.onEntryLeave).toHaveBeenCalled();
	});

	it("collapses loop traces into a fold row", () => {
		const output = [0, 1, 2, 3].map((i) => entry(`iter ${i}\n`, 100 + i, 3));
		const handlers = renderTerminal({ output, outputRows: groupOutput(output) });
		const fold = screen.getByText(/trace · src\/main\.zig:3:5/);
		expect(screen.queryByText("iter 0", { selector: "pre" })).toBeNull();
		fireEvent.click(fold.closest("button") as HTMLElement);
		expect(handlers.onToggleFold).toHaveBeenCalledWith("loop:src/main.zig:3:5:0");
	});

	it("switches views from the ⋮ menu", () => {
		const handlers = renderTerminal();
		fireEvent.click(screen.getByLabelText("Terminal options"));
		fireEvent.click(screen.getByText("Runtime"));
		expect(handlers.onTab).toHaveBeenCalledWith("runtime");
	});

	it("focuses the first menu item on open and walks items with arrows", () => {
		renderTerminal();
		fireEvent.click(screen.getByLabelText("Terminal options"));
		const items = screen.getAllByRole("menuitem");
		const first = items[0] as HTMLElement;
		const last = items.at(-1) as HTMLElement;
		expect(document.activeElement).toBe(first);

		const menu = screen.getByRole("menu");
		fireEvent.keyDown(menu, { key: "ArrowDown" });
		expect(document.activeElement).toBe(items[1]);
		fireEvent.keyDown(menu, { key: "ArrowUp" });
		fireEvent.keyDown(menu, { key: "ArrowUp" });
		expect(document.activeElement).toBe(last);
		fireEvent.keyDown(menu, { key: "Home" });
		expect(document.activeElement).toBe(first);
	});

	it("returns focus to the ⋮ button when Escape closes the menu", () => {
		renderTerminal();
		const trigger = screen.getByLabelText("Terminal options");
		fireEvent.click(trigger);
		expect(screen.getByRole("menu")).toBeTruthy();
		fireEvent.keyDown(window, { key: "Escape" });
		expect(screen.queryByRole("menu")).toBeNull();
		expect(document.activeElement).toBe(trigger);
	});

	it("leaves focus alone when a click elsewhere closes the menu", () => {
		renderTerminal();
		fireEvent.click(screen.getByLabelText("Terminal options"));
		fireEvent.pointerDown(document.body);
		expect(screen.queryByRole("menu")).toBeNull();
		expect(document.activeElement).not.toBe(screen.getByLabelText("Terminal options"));
	});

	it("offers the Input view in the menu and shows it", () => {
		const handlers = renderTerminal();
		fireEvent.click(screen.getByLabelText("Terminal options"));
		fireEvent.click(screen.getByText("Input"));
		expect(handlers.onTab).toHaveBeenCalledWith("input");
		cleanup();
		renderTerminal({ tab: "input" });
		expect(screen.getByTestId("input-stub")).toBeTruthy();
	});

	it("says on Output that the program read input, and leads there", () => {
		renderTerminal();
		expect(screen.queryByText(/^stdin ·/)).toBeNull();
		cleanup();
		const handlers = renderTerminal({ inputLines: "3 lines" });
		fireEvent.click(screen.getByText("stdin · 3 lines"));
		expect(handlers.onTab).toHaveBeenCalledWith("input");
	});

	it("shows the stdin line under Output only when given one", () => {
		renderTerminal({ stdinLine: <div data-testid="stdin-stub" /> });
		expect(screen.getByTestId("stdin-stub")).toBeTruthy();
		cleanup();
		renderTerminal({ tab: "problems", stdinLine: <div data-testid="stdin-stub" /> });
		expect(screen.queryByTestId("stdin-stub")).toBeNull();
	});

	it("lists problems with their location and jumps on click", () => {
		const handlers = renderTerminal({
			tab: "problems",
			allProblems: [
				{
					owner: "compiler",
					message: "use of undeclared identifier",
					severity: "error",
					line: 7,
					column: 2,
					path: "src/main.zig",
				},
			],
		});
		fireEvent.click(screen.getByText("use of undeclared identifier"));
		expect(handlers.onProblemJump).toHaveBeenCalledWith(
			expect.objectContaining({ line: 7 }),
		);
	});

	it("shows the runtime grid values", () => {
		renderTerminal({ tab: "runtime" });
		expect(screen.getByText("4 / 4")).toBeTruthy();
		expect(screen.getByText("zls connected")).toBeTruthy();
		expect(screen.getByText("0.16.0")).toBeTruthy();
	});

	it("expands the tests bar into the drawer", () => {
		const handlers = renderTerminal();
		fireEvent.click(screen.getByTitle("Show tests (⌘T)"));
		expect(handlers.onOpenDrawer).toHaveBeenCalled();
	});

	it("renders the drawer children instead of the bar when open", () => {
		renderTerminal({
			drawer: true,
			children: <div data-testid="drawer-stub" />,
		});
		expect(screen.getByTestId("drawer-stub")).toBeTruthy();
		expect(screen.queryByTitle("Show tests (⌘T)")).toBeNull();
	});

	it("keeps timestamps anchored to the first entry after the buffer slides", () => {
		const first = { ...entry("uno\n", 1000), seq: 1 };
		const second = { ...entry("dos\n", 3500), seq: 2 };
		const view = renderTerminal({
			output: [first, second],
			outputRows: groupOutput([first, second]),
		});
		expect(screen.getByText("2.500s")).toBeTruthy();
		// The window slides: "uno" falls out. Relative to the new output[0]
		// this used to become 0.000s — the past rewriting itself.
		view.rerenderOutput([second]);
		expect(screen.getByText("2.500s")).toBeTruthy();
		expect(screen.queryByText("0.000s")).toBeNull();
	});

	it("strips ANSI escapes from rendered output", () => {
		const esc = String.fromCodePoint(0x1b);
		const colored = entry(`${esc}[31mrojo${esc}[0m\n`, 100);
		renderTerminal({
			output: [colored],
			outputRows: groupOutput([colored]),
		});
		expect(screen.getByText("rojo", { selector: "pre" })).toBeTruthy();
	});
});

/** The Terminal with fixed props but fresh handler closures per render. */
function TerminalHarness(
	props: Pick<React.ComponentProps<typeof Terminal>, "output" | "outputRows" | "onEntryClick">,
): React.JSX.Element {
	return (
		<Terminal
			active={false}
			allProblems={[]}
			busy={false}
			caseTone={() => ""}
			depsBusy={false}
			depsCount={0}
			depsPanel={null}
			dockEffective="right"
			drawer={false}
			drawerScore="0"
			entryFile="main.zig"
			focused={false}
			httpPanel={null}
			inputLines=""
			inputPanel={null}
			lspLabel=""
			narrow={false}
			onClearOutput={() => {}}
			onCloseTerm={() => {}}
			onDock={() => {}}
			onEntryClick={(location) => props.onEntryClick(location)}
			onEntryHover={() => {}}
			onEntryLeave={() => {}}
			onOpenDrawer={() => {}}
			onProblemJump={() => {}}
			onTab={() => {}}
			onToggleDrawer={() => {}}
			onToggleFold={() => {}}
			onToggleMax={() => {}}
			openFolds={new Set()}
			output={props.output}
			outputRows={props.outputRows}
			probesLabel=""
			runCommand="zig build run"
			runStateLabel="ready"
			stageLabel=""
			tab="output"
			termMax={false}
			termTone="ok"
			testCommand="zig test"
			tests={[]}
			testsLabel=""
			testsTone=""
			toolchainLabel=""
		/>
	);
}
