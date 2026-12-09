import { describe, expect, it } from "vitest";
import { createCursorStore } from "./cursor.js";

describe("createCursorStore", () => {
	it("tells its subscribers when the caret moves, and only then", () => {
		const store = createCursorStore();
		const seen: string[] = [];
		const unsubscribe = store.subscribe(() => {
			const { line, column } = store.get();
			seen.push(`${line}:${column}`);
		});
		store.set({ line: 2, column: 5 });
		// The same place again — a click on the caret — is not a move.
		store.set({ line: 2, column: 5 });
		store.set({ line: 3, column: 1 });
		unsubscribe();
		store.set({ line: 9, column: 9 });
		expect(seen).toEqual(["2:5", "3:1"]);
		expect(store.get()).toEqual({ line: 9, column: 9 });
	});

	it("keeps the snapshot stable between moves", () => {
		const store = createCursorStore({ line: 4, column: 7 });
		expect(store.get()).toBe(store.get());
	});
});
