import { useCallback, useRef } from "react";
import { isDependencyName, MAX_INPUT_BYTES, type CreateSessionRequest, type CreateSessionResponse, type Dependency, type Language } from "@atomis/protocol";

import { apiFetch } from "../../shared/api/client.js";
import { WEB_LANGUAGE_PACKS } from "../editor/languagePacks.js";
import {
	loadDefaultTemplate,
	loadScaffold,
} from "../../shared/stores/settings.js";
import {
	loadActiveWorkspace,
	saveActiveWorkspace,
} from "../../shared/stores/workspaces.js";
import type { LspClient } from "../editor/lsp/LspClient.js";
import { WorkspaceGoneError } from "../runtime/useRuntimeSocket.js";
import type { ProjectFile, ProjectFilesReader } from "../../shared/types.js";
import type { Settings } from "../../shared/stores/settings.js";

/** What a new scratch session starts with instead of a scaffold: a demo. */
export interface SessionSeed {
	language: Language;
	files: { path: string; source: string }[];
	input?: string;
	/** Installed before the first run (a demo built on a framework). */
	dependencies?: string[];
}

interface SessionLifecycleOptions {
	/** The session everything else hangs off; the shell owns it. */
	sessionRef: React.RefObject<CreateSessionResponse | undefined>;
	setSession: (session: CreateSessionResponse) => void;
	entryRef: React.RefObject<string>;
	activeLanguageRef: React.RefObject<Language>;
	versionRef: React.RefObject<number>;
	settingsRef: React.RefObject<Settings>;
	lspClientsRef: React.RefObject<Partial<Record<Language, LspClient>>>;
	setProjectFiles: (files: ProjectFile[]) => void;
	filesRef: ProjectFilesReader;
	setSettings: (update: (previous: Settings) => Settings) => void;
	setStartupError: (message: string | undefined) => void;
	/**
	 * A session open failing during a workspace SWITCH — not the boot. By
	 * then the old socket and language clients are already torn down, but
	 * the rest of the UI is alive; replacing it wholesale with the fatal
	 * boot screen threw away a working editor over a network blip. The
	 * shell shows this recoverably instead.
	 */
	onSwitchFailed: (message: string) => void;
	setSwitching: (switching: boolean) => void;
	setCapabilities: (capabilities: Record<string, never>) => void;
	setStatus: (status: string) => void;
	setPeek: (peek: null) => void;
	resetToEntry: (entry: string) => void;
	closeRuntime: () => void;
	resetRuntime: () => void;
	closePicker: () => void;
	/**
	 * A scratch session's state that lives only on the server: its Input
	 * and its dependencies. Recovery carries them into the new session —
	 * an idle tab lets its socket go, the server drops the session after
	 * the reconnect grace, and the files alone would come back without
	 * the Input typed or the packages added since it was created.
	 */
	scratchStateRef?: React.RefObject<{ input: string; dependencies: Dependency[] }>;
}

/**
 * What the create-session handler says when the workspace asked for does
 * not exist (session.rs `create`). It answers 404 with it; the text is
 * also read, for a server from before that.
 */
const GONE_WORKSPACE_ERRORS: ReadonlySet<string> = new Set([
	"Unknown workspace",
	"Invalid workspace id",
]);

/**
 * What the server says, with a 503, to a session asked for while its
 * workspace is being deleted (workspace.rs `WorkspaceError::Deleting`):
 * gone or not is known once the deletion is done, so ask again.
 */
const DELETING_WORKSPACE_ERROR = "This workspace is being deleted";
/** How long an open waits out a workspace's deletion, asking each second:
 * stopping each of its sessions may take up to 15 s. */
const DELETION_RETRIES = 45;
const DELETION_RETRY_MS = 1000;

/**
 * Reads a failed session request: whether the workspace it named is gone
 * for good, whether it is being deleted (ask again), and a message to
 * show. Only "gone" may forget a stored workspace — a restart, a full disk,
 * a dropped connection or a deletion that may yet fail must not send
 * someone to a scratch session and lose track of their work.
 */
export async function sessionFailure(
	response: Response,
): Promise<{ gone: boolean; deleting: boolean; message: string }> {
	let error: string | undefined;
	try {
		const body = (await response.json()) as { error?: string };
		if (typeof body.error === "string") error = body.error;
	} catch {
		// No JSON body (a proxy's error page): nothing more to say.
	}
	return {
		gone: response.status === 404 || (error !== undefined && GONE_WORKSPACE_ERRORS.has(error)),
		deleting: response.status === 503 && error === DELETING_WORKSPACE_ERROR,
		message: `Session creation failed (${response.status})${error ? `: ${error}` : ""}`,
	};
}

