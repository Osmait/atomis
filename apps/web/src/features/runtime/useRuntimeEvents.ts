import {
	useCallback,
	useEffect,
	useRef,
	useState,
	type SetStateAction,
} from "react";
import type { Monaco } from "@monaco-editor/react";
import type {
	AppDiagnostic,
	Dependency,
	DepsState,
	ProbeDescriptor,
	RunResult,
	RunState,
	RuntimeServerEvent,
	TestCase,
	TestResultEvent,
	TestSummaryEvent,
} from "@atomis/protocol";
import type * as MonacoApi from "monaco-editor";
import {
	diagnosticDocPath,
	type ProjectDiagnostic,
} from "../../shared/lib/diagnostics.js";
import {
	finishedRunEntry,
	shouldAutoOpenDrawer,
	type RunHistoryEntry,
} from "../../shared/lib/runSummary.js";
import {
	acceptsVersion,
	updateInlineValue,
	type InlineValue,
} from "../../shared/lib/runtimeState.js";
import {
	appendOutput,
	appendOutputs,
	OUTPUT_LIMIT,
} from "../../shared/lib/terminalFolds.js";
import { applyRemotePreferences } from "../../shared/stores/storage.js";
import type { LogSourceLocation, ProjectFile, ProjectFilesReader, TerminalEntry } from "../../shared/types.js";

function markerSeverity(
	monaco: Monaco,
	severity: AppDiagnostic["severity"],
): MonacoApi.MarkerSeverity {
	return {
		error: monaco.MarkerSeverity.Error,
		warning: monaco.MarkerSeverity.Warning,
		information: monaco.MarkerSeverity.Info,
		hint: monaco.MarkerSeverity.Hint,
	}[severity];
}

/**
 * Diagnostic owners a run reports under, cleared when the next run starts.
 * `probes` says the run's inline values were cut short.
 */
const RUN_OWNERS = ["compiler", "runtime", "atomis-instrumenter", "probes"] as const;

interface RuntimeEventsOptions {
	versionRef: React.RefObject<number>;
	filesRef: ProjectFilesReader;
	setProjectFiles: (
		next: ProjectFile[] | ((previous: ProjectFile[]) => ProjectFile[]),
	) => void;
	monacoRef: React.RefObject<Monaco | undefined>;
	entryRef: React.RefObject<string>;
	pinnedLogLocationRef: React.RefObject<LogSourceLocation | undefined>;
	logSourceDecorationsRef: React.RefObject<
		MonacoApi.editor.IEditorDecorationsCollection | undefined
	>;
	setStatus: (status: string) => void;
}

/**
 * Owns every piece of state fed by the runtime WebSocket — run state, probe
 * catalog/values, terminal output, diagnostics, tests and run history — and
 * the `handleRuntimeEvent` dispatcher that updates it, gated on the current
 * document version.
 */
