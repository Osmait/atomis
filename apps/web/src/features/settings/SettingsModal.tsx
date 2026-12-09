import type React from "react";
import { useEffect, useMemo, useRef, useState } from "react";
import type { Language } from "@atomis/protocol";
import { WEB_LANGUAGE_PACKS } from "../editor/languagePacks.js";
import { VALUE_FMTS, type ValueFmt } from "../../shared/lib/lowlevel.js";
import { Lucide } from "../../shared/ui/Lucide.js";

import {
	APP_THEMES,
	isUsableLeader,
	leaderLabel,
	LEADER_OPTIONS,
	type LeaderKey,
} from "../../shared/stores/appearance.js";
import {
	APP_SIZES,
	detectAvailableFonts,
	fontStack,
	MONO_FONTS,
} from "../../shared/lib/fonts.js";
import { paletteOf, type AppTheme, type Palette } from "../../shared/lib/themes.js";

/** Which tab a behaviour toggle belongs to. */
export type ToggleGroup = "run" | "editor" | "appearance";

export interface Toggle {
	label: string;
	hint: string;
	group: ToggleGroup;
	on: boolean;
	disabled?: boolean;
	act: () => void;
}

const TABS = [
	{ id: "run", label: "Run", icon: "play" },
	{ id: "editor", label: "Editor", icon: "code" },
	{ id: "appearance", label: "Appearance", icon: "palette" },
	{ id: "keyboard", label: "Keyboard", icon: "keyboard" },
] as const;

type TabId = (typeof TABS)[number]["id"];

interface SettingsModalProps {
	toggles: Toggle[];
	defaultTemplate: Language;
	onDefaultTemplate: (language: Language) => void;
	valueFmt: ValueFmt;
	onValueFmt: (fmt: ValueFmt) => void;
	theme: AppTheme;
	onTheme: (theme: AppTheme) => void;
	/** Hovering a theme paints the window without committing to it. */
	previewTheme: AppTheme | undefined;
	onPreview: (theme: AppTheme | undefined) => void;
	font: string;
	onFont: (id: string) => void;
	fontSize: number;
	onSize: (size: number) => void;
	leader: LeaderKey;
	onLeader: (leader: LeaderKey) => void;
	onClose: () => void;
	/**
	 * Where focus goes on close when what had it on open is gone — opened
	 * from the command palette, that input unmounted with the palette.
	 */
	focusFallback?: () => void;
}

/**
 * A miniature of the editor in a palette: enough of the real thing —
 * gutter, keywords, a string, a comment, the status strip — to tell two
 * themes apart without applying either.
 */
function ThemePreview({ palette }: { palette: Palette }): React.JSX.Element {
	return (
		<div
			className="theme-preview"
			style={{
				background: palette.panelBorder ?? palette.base,
				borderColor: palette.surface0,
			}}
		>
			<div
				className="theme-preview-side"
				style={{ background: palette.panelSide ?? palette.mantle }}
			>
				<span style={{ background: palette.surface1 }} />
				<span style={{ background: palette.surface0 }} />
				<span style={{ background: palette.surface0 }} />
			</div>
			<div
				className="theme-preview-code"
				style={{
					background: palette.panelEditor ?? palette.surface,
					color: palette.text,
				}}
			>
				<div>
					<span style={{ color: palette.dim }}>1</span>
					<span style={{ color: palette.mauve, fontWeight: 700 }}>const</span>
					<span style={{ color: palette.text }}>std</span>
					<span style={{ color: palette.sky }}>=</span>
					<span style={{ color: palette.peach }}>@import</span>
					<span style={{ color: palette.green }}>&quot;std&quot;</span>
				</div>
				<div>
					<span style={{ color: palette.dim }}>2</span>
					<span style={{ color: palette.mauve, fontWeight: 700 }}>fn</span>
					<span style={{ color: palette.blue }}>main</span>
					<span style={{ color: palette.yellow }}>!void</span>
				</div>
				<div>
					<span style={{ color: palette.dim }}>3</span>
					<span style={{ color: palette.overlayDim, fontStyle: "italic" }}>
						{"// inline values"}
					</span>
					<span style={{ color: palette.teal }}>42</span>
				</div>
				<div>
					<span style={{ color: palette.dim }}>4</span>
					<span style={{ color: palette.red }}>error</span>
					<span style={{ color: palette.yellow }}>warn</span>
					<span style={{ color: palette.subtext }}>ok</span>
				</div>
			</div>
		</div>
	);
}

