import type { Monaco } from "@monaco-editor/react";
import { EditorPane } from "../features/editor/EditorPane.js";
import React, {
	useCallback,
	useEffect,
	useMemo,
	useRef,
	useState,
} from "react";
import { createPortal } from "react-dom";
import type {
	CreateSessionResponse,
	Dependency,
	Language,
} from "@atomis/protocol";
import type * as MonacoApi from "monaco-editor";
import type { EditorContextMenuState } from "../features/editor/editorContextMenu.js";
import { useEditorContextMenu } from "../features/editor/useEditorContextMenu.js";
import { CommandPalette } from "./CommandPalette.js";
import {
	EditorContextMenu,
	TreeContextMenu,
} from "./ContextMenus.js";
import { Sidebar } from "../features/files/Sidebar.js";
import { PeekPanel } from "../features/editor/PeekPanel.js";
import { SettingsModal } from "../features/settings/SettingsModal.js";
import { StatusBar, ZenPill } from "./StatusBar.js";
import type { TerminalTab } from "../features/terminal/Terminal.js";
import { TerminalPane } from "../features/terminal/TerminalPane.js";
import { WorkspacePicker } from "../features/workspaces/WorkspacePicker.js";
import { DemoPicker } from "../features/demos/DemoPicker.js";
import { HttpPanel } from "../features/http/HttpPanel.js";
import { useHttpPanel } from "../features/http/useHttpPanel.js";
import { detectEndpoints } from "../features/http/endpoints.js";
import { updateVimAppCommands } from "../features/editor/vimExtensions.js";
import { useDismissable } from "../shared/ui/useDismissable.js";
import { confirmAction, ConfirmHost } from "../shared/ui/confirm.js";
import { useEditorDecorations } from "../features/editor/useEditorDecorations.js";
import { useGlobalShortcuts } from "./useGlobalShortcuts.js";
import { useKeyboardNav, type TreeNavRow } from "./useKeyboardNav.js";
import { useMediaLayout } from "./useMediaLayout.js";
import { usePeekPanel } from "../features/editor/usePeekPanel.js";
import { useQuickScope } from "../features/editor/useQuickScope.js";
import { useProjectFiles } from "../features/files/useProjectFiles.js";
import { useRuntimeEvents } from "../features/runtime/useRuntimeEvents.js";
import { useRunInput } from "../features/runtime/useRunInput.js";
import {
	languageForPath,
	lspLanguageForPath,
	lspUnavailable,
	monacoIdsServedBy,
	monacoLanguageFor,
	WEB_LANGUAGE_PACKS,
} from "../features/editor/languagePacks.js";
import {
	parseIntegerPreview,
	VALUE_FMTS,
	type ValueFmt,
} from "../shared/lib/lowlevel.js";
import { LspClient, type LspWorkspaceHooks } from "../features/editor/lsp/LspClient.js";
import { installEditorOpener } from "../features/editor/editorOpener.js";
import { useActiveFileInLsp } from "../features/editor/lsp/useActiveFileInLsp.js";
import { lspSeverityName, type JsonValue } from "../features/editor/lsp/protocol.js";
import {
	APPEARANCE_KEY,
	loadAppearance,
} from "../shared/stores/appearance.js";
import { flattenProblems, type OwnedDiagnostic } from "../shared/lib/diagnostics.js";
import { buildTreeRows } from "../shared/lib/fileTree.js";
import { websocketUrl } from "../shared/api/client.js";
import {
	computeFailsByFile,
	isActive,
	isBusy,
	TEST_HINTS,
	termTone,
	testsTone,
	totalFails,
	zenStatusLabel,
	zenTone,
} from "../shared/lib/runSummary.js";
import { type InlineValue } from "../shared/lib/runtimeState.js";
import {
	CHROME_KEY,
	loadChrome,
	saveChrome,
	tabsVisible,
	type ChromeSettings,
} from "../shared/stores/chrome.js";
import { subscribeToPreferences } from "../shared/stores/storage.js";
import { createCursorStore } from "../shared/stores/cursor.js";
import { fontStack } from "../shared/lib/fonts.js";
import { useRuntimeSocket } from "../features/runtime/useRuntimeSocket.js";

import { useAppearance } from "../features/settings/useAppearance.js";
import { settingsToggles } from "../features/settings/toggles.js";
import { useVim } from "../features/editor/useVim.js";
import { useEditorMount } from "../features/editor/useEditorMount.js";
import { useEditorClipboard } from "../features/editor/useEditorClipboard.js";
import { useSourceNavigation } from "../features/editor/useSourceNavigation.js";
import { useWorkspaces } from "../features/workspaces/useWorkspaces.js";
import { useSessionLifecycle } from "../features/session/useSessionLifecycle.js";
import {
	DEFAULT_TEMPLATE_KEY,
	INLINE_LOGS_KEY,
	SETTINGS_KEY,
	VALUE_FMT_KEY,
	VIM_MODE_KEY,
	loadDefaultTemplate,
	loadEntrySource,
	loadInlineLogs,
	loadLayout,
	loadSettings,
	loadValueFmt,
	loadVimMode,
	saveDefaultTemplate,
	saveEntrySource,
	saveLayout,
	saveSettings,
	saveValueFmt,
	type LayoutState,
	type Settings,
} from "../shared/stores/settings.js";
import type { LogSourceLocation, ProjectFile } from "../shared/types.js";
import { findProjectFile } from "../shared/lib/uris.js";

/** The previous list while this one holds the same items, in order. */
function useStableList(list: readonly string[]): readonly string[] {
	const ref = useRef(list);
	if (
		ref.current.length !== list.length ||
		ref.current.some((item, index) => item !== list[index])
	)
		ref.current = list;
	return ref.current;
}