export function useRuntimeEvents(options: RuntimeEventsOptions) {
	const {
		versionRef,
		filesRef,
		setProjectFiles,
		monacoRef,
		entryRef,
		pinnedLogLocationRef,
		logSourceDecorationsRef,
		setStatus,
	} = options;
	const [runState, setRunState] = useState<RunState>("idle");
	/** The run the last state belongs to. */
	const [runId, setRunId] = useState<string>();
	/** The run whose program reads typed input, once the server says so. */
	const [stdinRunId, setStdinRunId] = useState<string>();
	const [catalog, setCatalog] = useState<ProbeDescriptor[]>([]);
	const catalogRef = useRef<ProbeDescriptor[]>([]);
	const [values, setValues] = useState<Map<string, InlineValue>>(new Map());
	const valuesRef = useRef(values);
	valuesRef.current = values;
	const [stale, setStale] = useState(false);
	/** How many sessions share this workspace, this one included. */
	const [peers, setPeers] = useState(1);
	/** The shared workspace revision our next edit will be built on. */
	const [revision, setRevision] = useState<number | undefined>(undefined);
	const revisionRef = useRef<number | undefined>(undefined);
	/** The file another session changed under a write we could not apply. */
	const [conflict, setConflict] = useState<string | undefined>(undefined);
	// Decide synchronously, before another message or keystroke can observe
	// the new revision. React can batch multiple messages into one render.
	const applyRemoteEditRef = useRef<(path: string, source: string) => boolean>(() => false);
	const held = useRef(new Map<string, { base: number; dirty: boolean }>());
	const editBase = useCallback((path: string) => {
		const pending = held.current.get(path);
		if (!pending) return revisionRef.current;
		pending.dirty = true;
		return pending.base;
	}, []);
	const applyCatalog = useCallback((files: ProjectFile[]) => {
		// keepLocalWork retains the local file object for unsaved paths.
		// Only a replacement from the server (or removal) resolves a hold.
		for (const path of held.current.keys()) {
			const next = files.find(file => file.path === path);
			if (!next || !filesRef.current.includes(next)) held.current.delete(path);
		}
		setConflict(held.current.keys().next().value);
		setProjectFiles(files);
	}, [filesRef, setProjectFiles]);
	const [output, setOutputState] = useState<TerminalEntry[]>([]);
	// A program printing in a loop sends a message per chunk, and each one
	// rendered the app. Output is queued as it arrives and appended once a
	// frame; anything else that changes the output first takes the queue,
	// so the order it arrived in stands.
	const pendingOutputRef = useRef<TerminalEntry[]>([]);
	const cancelOutputFrameRef = useRef<(() => void) | undefined>(undefined);
	const flushOutput = useCallback((): void => {
		cancelOutputFrameRef.current?.();
		cancelOutputFrameRef.current = undefined;
		const pending = pendingOutputRef.current;
		if (!pending.length) return;
		pendingOutputRef.current = [];
		setOutputState((previous) => appendOutputs(previous, pending));
	}, []);
	const queueOutput = useCallback(
		(entry: TerminalEntry): void => {
			pendingOutputRef.current.push(entry);
			// More than the terminal keeps: no reason to hold it any longer.
			if (pendingOutputRef.current.length >= OUTPUT_LIMIT) flushOutput();
			else cancelOutputFrameRef.current ??= nextFrame(flushOutput);
		},
		[flushOutput],
	);
	const setOutput = useCallback(
		(next: SetStateAction<TerminalEntry[]>): void => {
			flushOutput();
			setOutputState(next);
		},
		[flushOutput],
	);
	useEffect(
		() => () => {
			cancelOutputFrameRef.current?.();
			cancelOutputFrameRef.current = undefined;
		},
		[],
	);
	const [diagnostics, setDiagnostics] = useState<
		Record<string, ProjectDiagnostic[]>
	>({});
	const [result, setResult] = useState<RunResult>();
	const [tests, setTests] = useState<TestCase[]>([]);
	const [testResults, setTestResults] = useState<Map<string, TestResultEvent>>(
		new Map(),
	);
	const [testSummary, setTestSummary] = useState<TestSummaryEvent>();
	const testSummaryRef = useRef<TestSummaryEvent | undefined>(undefined);
	const [history, setHistory] = useState<RunHistoryEntry[]>([]);
	const [drawer, setDrawer] = useState(false);
	const [deps, setDeps] = useState<Dependency[]>([]);
	const [depsSupported, setDepsSupported] = useState(false);
	const [depsManifest, setDepsManifest] = useState<string>();
	const [depsHint, setDepsHint] = useState<string>();
	const [depsUntrusted, setDepsUntrusted] = useState(false);
	const [depsState, setDepsState] = useState<DepsState>("idle");
	const [depsError, setDepsError] = useState<string>();
	const [depsOutput, setDepsOutput] = useState<string[]>([]);
	const [openFolds, setOpenFolds] = useState<Set<string>>(new Set());
	const lastRunFailedRef = useRef(false);
	const runNoRef = useRef(0);
	const outputSeqRef = useRef(0);

	const handleRuntimeEvent = useCallback(
		(event: RuntimeServerEvent): void => {
			// Whatever else the run says lands after the output it sent
			// first: a run that finished must not show "no output" for a
			// frame. Probe values come with every iteration, as output does,
			// and their order against it shows nowhere.
			if (event.type !== "output" && event.type !== "probe_value")
				flushOutput();
			if (event.type === "document.saved") return;
			// A refused file operation, undone: the files the server holds.
			// Whatever version the editor has moved on to since, this is
			// the answer to one it sent, so the version gate does not apply.
			if (event.type === "document.refused") {
				if (event.files) applyCatalog(event.files);
				return;
			}
			if (event.type === "project.changed") {
				if (event.revision < (revisionRef.current ?? 0)) return;
				revisionRef.current = event.revision;
				setRevision(event.revision);
				applyCatalog(event.files);
				setStale(true);
				return;
			}
			// Not session state: a setting changed on some device, this tab's
			// own saves included (`origin` tells them apart). It carries no
			// documentVersion, so handle it before the gate.
			if (event.type === "preferences.changed") {
				applyRemotePreferences(event.preferences, event.origin);
				return;
			}
			// Nor is anything about the workspace being shared. These come
			// from another session entirely, so the version gate below —
			// which is about *our* edits — must not swallow them.
			if (event.type === "workspace.peers") {
				setPeers(event.count);
				return;
			}
			if (event.type === "document.changed") {
				const { path, source, revision: incoming } = event;
				const previous = revisionRef.current ?? 0;
				if (incoming < previous) return;
				if (path) {
					const pending = held.current.get(path);
					if (pending?.dirty || !applyRemoteEditRef.current(path, source)) {
						// Repeated peer writes must never advance a skipped file's base.
						if (!pending) {
							// A conflict notification may already have announced this revision.
							const base = Math.max(0, Math.min(previous, incoming - 1));
							held.current.set(path, { base, dirty: false });
						}
						setConflict(path);
					} else if (held.current.delete(path)) {
						setConflict(held.current.keys().next().value);
					}
				} else {
					// A join or another file's acknowledgement cannot resolve a hold.
					setConflict(held.current.keys().next().value);
				}
				revisionRef.current = incoming;
				setRevision(incoming);
				return;
			}
			if (event.type === "document.conflict") {
				revisionRef.current = event.revision;
				setRevision(event.revision);
				setConflict(event.path);
				return;
			}
			if (event.type === "project.files") {
				if (!acceptsVersion(versionRef.current, event.documentVersion)) return;
				applyCatalog(event.files);
				return;
			}
			if (
				"documentVersion" in event &&
				!acceptsVersion(versionRef.current, event.documentVersion)
			)
				return;
			if (event.type === "stdin.open") {
				setStdinRunId(event.runId);
				// The drawer lies over the line to type in, and it may have
				// opened by itself when the run before this one failed.
				setDrawer(false);
				return;
			}
			if (event.type === "run.state") {
				setRunState(event.state);
				if (event.runId) setRunId(event.runId);
				// A run that reached the end is showing you the current code,
				// whether or not it had any values to report. Clearing this
				// only when a probe value arrived left a program whose only
				// feedback is a log struck through for good, which reads as
				// "still broken" long after it was fixed.
				if (event.state === "succeeded") setStale(false);
				if (event.state === "instrumenting") {
					setOutput([]);
					pinnedLogLocationRef.current = undefined;
					logSourceDecorationsRef.current?.clear();
					setResult(undefined);
					setTestResults(new Map());
					setTestSummary(undefined);
					testSummaryRef.current = undefined;
					setOpenFolds(new Set());
					setDiagnostics((previous) => ({
						...previous,
						...Object.fromEntries(RUN_OWNERS.map((owner) => [owner, []])),
					}));
					const monaco = monacoRef.current;
					if (monaco)
						for (const model of monaco.editor.getModels())
							for (const owner of RUN_OWNERS)
								monaco.editor.setModelMarkers(model, owner, []);
				}
			} else if (event.type === "probe.catalog") {
				catalogRef.current = event.probes;
				setCatalog(event.probes);
			} else if (event.type === "probe_value") {
				setValues((previous) => updateInlineValue(previous, event));
				setStale(false);
			} else if (event.type === "output") {
				const sourceLocation = event.sourceLocation as
					| LogSourceLocation
					| undefined;
				queueOutput({
					stream: event.stream,
					category: event.category,
					chunk: event.chunk,
					receivedAt: performance.now(),
					seq: ++outputSeqRef.current,
					...(sourceLocation ? { sourceLocation } : {}),
				});
			} else if (event.type === "diagnostics") {
				const projectDiagnostics = event.diagnostics as ProjectDiagnostic[];
				setDiagnostics((previous) => ({
					...previous,
					[event.owner]: projectDiagnostics,
				}));
				const monaco = monacoRef.current;
				if (monaco)
					for (const file of filesRef.current) {
						const model = monaco.editor.getModel(monaco.Uri.parse(file.uri));
						if (!model) continue;
						const path = `src/${file.path}`;
						monaco.editor.setModelMarkers(
							model,
							event.owner,
							projectDiagnostics
								.filter(
									(item) => diagnosticDocPath(item, entryRef.current) === path,
								)
								.map((item) => ({
									message: item.message,
									severity: markerSeverity(monaco, item.severity),
									source: item.source ?? event.owner,
									startLineNumber: item.line,
									startColumn: item.column,
									endLineNumber: item.endLine ?? item.line,
									endColumn: item.endColumn ?? item.column + 1,
								})),
						);
					}
			} else if (event.type === "test.catalog") setTests(event.tests);
			else if (event.type === "test.result")
				setTestResults((previous) =>
					new Map(previous).set(event.testId ?? event.name, event),
				);
			else if (event.type === "test.summary") {
				testSummaryRef.current = event;
				setTestSummary(event);
			} else if (event.type === "run.finished") {
				setResult(event.result);
				if (!event.result.cancelled) {
					const summary = testSummaryRef.current;
					setHistory((previous) =>
						[
							finishedRunEntry(++runNoRef.current, event.result, summary),
							...previous,
						].slice(0, 4),
					);
					const { open, failed } = shouldAutoOpenDrawer(
						summary,
						lastRunFailedRef.current,
					);
					if (open) setDrawer(true);
					lastRunFailedRef.current = failed;
				}
			} else if (event.type === "deps.catalog") {
				setDeps(event.dependencies);
				setDepsSupported(event.supported);
				setDepsManifest(event.manifest);
				setDepsHint(event.inputHint);
				setDepsUntrusted(event.runsUntrustedCode);
			} else if (event.type === "deps.state") {
				setDepsState(event.state);
				setDepsError(event.error);
				// A fresh run starts with a clean log.
				if (event.state === "installing" || event.state === "removing")
					setDepsOutput([]);
			} else if (event.type === "deps.output") {
				setDepsOutput((previous) =>
					[...previous, event.chunk].slice(-200),
				);
			} else if (event.type === "server.error") setStatus(event.message);
		},
		[
			entryRef,
			filesRef,
			logSourceDecorationsRef,
			monacoRef,
			pinnedLogLocationRef,
			flushOutput,
			queueOutput,
			setOutput,
			applyCatalog,
			setStatus,
			versionRef,
		],
	);

	/// Clears everything the previous session produced. Used when the app
	/// switches workspaces without reloading the page. EVERYTHING: a field
	/// that survives the switch leaks the old workspace into the new one —
	/// a stale revision makes the first keystroke a phantom conflict, a
	/// stale peer count leaves a "2 devices" badge on a scratch session.
	const reset = useCallback((): void => {
		setRunState("idle");
		setCatalog([]);
		catalogRef.current = [];
		setValues(new Map());
		setStale(false);
		setPeers(1);
		setRevision(undefined);
		revisionRef.current = undefined;
		setConflict(undefined);
		held.current.clear();
		setOutput([]);
		setDiagnostics({});
		setResult(undefined);
		setTests([]);
		setTestResults(new Map());
		setTestSummary(undefined);
		testSummaryRef.current = undefined;
		setHistory([]);
		setDrawer(false);
		setDeps([]);
		setDepsSupported(false);
		setDepsManifest(undefined);
		setDepsHint(undefined);
		setDepsUntrusted(false);
		setDepsState("idle");
		setDepsError(undefined);
		setDepsOutput([]);
		setOpenFolds(new Set());
		lastRunFailedRef.current = false;
		runNoRef.current = 0;
		outputSeqRef.current = 0;
		setRunId(undefined);
		setStdinRunId(undefined);
	}, [setOutput]);

	/** Shows typed input in the output, where the program's reply follows:
	 * a program reading a pipe does not echo it. */
	const echoInput = useCallback((text: string): void => {
		setOutput((previous) =>
			appendOutput(previous, {
				stream: "stdout",
				category: "input",
				chunk: text,
				receivedAt: performance.now(),
				seq: ++outputSeqRef.current,
			}),
		);
	}, [setOutput]);

	return {
		reset,
		runState,
		runId,
		stdinRunId,
		echoInput,
		catalog,
		catalogRef,
		values,
		valuesRef,
		stale,
		setStale,
		peers,
		revision,
		revisionRef,
		conflict,
		applyRemoteEditRef,
		editBase,
		output,
		setOutput,
		diagnostics,
		setDiagnostics,
		result,
		tests,
		testResults,
		testSummary,
		history,
		drawer,
		setDrawer,
		deps,
		depsSupported,
		depsManifest,
		depsHint,
		depsUntrusted,
		depsState,
		depsError,
		depsOutput,
		openFolds,
		setOpenFolds,
		handleRuntimeEvent,
	};
}

/**
 * Runs `callback` at the next frame, or soon in a hidden tab, where frames
 * stop: output must not pile up there. Returns how to call it off.
 */
function nextFrame(callback: () => void): () => void {
	if (
		typeof requestAnimationFrame === "function" &&
		typeof document !== "undefined" &&
		document.visibilityState !== "hidden"
	) {
		const frame = requestAnimationFrame(callback);
		return () => cancelAnimationFrame(frame);
	}
	const timer = setTimeout(callback, 50);
	return () => clearTimeout(timer);
}