/**
 * Keeps Tab inside the dialog: past the last control it wraps to the first
 * and back, instead of walking into the page behind the backdrop.
 */
function trapTab(event: KeyboardEvent, dialog: HTMLElement | null): void {
	if (!dialog) return;
	const focusable = [
		...dialog.querySelectorAll<HTMLElement>(
			"button:not(:disabled), input:not(:disabled), select:not(:disabled), [tabindex]:not([tabindex='-1'])",
		),
	];
	const first = focusable[0];
	const last = focusable.at(-1);
	if (!first || !last) return;
	const active = document.activeElement;
	const inside = active instanceof Node && dialog.contains(active);
	if (event.shiftKey && (active === first || !inside)) {
		event.preventDefault();
		last.focus();
	} else if (!event.shiftKey && (active === last || !inside)) {
		event.preventDefault();
		first.focus();
	}
}

function ToggleRow({ toggle }: { toggle: Toggle }): React.JSX.Element {
	return (
		<button
			aria-checked={toggle.on}
			className="settings-toggle"
			disabled={toggle.disabled}
			onClick={toggle.act}
			role="switch"
		>
			<span className="settings-toggle-label">{toggle.label}</span>
			{toggle.hint && (
				<span className="settings-toggle-hint">{toggle.hint}</span>
			)}
			<span className={`switch${toggle.on ? " on" : ""}`}>
				<span className="knob" />
			</span>
		</button>
	);
}

/**
 * Preferences dialog (⌘,), split into tabs by what a setting affects rather
 * than one long scroll: Run, Editor, Appearance and Keyboard.
 */
