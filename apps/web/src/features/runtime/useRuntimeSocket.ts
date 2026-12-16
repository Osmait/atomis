import { useCallback, useEffect, useRef, useState } from "react";
import { refreshPreferences } from "../../shared/stores/storage.js";
import {
	isDependencyName,
	MAX_RUNTIME_MESSAGE_BYTES,
	MAX_SOURCE_BYTES,
	RUNTIME_REPLACED_CLOSE_CODE,
	WORKSPACE_DELETING_CLOSE_CODE,
	type CreateSessionResponse,
	type Language,
	type RuntimeServerEvent,
} from "@atomis/protocol";
import type { LspClient } from "../editor/lsp/LspClient.js";
import { apiFetch, websocketUrl } from "../../shared/api/client.js";
import type { ProjectFile, ProjectFilesReader } from "../../shared/types.js";
import type { Settings } from "../../shared/stores/settings.js";

/** Longest gap between reconnection attempts. */
const MAX_RETRY_MS = 10_000;

/**
 * An open socket keeps a hosted server awake: Railway (and hosts like it)
 * sleep a service only after minutes without a packet, and the proxy's
 * keepalives on a live websocket are packets. Measured there, a tab left
 * open never let the service sleep, billing whatever memory the last
 * session had pulled in — ~0.9 GB after some C — around the clock. So a
 * tab that nobody is looking at lets go: hidden this long, or visible but
 * untouched this long, and the socket closes until someone comes back.
 */
export const HIDDEN_PAUSE_MS = 5 * 60_000;
export const INACTIVE_PAUSE_MS = 30 * 60_000;
/** How often the tab asks itself whether it is idle. */
const IDLE_CHECK_MS = 30_000;

/**
 * Whether an idle tab should let its socket go. A run in flight holds it —
 * an interactive program or a server in "Run as a server" mode can sit
 * quietly for a long time and still be the thing the person is using.
 */
export function shouldPauseForIdle({
	now,
	hiddenSince,
	lastInput,
	busy,
}: {
	now: number;
	hiddenSince: number | undefined;
	lastInput: number;
	busy: boolean;
}): boolean {
	if (busy) return false;
	if (hiddenSince !== undefined && now - hiddenSince >= HIDDEN_PAUSE_MS) return true;
	return now - lastInput >= INACTIVE_PAUSE_MS;
}

/** What counts as someone being there. */
const PRESENCE_EVENTS = ["pointerdown", "pointermove", "keydown", "wheel", "touchstart", "focus"] as const;

/**
 * Messages worth keeping while the socket is away. Edits and file
 * operations are the user's work: dropped, the server compiles stale code
 * after a reconnect and a file created offline "does not exist". Runs and
 * cancels are moments, not state — replaying them would be wrong.
 */
const QUEUEABLE = new Set([
	"document.update",
	"file.create",
	"file.rename",
	"file.delete",
	"workspace.reset",
]);
const QUEUE_LIMIT = 256;
/** The paths a queued message is about: its file, and a rename's target. */
function queuedPaths(item: QueuedMessage): string[] {
	return [item.path, item.newPath].filter((path): path is string => path !== undefined);
}

/**
 * Names this tab to the server (ws/runtime.rs), for as long as the page
 * lives: a reconnect of the same tab takes its session back from its own
 * stale socket, while a tab some other tab replaced is turned away even if
 * it never heard the 4409 that told it so. Held in memory, never in
 * storage: a duplicated tab copies sessionStorage, and would be taken for
 * this one.
 */
