import { useEffect } from "react";
import { VALUE_FMTS } from "../shared/lib/lowlevel.js";

interface GlobalShortcutOptions {
	paletteOpenRef: React.RefObject<boolean>;
	closePalette: () => void;
	run: () => void;
	toggleZen: () => void;
	toggleTree: () => void;
	toggleTerm: () => void;
	openPalette: () => void;
	formatDocument: () => void;
	toggleDrawer: () => void;
	toggleSettings: () => void;
	setValueFmtIndex: (index: number) => void;
}

/**
 * Apple keyboards: there ⌘ is the app's modifier, and Ctrl+letter belongs to
 * text editing (Ctrl+K kills to the end of the line, Ctrl+T transposes, …).
 */
function isApplePlatform(): boolean {
	const platform =
		(navigator as Navigator & { userAgentData?: { platform?: string } })
			.userAgentData?.platform ?? navigator.platform;
	return /mac|iphone|ipad|ipod/i.test(platform);
}

/**
 * A text field of the page's own — an input, textarea or contenteditable —
 * as opposed to Monaco, whose hidden textarea is where the chords are meant
 * to work.
 */
function isPlainTextField(target: EventTarget | null): boolean {
	if (!(target instanceof HTMLElement)) return false;
	if (target.closest(".monaco-editor")) return false;
	return (
		target instanceof HTMLInputElement ||
		target instanceof HTMLTextAreaElement ||
		target.isContentEditable
	);
}

/** Letter chords a text field may want for itself: left alone there. */
const TEXT_FIELD_KEYS: ReadonlySet<string> = new Set(["b", "j", "k", "s", "t"]);

/**
 * The Ctrl/Cmd chords: ⌘↵ run, ⌘. zen, ⌘B tree, ⌘J terminal, ⌘K palette,
 * ⌘S format, ⌘T tests drawer, ⌘, settings, ⌘1–5 inline-value format —
 * plus Escape closing the palette.
 */
export function useGlobalShortcuts(options: GlobalShortcutOptions): void {
	const {
		paletteOpenRef,
		closePalette,
		run,
		toggleZen,
		toggleTree,
		toggleTerm,
		openPalette,
		formatDocument,
		toggleDrawer,
		toggleSettings,
		setValueFmtIndex,
	} = options;
	useEffect(() => {
		const onKey = (event: KeyboardEvent): void => {
			if (event.key === "Escape" && paletteOpenRef.current) {
				closePalette();
				return;
			}
			// The palette answers its own keys — ⌘↵ there opens the chosen
			// file beside the current one, it does not run.
			if (paletteOpenRef.current) return;
			const mod = isApplePlatform() ? event.metaKey : event.ctrlKey;
			if (!mod) return;
			const key = event.key.toLowerCase();
			if (TEXT_FIELD_KEYS.has(key) && isPlainTextField(event.target)) return;
			const claim = (): void => {
				event.preventDefault();
				event.stopPropagation();
			};
			if (event.key === "Enter") {
				claim();
				run();
			} else if (event.key === ".") {
				claim();
				toggleZen();
			} else if (key === "b") {
				claim();
				toggleTree();
			} else if (key === "j") {
				claim();
				toggleTerm();
			} else if (key === "k") {
				claim();
				openPalette();
			} else if (key === "s") {
				claim();
				formatDocument();
			} else if (key === "t") {
				claim();
				toggleDrawer();
			} else if (event.key === ",") {
				claim();
				toggleSettings();
			} else if ("12345".includes(event.key)) {
				claim();
				if (VALUE_FMTS[Number(event.key) - 1])
					setValueFmtIndex(Number(event.key) - 1);
			}
		};
		window.addEventListener("keydown", onKey, true);
		return () => window.removeEventListener("keydown", onKey, true);
	}, [
		closePalette,
		formatDocument,
		openPalette,
		paletteOpenRef,
		run,
		setValueFmtIndex,
		toggleDrawer,
		toggleSettings,
		toggleTerm,
		toggleTree,
		toggleZen,
	]);
}