export function SettingsModal({
	toggles,
	defaultTemplate,
	onDefaultTemplate,
	valueFmt,
	onValueFmt,
	theme,
	onTheme,
	previewTheme,
	onPreview,
	font,
	onFont,
	fontSize,
	onSize,
	leader,
	onLeader,
	onClose,
	focusFallback,
}: SettingsModalProps): React.JSX.Element {
	const [tab, setTab] = useState<TabId>("run");
	const dialogRef = useRef<HTMLDivElement>(null);
	// Where focus was when the dialog opened — usually the editor. Read on
	// the first render, before the effect below moves focus into the dialog.
	const [returnFocus] = useState(() =>
		document.activeElement instanceof HTMLElement
			? document.activeElement
			: undefined,
	);

	const focusFallbackRef = useRef(focusFallback);
	focusFallbackRef.current = focusFallback;

	// Take focus on open and give it back on close: otherwise the editor
	// keeps it behind the backdrop, and keystrokes (vim's above all) edit
	// code nobody can see.
	useEffect(() => {
		dialogRef.current
			?.querySelector<HTMLElement>('[role="tab"][aria-selected="true"]')
			?.focus();
		return () => {
			// Focusing a detached node does nothing, leaving focus on <body>.
			if (returnFocus?.isConnected) returnFocus.focus();
			else focusFallbackRef.current?.();
		};
	}, [returnFocus]);

	const [capturing, setCapturing] = useState(false);
	// Measuring every family touches the canvas, so do it once per opening
	// rather than on each render.
	const installed = useMemo(() => detectAvailableFonts(), []);

	useEffect(() => {
		const onKey = (event: KeyboardEvent): void => {
			// Another dialog opened over this one (the command palette) owns
			// the keyboard: its Tab walks its own results, its Escape closes it.
			const active = document.activeElement;
			const owner = active instanceof Element ? active.closest("[role='dialog']") : null;
			if (owner && owner !== dialogRef.current) return;
			if (event.key === "Escape") {
				event.stopPropagation();
				// While recording, Escape backs out of the recording only —
				// otherwise there would be no way to change your mind.
				if (capturing) setCapturing(false);
				else onClose();
			} else if (event.key === "Tab") {
				trapTab(event, dialogRef.current);
			}
		};
		window.addEventListener("keydown", onKey, true);
		return () => window.removeEventListener("keydown", onKey, true);
	}, [capturing, onClose]);

	// Recording swallows the next key press, whatever it is: the dialog's own
	// shortcuts must not fire while the point is to capture them.
	useEffect(() => {
		if (!capturing) return;
		const onKey = (event: KeyboardEvent): void => {
			if (event.key === "Escape") return;
			event.preventDefault();
			event.stopPropagation();
			// A modifier on its own is the user still reaching for the key.
			if (!isUsableLeader(event.key)) return;
			onLeader(event.key);
			setCapturing(false);
		};
		window.addEventListener("keydown", onKey, true);
		return () => window.removeEventListener("keydown", onKey, true);
	}, [capturing, onLeader]);

	const groupToggles = (group: ToggleGroup): Toggle[] =>
		toggles.filter((toggle) => toggle.group === group);

	return (
		<div
			className="settings-backdrop"
			onClick={onClose}
			onKeyDown={() => {}}
			role="presentation"
		>
			<div
				className="settings-modal"
				onClick={(event) => event.stopPropagation()}
				onKeyDown={() => {}}
				ref={dialogRef}
				role="dialog"
				aria-label="Settings"
				aria-modal="true"
			>
				<header className="settings-header">
					<Lucide icon="settings" size={15} />
					<span>Settings</span>
					<button className="settings-close" onClick={onClose} title="Close">
						<Lucide icon="x" size={14} />
					</button>
				</header>

				<div className="settings-tabs" role="tablist">
					{TABS.map((entry) => (
						<button
							aria-selected={tab === entry.id}
							className={`settings-tab${tab === entry.id ? " active" : ""}`}
							key={entry.id}
							onClick={() => setTab(entry.id)}
							role="tab"
						>
							<Lucide icon={entry.icon} size={13} />
							{entry.label}
						</button>
					))}
				</div>

				<div className="settings-body">
					{tab === "run" && (
						<>
							<section className="settings-section">
								<div className="settings-title">Behaviour</div>
								{groupToggles("run").map((toggle) => (
									<ToggleRow key={toggle.label} toggle={toggle} />
								))}
							</section>
							<section className="settings-section">
								<div className="settings-title">Inline values</div>
								<div className="settings-pills fmt-switch">
									{VALUE_FMTS.map((fmt, index) => (
										<button
											aria-pressed={valueFmt === fmt}
											className={valueFmt === fmt ? "active" : ""}
											key={fmt}
											onClick={() => onValueFmt(fmt)}
											title={`⌘${index + 1}`}
										>
											{fmt}
										</button>
									))}
								</div>
							</section>
						</>
					)}

					{tab === "editor" && (
						<>
							<section className="settings-section">
								<div className="settings-title">Default template</div>
								<p className="settings-description">
									Used for new scratch sessions and named workspaces. Existing
									files stay unchanged.
								</p>
								<div
									aria-label="Default template"
									className="template-grid"
									role="group"
								>
									{Object.values(WEB_LANGUAGE_PACKS).map((template) => (
										<button
											aria-pressed={defaultTemplate === template.id}
											className={defaultTemplate === template.id ? "active" : ""}
											key={template.id}
											onClick={() => onDefaultTemplate(template.id)}
											title={`Start new workspaces with ${template.label}`}
										>
											<span className="template-name">{template.label}</span>
											<code>{template.entryFile}</code>
										</button>
									))}
								</div>
							</section>
							<section className="settings-section">
								<div className="settings-title">Editor</div>
								{groupToggles("editor").map((toggle) => (
									<ToggleRow key={toggle.label} toggle={toggle} />
								))}
							</section>
						</>
					)}

					{tab === "appearance" && (
						<>
							<section className="settings-section">
								<div className="settings-title">Theme</div>
								<ThemePreview palette={paletteOf(previewTheme ?? theme)} />
								<div
									className="theme-grid"
									onMouseLeave={() => onPreview(undefined)}
								>
									{APP_THEMES.map((entry) => (
										<button
											aria-pressed={theme === entry.id}
											className={`theme-card${theme === entry.id ? " active" : ""}`}
											key={entry.id}
											onClick={() => onTheme(entry.id)}
											onFocus={() => onPreview(entry.id)}
											onMouseEnter={() => onPreview(entry.id)}
										>
											<span className="theme-swatches">
												<span
													style={{ background: entry.palette.surface }}
												/>
												<span style={{ background: entry.palette.mauve }} />
												<span style={{ background: entry.palette.green }} />
												<span style={{ background: entry.palette.peach }} />
											</span>
											{entry.label}
										</button>
									))}
								</div>
							</section>
							<section className="settings-section">
								<div className="settings-title">Typography</div>
								<div className="font-grid">
									{MONO_FONTS
										// Installed first: what you can actually use here.
										.toSorted(
											(left, right) =>
												Number(installed.has(right.id)) -
												Number(installed.has(left.id)),
										)
										.map((entry) => {
											const here = installed.has(entry.id);
											return (
												<button
													aria-pressed={font === entry.id}
													className={`font-card${font === entry.id ? " active" : ""}${here ? "" : " missing"}`}
													key={entry.id}
													onClick={() => onFont(entry.id)}
													style={here ? { fontFamily: fontStack(entry.id) } : {}}
													title={
														here
															? entry.label
															: `${entry.label} — not installed on this device`
													}
												>
													{entry.label}
													{!here && <span className="font-missing">·</span>}
												</button>
											);
										})}
								</div>
								<div className="settings-sizes">
									<span>Size</span>
									{APP_SIZES.map((size) => (
										<button
											aria-pressed={fontSize === size}
											className={fontSize === size ? "active" : ""}
											key={size}
											onClick={() => onSize(size)}
										>
											{size}
										</button>
									))}
								</div>
							</section>
							<section className="settings-section">
								<div className="settings-title">Window</div>
								{groupToggles("appearance").map((toggle) => (
									<ToggleRow key={toggle.label} toggle={toggle} />
								))}
							</section>
						</>
					)}

					{tab === "keyboard" && (
						<section className="settings-section">
							<div className="settings-title">Leader key</div>
							<div className="leader-row">
								<button
									className={`leader-capture${capturing ? " capturing" : ""}`}
									onClick={() => setCapturing((previous) => !previous)}
								>
									{capturing ? (
										"Press any key…"
									) : (
										<>
											Leader is <kbd>{leaderLabel(leader)}</kbd>
										</>
									)}
								</button>
								{capturing && (
									<span className="settings-toggle-hint">
										Esc to keep the current one
									</span>
								)}
							</div>
							<div className="settings-pills">
								{LEADER_OPTIONS.map((option) => (
									<button
										aria-pressed={leader === option.key}
										className={leader === option.key ? "active" : ""}
										key={option.key}
										onClick={() => onLeader(option.key)}
									>
										{option.label}
									</button>
								))}
							</div>
							<div className="settings-toggle-hint">
								leader+e tree · leader+t terminal · leader+h/l switches panel ·
								leader+o closes the other tabs · Shift+H/L cycles tabs ·
								j/k navigate
							</div>
						</section>
					)}
				</div>
			</div>
		</div>
	);
}
