import { useEffect } from "react";

/**
 * Closes a menu/popover on any pointer press outside `containSelector` or on
 * Escape — the shared dismiss behaviour of every dropdown and context menu.
 * `close` hears which: a menu left with Escape puts focus back on its
 * trigger, one left by clicking elsewhere lets the click place it.
 */
export function useDismissable(
	open: boolean,
	containSelector: string,
	close: (via: "pointer" | "escape") => void,
): void {
	useEffect(() => {
		if (!open) return;
		const onPointer = (event: PointerEvent): void => {
			if (
				event.target instanceof Element &&
				event.target.closest(containSelector)
			)
				return;
			close("pointer");
		};
		const onEscape = (event: KeyboardEvent): void => {
			if (event.key === "Escape") close("escape");
		};
		window.addEventListener("pointerdown", onPointer);
		window.addEventListener("keydown", onEscape);
		return () => {
			window.removeEventListener("pointerdown", onPointer);
			window.removeEventListener("keydown", onEscape);
		};
	}, [open, containSelector, close]);
}