/**
 * A session request's answer, asked again while its workspace is being
 * deleted: gone once that is done, or still there if it failed. Taken for
 * "gone" at once, a boot would drop the workspace for scratch and lose it
 * even when it survives. With the failure read, unless it succeeded;
 * undefined if `current` says a newer open took over meanwhile.
 */
async function askThroughDeletion(
	ask: () => Promise<Response>,
	response: Response,
	current: () => boolean,
	waiting: () => void,
	attempt = 0,
): Promise<{ response: Response; failure?: Awaited<ReturnType<typeof sessionFailure>> } | undefined> {
	if (response.ok) return { response };
	const failure = await sessionFailure(response);
	if (!failure.deleting || attempt >= DELETION_RETRIES) return { response, failure };
	if (!current()) return undefined;
	waiting();
	await new Promise<void>((resolve) => {
		setTimeout(resolve, DELETION_RETRY_MS);
	});
	if (!current()) return undefined;
	return askThroughDeletion(ask, await ask(), current, waiting, attempt + 1);
}

/** protocol.rs MAX_SESSION_DEPENDENCIES: more and the request is refused. */
const MAX_SESSION_DEPENDENCIES = 16;

/** What re-adds each declared dependency at the version its manifest had:
 * a bare name would let `go get` or `npm install` move it to the latest.
 * A pin the server would refuse falls back to the name; an entry it
 * cannot take at all (a requirement with an environment marker) is left
 * out, so it cannot fail the whole recovery. */
export function recoveryDependencies(language: Language, dependencies: Dependency[]): string[] {
	return dependencies
		.flatMap(({ name, version }) => {
			const pinned = !version.trim()
				? name
				: language === "py"
					? `${name}${version.trim()}`
					: language === "zig"
						? name
						: `${name}@${version.trim()}`;
			return [pinned, name].find((spec) => isDependencyName(spec)) ?? [];
		})
		.slice(0, MAX_SESSION_DEPENDENCIES);
}

/**
 * Opening a session, and swapping the one underneath the window.
 *
 * This is the only place that can do either, because it is the only place
 * that holds all of what a session owns: the socket, the language clients,
 * the models and the file list. That is why it takes so many collaborators
 * — the orchestration is the thing being named here, not hidden.
 */
/** The reopened workspace as the server has it, except the files the old
 * session never confirmed: those stay as they are on screen (or stay gone,
 * for a delete or the old name of a rename) until the replay reaches the
 * server. */
export function withLocalFiles(
	created: CreateSessionResponse,
	local: readonly ProjectFile[],
	dirty: readonly string[],
): CreateSessionResponse {
	const touched = new Set(dirty);
	const entry = WEB_LANGUAGE_PACKS[created.language].entryFile;
	const root = created.documentUri.endsWith(entry) ? created.documentUri.slice(0, -entry.length) : undefined;
	const served = new Map((created.files ?? []).map(file => [file.path, file]));
	const kept = local.flatMap(({ path, source }) => {
		if (!touched.has(path)) return [];
		const uri = served.get(path)?.uri ?? (root === undefined ? undefined : root + path);
		return uri === undefined ? [] : [{ path, source, uri }];
	});
	return { ...created, files: [...(created.files ?? []).filter(file => !touched.has(file.path)), ...kept] };
}

