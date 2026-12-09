import { useSyncExternalStore } from "react";

export interface CursorPosition {
	line: number;
	column: number;
}

/**
 * The editor's caret, outside React state: it moves on every arrow key and
 * click, and held by the shell it re-rendered the whole app each time — the
 * file tree, the terminal and every output row — to change two numbers in
 * the status bar. Whatever shows it subscribes here instead.
 */
export interface CursorStore {
	get: () => CursorPosition;
	set: (position: CursorPosition) => void;
	subscribe: (listener: () => void) => () => void;
}

export function createCursorStore(initial?: CursorPosition): CursorStore {
	let current = initial ?? { line: 1, column: 1 };
	const listeners = new Set<() => void>();
	return {
		get: () => current,
		set: (position) => {
			if (position.line === current.line && position.column === current.column)
				return;
			current = { line: position.line, column: position.column };
			for (const listener of listeners) listener();
		},
		subscribe: (listener) => {
			listeners.add(listener);
			return () => {
				listeners.delete(listener);
			};
		},
	};
}

/** The caret, re-rendering only the component that reads it. */
export function useCursorPosition(store: CursorStore): CursorPosition {
	return useSyncExternalStore(store.subscribe, store.get);
}
