import React, {
	memo,
	useCallback,
	useEffect,
	useLayoutEffect,
	useRef,
	useState,
} from "react";
import type { RunResult, TestCase } from "@atomis/protocol";
import { useDismissable } from "../../shared/ui/useDismissable.js";
import { sanitizeTerminalText } from "../../shared/lib/ansi.js";
import type { OwnedDiagnostic } from "../../shared/lib/diagnostics.js";
import type { TerminalRow } from "../../shared/lib/terminalFolds.js";
import type { LogSourceLocation, TerminalEntry } from "../../shared/types.js";
import { Lucide } from "../../shared/ui/Lucide.js";

export type TerminalTab = "output" | "problems" | "runtime" | "deps" | "input" | "http";

interface OutputEntryProps {
	entry: TerminalEntry;
	child?: boolean;
	baseTime: number | undefined;
	entryFile: string;
	onEntryClick: (location: LogSourceLocation) => void;
	onEntryHover: (location?: LogSourceLocation) => void;
	onEntryLeave: () => void;
}

/**
 * One line of output. Memoized: the panel re-renders with every keystroke
 * and every chunk, and up to 500 of these each ran the terminal sanitizer
 * again over a line that had not changed. Entries are never mutated, and
 * the handlers come through `useLatest`, so a line re-renders only when it
 * or the run's base time does.
 */
const OutputEntry = memo(function OutputEntry(props: OutputEntryProps): React.JSX.Element {
	const { entry } = props;
	const location = entry.sourceLocation;
	const originPath = location?.path ?? `src/${props.entryFile}`;
	return (
		<div
			className={`output-entry${location ? " has-source" : ""}${props.child ? " fold-child" : ""}`}
			onClick={() => {
				if (location) props.onEntryClick(location);
			}}
			onKeyDown={(event) => {
				if (location && (event.key === "Enter" || event.key === " ")) {
					event.preventDefault();
					props.onEntryClick(location);
				}
			}}
			onMouseEnter={() => props.onEntryHover(location)}
			onMouseLeave={props.onEntryLeave}
			role={location ? "button" : undefined}
			tabIndex={location ? 0 : undefined}
			title={
				location
					? `Emitted by ${originPath}:${location.line}:${location.column} · execution #${location.executionIndex}`
					: undefined
			}
		>
			<span className="output-chevron">›</span>
			<pre className={entry.category}>{sanitizeTerminalText(entry.chunk)}</pre>
			<time>
				{((entry.receivedAt - (props.baseTime ?? entry.receivedAt)) / 1000).toFixed(3)}
				s
			</time>
			{location && (
				<span className="log-origin-tooltip">
					↳ {originPath}:{location.line}:{location.column} · execution #
					{location.executionIndex}
					{location.loop && (
						<>
							{" "}
							· loop {location.loop.line}:{location.loop.column} ·{" "}
							<b>
								{location.loop.variable}={location.loop.value}
							</b>
						</>
					)}
				</span>
			)}
		</div>
	);
});

/**
 * A stable function that always calls the latest `callback`: the parent
 * passes fresh closures on every render, which would defeat OutputEntry's
 * memo while doing exactly what the previous ones did.
 */
function useLatest<Callback extends (...args: never[]) => void>(
	callback: Callback,
): (...args: Parameters<Callback>) => void {
	const ref = useRef(callback);
	useLayoutEffect(() => {
		ref.current = callback;
	});
	return useCallback(
		(...args: Parameters<Callback>) => ref.current(...args),
		[],
	);
}

interface TerminalProps {
	focused: boolean;
	narrow: boolean;
	dockEffective: "right" | "bottom";
	termMax: boolean;
	drawer: boolean;
	tab: TerminalTab;
	onTab: (tab: TerminalTab) => void;
	onDock: (dock: "right" | "bottom") => void;
	onToggleMax: () => void;
	onToggleDrawer: () => void;
	onOpenDrawer: () => void;
	onClearOutput: () => void;
	onCloseTerm: () => void;
	termTone: string;
	runCommand: string;
	testCommand: string;
	output: TerminalEntry[];
	outputRows: TerminalRow[];
	openFolds: Set<string>;
	onToggleFold: (key: string) => void;
	entryFile: string;
	busy: boolean;
	active: boolean;
	stageLabel: string;
	allProblems: OwnedDiagnostic[];
	onProblemJump: (item: OwnedDiagnostic) => void;
	onEntryClick: (location: LogSourceLocation) => void;
	onEntryHover: (location?: LogSourceLocation) => void;
	onEntryLeave: () => void;
	runStateLabel: string;
	result?: RunResult;
	probesLabel: string;
	testsLabel: string;
	toolchainLabel: string;
	lspLabel: string;
	testsTone: string;
	drawerScore: string;
	tests: TestCase[];
	caseTone: (testId: string) => string;
	depsPanel: React.ReactNode;
	depsCount: number;
	depsBusy: boolean;
	inputPanel: React.ReactNode;
	/** "3 lines", or empty when the program reads nothing on stdin. */
	inputLines: string;
	/** Where an interactive run's program reads typed input, while it runs. */
	stdinLine?: React.ReactNode;
	httpPanel: React.ReactNode;
	/** The port a program run as a server is serving on right now. */
	servingPort?: number | undefined;
	children?: React.ReactNode;
}

