export interface TerminalSourceLocation {
	path?: string;
	line: number;
	column: number;
	executionIndex: number;
	loop?: { line: number; column: number; variable: string; value: string };
}

export interface TerminalEntry {
	stream: "stdout" | "stderr";
	/** "input" is typed input echoed by the client, never from the server. */
	category: "program" | "error" | "input";
	chunk: string;
	receivedAt: number;
	/**
	 * Monotonic id assigned at arrival. The buffer keeps only the last 500
	 * entries, so an entry's INDEX shifts every time the window slides —
	 * anything keyed by index (React rows, fold open-state) re-mounts or
	 * collapses mid-stream. The seq never changes.
	 */
	seq?: number;
	/**
	 * The seq of the first entry in the unbroken streak of lines from this
	 * entry's statement — a loop trace's start. Stamped on arrival (see
	 * appendOutput), so it outlives that first entry leaving the buffer.
	 */
	traceStart?: number;
	sourceLocation?: TerminalSourceLocation;
}

export type TerminalRow =
	| { kind: "line"; entry: TerminalEntry; index: number }
	| {
			kind: "fold";
			key: string;
			label: string;
			entries: { entry: TerminalEntry; index: number }[];
	  };

const LOOP_FOLD_MIN = 4;
const STACK_FOLD_MIN = 3;

function sourceKey(entry: TerminalEntry): string | undefined {
	const location = entry.sourceLocation;
	if (!location) return undefined;
	return `${location.path ?? "src/main.zig"}:${location.line}:${location.column}`;
}

/** How many entries the terminal keeps; older ones drop from the front. */
export const OUTPUT_LIMIT = 500;

/**
 * Appends an entry to the output buffer, keeping the last OUTPUT_LIMIT.
 * An entry from the same statement as the one before it carries that
 * streak's traceStart: once a long trace's first line slides out of the
 * window, its fold still knows where it began, and keeps its key (and so
 * its open state).
 */
export function appendOutput(
	buffer: readonly TerminalEntry[],
	entry: TerminalEntry,
): TerminalEntry[] {
	return appendOutputs(buffer, [entry]);
}

/** `appendOutput` for several entries at once, in one copy of the buffer. */
export function appendOutputs(
	buffer: readonly TerminalEntry[],
	entries: readonly TerminalEntry[],
): TerminalEntry[] {
	const next = [...buffer];
	for (const entry of entries) {
		const previous = next.at(-1);
		const key = sourceKey(entry);
		const continues =
			key !== undefined && previous !== undefined && sourceKey(previous) === key;
		const traceStart = continues
			? (previous.traceStart ?? previous.seq)
			: entry.seq;
		next.push(traceStart === undefined ? entry : { ...entry, traceStart });
	}
	return next.slice(-OUTPUT_LIMIT);
}

/**
 * Groups repetitive terminal output into collapsible folds: runs of lines
 * produced by the same source statement (loop traces) and the error trace
 * that follows a panic line. Every other entry stays a plain line.
 */
export function groupOutput(
	entries: readonly TerminalEntry[],
	options: {
		/**
		 * Fold runs of lines from one statement. Off for a program reading
		 * stdin: a REPL answers every command from the same print, and that
		 * conversation is the output, not a trace to tuck away.
		 */
		loops?: boolean;
	} = {},
): TerminalRow[] {
	const foldLoops = options.loops ?? true;
	const rows: TerminalRow[] = [];
	let index = 0;
	while (index < entries.length) {
		const entry = entries[index];
		if (!entry) break;
		const key = foldLoops ? sourceKey(entry) : undefined;
		if (key) {
			let end = index;
			while (end < entries.length) {
				const candidate = entries[end];
				if (!candidate || sourceKey(candidate) !== key) break;
				end++;
			}
			if (end - index >= LOOP_FOLD_MIN) {
				const location = entry.sourceLocation;
				const loopSuffix = location?.loop
					? ` · loop ${location.loop.variable}`
					: "";
				const start = index;
				rows.push({
					kind: "fold",
					// Keyed by where the trace began, not its buffer index nor
					// its first visible entry: both change as the 500-entry
					// window slides, which re-mounted the fold and collapsed
					// it mid-stream.
					key: `loop:${key}:${entry.traceStart ?? entry.seq ?? start}`,
					label: `trace · ${key}${loopSuffix}`,
					entries: entries
						.slice(start, end)
						.map((grouped, offset) => ({
							entry: grouped,
							index: start + offset,
						})),
				});
				index = end;
				continue;
			}
		}
		rows.push({ kind: "line", entry, index });
		index++;
		if (entry.category === "error" && /(?:^|\s)panic:/i.test(entry.chunk)) {
			let end = index;
			while (end < entries.length) {
				const candidate = entries[end];
				if (
					!candidate ||
					candidate.category !== "error" ||
					/(?:^|\s)panic:/i.test(candidate.chunk)
				)
					break;
				end++;
			}
			if (end - index >= STACK_FOLD_MIN) {
				const start = index;
				rows.push({
					kind: "fold",
					key: `stack:${entries[start]?.seq ?? start}`,
					label: "panic trace",
					entries: entries
						.slice(start, end)
						.map((grouped, offset) => ({
							entry: grouped,
							index: start + offset,
						})),
				});
				index = end;
			}
		}
	}
	return rows;
}