export function useSessionLifecycle(options: SessionLifecycleOptions) {
	const {
		sessionRef,
		setSession,
		entryRef,
		activeLanguageRef,
		versionRef,
		settingsRef,
		lspClientsRef,
		setProjectFiles,
		filesRef,
		setSettings,
		setStartupError,
		onSwitchFailed,
		setSwitching,
		setCapabilities,
		setStatus,
		setPeek,
		resetToEntry,
		closeRuntime,
		resetRuntime,
		closePicker,
		scratchStateRef,
	} = options;

	/**
	 * Whether the last open attempt failed. It keeps the "already there"
	 * shortcut in switchToWorkspace honest: after a failed switch the
	 * session ref still names the OLD workspace, whose socket is gone —
	 * going back to it must be a real reopen, not a no-op.
	 */
	const lastOpenFailedRef = useRef(false);
	const recoveryRef = useRef<Promise<void> | undefined>(undefined);
	const operationRef = useRef(0);
	const adoptSession = useCallback((created: CreateSessionResponse): void => {
		lastOpenFailedRef.current = false;
		sessionRef.current = created;
		const entry = WEB_LANGUAGE_PACKS[created.language].entryFile;
		entryRef.current = entry;
		activeLanguageRef.current = created.language;
		versionRef.current = 1;
		resetToEntry(entry);
		setProjectFiles(created.files ?? [{ path: entry, uri: created.documentUri, source: created.initialSource }]);
		setSession(created);
		if (created.sandboxSupport === "unsupported") setSettings(previous => {
			const next = { ...previous, sandbox: false };
			settingsRef.current = next;
			return next;
		});
	}, [activeLanguageRef, entryRef, resetToEntry, sessionRef, setProjectFiles, setSession, setSettings, settingsRef, versionRef]);

	const requestSession = useCallback(
		(workspace: string | undefined, demo?: SessionSeed): Promise<Response> =>
			apiFetch("/api/sessions", {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify(
					(demo
						? {
								language: demo.language,
								files: demo.files,
								...(demo.input ? { input: demo.input } : {}),
								...(demo.dependencies?.length ? { dependencies: demo.dependencies } : {}),
							}
						: {
								language: loadDefaultTemplate(),
								scaffold: loadScaffold(),
								...(workspace ? { workspace } : {}),
							}) satisfies CreateSessionRequest,
				),
			}),
		[],
	);

	const openSession = useCallback(
		async (workspace: string | undefined, demo?: SessionSeed): Promise<void> => {
			const operation = ++operationRef.current;
			// A previous session means this is a switch, not the boot.
			const isSwitch = sessionRef.current !== undefined;
			try {
				let response = await requestSession(workspace, demo);
				if (!response.ok && workspace) {
					const answer = await askThroughDeletion(
						() => requestSession(workspace, demo),
						response,
						() => operation === operationRef.current,
						() => setStatus("This workspace is being deleted — waiting to see how it ends…"),
					);
					// A newer open may have taken over while the body was
					// read: the stored workspace is its now, not ours to clear.
					if (answer === undefined || operation !== operationRef.current) return;
					response = answer.response;
					if (answer.failure !== undefined) {
						// Any other failure keeps the stored workspace, to try
						// again: the boot screen's Retry, or the switcher.
						if (!answer.failure.gone) throw new Error(answer.failure.message);
						saveActiveWorkspace(undefined);
						// A switch reports it; the boot falls back to a scratch
						// session rather than failing over a workspace deleted
						// elsewhere.
						if (isSwitch) throw new Error(answer.failure.message);
						response = await requestSession(undefined);
					}
				}
				if (!response.ok) throw new Error((await sessionFailure(response)).message);
				const created = (await response.json()) as CreateSessionResponse;
				if (operation !== operationRef.current) return;
				adoptSession(created);
			} catch (error) {
				if (operation !== operationRef.current) return;
				lastOpenFailedRef.current = true;
				const message =
					error instanceof Error ? error.message : String(error);
				if (isSwitch) onSwitchFailed(message);
				else setStartupError(message);
			} finally {
				if (operation === operationRef.current) setSwitching(false);
			}
		},
		[
			adoptSession,
			onSwitchFailed,
			requestSession,
			sessionRef,
			setStartupError,
			setStatus,
			setSwitching,
		],
	);

	/** Recover only after the API confirms expiry; failed attempts leave the
	 * complete local mirror intact. A persistent session reopens its own
	 * workspace: the files in `dirty` (local work the server never
	 * confirmed) keep what is on screen, and the socket replays the edits
	 * behind them against the revisions they were made on — another
	 * device's newer work surfaces as a conflict, never as a silent
	 * overwrite, and an idle return no longer forks the workspace. */
	const recoverSession = useCallback((dirty: readonly string[]): Promise<void> => {
		if (recoveryRef.current) return recoveryRef.current;
		const previous = sessionRef.current;
		if (!previous) return Promise.resolve();
		const operation = ++operationRef.current;
		const attempt = async (): Promise<void> => {
			setSwitching(true);
			setStatus("Restoring session…");
			const files = filesRef.current.map(({ path, source }) => ({ path, source }));
			try {
				const workspace = previous.workspace?.id;
				// A workspace keeps its own Input and manifest; a scratch
				// session's go with it, so they travel in the request.
				const scratch = workspace ? undefined : scratchStateRef?.current;
				const input = scratch?.input && new TextEncoder().encode(scratch.input).length <= MAX_INPUT_BYTES
					? scratch.input
					: undefined;
				const dependencies = scratch ? recoveryDependencies(previous.language, scratch.dependencies) : [];
				const response = await apiFetch("/api/sessions", {
					method: "POST", headers: { "content-type": "application/json" },
					body: JSON.stringify({
						language: previous.language,
						...(workspace
							// The expired session's credentials: the server lets
							// this one continue its run of writes, so replaying
							// an edit whose acknowledgement was lost is not
							// taken for a conflict.
							? { workspace, continues: { sessionId: previous.sessionId, authToken: previous.authToken } }
							: { files, ...(input ? { input } : {}), ...(dependencies.length ? { dependencies } : {}) }),
					} satisfies CreateSessionRequest),
				});
				if (!response.ok) {
					// The workspace is gone: deleted, from here or elsewhere —
					// what a socket closed for its deletion waits to learn, and
					// a tab that slept through it learns here too. Unless the
					// session has changed since: then it is not this tab's.
					if (workspace && (await sessionFailure(response)).gone) {
						if (sessionRef.current !== previous || operation !== operationRef.current) return;
						throw new WorkspaceGoneError();
					}
					throw new Error(`Session recovery failed (${response.status})`);
				}
				let created = (await response.json()) as CreateSessionResponse;
				if (workspace && dirty.length > 0) created = withLocalFiles(created, filesRef.current, dirty);
				// A user switching workspace during the request owns the newer session.
				if (sessionRef.current !== previous || operation !== operationRef.current) return;
				for (const client of Object.values(lspClientsRef.current)) client?.dispose();
				lspClientsRef.current = {};
				closeRuntime();
				resetRuntime();
				setCapabilities({});
				setPeek(null);
				saveActiveWorkspace(created.workspace?.id);
				adoptSession(created);
				setStatus(previous.workspace && dirty.length > 0 ? "Session restored — unsaved edits sent again" : "Session restored");
			} finally { if (operation === operationRef.current) setSwitching(false); }
		};
		recoveryRef.current = attempt().finally(() => { recoveryRef.current = undefined; });
		return recoveryRef.current;
	}, [adoptSession, closeRuntime, filesRef, lspClientsRef, resetRuntime, scratchStateRef, sessionRef, setCapabilities, setPeek, setStatus, setSwitching]);

	/** Tears down what is bound to the current session before the next. */
	const leaveSession = useCallback(
		(status: string): void => {
			setSwitching(true);
			for (const client of Object.values(lspClientsRef.current))
				client?.dispose();
			lspClientsRef.current = {};
			closeRuntime();
			resetRuntime();
			setCapabilities({});
			setPeek(null);
			setStatus(status);
			versionRef.current = 1;
		},
		[
			closeRuntime,
			lspClientsRef,
			resetRuntime,
			setCapabilities,
			setPeek,
			setStatus,
			setSwitching,
			versionRef,
		],
	);

	const switchToWorkspace = useCallback(
		(id: string | undefined): void => {
			closePicker();
			// Re-opening the workspace you are already in would throw away a
			// live session (and flash the tree) to arrive exactly where you
			// started — unless the last open failed, in which case "already
			// there" is a fiction: the session ref still names a workspace
			// whose socket and clients were torn down for the switch.
			if (
				!lastOpenFailedRef.current &&
				id === sessionRef.current?.workspace?.id
			)
				return;
			saveActiveWorkspace(id);
			leaveSession("Opening workspace…");
			void openSession(id);
		},
		[closePicker, leaveSession, openSession, sessionRef],
	);

	/**
	 * Opens a demo in a fresh scratch session seeded with its files and
	 * input — never in the open workspace, whose files it would replace.
	 */
	const openDemo = useCallback(
		(demo: SessionSeed): void => {
			closePicker();
			saveActiveWorkspace(undefined);
			leaveSession("Opening demo…");
			void openSession(undefined, demo);
		},
		[closePicker, leaveSession, openSession],
	);
	/** Boots once, into whatever workspace was last open. */
	const bootedRef = useRef(false);
	const boot = useCallback((): void => {
		if (bootedRef.current) return;
		bootedRef.current = true;
		void openSession(loadActiveWorkspace());
	}, [openSession]);

	/**
	 * A second try at a failed boot, without the full page reload the error
	 * screen otherwise demands — the server may simply have been slower to
	 * come up than the page.
	 */
	const retryBoot = useCallback((): void => {
		setStartupError(undefined);
		setStatus("Retrying…");
		void openSession(loadActiveWorkspace());
	}, [openSession, setStartupError, setStatus]);

	return { openSession, switchToWorkspace, openDemo, boot, retryBoot, recoverSession };
}