/** The dockable terminal: Salida/Problems/Runtime views behind the ⋮ menu,
 * log provenance hover/click, collapsible folds, and the slim tests bar that
 * expands into the drawer (passed as children). */
/** Kept in step with `.term-menu` in the stylesheet. */
const MENU_WIDTH = 210;
const MENU_MARGIN = 8;
/** Below the button only if the whole menu fits there. */
const MENU_MIN_HEIGHT = 280;

/**
 * Arrow keys walk a role="menu" the way the role promises: Up/Down move
 * between items (wrapping), Home/End jump to the ends.
 */
function onMenuKeyDown(event: React.KeyboardEvent<HTMLElement>): void {
	const items = [
		...event.currentTarget.querySelectorAll<HTMLElement>(
			'[role="menuitem"]:not(:disabled)',
		),
	];
	if (items.length === 0) return;
	const index = items.indexOf(document.activeElement as HTMLElement);
	let next: number;
	if (event.key === "ArrowDown") next = (index + 1) % items.length;
	else if (event.key === "ArrowUp")
		next = (index - 1 + items.length) % items.length;
	else if (event.key === "Home") next = 0;
	else if (event.key === "End") next = items.length - 1;
	else return;
	event.preventDefault();
	items[next]?.focus();
}

export function Terminal(props: TerminalProps): React.JSX.Element {
	const [menuOpen, setMenuOpen] = useState(false);
	const menuButtonRef = useRef<HTMLButtonElement>(null);
	useDismissable(menuOpen, ".term-menu-wrap", (via) => {
		setMenuOpen(false);
		// Focus was on an item that is about to unmount: back to the ⋮.
		if (via === "escape") menuButtonRef.current?.focus();
	});
	const menuRef = useRef<HTMLDivElement>(null);
	// Opening the menu puts focus on its first item, so the arrow keys work
	// from the start, as they do in any other menu.
	useEffect(() => {
		if (menuOpen)
			menuRef.current?.querySelector<HTMLElement>('[role="menuitem"]')?.focus();
	}, [menuOpen]);
	const [menuAt, setMenuAt] = useState<{
		left: number;
		top?: number;
		bottom?: number;
	}>();

	/**
	 * The panel clips its overflow, and the button sits on its top edge, so a
	 * menu positioned inside it is cut off — upwards it lands outside the
	 * panel entirely, and downwards it is taller than the panel is when the
	 * terminal is docked at the bottom. So it is placed against the viewport
	 * instead, below the button when there is room and above it otherwise.
	 */
	const toggleMenu = (): void => {
		if (menuOpen) {
			setMenuOpen(false);
			return;
		}
		const rect = menuButtonRef.current?.getBoundingClientRect();
		if (rect) {
			const left = Math.max(
				MENU_MARGIN,
				Math.min(
					rect.right - MENU_WIDTH,
					window.innerWidth - MENU_WIDTH - MENU_MARGIN,
				),
			);
			setMenuAt(
				window.innerHeight - rect.bottom >= MENU_MIN_HEIGHT
					? { left, top: rect.bottom + 4 }
					: { left, bottom: window.innerHeight - rect.top + 4 },
			);
		}
		setMenuOpen(true);
	};
	const { tab, allProblems } = props;
	// Timestamps are relative to the run's FIRST entry, not to whatever the
	// sliding 500-entry buffer currently starts with — pinned when output
	// first appears, released when it is cleared (new run, Clear output),
	// so old lines' times cannot rewrite themselves as the window slides.
	const baseTimeRef = useRef<number | undefined>(undefined);
	const firstEntry = props.output[0];
	if (!firstEntry) baseTimeRef.current = undefined;
	else baseTimeRef.current ??= firstEntry.receivedAt;
	const onEntryClick = useLatest(props.onEntryClick);
	const onEntryHover = useLatest(props.onEntryHover);
	const onEntryLeave = useLatest(props.onEntryLeave);
	const entryProps = {
		baseTime: baseTimeRef.current,
		entryFile: props.entryFile,
		onEntryClick,
		onEntryHover,
		onEntryLeave,
	};
	return (
		<section className={`side-panel${props.focused ? " kb-zone" : ""}`}>
			<header className="pane-header terminal-header">
				<span className={`run-dot ${props.termTone}`} />
				{tab !== "output" && (
					<span className="term-view-label">
						{tab === "problems"
							? `Problems${allProblems.length ? ` ${allProblems.length}` : ""}`
							: tab === "deps"
								? `Dependencies${props.depsCount ? ` ${props.depsCount}` : ""}`
								: tab === "input"
									? "Input"
									: tab === "http"
										? "HTTP"
										: "Runtime"}
					</span>
				)}
				{/* Output is where a run's effect shows, so that is where to
				    say it read something — and the way to what it read. */}
				{tab === "output" && props.servingPort !== undefined && (
					<button
						className="term-stdin-chip serving"
						onClick={() => props.onTab("http")}
						title="The program is serving — open HTTP to call it"
					>
						● serving · PORT {props.servingPort}
					</button>
				)}
				{tab === "output" && props.inputLines && (
					<button
						className="term-stdin-chip"
						onClick={() => props.onTab("input")}
						title="The program reads this on stdin — open Input"
					>
						stdin · {props.inputLines}
					</button>
				)}
				<span className="term-menu-wrap">
					<button
						aria-expanded={menuOpen}
						aria-haspopup="menu"
						aria-label="Terminal options"
						className={`term-menu-btn${menuOpen ? " open" : ""}`}
						onClick={toggleMenu}
						ref={menuButtonRef}
					>
						<Lucide icon="ellipsis-vertical" size={15} />
					</button>
					{menuOpen && (
						<div
							className="term-menu"
							onKeyDown={onMenuKeyDown}
							ref={menuRef}
							role="menu"
							style={menuAt}
						>
							{!props.narrow && (
								<>
									<button
										className={
											props.dockEffective === "right" && !props.termMax
												? "on"
												: ""
										}
										onClick={() => {
											props.onDock("right");
											setMenuOpen(false);
										}}
										role="menuitem"
									>
										<Lucide icon="panel-right" size={13} />
										<span>Dock right</span>
									</button>
									<button
										className={
											props.dockEffective === "bottom" && !props.termMax
												? "on"
												: ""
										}
										onClick={() => {
											props.onDock("bottom");
											setMenuOpen(false);
										}}
										role="menuitem"
									>
										<Lucide icon="panel-bottom" size={13} />
										<span>Dock bottom</span>
									</button>
								</>
							)}
							<button
								className={props.termMax ? "on" : ""}
								onClick={() => {
									props.onToggleMax();
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide
									icon={props.termMax ? "minimize-2" : "maximize-2"}
									size={13}
								/>
								<span>
									{props.termMax ? "Restore size" : "Maximize"}
								</span>
							</button>
							<button
								className={props.drawer ? "on" : ""}
								onClick={() => {
									props.onToggleDrawer();
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="flask-conical" size={13} />
								<span>{props.drawer ? "Hide tests" : "Show tests"}</span>
								<b>⌘T</b>
							</button>
							<span className="term-menu-sep" />
							<button
								className={tab === "output" ? "on" : ""}
								onClick={() => {
									props.onTab("output");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="terminal" size={13} />
								<span>Output</span>
							</button>
							<button
								aria-label={`Problems (${allProblems.length})`}
								className={tab === "problems" ? "on" : ""}
								onClick={() => {
									props.onTab("problems");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="triangle-alert" size={13} />
								<span>
									Problems
									{allProblems.length ? ` ${allProblems.length}` : ""}
								</span>
							</button>
							<button
								className={tab === "runtime" ? "on" : ""}
								onClick={() => {
									props.onTab("runtime");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="activity" size={13} />
								<span>Runtime</span>
							</button>
							<button
								className={tab === "deps" ? "on" : ""}
								onClick={() => {
									props.onTab("deps");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="package" size={13} />
								<span>
									Dependencies
									{props.depsCount ? ` ${props.depsCount}` : ""}
								</span>
								{props.depsBusy && <b className="spin">⟳</b>}
							</button>
							<button
								className={tab === "input" ? "on" : ""}
								onClick={() => {
									props.onTab("input");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="keyboard" size={13} />
								<span>Input</span>
								{props.inputLines && <b>{props.inputLines}</b>}
							</button>
							<button
								className={tab === "http" ? "on" : ""}
								onClick={() => {
									props.onTab("http");
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="code" size={13} />
								<span>HTTP</span>
								{props.servingPort !== undefined && <b>serving</b>}
							</button>
							<span className="term-menu-sep" />
							<button
								onClick={() => {
									props.onClearOutput();
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="eraser" size={13} />
								<span>Clear output</span>
							</button>
							<button
								onClick={() => {
									props.onCloseTerm();
									setMenuOpen(false);
								}}
								role="menuitem"
							>
								<Lucide icon="x" size={13} />
								<span>Close terminal</span>
								<b>⌘J</b>
							</button>
						</div>
					)}
				</span>
			</header>

			<div className="panel-content">
				{tab === "output" && (
					<div className={`output-list${props.drawer ? " dimmed" : ""}`}>
						<div className="terminal-command">
							<b>$</b> {props.runCommand}
							{props.tests.length
								? ` · ${props.testCommand} (${props.tests.length})`
								: ""}
						</div>
						{props.outputRows.map((row) =>
							row.kind === "line" ? (
								<OutputEntry
									entry={row.entry}
									// Keyed by seq: the buffer index shifts when the
									// 500-entry window slides, and index keys re-mounted
									// every row past that point.
									key={row.entry.seq ?? row.index}
									{...entryProps}
								/>
							) : (
								<div className="fold-group" key={row.key}>
									<button
										className="fold-row"
										onClick={() => props.onToggleFold(row.key)}
									>
										<span>
											{props.openFolds.has(row.key) ? "▾" : "▸"} {row.label}{" "}
											({row.entries.length} lines)
										</span>
										<b>
											{props.openFolds.has(row.key) ? "hide" : "show"}
										</b>
									</button>
									{props.openFolds.has(row.key) &&
										row.entries.map((grouped) => (
											<OutputEntry
												child
												entry={grouped.entry}
												key={grouped.entry.seq ?? grouped.index}
												{...entryProps}
											/>
										))}
								</div>
							),
						)}
						{!props.output.length && !props.busy && (
							<p className="empty-state">Output will show up here.</p>
						)}
						{props.active && (
							<div className="run-stage">
								<span className="spin">⟳</span> {props.stageLabel}
							</div>
						)}
					</div>
				)}
				{tab === "problems" && (
					<ul className="problems-list">
						{allProblems.length ? (
							allProblems.map((item, index) => (
								<li
									className={`problem problem-${item.severity}`}
									key={`${item.owner}-${index}`}
								>
									<button onClick={() => props.onProblemJump(item)}>
										<i>{item.severity === "error" ? "×" : "△"}</i>
										<span>{item.message}</span>
										<small>
											{item.path ?? `src/${props.entryFile}`} · {item.owner} ·
											Ln {item.line}, Col {item.column}
										</small>
									</button>
								</li>
							))
						) : (
							<li className="empty-state">No diagnostics.</li>
						)}
					</ul>
				)}
				{tab === "deps" && props.depsPanel}
				{tab === "input" && props.inputPanel}
				{tab === "http" && props.httpPanel}
				{tab === "runtime" && (
					<div className="runtime-grid">
						<span>State</span>
						<b>{props.runStateLabel}</b>
						<span>Exit code</span>
						<b>{props.result?.exitCode ?? "—"}</b>
						<span>Signal</span>
						<b>{props.result?.signal ?? "—"}</b>
						<span>Timeout</span>
						<b>{props.result?.timedOut ? "yes" : "no"}</b>
						<span>Probes / values</span>
						<b>{props.probesLabel}</b>
						<span>Tests</span>
						<b>{props.testsLabel}</b>
						<span>Toolchain</span>
						<b>{props.toolchainLabel}</b>
						<span>LSP</span>
						<b className="capabilities">{props.lspLabel}</b>
					</div>
				)}
			</div>
			{tab === "output" && props.stdinLine}

			{tab === "output" && !props.drawer && (
				<button
					className="test-bar"
					onClick={props.onOpenDrawer}
					title="Show tests (⌘T)"
				>
					<Lucide icon="chevron-up" size={13} />
					<span className="test-bar-label">
						<span className={`run-dot ${props.testsTone}`} />
						Tests
					</span>
					<span className="case-bars">
						{props.tests.slice(0, 24).map((test) => (
							<span
								className={`case-bar ${props.caseTone(test.testId)}`}
								key={test.testId}
							/>
						))}
					</span>
					<b className={`test-score ${props.testsTone}`}>
						{props.drawerScore}
					</b>
					<span className="test-bar-kbd">⌘T</span>
				</button>
			)}

			{tab === "output" && props.drawer && props.children}
		</section>
	);
}