function newTabId(): string {
	const bytes = crypto.getRandomValues(new Uint8Array(12));
	return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

/**
 * What `onSessionExpired` rejects with when the session's workspace is gone
 * for good — deleted, from this tab or another: nothing is left to recover,
 * and the tab stays down saying so.
 */
export class WorkspaceGoneError extends Error {
	constructor() {
		super("This workspace was deleted");
		this.name = "WorkspaceGoneError";
	}
}

/** Applied locally before the server answers, and undone if it refuses. */
const FILE_OPERATIONS = new Set(["file.create", "file.rename", "file.delete"]);

interface QueuedMessage {
	type?: string;
	text?: string;
	path?: string;
	source?: string;
	newPath?: string;
	version?: number;
	baseRevision?: number;
}

/**
 * Why the server would refuse an edit, as a status line, or undefined if
 * it would not: past its 1 MiB source limit, or past its frame limit
 * (ws/runtime.rs), which it measures on the whole JSON frame in UTF-8 and
 * answers by closing the socket. The frame is the one
 * that bites unseen: JSON escaping makes up to six bytes of one character
 * (`\u0001`), so a source well inside 1 MiB can still overflow it.
 */
export function runtimeLimitRefusal(
	message: QueuedMessage,
): string | undefined {
	const source = message.source ?? "";
	// No character costs more than six bytes in either measure: below this
	// neither limit is in reach, and typing in an ordinary file skips the
	// encoding (a copy of the whole file per keystroke).
	if (source.length * 6 <= MAX_SOURCE_BYTES) return undefined;
	const encoder = new TextEncoder();
	if (encoder.encode(source).length > MAX_SOURCE_BYTES)
		return "File exceeds 1 MiB — edits stay local until it shrinks";
	// Under 1 MiB, yet too big once escaped: saying "exceeds 1 MiB" here
	// would be false, and point at the wrong thing to change.
	if (encoder.encode(JSON.stringify(message)).length > MAX_RUNTIME_MESSAGE_BYTES)
		return "File too large to send (control characters escape to several bytes each) — edits stay local until it shrinks";
	return undefined;
}

interface RuntimeSocketOptions {
	session: CreateSessionResponse | undefined;
	handleRuntimeEvent: (event: RuntimeServerEvent) => void;
	settingsRef: React.RefObject<Settings>;
	/** Whether this session runs its program as a server: session state,
	 * never a saved preference. */
	serveRef?: React.RefObject<boolean>;
	filesRef: ProjectFilesReader;
	entryRef: React.RefObject<string>;
	versionRef: React.RefObject<number>;
	/** The shared-workspace revision our next write is built on, if any. */
	revisionRef: React.RefObject<number | undefined>;
	lspClientsRef: React.RefObject<Partial<Record<Language, LspClient>>>;
	setStatus: (status: string) => void;
	/** Called with the paths of local work the expired session never
	 * confirmed; that work is replayed once the replacement opens. Rejects
	 * with `WorkspaceGoneError` when the session's workspace is gone. */
	onSessionExpired?: (dirty: readonly string[]) => Promise<void>;
	/** True while a run is in flight: an idle tab does not let go then. */
	busyRef?: React.RefObject<boolean>;
	/** Told which language clients the idle pause — or a dropped socket —
	 * closed, so the next edit in each restarts its server, as after the
	 * server's own idle stop. */
	onIdlePause?: (languages: Language[]) => void;
}

/**
 * The session's runtime channel, and getting it back when it drops.
 *
 * A tablet drops this socket every time its screen locks, so losing it is
 * ordinary rather than exceptional: the effect re-runs on `reconnect`, each
 * attempt waiting a little longer, and the language clients are disposed on
 * the way down because the servers behind them went with the session's
 * socket and the cached ones would be talking to nothing.
 */
export function useRuntimeSocket(options: RuntimeSocketOptions) {
	const {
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
		onSessionExpired,
		busyRef,
		onIdlePause,
	} = options;
	const runtimeRef = useRef<WebSocket | undefined>(undefined);
	const [tab] = useState(newTabId);
	const [reconnect, setReconnect] = useState(0);
	const retryRef = useRef(0);
	const pendingRef = useRef<QueuedMessage[]>([]);
	const unacknowledgedRef = useRef(new Map<number, QueuedMessage>());
	/** Per path, the latest edit too large to send: unsaved work that never
	 * took a version (the server never saw it), kept apart so the version
	 * sequence stays exactly what was sent. */
	const localOnlyRef = useRef(new Map<string, QueuedMessage>());
	/** Per path, the latest edit the server refused (a conflict): never
	 * sent again, but its text stays in the editor until the user edits
	 * the file again, so a peer catalog must not replace it either. */
	const conflictedRef = useRef(new Map<string, QueuedMessage>());
	const recoveringRef = useRef(false);
	const retryTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(
		undefined,
	);
	/** Closed for idleness; reopens at the first sign of someone. */
	const [paused, setPaused] = useState(false);
	const pausedRef = useRef(false);
	/** A newer connection took this session over, or its workspace is
	 * gone: nothing reconnects — not a retry, not an idle wake, not an
	 * effect re-run — until the session changes. Reconnecting would take it
	 * back, and the two would trade it forever; or find nothing there. */
	const [replaced, setReplaced] = useState(false);
	const replacedRef = useRef(false);
	/** Between an idle tab waking and its socket opening. */
	const wakingRef = useRef(false);
	/** What an idle tab is asked for while it wakes — the latest Input,
	 * installs and removals, then the run or cancel of the click that woke
	 * it — sent once open. */
	const afterOpenRef = useRef<{ input?: QueuedMessage; deps?: QueuedMessage[]; run?: QueuedMessage }>({});
	/** Across an expired session's recovery: the workspace it had and the
	 * edits and file operations it never confirmed, oldest first. */
	const carryRef = useRef<{ workspace: string | undefined; ops: QueuedMessage[] } | undefined>(undefined);
	/** Those operations, once the replacement is the same workspace: sent
	 * when its socket opens. */
	const replayRef = useRef<QueuedMessage[]>([]);
	/** Installs and removals that waited out a reconnect: the server runs
	 * one at a time and refuses the next while one runs, so they go one by
	 * one, each after the previous finished. */
	const depsQueueRef = useRef<QueuedMessage[]>([]);
	/** Set by the first open of the page: every later one (a reconnect, a
	 * recovered session) re-reads preferences. */
	const openedRef = useRef(false);

	// A new session starts from nothing: pending traffic and backoff state
	// belong to the one being left behind.
	useEffect(() => {
		retryRef.current = 0;
		pendingRef.current = [];
		unacknowledgedRef.current.clear();
		localOnlyRef.current.clear();
		conflictedRef.current.clear();
	}, [session]);

	const sendRuntime = useCallback(
		(message: object): void => {
			const typed = { ...message } as QueuedMessage;
			if (QUEUEABLE.has(typed.type ?? "") && typed.baseRevision === undefined && revisionRef.current !== undefined)
				typed.baseRevision = revisionRef.current;
			// Even an update refused locally is unsaved work that recovery
			// must preserve (or report as too large), never silently discard.
			// The server closes the socket outright past its frame limit,
			// and the reconnect would push the same oversized source again:
			// a silent forever-loop. Refuse here, visibly.
			const refusal =
				typed.type === "document.update" ? runtimeLimitRefusal(typed) : undefined;
			if (refusal) {
				// Only the latest refused snapshot of a file is unsaved work.
				localOnlyRef.current.set(typed.path ?? "", typed);
				setStatus(refusal);
				return;
			}
			if (QUEUEABLE.has(typed.type ?? "") && typed.version !== undefined) {
				unacknowledgedRef.current.set(typed.version, typed);
				// A newer edit of the file supersedes its oversized or
				// refused one; a rename or a delete carries them along.
				if (typed.path !== undefined) {
					for (const held of [localOnlyRef.current, conflictedRef.current]) {
						const record = held.get(typed.path);
						if (record === undefined) continue;
						if (typed.type === "document.update" || typed.type === "file.delete") held.delete(typed.path);
						else if (typed.type === "file.rename" && typed.newPath !== undefined) {
							held.delete(typed.path);
							held.set(typed.newPath, { ...record, path: typed.newPath });
						}
					}
				}
			}
			const socket = runtimeRef.current;
			if (socket?.readyState === WebSocket.OPEN) {
				socket.send(JSON.stringify(typed));
				return;
			}
			// The panel already cleared the name it was typed into: an
			// install or removal waits for any reopen, not only a wake-up —
			// unless the server would refuse the name outright, which ends
			// in no completion event and would stall the ones after it.
			if (typed.type === "deps.add" || typed.type === "deps.remove") {
				const name = (typed as { name?: string }).name ?? "";
				if (!isDependencyName(name)) {
					setStatus(`Not a package name: ${name}`);
					return;
				}
				(afterOpenRef.current.deps ??= []).push(typed);
				return;
			}
			// Input replaces the entire stdin buffer. Only its latest value
			// needs to survive a disconnect, including an explicit clear.
			if (typed.type === "input.update") {
				afterOpenRef.current.input = typed;
				return;
			}
			// Only while an idle tab wakes, which is seconds: a run asked for
			// during a real outage is a moment that has passed.
			if (
				(pausedRef.current || wakingRef.current) &&
				(typed.type === "run.request" || typed.type === "run.cancel")
			) {
				afterOpenRef.current.run = typed;
				return;
			}
			// Away (screen lock, restart mid-flight): edits and file
			// operations queue and replay on reattach, in order, with the
			// versions and base revisions they were built with — a stale
			// base surfaces as a conflict instead of a silent overwrite.
			if (!QUEUEABLE.has(typed.type ?? "")) return;
			const pending = pendingRef.current;
			if (typed.type === "document.update") {
				// Coalesce only within the suffix of edits, never across a
				// create/rename/delete. Move the replacement to the end so
				// interleaved A-B-A edits retain ascending versions.
				for (let index = pending.length - 1; index >= 0; index--) {
					const queued = pending[index];
					if (queued?.type !== "document.update") break;
					if (queued.path !== typed.path) continue;
					if (queued.version !== undefined) unacknowledgedRef.current.delete(queued.version);
					pending.splice(index, 1);
					break;
				}
			}
			if (pending.length >= QUEUE_LIMIT) {
				setStatus("Offline queue full — oldest offline edit dropped");
				pending.shift();
			}
			pending.push(typed);
		},
		[revisionRef, setStatus],
	);

	useEffect(() => {
		if (!session || paused || replaced) return;
		const socket = new WebSocket(websocketUrl("/ws/runtime", session, { tab }));
		let disposed = false;
		runtimeRef.current = socket;
		socket.addEventListener("open", () => {
			const reattached = retryRef.current > 0;
			retryRef.current = 0;
			if (reattached) setStatus("Runtime reconnected");
			sendRuntime({
				type: "settings.update",
				sessionId: session.sessionId,
				...settingsRef.current,
				serve: serveRef?.current ?? false,
			});
			// The server sends the dependency catalog only when asked, and
			// a request sent before the socket opened was dropped.
			sendRuntime({ type: "deps.list", sessionId: session.sessionId });
			// Preferences changed elsewhere while this tab was away — a
			// replacement session counts: it opens with a fresh retry count.
			if (openedRef.current) void refreshPreferences();
			openedRef.current = true;
			// Everything that happened while the socket was away, in order:
			// creates before the edits that need them, versions ascending.
			// What an expired session never confirmed goes first, before
			// what was typed while its replacement opened, and the whole
			// sequence is renumbered for this session so the newest edit
			// stays last. Each keeps the revision it was made on, so a file
			// another device has since changed comes back as a conflict.
			const replay = replayRef.current;
			replayRef.current = [];
			let pending = pendingRef.current;
			pendingRef.current = [];
			if (replay.length > 0) {
				for (const queued of pending)
					if (queued.version !== undefined) unacknowledgedRef.current.delete(queued.version);
				let version = 1;
				// Refused since the reopen: newer than anything below, since
				// a sendable edit of the same file would have cleared it.
				const newest = new Map(localOnlyRef.current);
				pending = [...replay, ...pending].flatMap((operation) => {
					if (operation.version === undefined) return [operation];
					// Refused locally before, for the same reason: never sent,
					// and still unsaved, so a later recovery keeps it — unless
					// a later edit of the file below supersedes it.
					if (operation.type === "document.update" && runtimeLimitRefusal(operation) !== undefined) {
						localOnlyRef.current.set(operation.path ?? "", operation);
						return [];
					}
					if (operation.type === "document.update" && operation.path !== undefined)
						localOnlyRef.current.delete(operation.path);
					version += 1;
					const renumbered = { ...operation, sessionId: session.sessionId, version };
					unacknowledgedRef.current.set(version, renumbered);
					return [renumbered];
				});
				for (const [path, operation] of newest) localOnlyRef.current.set(path, operation);
				// Exactly the last version used: a run is asked at the
				// counter, and the server refuses one that is not current.
				versionRef.current = version;
			}
			for (const queued of pending) socket.send(JSON.stringify(queued));
			const afterOpen = afterOpenRef.current;
			afterOpenRef.current = {};
			wakingRef.current = false;
			const entryQueued = pending.some(
				(queued) =>
					queued.type === "document.update" &&
					queued.path === entryRef.current,
			);
			const mainSource =
				filesRef.current.find((file) => file.path === entryRef.current)
					?.source ?? session.initialSource;
			// On a first connect the server is at version 1 with the initial
			// source; on a reattach it may have missed edits made while the
			// socket was down, so push what is on screen unless the queue
			// already carried it. The version only moves forward, and the
			// base revision comes along so a shared workspace can refuse a
			// write built on what a peer has since replaced — losing THEIR
			// work silently is exactly what the revisions exist to prevent.
			if (!entryQueued && !session.workspace && (reattached || mainSource !== session.initialSource)) {
				const version = Math.max(versionRef.current + 1, 2);
				versionRef.current = version;
				sendRuntime({
					type: "document.update",
					sessionId: session.sessionId,
					version,
					path: entryRef.current,
					source: mainSource,
					...(revisionRef.current === undefined
						? {}
						: { baseRevision: revisionRef.current }),
				});
			}
			// Asked of the session a recovery replaced, perhaps: they go to
			// this one.
			const here = (queued: QueuedMessage): string => JSON.stringify({ ...queued, sessionId: session.sessionId });
			if (afterOpen.input) socket.send(here(afterOpen.input));
			depsQueueRef.current = [...depsQueueRef.current, ...(afterOpen.deps ?? [])]
				.map(action => ({ ...action, sessionId: session.sessionId }));
			const firstAction = depsQueueRef.current.shift();
			if (firstAction) socket.send(JSON.stringify(firstAction));
			// The push above may have moved the version past the one the run
			// was asked at, and the server refuses a run of a stale version.
			if (afterOpen.run)
				socket.send(here(afterOpen.run.type === "run.request"
					? { ...afterOpen.run, version: versionRef.current }
					: afterOpen.run));
		});
		/**
		 * A catalog with the local text the server does not have kept in it:
		 * unconfirmed, too large to send, or refused. A server file is only
		 * left out when a local one replaces it or an operation still in
		 * flight removes it (a delete, a rename away) — a record of unsaved
		 * work about a file the editor no longer has must not hide the
		 * server's. `mirror` is the editor's files as the catalog should see
		 * them: the undo of a refused file operation passes them without the
		 * operation's own phantoms, and only those.
		 */
		const keepLocalWork = (files: ProjectFile[], mirror: readonly ProjectFile[] = filesRef.current): ProjectFile[] => {
			const pending = [...unacknowledgedRef.current.values()];
			const dirty = new Set([
				...pending,
				...localOnlyRef.current.values(),
				...conflictedRef.current.values(),
			].flatMap(item => queuedPaths(item)));
			if (dirty.size === 0) return files;
			const leaving = new Set(pending.flatMap(item =>
				(item.type === "file.delete" || item.type === "file.rename") && item.path !== undefined ? [item.path] : []));
			const local = new Map(mirror.map(file => [file.path, file]));
			const server = new Set(files.map(file => file.path));
			const merged = files.flatMap(file => {
				if (!dirty.has(file.path)) return [file];
				const mine = local.get(file.path);
				if (mine !== undefined) return [mine];
				return leaving.has(file.path) ? [] : [file];
			});
			for (const file of mirror)
				if (!server.has(file.path) && dirty.has(file.path)) merged.push(file);
			return merged;
		};
		socket.addEventListener("message", (message) => {
			if (disposed || runtimeRef.current !== socket) return;
			try {
				const event = JSON.parse(String(message.data)) as RuntimeServerEvent;
				if (event.type === "document.saved") {
					const accepted = unacknowledgedRef.current.get(event.documentVersion);
					for (const [version, pending] of unacknowledgedRef.current) {
						if (version === event.documentVersion || (version < event.documentVersion &&
							accepted?.type === "document.update" && pending.type === "document.update" && pending.path === accepted.path))
							unacknowledgedRef.current.delete(version);
					}
					return;
				}
				// One deferred install or removal finished: the next one.
				if (event.type === "deps.state" && (event.state === "idle" || event.state === "failed")) {
					const next = depsQueueRef.current.shift();
					if (next) socket.send(JSON.stringify(next));
				}
				// Refused (a conflict, or an error reported beside this): it
				// will never be saved, and held here it would make every
				// later recovery treat the session as dirty.
				if (event.type === "document.refused") {
					const refused = unacknowledgedRef.current.get(event.documentVersion);
					unacknowledgedRef.current.delete(event.documentVersion);
					if (refused?.type === "document.update" && refused.path !== undefined)
						conflictedRef.current.set(refused.path, refused);
					// A create, rename or delete applied ahead of the answer:
					// the file it made is a phantom, the one it removed is
					// still there.
					if (refused === undefined || !FILE_OPERATIONS.has(refused.type ?? "")) return;
					let mirror: readonly ProjectFile[] = filesRef.current;
					const start = refused.type === "file.rename" ? refused.newPath : refused.type === "file.create" ? refused.path : undefined;
					if (start !== undefined) {
						// The file the operation made, followed through what was
						// sent since, in order: the renames it went on to take and
						// the edits typed into it under each name are refused in
						// their turn (it never existed), so they are undone here,
						// as one. A delete of it ends it — and whatever takes one
						// of its names afterwards is another file, which this undo
						// must leave alone.
						let current: string | undefined = start;
						let latest: QueuedMessage | undefined;
						for (const [version, pending] of [...unacknowledgedRef.current.entries()].toSorted(([a], [b]) => a - b)) {
							if (current === undefined) break;
							if (pending.path !== current) continue;
							if (pending.type === "file.rename" && pending.newPath !== undefined) {
								unacknowledgedRef.current.delete(version);
								current = pending.newPath;
							} else if (pending.type === "document.update") {
								// The newest is the file's unsaved text, held as
								// refused text and saved with the next edit.
								unacknowledgedRef.current.delete(version);
								latest = pending;
							} else if (pending.type === "file.delete") {
								// Refused in its turn, with its own catalog.
								current = undefined;
							}
						}
						const restored = refused.type === "file.rename" ? refused.path : undefined;
						// What the editor holds under the name it reached, if it
						// still holds it.
						const mine = current === undefined ? undefined : filesRef.current.find(file => file.path === current);
						const keep = restored !== undefined && mine !== undefined;
						// Held records follow the file back to the server's name;
						// without a file they are nobody's.
						if (current !== undefined)
							for (const held of [localOnlyRef.current, conflictedRef.current]) {
								const record = held.get(current);
								if (record === undefined) continue;
								held.delete(current);
								if (keep) held.set(restored, { ...record, path: restored });
							}
						if (keep && latest !== undefined && !localOnlyRef.current.has(restored))
							conflictedRef.current.set(restored, { ...latest, path: restored });
						// A file created under the old name since is refused in
						// its turn (the server still has the old file): its undo
						// must not clear the work just restored there.
						if (keep)
							for (const [version, pending] of unacknowledgedRef.current)
								if (pending.type === "file.create" && pending.path === restored)
									unacknowledgedRef.current.delete(version);
						const uri = restored === undefined ? undefined : event.files?.find(file => file.path === restored)?.uri;
						// The restored file in place of the phantom, and of any file
						// created under its name since.
						mirror = filesRef.current.flatMap(file => {
							if (keep && file === mine) return [{ ...file, path: restored, ...(uri === undefined ? {} : { uri }) }];
							return file === mine || (keep && file.path === restored) ? [] : [file];
						});
					}
					if (event.files === undefined) return;
					handleRuntimeEvent({ ...event, files: keepLocalWork(event.files, mirror) });
					return;
				}
				// A catalog (a peer's change, or the one answering a replay)
				// must not throw away local text the server does not have.
				if (event.type === "project.changed" || event.type === "project.files")
					event.files = keepLocalWork(event.files);
				handleRuntimeEvent(event);
			} catch (error) {
				setStatus(
					`Runtime protocol error: ${error instanceof Error ? error.message : String(error)}`,
				);
			}
		});
		socket.addEventListener("close", (event: CloseEvent) => {
			// Only the socket this effect still owns may schedule a retry: one
			// closed by the cleanup below belongs to a session we have left.
			if (runtimeRef.current !== socket) return;
			runtimeRef.current = undefined;
			// The language servers went down with the session's socket, so the
			// cached clients are talking to nothing. Drop them, and say which:
			// a disposed client never reports its own close, and only a
			// language marked paused gets a new client from the next edit.
			const languages = Object.keys(lspClientsRef.current) as Language[];
			for (const client of Object.values(lspClientsRef.current))
				client?.dispose({ keepDiagnostics: true });
			lspClientsRef.current = {};
			onIdlePause?.(languages);
			// The server cancels an install or removal when its socket goes:
			// left "installing", the idle pause would never let the tab sleep.
			handleRuntimeEvent({ type: "deps.state", state: "idle" });

			/** For good, until the session changes. */
			const stayDown = (status: string): void => {
				replacedRef.current = true;
				setReplaced(true);
				// The server stopped this connection's run without a word,
				// and nothing will come to say so: a tab left on "running"
				// would go on treating a dead program as serving.
				handleRuntimeEvent({ type: "run.state", documentVersion: versionRef.current, state: "cancelled" });
				setStatus(status);
			};
			// A newer connection to this session took it over. Reconnecting
			// would take it back, and the two would trade it forever.
			if (event.code === RUNTIME_REPLACED_CLOSE_CODE) {
				stayDown("Runtime taken over by another connection to this session — reload to reconnect");
				return;
			}

			// A deletion stops the run with the socket, and as with a
			// takeover nothing will come to say so: stop showing it as running
			// now, while recovery finds out how the deletion ends.
			if (event.code === WORKSPACE_DELETING_CLOSE_CODE)
				handleRuntimeEvent({ type: "run.state", documentVersion: versionRef.current, state: "cancelled" });

			const attempt = (retryRef.current += 1);
			const delay = Math.min(1000 * 2 ** (attempt - 1), MAX_RETRY_MS);
			// The workspace is being deleted, from here or elsewhere. Not
			// the end yet: the deletion can fail. Reconnecting as after any
			// drop finds out — the session's recovery is refused as gone
			// once the deletion is done, or reopens the workspace if it
			// failed.
			setStatus(event.code === WORKSPACE_DELETING_CLOSE_CODE
				? `This workspace is being deleted — checking again in ${Math.round(delay / 1000)}s`
				: `Runtime disconnected — reconnecting in ${Math.round(delay / 1000)}s (attempt ${attempt})`);
			retryTimerRef.current = setTimeout(() => {
				void (async () => {
					if (onSessionExpired) {
						try {
							const response = await apiFetch(`/api/sessions/${session.sessionId}?token=${encodeURIComponent(session.authToken)}`);
							if (disposed) return;
							if (response.status === 404 && !recoveringRef.current) {
								recoveringRef.current = true;
								// A replay still waiting for its socket is older than
								// anything since, and as unsaved.
								const ops = [
									...replayRef.current,
									...[...unacknowledgedRef.current.entries()]
										.toSorted(([a], [b]) => a - b)
										.map(([, operation]) => operation),
									...localOnlyRef.current.values(),
								];
								const dirty = [...new Set(ops.flatMap(operation =>
									[operation.path, operation.newPath].filter((path): path is string => path !== undefined)))];
								carryRef.current = { workspace: session.workspace?.id, ops };
								try { await onSessionExpired(dirty); return; }
								catch (error) { carryRef.current = undefined; throw error; }
								finally { recoveringRef.current = false; }
							}
						} catch (error) {
							if (disposed) return;
							// Deleted: nothing to reconnect to, and recovering
							// again would only be refused again.
							if (error instanceof WorkspaceGoneError) {
								stayDown("This workspace was deleted — open another one to go on");
								return;
							}
							setStatus(`Recovery pending: ${error instanceof Error ? error.message : String(error)}`);
						}
					}
					if (!disposed) setReconnect(previous => previous + 1);
				})();
			}, delay);
		});
		return () => {
			disposed = true;
			// Closing here stops the old session's events from reaching the
			// new one; the server tears its side down on disconnect.
			if (runtimeRef.current === socket) runtimeRef.current = undefined;
			socket.close();
			if (retryTimerRef.current !== undefined)
				clearTimeout(retryTimerRef.current);
		};
	}, [
		entryRef,
		filesRef,
		handleRuntimeEvent,
		lspClientsRef,
		reconnect,
		onIdlePause,
		onSessionExpired,
		paused,
		replaced,
		revisionRef,
		sendRuntime,
		session,
		setStatus,
		settingsRef,
		serveRef,
		tab,
		versionRef,
	]);

	// The idle watch: hidden for a while, or untouched for longer, closes
	// the socket; the first sign of someone reopens it. A reopen goes
	// through the ordinary reattach — queued edits replay, and a session the
	// server dropped while asleep surfaces as a 404 and is recovered.
	useEffect(() => {
		if (!session) return;
		let hiddenSince = document.visibilityState === "hidden" ? Date.now() : undefined;
		let lastInput = Date.now();
		const resume = (): void => {
			if (!pausedRef.current || replacedRef.current) return;
			pausedRef.current = false;
			wakingRef.current = true;
			// Counted as a reattach: the open handler pushes what is on screen.
			retryRef.current = Math.max(retryRef.current, 1);
			setPaused(false);
		};
		const pause = (): void => {
			const socket = runtimeRef.current;
			pausedRef.current = true;
			setPaused(true);
			// Disowned first, as in closeRuntime: its close must not be
			// taken for a crash and scheduled for a retry.
			runtimeRef.current = undefined;
			if (retryTimerRef.current !== undefined) {
				clearTimeout(retryTimerRef.current);
				retryTimerRef.current = undefined;
			}
			socket?.close();
			const languages = Object.keys(lspClientsRef.current) as Language[];
			for (const client of Object.values(lspClientsRef.current))
				client?.dispose({ keepDiagnostics: true });
			lspClientsRef.current = {};
			onIdlePause?.(languages);
			setStatus("Disconnected while idle — reconnects when you come back");
		};
		const present = (): void => {
			lastInput = Date.now();
			resume();
		};
		const visibility = (): void => {
			if (document.visibilityState === "hidden") {
				hiddenSince ??= Date.now();
				return;
			}
			hiddenSince = undefined;
			present();
		};
		const check = (): void => {
			if (pausedRef.current || replacedRef.current) return;
			if (shouldPauseForIdle({ now: Date.now(), hiddenSince, lastInput, busy: busyRef?.current ?? false }))
				pause();
		};
		const timer = setInterval(check, IDLE_CHECK_MS);
		document.addEventListener("visibilitychange", visibility);
		for (const name of PRESENCE_EVENTS)
			window.addEventListener(name, present, { capture: true, passive: true });
		return () => {
			clearInterval(timer);
			document.removeEventListener("visibilitychange", visibility);
			for (const name of PRESENCE_EVENTS)
				window.removeEventListener(name, present, { capture: true });
		};
	}, [busyRef, lspClientsRef, onIdlePause, session, setStatus]);

	// A different session starts awake. One that replaces an expired
	// session of the same workspace (or scratch for scratch) inherits what
	// the old one left unconfirmed, and the requests of the click that woke
	// the tab: the session ending under a sleeping tab is the usual case.
	useEffect(() => {
		const carry = carryRef.current;
		carryRef.current = undefined;
		const inherits = carry !== undefined && carry.workspace === session?.workspace?.id;
		replayRef.current = inherits && carry.workspace !== undefined ? carry.ops : [];
		pausedRef.current = false;
		replacedRef.current = false;
		setReplaced(false);
		if (!inherits) {
			wakingRef.current = false;
			afterOpenRef.current = {};
			depsQueueRef.current = [];
		}
		setPaused(false);
	}, [session]);

	/**
	 * Drops the current connection. Used when the session underneath is
	 * being replaced, so its events cannot reach the one that follows.
	 * Disowning the socket FIRST matters: the close handler treats a socket
	 * it still owns as a crash, announces "reconnecting", and a retry
	 * landing after the switch would reattach to the session being left —
	 * pushing the old workspace's content into the new session's document.
	 */
	const closeRuntime = useCallback((): void => {
		const socket = runtimeRef.current;
		runtimeRef.current = undefined;
		retryRef.current = 0;
		pendingRef.current = [];
		unacknowledgedRef.current.clear();
		localOnlyRef.current.clear();
		conflictedRef.current.clear();
		if (retryTimerRef.current !== undefined) {
			clearTimeout(retryTimerRef.current);
			retryTimerRef.current = undefined;
		}
		socket?.close();
	}, []);

	return { sendRuntime, closeRuntime };
}
