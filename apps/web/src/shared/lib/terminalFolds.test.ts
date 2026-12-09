import { describe, expect, it } from "vitest";
import {
	appendOutput,
	appendOutputs,
	groupOutput,
	OUTPUT_LIMIT,
	type TerminalEntry,
} from "./terminalFolds.js";

function line(
	chunk: string,
	options: Partial<TerminalEntry> = {},
): TerminalEntry {
	return {
		stream: "stdout",
		category: "program",
		chunk,
		receivedAt: 0,
		...options,
	};
}

function loopLine(
	chunk: string,
	executionIndex: number,
	seq?: number,
): TerminalEntry {
	return line(chunk, {
		stream: "stderr",
		...(seq !== undefined ? { seq } : {}),
		sourceLocation: {
			path: "src/main.zig",
			line: 4,
			column: 9,
			executionIndex,
			loop: { line: 3, column: 5, variable: "i", value: String(executionIndex - 1) },
		},
	});
}

/** First fold key of a grouping, for stability assertions. */
function firstFoldKey(entries: readonly TerminalEntry[]): string | undefined {
	for (const row of groupOutput(entries))
		if (row.kind === "fold") return row.key;
	return undefined;
}

describe("groupOutput", () => {
	it("keeps short runs as plain lines", () => {
		const rows = groupOutput([
			line("hola\n"),
			loopLine("iter 0\n", 1),
			loopLine("iter 1\n", 2),
			loopLine("iter 2\n", 3),
		]);
		expect(rows.every((row) => row.kind === "line")).toBe(true);
	});

	it("folds four or more lines from the same source statement", () => {
		const rows = groupOutput([
			line("inicio\n"),
			loopLine("iter 0\n", 1),
			loopLine("iter 1\n", 2),
			loopLine("iter 2\n", 3),
			loopLine("iter 3\n", 4),
			line("fin\n"),
		]);
		expect(rows.map((row) => row.kind)).toEqual(["line", "fold", "line"]);
		const fold = rows[1];
		if (fold?.kind !== "fold") throw new Error("expected fold");
		expect(fold.label).toBe("trace · src/main.zig:4:9 · loop i");
		expect(fold.entries).toHaveLength(4);
		expect(fold.entries[0]?.index).toBe(1);
	});

	it("leaves a REPL's answers unfolded when the program reads input", () => {
		const answers = [0, 1, 2, 3].map((n) => loopLine(`redis> (integer) ${n}\n`, n + 1));
		expect(groupOutput(answers, { loops: false }).map((row) => row.kind)).toEqual([
			"line",
			"line",
			"line",
			"line",
		]);
	});

	it("folds the error trace after a panic line", () => {
		const trace = (chunk: string): TerminalEntry =>
			line(chunk, { stream: "stderr", category: "error" });
		const rows = groupOutput([
			line("antes\n"),
			trace("thread 100 panic: boom\n"),
			trace("/lib/std/debug.zig:415:5\n"),
			trace("main.zig:4:5: in main\n"),
			trace("start.zig:100:2: in start\n"),
		]);
		expect(rows.map((row) => row.kind)).toEqual(["line", "line", "fold"]);
		const fold = rows[2];
		if (fold?.kind !== "fold") throw new Error("expected fold");
		expect(fold.label).toBe("panic trace");
		expect(fold.entries).toHaveLength(3);
	});

	it("keeps loop fold keys stable while the buffer window slides", () => {
		// Past 500 entries the buffer drops from the front, so every INDEX
		// shifts; a key built on the index re-mounted the fold and collapsed
		// its open state. The seq travels with the entry.
		const entries = [
			line("inicio\n", { seq: 10 }),
			loopLine("iter 0\n", 1, 11),
			loopLine("iter 1\n", 2, 12),
			loopLine("iter 2\n", 3, 13),
			loopLine("iter 3\n", 4, 14),
		];
		const before = firstFoldKey(entries);
		const after = firstFoldKey(entries.slice(1));
		expect(before).toBe("loop:src/main.zig:4:9:11");
		expect(after).toBe(before);
	});

	it("keeps a loop fold's key once its first line leaves the buffer", () => {
		// A trace longer than the buffer: its first entries are evicted
		// while it is still streaming, and the fold must not snap shut.
		let buffer: TerminalEntry[] = appendOutput([], line("inicio\n", { seq: 1 }));
		for (let seq = 2; seq < 10; seq++)
			buffer = appendOutput(buffer, loopLine(`iter ${seq}\n`, seq, seq));
		const before = firstFoldKey(buffer);
		expect(before).toBe("loop:src/main.zig:4:9:2");

		for (let seq = 10; seq < OUTPUT_LIMIT + 50; seq++)
			buffer = appendOutput(buffer, loopLine(`iter ${seq}\n`, seq, seq));
		expect(buffer).toHaveLength(OUTPUT_LIMIT);
		expect(buffer[0]?.seq).toBeGreaterThan(2);
		expect(firstFoldKey(buffer)).toBe(before);
	});

	it("appends a batch exactly as one entry at a time", () => {
		const start = [line("inicio\n", { seq: 1 }), loopLine("a\n", 2, 2)];
		const batch = [
			loopLine("a\n", 3, 3),
			line("between\n", { seq: 4 }),
			...Array.from({ length: OUTPUT_LIMIT }, (_, index) =>
				loopLine("b\n", index + 5, index + 5),
			),
		];
		const oneByOne = batch.reduce<TerminalEntry[]>(
			(buffer, next) => appendOutput(buffer, next),
			start,
		);
		expect(appendOutputs(start, batch)).toEqual(oneByOne);
		expect(oneByOne).toHaveLength(OUTPUT_LIMIT);
	});

	it("starts a new trace after a line from elsewhere", () => {
		let buffer: TerminalEntry[] = [];
		for (let seq = 1; seq <= 4; seq++)
			buffer = appendOutput(buffer, loopLine("a\n", seq, seq));
		buffer = appendOutput(buffer, line("between\n", { seq: 5 }));
		for (let seq = 6; seq <= 9; seq++)
			buffer = appendOutput(buffer, loopLine("b\n", seq, seq));
		const keys = groupOutput(buffer).flatMap((row) =>
			row.kind === "fold" ? [row.key] : [],
		);
		expect(keys).toEqual(["loop:src/main.zig:4:9:1", "loop:src/main.zig:4:9:6"]);
	});

	it("keeps panic fold keys stable while the buffer window slides", () => {
		const trace = (chunk: string, seq: number): TerminalEntry =>
			line(chunk, { stream: "stderr", category: "error", seq });
		const entries = [
			line("antes\n", { seq: 1 }),
			trace("thread 100 panic: boom\n", 2),
			trace("/lib/std/debug.zig:415:5\n", 3),
			trace("main.zig:4:5: in main\n", 4),
			trace("start.zig:100:2: in start\n", 5),
		];
		const before = firstFoldKey(entries);
		const after = firstFoldKey(entries.slice(1));
		expect(before).toBe("stack:3");
		expect(after).toBe(before);
	});

	it("falls back to the buffer index when entries carry no seq", () => {
		const rows = groupOutput([
			line("inicio\n"),
			loopLine("iter 0\n", 1),
			loopLine("iter 1\n", 2),
			loopLine("iter 2\n", 3),
			loopLine("iter 3\n", 4),
		]);
		const fold = rows.find((row) => row.kind === "fold");
		if (fold?.kind !== "fold") throw new Error("expected fold");
		expect(fold.key).toBe("loop:src/main.zig:4:9:1");
	});
});