export function App(): React.JSX.Element {
	const entryRef = useRef("main.zig");
	const [session, setSession] = useState<CreateSessionResponse>();
	const [files, setFiles] = useState<ProjectFile[]>([]);
	const [startupError, setStartupError] = useState<string>();
	/** A workspace switch that failed — recoverable, unlike a failed boot. */
	const [switchError, setSwitchError] = useState<string>();
	const [settings, setSettings] = useState<Settings>(loadSettings);
	const [defaultTemplate, setDefaultTemplate] = useState(loadDefaultTemplate);
	const [valueFmt, setValueFmt] = useState<ValueFmt>(loadValueFmt);
	const [settingsOpen, setSettingsOpen] = useState(false);
	const [status, setStatus] = useState("Starting…");
	const [tab, setTab] = useState<TerminalTab>("output");
	const [drawerTab, setDrawerTab] = useState<"tests" | "hist">("tests");
	const [capabilities, setCapabilities] = useState<
		Partial<Record<Language, Record<string, JsonValue>>>
	>({});
	// The caret lives outside React state: see createCursorStore.
	const [cursorStore] = useState(createCursorStore);
	const [inlineLogs, setInlineLogs] = useState(loadInlineLogs);
	const [editorContextMenu, setEditorContextMenu] =
		useState<EditorContextMenuState>();
	const [layout, setLayout] = useState<LayoutState>(loadLayout);
	const [chrome, setChrome] = useState<ChromeSettings>(loadChrome);
	const [paletteOpen, setPaletteOpen] = useState(false);
	const [workspacePickerOpen, setWorkspacePickerOpen] = useState(false);
	const [demoPickerOpen, setDemoPickerOpen] = useState(false);
	const [switching, setSwitching] = useState(false);


	const editorRef = useRef<MonacoApi.editor.IStandaloneCodeEditor | undefined>(
		undefined,
	);
	const monacoRef = useRef<Monaco | undefined>(undefined);

	const {
		vimEnabled,
		vimEnabledRef,
		vimModeLabel,
		vimModeRef,
		vimStatusRef,
		changeVimMode,
		syncVimEnabled,
		setupVimKeys,
		attachVim,
		formatAndNormal,
		escape,
		disposeVim,
	} = useVim({ editorRef });

	const {
		appearance,
		appearanceRef,
		updateAppearance,
		activeTheme,
		palette,
		previewTheme,
		setPreviewTheme,
		setAppearance,
	} = useAppearance({ monacoRef, zen: layout.zen, session });

	// Settings changed on another device arrive over the runtime socket and
	// land in the shared store; re-read through the same loaders so what
	// validates a stored value is the same code either way. Only the keys
	// that actually moved are reported, so this never re-renders on our own
	// change — which matters because `settings` gates the auto-run effect.
	const applyRemoteSettingsRef = useRef<(remote: Settings) => void>(() => {});
	useEffect(
		() =>
			subscribeToPreferences((changed) => {
				if (changed.has(SETTINGS_KEY)) applyRemoteSettingsRef.current(loadSettings());
				if (changed.has(VALUE_FMT_KEY)) setValueFmt(loadValueFmt());
				if (changed.has(DEFAULT_TEMPLATE_KEY))
					setDefaultTemplate(loadDefaultTemplate());
				if (changed.has(APPEARANCE_KEY)) setAppearance(loadAppearance());
				if (changed.has(VIM_MODE_KEY)) syncVimEnabled(loadVimMode());
				if (changed.has(INLINE_LOGS_KEY)) setInlineLogs(loadInlineLogs());
				if (changed.has(CHROME_KEY)) setChrome(loadChrome());
			}),
		[setAppearance, syncVimEnabled],
	);

	const lspClientsRef = useRef<Partial<Record<Language, LspClient>>>({});
	/** What a language client asks of the editor (see LspWorkspaceHooks);
	 * set once the functions it needs exist, read at call time. */
	const lspWorkspaceRef = useRef<LspWorkspaceHooks>({});
	/**
	 * Languages whose server was stopped for being idle. An edit in one of
	 * them starts a new client; any other closed client stays closed until a
	 * file is opened, or a language without a server would reconnect on
	 * every keystroke.
	 */
	const lspPausedRef = useRef(new Set<Language>());
	/** Per language, the documents its servers have published diagnostics
	 * for: outlives the clients, whose markers a kept dispose leaves. */
	const lspDiagnosedRef = useRef<Partial<Record<Language, Set<string>>>>({});
	const sessionRef = useRef<CreateSessionResponse | undefined>(undefined);
	const activeLanguageRef = useRef<Language>("zig");
	const decorationsRef = useRef<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>(undefined);
	const errorLensDecorationsRef = useRef<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>(undefined);
	const logSourceDecorationsRef = useRef<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>(undefined);
	const pinnedLogLocationRef = useRef<LogSourceLocation | undefined>(undefined);
	const errorLensWidgetsRef = useRef<MonacoApi.editor.IContentWidget[]>([]);
	const testLensDecorationsRef = useRef<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>(undefined);
	const testLensWidgetsRef = useRef<MonacoApi.editor.IContentWidget[]>([]);
	const inlineLogDecorationsRef = useRef<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>(undefined);
	const versionRef = useRef(1);
	const filesRef = useRef<ProjectFile[]>([]);

	/**
	 * The one way to change the file list: the ref keeps callbacks reading
	 * the current value, the state makes the UI render it, and writing only
	 * one of them is how they drift apart.
	 */
	const setProjectFiles = useCallback(
		(next: ProjectFile[] | ((previous: ProjectFile[]) => ProjectFile[])) => {
			const value =
				typeof next === "function" ? next(filesRef.current) : next;
			filesRef.current = value;
			setFiles(value);
		},
		[],
	);
	const lastRunLanguageRef = useRef<Language | null>(null);
	const settingsRef = useRef(settings);
	// Server mode is the session's, never a saved setting: left on, every
	// later program would get a server's hour instead of its run timeout.
	const serveRef = useRef(false);
	const [serve, setServeState] = useState(false);
	const treeNavRef = useRef<TreeNavRow[]>([]);
	const layoutRef = useRef(layout);
	layoutRef.current = layout;
	const paletteOpenRef = useRef(paletteOpen);
	paletteOpenRef.current = paletteOpen;

	const { narrow, tight } = useMediaLayout();

	const runtime = useRuntimeEvents({
		versionRef,
		filesRef,
		setProjectFiles,
		monacoRef,
		entryRef,
		pinnedLogLocationRef,
		logSourceDecorationsRef,
		setStatus,
	});
	const {
		reset: resetRuntime,
		runState,
		catalog,
		catalogRef,
		values,
		valuesRef,
		stale,
		setStale,
		peers,
		revisionRef,
		conflict,
		applyRemoteEditRef,
		editBase,
		output,
		setOutput,
		setDiagnostics,
		result,
		tests,
		testResults,
		testSummary,
		setDrawer,
		setOpenFolds,
		handleRuntimeEvent,
	} = runtime;

	const allProblems = useMemo<OwnedDiagnostic[]>(
		// entryRef is read through the ref on purpose: it moves only when the
		// session does, and a session change resets the diagnostics anyway.
		() => flattenProblems(runtime.diagnostics, entryRef.current),
		[runtime.diagnostics],
	);

	const recoverSessionRef = useRef<(dirty: readonly string[]) => Promise<void>>(async () => {});
	// Read by the idle watch at its own pace, so a ref rather than a dep.
	// Installing counts: closing the socket cancels the install, and a
	// session's seeded installs would not resume after it.
	const runBusyRef = useRef(false);
	const depsBusy = runtime.depsState === "installing" || runtime.depsState === "removing";
	useEffect(() => {
		runBusyRef.current = isBusy(runState) || depsBusy;
	}, [runState, depsBusy]);
	const { sendRuntime, closeRuntime } = useRuntimeSocket({
		session,
		handleRuntimeEvent,
		settingsRef,
		serveRef,
		filesRef,
		entryRef,
		versionRef,
		revisionRef,
		lspClientsRef,
		setStatus,
		onSessionExpired: useCallback((dirty: readonly string[]) => recoverSessionRef.current(dirty), []),
		busyRef: runBusyRef,
		// The language servers an idle tab let go of come back with the
		// next edit, the same way as those the server stopped for idleness.
		onIdlePause: useCallback((languages: Language[]) => {
			for (const language of languages) lspPausedRef.current.add(language);
		}, []),
	});

	const ensureLspClient = useCallback(
		(
			language: Language,
			model: MonacoApi.editor.ITextModel,
		): LspClient | undefined => {
			const existing = lspClientsRef.current[language];
			if (existing) return existing;
			const monaco = monacoRef.current;
			const created = sessionRef.current;
			if (!monaco || !created) return undefined;
			// No server for it on this host: the socket would only be
			// accepted to be closed (1011), over and over.
			if (lspUnavailable(created, language)) return undefined;
			const workspaceUri = created.documentUri.slice(
				0,
				created.documentUri.lastIndexOf("/"),
			);
			const pack = WEB_LANGUAGE_PACKS[language];
			const serverName = pack.serverName;
			const client = new LspClient(
				monaco,
				model,
				workspaceUri,
				(capabilitiesResult) =>
					setCapabilities((previous) => ({
						...previous,
						[language]: capabilitiesResult,
					})),
				(uri, items) => {
					// Compared canonically: a server may publish the URI in
					// Monaco's encoding (`%28`), never the server's (`(`).
					const path = findProjectFile(filesRef.current, uri, (raw) =>
						monaco.Uri.parse(raw).toString(),
					)?.path;
					// A URI that is no project file has nowhere to show. Kept
					// without a path, it landed on the entry file, at the
					// wrong lines, and nothing ever cleared it.
					if (path === undefined) return;
					setDiagnostics((previous) => ({
						...previous,
						[`${serverName}:${path}`]: items.map((item) => ({
							path: `src/${path}`,
							message: item.message,
							severity: lspSeverityName(item.severity),
							line: item.range.start.line + 1,
							column: item.range.start.character + 1,
							endLine: item.range.end.line + 1,
							endColumn: item.range.end.character + 1,
							...(item.code !== undefined ? { code: item.code } : {}),
							source: item.source ?? serverName,
						})),
					}));
				},
				setStatus,
				monacoIdsServedBy(language),
				serverName,
				(lspDiagnosedRef.current[language] ??= new Set()),
				{
					ensureModel: (uri) => lspWorkspaceRef.current.ensureModel?.(uri),
					modelEdited: (edited) => lspWorkspaceRef.current.modelEdited?.(edited),
				},
			);
			lspClientsRef.current[language] = client;
			// A client whose socket has closed answers nothing, but it used
			// to stay cached — every ensure kept handing it back. Dropped on
			// close (by identity, in case a newer client took the slot), so
			// the next ensure builds a live one.
			lspPausedRef.current.delete(language);
			client.onClose = () => {
				if (lspClientsRef.current[language] === client)
					delete lspClientsRef.current[language];
				if (client.pausedForIdle) lspPausedRef.current.add(language);
			};
			client.connect(
				websocketUrl("/ws/lsp", created, { lang: language }),
				versionRef.current,
			);
			return client;
		},
		[setDiagnostics],
	);

	const openInLsp = useCallback(
		(path: string, model: MonacoApi.editor.ITextModel): void => {
			const language = lspLanguageForPath(path, sessionRef.current?.language);
			if (!language) return;
			const client = ensureLspClient(language, model);
			client?.open(model, versionRef.current);
		},
		[ensureLspClient],
	);

	/**
	 * A deleted or renamed file takes its diagnostics with it. Waiting for
	 * the LSP's empty publishDiagnostics does not work: by the time it
	 * arrives the file has left filesRef, so the publish keys under the URI
	 * while the stale entries sit under the path — listed forever. Both the
	 * per-server keys and the path-attributed entries of the shared owners
	 * (compiler, runtime, instrumenter) are pruned at operation time.
	 */
	const pruneDiagnosticsForPath = useCallback(
		(path: string): void => {
			const docPath = `src/${path}`;
			const lspKeys = new Set(
				Object.values(WEB_LANGUAGE_PACKS).map(
					(pack) => `${pack.serverName}:${path}`,
				),
			);
			setDiagnostics((previous) => {
				const next: typeof previous = {};
				for (const [owner, items] of Object.entries(previous)) {
					if (lspKeys.has(owner)) continue;
					next[owner] = items.filter((item) => item.path !== docPath);
				}
				return next;
			});
		},
		[setDiagnostics],
	);

	const {
		input,
		setInput,
		flushInput,
		mode: stdinMode,
		setMode: setStdinMode,
	} = useRunInput(session, sendRuntime);
	// What a recovered scratch session must not lose: read at recovery time.
	const scratchStateRef = useRef<{ input: string; dependencies: Dependency[] }>({ input: "", dependencies: [] });
	useEffect(() => {
		scratchStateRef.current = { input, dependencies: runtime.deps };
	}, [input, runtime.deps]);
	/** The interactive run whose input was ended with EOF: no more to type. */
	const [stdinClosedRun, setStdinClosedRun] = useState<string>();
	// Open while the run the server opened stdin for is the one running —
	// another run starting, or this one ending, closes it by itself.
	const stdinOpen =
		runtime.stdinRunId !== undefined &&
		runtime.stdinRunId === runtime.runId &&
		runtime.stdinRunId !== stdinClosedRun &&
		isBusy(runtime.runState);
	const sendStdin = useCallback(
		(text: string, eof: boolean): void => {
			if (!session) return;
			if (text) runtime.echoInput(text);
			if (eof) setStdinClosedRun(runtime.stdinRunId);
			sendRuntime({
				type: "stdin.write",
				sessionId: session.sessionId,
				data: text,
				...(eof ? { eof: true } : {}),
			});
		},
		[runtime, sendRuntime, session],
	);
	const project = useProjectFiles({
		session,
		sendRuntime,
		versionRef,
		entryRef,
		activeLanguageRef,
		filesRef,
		setProjectFiles,
		lspClientsRef,
		monacoRef,
		openInLsp,
		pinnedLogLocationRef,
		logSourceDecorationsRef,
		setStatus,
		pruneDiagnosticsFor: pruneDiagnosticsForPath,
	});
	const {
		activePath,
		activePathRef,
		openTabs,
		openTabsRef,
		selectFile,
		toggleFolder,
		resetToEntry,
		closeOtherTabs,
		setSrcCollapsed,
		setTreeContextMenu,
		reconcileCatalog,
	} = project;
	useEffect(() => reconcileCatalog(files), [files, reconcileCatalog]);

	// Leave the focused buffer alone. The runtime keeps its previous base
	// until the editor actually takes the peer's text.
	applyRemoteEditRef.current = (path, source) => {
		if (activePathRef.current === path && editorRef.current?.hasTextFocus())
			return false;
		setProjectFiles((previous) =>
			previous.map((file) => (file.path === path ? { ...file, source } : file)),
		);
		const model = editorRef.current?.getModel();
		if (activePathRef.current === path && model && model.getValue() !== source) {
			model.setValue(source);
			// setValue re-enters onChange, which cuts on "nothing changed" —
			// the file list above already holds this text — so the LSP never
			// hears the didChange and keeps diagnosing the old document. Tell
			// it directly. The runtime's document version stays put (this is
			// not our edit, and the version gate compares exactly); the
			// client pads its own wire version monotonic.
			const language = lspLanguageForPath(path, sessionRef.current?.language);
			if (language)
				lspClientsRef.current[language]?.change(
					model,
					versionRef.current,
					source,
				);
		}
		return true;
	};


	const updateLayout = useCallback((patch: Partial<LayoutState>): void => {
		setLayout((previous) => {
			const next = { ...previous, ...patch };
			saveLayout(next);
			return next;
		});
	}, []);
	const toggleZen = useCallback(
		() => updateLayout({ zen: !layoutRef.current.zen }),
		[updateLayout],
	);
	const updateChrome = useCallback((patch: Partial<ChromeSettings>): void => {
		setChrome((previous) => {
			const next = { ...previous, ...patch };
			saveChrome(next);
			return next;
		});
	}, []);

	const nav = useKeyboardNav({
		appearanceRef,
		vimEnabledRef,
		vimModeRef,
		paletteOpenRef,
		layoutRef,
		updateLayout,
		openTabsRef,
		activePathRef,
		treeNavRef,
		editorRef,
		selectFile,
		toggleFolder,
		closeOtherTabs,
		expandTreeRoot: useCallback(
			() => setSrcCollapsed(false),
			[setSrcCollapsed],
		),
	});
	const { focusZone, leaderPending, treeSel, setFocusZone } = nav;

	const peekPanel = usePeekPanel({
		editorRef,
		valuesRef,
		values,
		stale,
		activePath,
	});
	const { peek, setPeek, peekOverride, setPeekOverride, peekNode } = peekPanel;

	// ── Session lifecycle ──
	// Opening a session is the same work on first load and on every
	// workspace switch: tear the old one down, ask for a new one, and let
	// the socket/LSP effects rebuild themselves around it.
	const { switchToWorkspace, openDemo, boot, retryBoot, recoverSession } = useSessionLifecycle({
		filesRef,
		activeLanguageRef,
		// Also the start of every switch attempt, which is why it clears the
		// previous attempt's error: the picker reopens with it on failure.
		closePicker: useCallback(() => {
			setWorkspacePickerOpen(false);
			setSwitchError(undefined);
		}, []),
		closeRuntime,
		entryRef,
		lspClientsRef,
		resetRuntime,
		resetToEntry,
		sessionRef,
		setCapabilities,
		setPeek,
		setProjectFiles,
		setSession,
		setSettings,
		setStartupError,
		// A switch failing is not a boot failing: the UI around the old
		// session is still worth keeping on screen. Reopen the picker with
		// the error so choosing a workspace again IS the retry.
		onSwitchFailed: useCallback((message: string) => {
			setSwitchError(message);
			setWorkspacePickerOpen(true);
			setStatus(`Workspace switch failed: ${message}`);
		}, []),
		setStatus,
		setSwitching,
		settingsRef,
		versionRef,
		scratchStateRef,
	});
	recoverSessionRef.current = recoverSession;

	useEffect(boot, [boot]);

	const sendSettings = useCallback(
		(next: Settings): void => {
			settingsRef.current = next;
			setSettings(next);
			saveSettings(next);
			if (session)
				sendRuntime({
					type: "settings.update",
					sessionId: session.sessionId,
					...next,
					serve: serveRef.current,
				});
		},
		[sendRuntime, session],
	);

	// A server demo opens serving; anything else opens as a plain run.
	const serveNextSessionRef = useRef(false);
	useEffect(() => {
		serveRef.current = serveNextSessionRef.current;
		serveNextSessionRef.current = false;
		setServeState(serveRef.current);
	}, [session]);
	const setServe = useCallback(
		(on: boolean): void => {
			serveRef.current = on;
			setServeState(on);
			if (session)
				sendRuntime({
					type: "settings.update",
					sessionId: session.sessionId,
					...settingsRef.current,
					serve: on,
				});
		},
		[sendRuntime, session],
	);
	const http = useHttpPanel(session);
	const endpoints = useMemo(() => detectEndpoints(files), [files]);

	const run = useCallback((): void => {
		if (!session) return;
		// Typed input still waiting out its delay goes first: the run reads
		// what is on screen.
		flushInput();
		const language =
			languageForPath(activePathRef.current) ?? activeLanguageRef.current;
		lastRunLanguageRef.current = language;
		sendRuntime({
			type: "run.request",
			sessionId: session.sessionId,
			version: versionRef.current,
			reason: "manual",
			language,
			// Typed input only makes sense for a run you started and watch.
			...(stdinMode === "terminal" ? { interactive: true } : {}),
		});
	}, [activePathRef, flushInput, sendRuntime, session, stdinMode]);
	const stop = useCallback((): void => {
		if (session)
			sendRuntime({ type: "run.cancel", sessionId: session.sessionId });
	}, [sendRuntime, session]);

	// `run` and `sendSettings` are rebuilt per session — they embed
	// session.sessionId — but the editor mount and monaco-vim's `:w`
	// register their handlers exactly once. A handler that closed over the
	// first session's pair kept sending the old sessionId after a workspace
	// switch, and the server answers an unknown session by closing the
	// socket. These refs are the bridge between the two lifetimes.
	const runRef = useRef(run);
	runRef.current = run;
	const sendSettingsRef = useRef(sendSettings);
	sendSettingsRef.current = sendSettings;
	// Settings another device saved. The ref and the session follow them
	// (the server enforces sandbox, network and timeout, and everything
	// that later saves starts from the ref), nothing is saved back, and the
	// probes picked in this tab stay picked.
	applyRemoteSettingsRef.current = (remote: Settings): void => {
		const next = { ...remote, manualProbeIds: settingsRef.current.manualProbeIds };
		settingsRef.current = next;
		setSettings(next);
		if (session)
			sendRuntime({ type: "settings.update", sessionId: session.sessionId, ...next, serve: serveRef.current });
	};

	// Probe/test state holds the LAST run's language only: entering a file of
	// a different language would show nothing until an edit re-ran it. Kick
	// an automatic run for the newly active language instead.
	useEffect(() => {
		if (!session) return;
		const language = languageForPath(activePath);
		if (!language) return;
		const last = lastRunLanguageRef.current ?? session.language;
		if (language === last) return;
		if (!settingsRef.current.autoRun) return;
		if (session.degraded[language]) return;
		const timer = setTimeout(run, 80);
		return () => clearTimeout(timer);
	}, [activePath, session, run]);

	const { copyFromEditor, pasteIntoEditor } = useEditorClipboard({
		editorRef,
		setEditorContextMenu,
		setStatus,
	});
	useEditorContextMenu({ editorRef, monacoRef, setEditorContextMenu });

	const { highlightLogSource, onEntryClick, jumpToLine } = useSourceNavigation({
		editorRef,
		activePathRef,
		entryRef,
		logSourceDecorationsRef,
		pinnedLogLocationRef,
		selectFile,
	});

	// The editor as state, for what must re-run once it exists.
	const [mountedEditor, setMountedEditor] =
		useState<MonacoApi.editor.IStandaloneCodeEditor>();
	const handleEditorMount = useEditorMount({
		session,
		editorRef,
		monacoRef,
		entryRef,
		activePathRef,
		catalogRef,
		settingsRef,
		decorationsRef,
		errorLensDecorationsRef,
		logSourceDecorationsRef,
		testLensDecorationsRef,
		inlineLogDecorationsRef,
		setProjectFiles,
		setCursorPosition: cursorStore.set,
		setPeek,
		setFocusZone,
		openInLsp,
		setupVimKeys,
		attachVim,
		sendSettingsRef,
		runRef,
	});
	/** Go to definition into another project file: its tab, at the spot. */
	const openResourceRef = useRef<(uri: string, line: number, column: number) => boolean>(
		() => false,
	);
	openResourceRef.current = (uri, line, column) => {
		const monaco = monacoRef.current;
		if (!monaco) return false;
		const file = findProjectFile(filesRef.current, uri, (raw) =>
			monaco.Uri.parse(raw).toString(),
		);
		if (!file) return false;
		jumpToLine(file.path, line, column);
		return true;
	};
	const handleMount = useCallback<typeof handleEditorMount>(
		(editor, monaco) => {
			handleEditorMount(editor, monaco);
			installEditorOpener(monaco, (uri, line, column) =>
				openResourceRef.current(uri, line, column),
			);
			// Whatever the mount kept: it keeps nothing without a session.
			setMountedEditor(editorRef.current);
		},
		[handleEditorMount],
	);

	useEffect(() => {
		updateVimAppCommands({
			run,
			openOrCreateFile: (name) => {
				if (!name) {
					setPaletteOpen(true);
					return;
				}
				if (filesRef.current.some((file) => file.path === name))
					selectFile(name);
				else project.createFileNamed(name);
			},
			closeActiveTab: () => project.closeTab(activePathRef.current),
			closeOtherTabs: project.closeOtherTabs,
		});
	}, [activePathRef, project, run, selectFile]);

	useQuickScope({
		editor: mountedEditor,
		cursor: cursorStore,
		vimEnabled,
		vimModeLabel,
		activePath,
	});

	// monaco-vim writes its command line into the DOM node captured at
	// attach(). Toggling the status bar unmounts that node and mounts a
	// fresh one under the same ref, so vim kept typing into a dead element.
	// Re-bind once the swap has committed; with vim off, attach is a no-op.
	useEffect(() => {
		attachVim();
	}, [attachVim, chrome.statusBar]);


	// Monaco models are keyed by absolute session paths, so the previous
	// workspace's models would linger after a switch. Drop anything that is
	// not under the current session's source root.
	useEffect(() => {
		const monaco = monacoRef.current;
		if (!monaco || !session) return;
		// Canonical, like every model URI: a root with `(` or `+` in it (a
		// data dir under "My Code (2)") is spelled `%28` by Monaco, and a raw
		// comparison disposed the new session's own models too.
		const root = monaco.Uri.parse(
			session.documentUri.slice(0, session.documentUri.lastIndexOf("/") + 1),
		).toString();
		for (const model of monaco.editor.getModels())
			if (!model.uri.toString().startsWith(root)) model.dispose();
	}, [session]);

	useEditorDecorations({
		editorRef,
		monacoRef,
		decorationsRef,
		errorLensDecorationsRef,
		errorLensWidgetsRef,
		testLensDecorationsRef,
		testLensWidgetsRef,
		inlineLogDecorationsRef,
		entryRef,
		activePath,
		catalog,
		manualProbeIds: settings.manualProbeIds,
		values,
		stale,
		valueFmt,
		allProblems,
		tests,
		testResults,
		output,
		inlineLogs,
	});

	useEffect(
		() => () => {
			disposeVim();
			for (const client of Object.values(lspClientsRef.current))
				client?.dispose();
			closeRuntime();
		},
		[closeRuntime, disposeVim],
	);

	useGlobalShortcuts({
		paletteOpenRef,
		closePalette: useCallback(() => setPaletteOpen(false), []),
		run,
		toggleZen,
		toggleTree: useCallback(
			() =>
				updateLayout({ treeOpen: !layoutRef.current.treeOpen, zen: false }),
			[updateLayout],
		),
		toggleTerm: useCallback(
			() =>
				updateLayout({ termOpen: !layoutRef.current.termOpen, zen: false }),
			[updateLayout],
		),
		openPalette: useCallback(() => setPaletteOpen(true), []),
		formatDocument: formatAndNormal,
		toggleDrawer: useCallback(() => {
			setDrawer((previous) => !previous);
			updateLayout({ termOpen: true, zen: false });
		}, [setDrawer, updateLayout]),
		toggleSettings: useCallback(
			() => setSettingsOpen((previous) => !previous),
			[],
		),
		setValueFmtIndex: useCallback((index: number) => {
			const fmt = VALUE_FMTS[index];
			if (fmt) {
				setValueFmt(fmt);
				saveValueFmt(fmt);
			}
		}, []),
	});

	useDismissable(
		Boolean(editorContextMenu),
		".editor-context-menu",
		useCallback(() => setEditorContextMenu(undefined), []),
	);
	useDismissable(
		Boolean(project.treeContextMenu),
		// A row's ⋯ toggles the menu itself; dismissing on its press would
		// close the menu only for the click to open it again.
		".tree-context-menu, .file-actions",
		useCallback(
			() => setTreeContextMenu(undefined),
			[setTreeContextMenu],
		),
	);

	const activeFile = files.find((file) => file.path === activePath) ?? files[0];
	useActiveFileInLsp(activeFile, monacoRef, openInLsp, session?.sessionId);

	/** Saves one file's new text, typed or applied by a language server. */
	const commitSource = useCallback(
		(
			path: string,
			source: string,
			model: MonacoApi.editor.ITextModel | null | undefined,
		): void => {
			if (!session) return;
			const current = filesRef.current.find((file) => file.path === path);
			if (!current || source === current.source) return;
			const nextFiles = filesRef.current.map((file) =>
				file.path === path ? { ...file, source } : file,
			);
			setProjectFiles(nextFiles);
			pinnedLogLocationRef.current = undefined;
			logSourceDecorationsRef.current?.clear();
			if (path === entryRef.current) saveEntrySource(source);
			const version = ++versionRef.current;
			setStale(true);
			const language = languageForPath(path);
			const lspLanguage = lspLanguageForPath(path, session.language);
			if (model && lspLanguage)
				(
					lspClientsRef.current[lspLanguage] ??
					(lspPausedRef.current.has(lspLanguage)
						? ensureLspClient(lspLanguage, model)
						: undefined)
				)?.change(model, version, source);
			if (language && settingsRef.current.autoRun)
				lastRunLanguageRef.current = language;
			const baseRevision = editBase(path);
			sendRuntime({
				type: "document.update",
				sessionId: session.sessionId,
				version,
				path,
				source,
				// What this edit was built on, so a shared workspace can
				// refuse it rather than let it replace someone else's work.
				...(baseRevision === undefined ? {} : { baseRevision }),
			});
		},
		[
			ensureLspClient,
			editBase,
			sendRuntime,
			session,
			setProjectFiles,
			setStale,
		],
	);

	const onChange = useCallback(
		(source: string | undefined): void => {
			if (source === undefined) return;
			commitSource(activePathRef.current, source, editorRef.current?.getModel());
		},
		[activePathRef, commitSource],
	);

	lspWorkspaceRef.current = {
		ensureModel: (uri) => {
			const monaco = monacoRef.current;
			if (!monaco) return undefined;
			const file = findProjectFile(filesRef.current, uri, (raw) =>
				monaco.Uri.parse(raw).toString(),
			);
			if (!file) return undefined;
			const resource = monaco.Uri.parse(file.uri);
			const existing = monaco.editor.getModel(resource);
			// A model off screen is only updated when its tab shows again: a
			// peer's edit since would leave a server's edit landing on old
			// text. The editor's own model is the user's, never replaced.
			if (existing) {
				if (existing !== editorRef.current?.getModel() && existing.getValue() !== file.source)
					existing.setValue(file.source);
				return existing;
			}
			// The editor reuses a model already there for its path, so the
			// tab opened later shows this one.
			return monaco.editor.createModel(
				file.source,
				monacoLanguageFor(file.path, session?.language),
				resource,
			);
		},
		modelEdited: (model) => {
			// The editor's own model reports through onChange already.
			if (model === editorRef.current?.getModel()) return;
			const monaco = monacoRef.current;
			if (!monaco) return;
			const file = findProjectFile(filesRef.current, model.uri.toString(), (raw) =>
				monaco.Uri.parse(raw).toString(),
			);
			if (file) commitSource(file.path, model.getValue(), model);
		},
	};

	const loadDemoWorkspace = useCallback(async (): Promise<void> => {
		const confirmed = await confirmAction({
			title: "Load the demo workspace?",
			message: "Every file here is replaced by each language's example.",
			confirmLabel: "Load demo",
		});
		if (!confirmed || !session) return;
		sendRuntime({ type: "workspace.reset", sessionId: session.sessionId, version: ++versionRef.current, scaffold: "demo" });
	}, [sendRuntime, session]);

	const clearWorkspace = useCallback(async (): Promise<void> => {
		const entry = WEB_LANGUAGE_PACKS[session?.language ?? defaultTemplate].entryFile;
		const confirmed = await confirmAction({
			title: "Clear the workspace?",
			message: `Every file is deleted; only a fresh ${entry} remains.`,
			confirmLabel: "Clear workspace",
		});
		if (!confirmed || !session) return;
		sendRuntime({ type: "workspace.reset", sessionId: session.sessionId, version: ++versionRef.current, scaffold: "minimal" });
	}, [defaultTemplate, sendRuntime, session]);

	// Switching workspace swaps every file on disk, so the session is
	// rebuilt — but in place: the page never reloads. Tear down what is
	// bound to the old session, then open the new one; the socket, LSP and
	// model effects rebuild themselves around it.
	// The picker's own state lives with the picker; switching does not,
	// because it tears down the socket, the language clients and the models,
	// and only the shell holds all three. The ref is what lets the hook call
	// back into something declared after it.
	const switchToWorkspaceRef = useRef(switchToWorkspace);
	switchToWorkspaceRef.current = switchToWorkspace;

	const {
		workspaces,
		workspacesBusy,
		workspaceError,
		refreshWorkspaces,
		createNamedWorkspace,
		deleteNamedWorkspace,
		renameNamedWorkspace,
	} = useWorkspaces({
		switchToWorkspace: useCallback(
			(id: string | undefined) => switchToWorkspaceRef.current(id),
			[],
		),
	});

	const openWorkspacePicker = useCallback((): void => {
		setWorkspacePickerOpen(true);
		void refreshWorkspaces();
	}, [refreshWorkspaces]);

	// Both re-derived only when what they read changes: a keystroke changes
	// a file's source, never the tree, and a caret move changes neither.
	const failsByFile = useMemo(
		() => computeFailsByFile(tests, testResults),
		[tests, testResults],
	);
	const filePaths = useStableList(files.map((file) => file.path));
	const treeRows = useMemo(
		() =>
			buildTreeRows({
				files: filePaths,
				collapsed: project.collapsedFolders,
				pendingFolders: project.pendingFolders,
				failsByFile: new Map(
					[...failsByFile.entries()].map(([path, count]) => [
						path.replace(/^src\//, ""),
						count,
					]),
				),
			}),
		[failsByFile, filePaths, project.collapsedFolders, project.pendingFolders],
	);





	if (startupError)
		return (
			<main className="startup">
				<img alt="" className="startup-logo" src="/logo.png" />
				<h1>Atomis</h1>
				<h2>Environment error</h2>
				<pre>{startupError}</pre>
				<p>
					Run <code>pnpm run doctor</code>, correct the reported dependency, and
					reload — or retry, if the server was simply slower than the page.
				</p>
				<button onClick={retryBoot}>Retry</button>
			</main>
		);
	if (!session)
		return (
			<main className="startup">
				<img alt="" className="startup-logo pulsing" src="/logo.png" />
				<h1>Atomis</h1>
				<p>Running environment doctor…</p>
			</main>
		);

	const busy = isBusy(runState);
	const active = isActive(runState);
	const zen = layout.zen;
	const dockEffective = narrow ? "bottom" : layout.dock;
	const treeVisible = !zen && layout.treeOpen && !tight;
	const termVisible = !zen && layout.termOpen;
	const failingCount = totalFails(failsByFile);
	treeNavRef.current = project.srcCollapsed
		? []
		: treeRows.map((row) =>
				row.kind === "folder"
					? {
							kind: "folder" as const,
							path: row.path,
							collapsed: row.collapsed,
						}
					: { kind: "file" as const, path: row.path },
			);
	const testsDone = !busy && testSummary !== undefined;
	const tone = {
		tests: testsTone({ testsDone, testCount: tests.length, failingCount }),
		term: termTone({
			active,
			...(result !== undefined ? { result } : {}),
			failingCount,
		}),
		zen: zenTone({
			active,
			...(result !== undefined ? { result } : {}),
			failingCount,
		}),
	};
	const activeLanguage =
		languageForPath(activePath) ?? activeLanguageRef.current;
	const runDisabled = Boolean(session.degraded[activeLanguage]);
	const [casesHintSource, casesHintEmpty] = TEST_HINTS[activeLanguage];
	const pack = WEB_LANGUAGE_PACKS[activeLanguage];
	const toggleAutoRun = (): void =>
		sendSettings({ ...settings, autoRun: !settings.autoRun });
	const visibleSource =
		activeFile?.source ?? session.initialSource ?? loadEntrySource() ?? "";
	const editorLanguage = monacoLanguageFor(activePath, session.language);
	// Per language, plus what is true of the whole workspace (a src/ bigger
	// than the editor can hold).
	const degradedMessages = Object.entries(session.degraded)
		.filter(([key]) => key.startsWith(activeLanguage) || key === "workspace")
		.map(([, message]) => message ?? "");
	const sandboxAvailable = session.sandboxSupport !== "unsupported";
	const sandboxHint = !sandboxAvailable
		? "needs Linux 6.7+ with Landlock"
		: session.sandboxSupport === "files"
			? "workspace-only files"
			: "workspace-only files · no TCP";
	const networkHint = !sandboxAvailable
		? "your code already runs unconfined here"
		: settings.sandbox
			? "your code may call out; files stay confined"
			: "sandbox off — the network is already open";
	// The one file that cannot be renamed or deleted: the workspace
	// language's entry. Other languages' main files are ordinary.
	const entryFile = WEB_LANGUAGE_PACKS[session.language].entryFile;

	return (
		<main
			className={`app-shell${zen ? " zen" : ""} dock-${dockEffective}${layout.termMax ? " term-max" : ""}${switching ? " switching" : ""}`}
			data-theme={activeTheme}
			style={{ fontFamily: fontStack(appearance.font) }}
		>
			<div className="workspace">
				{treeVisible && (
					<Sidebar
						activeIsEntry={activePath === entryFile}
						activePath={activePath}
						failsByFile={failsByFile}
						focused={focusZone === "tree"}
						onClearWorkspace={() => void clearWorkspace()}
						onHideTree={() => updateLayout({ treeOpen: false })}
						onLoadDemo={() => void loadDemoWorkspace()}
						onOpenDemos={() => setDemoPickerOpen(true)}
						onSelect={selectFile}
						onSwitchWorkspace={openWorkspacePicker}
						onToggleFolder={toggleFolder}
						project={project}
						revealKey={session.sessionId}
						rows={treeRows}
						scratch={!session.workspace}
						treeSel={treeSel}
						workspaceName={session.workspace?.name ?? "Scratch session"}
					/>
				)}

				<div className="inner">
					<EditorPane
						readOnly={switching}
						appearance={appearance}
						chrome={
							!zen && chrome.toolbar
								? {
										active,
										activePath,
										autoRun: settings.autoRun,
										onCloseTab: project.closeTab,
										onOpenPalette: () => setPaletteOpen(true),
										onOpenSettings: () => setSettingsOpen(true),
										onRun: run,
										onSelect: selectFile,
										onShowTree: () => updateLayout({ treeOpen: true }),
										onStop: stop,
										onToggleAutoRun: toggleAutoRun,
										openTabs,
										runDisabled,
										showTabs: tabsVisible(chrome, openTabs.length),
										showTreeRestore: !treeVisible && !tight,
										stale,
									}
								: undefined
						}
						language={editorLanguage}
						mobileControls={{
							editorRef,
							onEscape: escape,
							onOpenCommands: () => setPaletteOpen(true),
							onOpenSettings: () => setSettingsOpen(true),
							onRun: run,
							onStop: stop,
							onToggleFiles: () =>
								updateLayout({
									treeOpen: !layoutRef.current.treeOpen,
									zen: false,
								}),
							onToggleTerminal: () =>
								updateLayout({
									termOpen: !layoutRef.current.termOpen,
									zen: false,
								}),
							runDisabled,
							running: active,
						}}
						onChange={onChange}
						onMount={handleMount}
						palette={palette}
						path={activeFile?.uri ?? session.documentUri}
						value={visibleSource}
						zen={zen}
					/>

					{termVisible && (
						<TerminalPane
							activeLanguage={activeLanguage}
							activePath={activePath}
							allProblems={allProblems}
							failsByFile={failsByFile}
							casesHintEmpty={casesHintEmpty}
							casesHintSource={casesHintSource}
							dockEffective={dockEffective}
							drawerTab={drawerTab}
							entryFile={entryRef.current}
							focused={focusZone === "term"}
							highlightLogSource={(location) => highlightLogSource(location)}
							jumpToLine={jumpToLine}
							lspLabel={
								Object.keys(capabilities[activeLanguage] ?? {})
									.filter((key) => capabilities[activeLanguage]?.[key])
									.join(", ") || status
							}
							narrow={narrow}
							input={input}
							onInputChange={setInput}
							onStdinEof={(text) => sendStdin(text, true)}
							onStdinModeChange={setStdinMode}
							onStdinSend={(text) => sendStdin(text, false)}
							stdinMode={stdinMode}
							stdinOpen={stdinOpen}
							servingPort={
								serve && runtime.runState === "running" ? session.httpPort : undefined
							}
							httpPanel={
								<HttpPanel
									draft={http.draft}
									endpoints={endpoints}
									history={http.history}
									onDraftChange={http.setDraft}
									onJump={(file, line) => jumpToLine(`src/${file}`, line, 1)}
									onPick={(past) => http.setDraft(past.request)}
									onSend={() => void http.send()}
									onServeChange={setServe}
									port={session.httpPort}
									sending={http.sending}
									serve={serve}
									serving={serve && runtime.runState === "running"}
									{...(http.exchange ? { exchange: http.exchange } : {})}
								/>
							}
							onAddDependency={(name) =>
								sendRuntime({
									type: "deps.add",
									sessionId: session.sessionId,
									name,
								})
							}
							onClearOutput={() => {
								setOutput([]);
								pinnedLogLocationRef.current = undefined;
								logSourceDecorationsRef.current?.clear();
							}}
							onCloseTerm={() => updateLayout({ termOpen: false })}
							onDock={(dock) => updateLayout({ dock, termMax: false })}
							onEntryClick={onEntryClick}
							onEntryLeave={() =>
								highlightLogSource(pinnedLogLocationRef.current)
							}
							onOpenManifest={(manifest) => {
								// Manifests live beside src/, so the palette cannot
								// open them: show where they are.
								setStatus(`${manifest} lives in the workspace root`);
							}}
							onRemoveDependency={(name) =>
								sendRuntime({
									type: "deps.remove",
									sessionId: session.sessionId,
									name,
								})
							}
							onToggleFold={(key) =>
								setOpenFolds((previous) => {
									const next = new Set(previous);
									if (next.has(key)) next.delete(key);
									else next.add(key);
									return next;
								})
							}
							onToggleMax={() => updateLayout({ termMax: !layout.termMax })}
							pack={pack}
							run={run}
							runtime={runtime}
							sandboxed={settings.sandbox}
							setDrawerTab={setDrawerTab}
							setTab={setTab}
							tab={tab}
							termMax={layout.termMax}
							toolchainLabel={
								session.toolchains?.[activeLanguage]?.run ??
								session.zigVersion
							}
						/>
					)}
				</div>
			</div>

			{project.treeContextMenu && (
				<TreeContextMenu
					entryFile={entryFile}
					menu={project.treeContextMenu}
					onClose={() => project.setTreeContextMenu(undefined)}
					onCreateFile={project.createFile}
					onCreateFolder={project.createFolder}
					onDelete={(path) => void project.deleteFile(path)}
					onOpen={selectFile}
					onRename={project.renameFile}
				/>
			)}
			{editorContextMenu && (
				<EditorContextMenu
					menu={editorContextMenu}
					onCopy={() => void copyFromEditor(
						editorContextMenu.copyText,
						editorContextMenu.copyEditor,
					)}
					onPaste={() => void pasteIntoEditor()}
				/>
			)}

			{!chrome.statusBar && (
				// Vim writes its command line into this node, so it stays mounted
				// out of sight: hiding the bar must not quietly disable vim.
				<div className="vim-status-host">
					<div className="vim-status" ref={vimStatusRef} />
				</div>
			)}
			{chrome.statusBar && (
				<StatusBar
					activePath={activePath}
				onWorkspace={openWorkspacePicker}
				workspaceName={session.workspace?.name ?? "scratch"}
				cursor={cursorStore}
				degradedMessages={degradedMessages}
				focusZone={focusZone}
				leaderPending={leaderPending}
				runState={runState}
				timingLabel={
					result
						? `run ${result.executionMs.toFixed(0)}ms · compile ${result.compilationMs.toFixed(0)}ms`
						: `${activeLanguage} · utf-8`
				}
				peers={peers}
				valuesCount={values.size}
				{...(conflict ? { conflict } : {})}
				vimModeLabel={vimModeLabel}
				vimStatusRef={vimStatusRef}
				/>
			)}

			{zen && (
				<ZenPill
					active={active}
					onExit={toggleZen}
					onRun={run}
					onStop={stop}
					runDisabled={runDisabled}
					status={zenStatusLabel({
						active,
						runState,
						...(result !== undefined ? { result } : {}),
						...(testSummary !== undefined ? { testSummary } : {}),
						failingCount,
						testCount: tests.length,
					})}
					tone={tone.zen}
				/>
			)}

			{peekNode &&
				peek &&
				(() => {
					const peekValue = values.get(peek.probeId);
					const peekModel = editorRef.current?.getModel();
					if (!peekValue || peek.path !== activePath || !peekModel)
						return null;
					const lineText =
						peekValue.line <= peekModel.getLineCount()
							? peekModel.getLineContent(peekValue.line)
							: "";
					// Previous value of the same variable: same-probe history in
					// loops, otherwise the closest earlier probe by sequence.
					let previousValue: bigint | undefined;
					if (peekValue.history.length >= 2)
						previousValue = parseIntegerPreview(
							peekValue.history[peekValue.history.length - 2] ?? "",
						);
					else {
						let best: InlineValue | undefined;
						for (const candidate of values.values())
							if (
								candidate.name === peekValue.name &&
								candidate.probeId !== peekValue.probeId &&
								candidate.sequence < peekValue.sequence &&
								(!best || candidate.sequence > best.sequence)
							)
								best = candidate;
						previousValue = best
							? parseIntegerPreview(best.preview)
							: undefined;
					}
					return createPortal(
						<PeekPanel
							fmt={valueFmt}
							previousValue={previousValue}
							language={activeLanguage}
							lineText={lineText}
							onClose={() => setPeek(null)}
							onFlip={setPeekOverride}
							onReset={() => setPeekOverride(undefined)}
							override={peekOverride}
							value={peekValue}
						/>,
						peekNode,
					);
				})()}
			{settingsOpen && (
				<SettingsModal
					defaultTemplate={defaultTemplate}
					focusFallback={() => editorRef.current?.focus()}
					font={appearance.font}
					onClose={() => {
						setPreviewTheme(undefined);
						setSettingsOpen(false);
					}}
					onDefaultTemplate={(template) => {
						setDefaultTemplate(template);
						saveDefaultTemplate(template);
					}}
					onFont={(font) => updateAppearance({ font })}
					onSize={(fontSize) => updateAppearance({ fontSize })}
					onPreview={setPreviewTheme}
					onTheme={(theme) => {
						setPreviewTheme(undefined);
						updateAppearance({ theme });
					}}
					previewTheme={previewTheme}
					onValueFmt={(fmt) => {
						setValueFmt(fmt);
						saveValueFmt(fmt);
					}}
					leader={appearance.leader}
					onLeader={(leader) => updateAppearance({ leader })}
					fontSize={appearance.fontSize}
					theme={appearance.theme}
					toggles={settingsToggles({
						settings,
						sendSettings,
						run,
						runDisabled,
						toggleAutoRun,
						inlineLogs,
						setInlineLogs,
						chrome,
						updateChrome,
						vimEnabled,
						changeVimMode,
						zen,
						toggleZen,
						setSettingsOpen,
						sandboxAvailable,
						sandboxHint,
						networkHint,
					})}
					valueFmt={valueFmt}
				/>
			)}
			{workspacePickerOpen && (
				<WorkspacePicker
					activeId={session.workspace?.id}
					busy={workspacesBusy}
					language={defaultTemplate}
					onClose={() => {
						setWorkspacePickerOpen(false);
						setSwitchError(undefined);
					}}
					onCreate={(name) => createNamedWorkspace(name, defaultTemplate)}
					onDelete={(id) =>
						void deleteNamedWorkspace(id, id === session.workspace?.id)
					}
					onOpen={switchToWorkspace}
					onRename={renameNamedWorkspace}
					onScratch={() => switchToWorkspace(undefined)}
					workspaces={workspaces}
					{...(switchError ?? workspaceError
						? { error: switchError ?? workspaceError }
						: {})}
				/>
			)}
			{demoPickerOpen && session && (
				<DemoPicker
					onClose={() => setDemoPickerOpen(false)}
					onOpen={(demo) => {
						setDemoPickerOpen(false);
						// A demo that reads typed input switches Run to it: that
						// is what it is there to show.
						if (demo.kind.stdinMode) setStdinMode(demo.kind.stdinMode);
						if (demo.kind.serve) {
							serveNextSessionRef.current = true;
							setTab("http");
						}
						openDemo({
							language: demo.language,
							files: demo.files,
							...(demo.kind.input ? { input: demo.kind.input } : {}),
							...(demo.dependencies.length ? { dependencies: demo.dependencies } : {}),
						});
					}}
					runnable={(language) => {
						const runner = session.toolchains[language]?.run;
						return Boolean(runner) && runner !== "unavailable";
					}}
				/>
			)}
			{/* Last, so a confirmation opened from the workspace switcher
			    sits above it. */}
			<ConfirmHost />
			{paletteOpen && (
				<CommandPalette
					activePath={activePath}
					commands={[
						{
							id: "demos",
							title: "Open a demo…",
							hint: "examples",
							act: () => {
								setPaletteOpen(false);
								setDemoPickerOpen(true);
							},
						},
						{
							id: "settings",
							title: "Open settings",
							hint: "⌘,",
							act: () => {
								setPaletteOpen(false);
								setSettingsOpen(true);
							},
						},
					]}
					files={files}
					onClose={() => setPaletteOpen(false)}
					onCreate={(path) => {
						project.createFileNamed(path);
						setPaletteOpen(false);
					}}
					onOpen={(path, runNow) => {
						selectFile(path);
						setPaletteOpen(false);
						if (runNow) setTimeout(run, 0);
					}}
				/>
			)}
		</main>
	);
}
