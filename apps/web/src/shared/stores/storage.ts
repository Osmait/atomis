/**
 * Preference storage, with the settings kept on the server.
 *
 * `localStorage` is per browser, so the same Atomis opened from a laptop and
 * from a tablet used to disagree with itself. The keys in SYNCED_KEYS are
 * held by the server instead; the rest stay local, because they describe the
 * device rather than the user's choices.
 *
 * Reads and writes stay synchronous — every loader runs during the first
 * render — so the remote store is fetched once before the app mounts and
 * mirrored in memory from then on. localStorage keeps a copy of everything:
 * it is the fallback when the server has no value yet, and the whole story
 * when the fetch fails.
 */

import { apiFetch } from "../api/client.js";

/** Settings that belong to you rather than to the machine you are on. */
const SYNCED_KEYS: ReadonlySet<string> = new Set([
	"atomis.settings.v1",
	"atomis.appearance.v1",
	"atomis.chrome.v1",
	"atomis.value-fmt.v1",
	"atomis.vim-mode.v1",
	"atomis.stdin-mode.v1",
	"atomis.language.v1",
	"atomis.scaffold.v1",
	"atomis.inline-logs.v1",
]);

const ENDPOINT = "/api/preferences";
/** A settings toggle can fire several writes in a row; batch them. */
const FLUSH_DELAY_MS = 400;
/** Ceiling on the backoff between retries of a save that keeps failing. */
const MAX_RETRY_MS = 30_000;
/** Long enough for a slow tablet, short enough not to hang on a dead server. */
const HYDRATE_TIMEOUT_MS = 5000;
/** A save holds the tab's queue (one at a time), so a stalled one is given
 * up after this and retried: resending the same values is harmless whether
 * or not the stalled request was committed. */
const SAVE_TIMEOUT_MS = 15_000;

/**
 * The server's copy, or null while it is unknown — a failed or timed-out
 * hydration leaves it null, which disables uploads entirely. Falling back to
 * local-only is the safe failure: it cannot overwrite good settings on the
 * server with the defaults this device would otherwise render.
 */
let remote: Map<string, string> | null = null;
let pending = new Map<string, string>();
/** Keys whose PUT is on its way. */
const sendingKeys = new Set<string>();
/** Bumped per key by every change, local or remote: a refresh that raced
 * one must not apply what it read before it. */
const keyChanges = new Map<string, number>();
const touch = (key: string): void => {
	keyChanges.set(key, (keyChanges.get(key) ?? 0) + 1);
};
let flushTimer: ReturnType<typeof setTimeout> | undefined;
let consecutiveFailures = 0;
/**
 * One save of this tab at a time. The server commits saves in the order
 * they reach it, not the order they were made, and this tab skips its own
 * broadcasts: two saves of one key in flight together could land oldest
 * last and leave the tab on a value the server no longer holds. A flush due
 * while one is on its way runs as soon as that one ends.
 */
let flushing = false;
let flushDueAfterCurrent = false;

/**
 * This tab's id. Every save carries it, and the server hands it back with
 * the broadcast of that save, so the tab knows its own saves when they come
 * back over the socket — by who sent them, never by comparing values, which
 * two saves of the same value, or another device's equal value, confuse.
 */
const tabOrigin = createTabOrigin();

function createTabOrigin(): string {
	try {
		if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
		// randomUUID needs a secure context, which a tablet reaching the
		// server over plain http on the LAN does not have.
		const bytes = crypto.getRandomValues(new Uint8Array(16));
		return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
	} catch {
		return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
	}
}

function saveBody(values: ReadonlyMap<string, string>): string {
	return JSON.stringify({ preferences: Object.fromEntries(values), origin: tabOrigin });
}

/**
 * Keys another device's broadcast moved since this tab last wrote them.
 * The broadcasts come in the order the server saved them, so a save of
 * ours that comes back after one of those landed after it, and is what the
 * server holds now: for these keys our own broadcasts are applied too.
 */
const overtaken = new Set<string>();

function scheduleFlush(delay: number): void {
	if (flushTimer !== undefined) clearTimeout(flushTimer);
	flushTimer = setTimeout(() => void flush(), delay);
}

function readLocal(key: string): string | null {
	try {
		return localStorage.getItem(key);
	} catch {
		return null;
	}
}

function writeLocal(key: string, value: string): void {
	try {
		localStorage.setItem(key, value);
	} catch {
		// storage unavailable; the preference simply won't persist locally
	}
}

function removeLocal(key: string): void {
	try {
		localStorage.removeItem(key);
	} catch {
		// storage unavailable; nothing to remove
	}
}

export function readStoredItem(key: string): string | null {
	const shared = remote?.get(key);
	return shared ?? readLocal(key);
}

export function writeStoredItem(key: string, value: string): void {
	writeLocal(key, value);
	if (remote === null || !SYNCED_KEYS.has(key)) return;
	remote.set(key, value);
	pending.set(key, value);
	overtaken.delete(key);
	touch(key);
	scheduleFlush(FLUSH_DELAY_MS);
}

async function flush(): Promise<void> {
	flushTimer = undefined;
	if (flushing) {
		flushDueAfterCurrent = true;
		return;
	}
	// A key another device moved past while ours sat queued (its newer value
	// arrived over the socket and is in `remote`) is stale here: retrying it
	// would overwrite their acknowledged value with our older one.
	for (const [key, value] of pending)
		if (remote !== null && remote.get(key) !== value) pending.delete(key);
	if (pending.size === 0) return;
	const sending = pending;
	pending = new Map();
	for (const key of sending.keys()) sendingKeys.add(key);
	flushing = true;
	const controller = new AbortController();
	const deadline = setTimeout(() => controller.abort(), SAVE_TIMEOUT_MS);
	try {
		const response = await apiFetch(ENDPOINT, {
			method: "PUT",
			headers: { "content-type": "application/json" },
			body: saveBody(sending),
			signal: controller.signal,
		});
		if (!response.ok) throw new Error(String(response.status));
		consecutiveFailures = 0;
	} catch {
		// Put back only what nothing newer has replaced — locally by a later
		// write, or remotely by another device's value.
		for (const [key, value] of sending)
			if (!pending.has(key) && remote?.get(key) === value)
				pending.set(key, value);
		// And retry on our own: waiting for the next write would strand a
		// change made while the server was briefly unreachable, for as long
		// as nothing else happens to be changed.
		consecutiveFailures += 1;
		scheduleFlush(
			Math.min(FLUSH_DELAY_MS * 2 ** consecutiveFailures, MAX_RETRY_MS),
		);
	} finally {
		clearTimeout(deadline);
		for (const key of sending.keys()) sendingKeys.delete(key);
		flushing = false;
		if (flushDueAfterCurrent) {
			flushDueAfterCurrent = false;
			// A failure above already scheduled its own backed-off retry.
			if (flushTimer === undefined) void flush();
		}
	}
}

function retryFlushLater(): void {
	consecutiveFailures += 1;
	scheduleFlush(
		Math.min(FLUSH_DELAY_MS * 2 ** consecutiveFailures, MAX_RETRY_MS),
	);
}

/**
 * Sends whatever is queued right now, in a request that outlives the page.
 *
 * The debounce is what makes a burst of toggles one save, but it also means
 * a setting changed immediately before a reload — "Load demo workspace" does
 * exactly that — was still waiting when the page went away, and the server's
 * older value came back on the next load.
 *
 * The queue is NOT emptied up front: this also runs on every
 * visibilitychange→hidden, where the page usually comes back, and a save the
 * server refused would have vanished in silence. Keys leave the queue only
 * once the response says they landed; a failure keeps them queued and
 * retries, exactly like the debounced path.
 */
export function flushPreferencesNow(): void {
	if (remote === null || pending.size === 0) return;
	const sending = new Map(pending);
	if (flushTimer !== undefined) clearTimeout(flushTimer);
	flushTimer = undefined;
	try {
		Promise.resolve(
			apiFetch(ENDPOINT, {
				method: "PUT",
				headers: { "content-type": "application/json" },
				body: saveBody(sending),
				// The page is going; without this the request is cancelled with it.
				keepalive: true,
			}),
		).then(
			(response) => {
				if (!response.ok) {
					retryFlushLater();
					return;
				}
				consecutiveFailures = 0;
				// Forget only what was actually delivered: a key rewritten
				// while the request flew keeps its newer value queued.
				for (const [key, value] of sending)
					if (pending.get(key) === value) pending.delete(key);
			},
			// The request died but the page may have survived (hidden and
			// shown again): everything is still queued, so retry on our own.
			// Handling the rejection here is also what keeps a genuinely
			// dying page from logging an unhandled rejection on the way out.
			retryFlushLater,
		);
	} catch {
		// Leaving anyway; the value stays in localStorage for this device.
	}
}

/**
 * Loads the server's settings before the app renders. Any synced key this
 * browser has but the server does not is sent up, which is what carries the
 * settings you already had into the shared store the first time.
 */
export async function hydratePreferences(): Promise<void> {
	const controller = new AbortController();
	const timeout = setTimeout(() => controller.abort(), HYDRATE_TIMEOUT_MS);
	try {
		const response = await apiFetch(ENDPOINT, { signal: controller.signal });
		if (!response.ok) return;
		const body = (await response.json()) as {
			preferences?: Record<string, string>;
		};
		remote = new Map(Object.entries(body.preferences ?? {}));
		for (const key of SYNCED_KEYS) {
			if (remote.has(key)) continue;
			const local = readLocal(key);
			if (local === null) continue;
			remote.set(key, local);
			pending.set(key, local);
		}
		if (pending.size > 0) await flush();
	} catch {
		// Offline, or no server: stay on localStorage and never upload.
	} finally {
		clearTimeout(timeout);
	}
	listenForUnload();
}

/**
 * pagehide covers reload, navigation and the tab closing; visibilitychange
 * is what actually fires on iOS when Safari is backgrounded, which is the
 * same story on a tablet. Guarded because the loaders are unit-tested
 * without a DOM.
 */
function listenForUnload(): void {
	if (typeof window === "undefined") return;
	window.addEventListener("pagehide", flushPreferencesNow);
	document.addEventListener("visibilitychange", () => {
		if (document.visibilityState === "hidden") flushPreferencesNow();
	});
}

/** Notified with the keys that a change from another device actually moved. */
type PreferencesListener = (changed: ReadonlySet<string>) => void;

const listeners = new Set<PreferencesListener>();

/** Subscribe to live changes. Returns the unsubscribe function. */
export function subscribeToPreferences(listener: PreferencesListener): () => void {
	listeners.add(listener);
	return () => {
		listeners.delete(listener);
	};
}

/**
 * Applies a change arriving over the runtime socket: the broadcast of a
 * save, tagged with the `origin` of the tab that made it.
 *
 * This tab's own saves come back too, and are skipped: the tab already
 * holds that value or a newer one. Applying one as if it were news is what
 * let the echo of an earlier save undo a newer write, and the newer save
 * then be dropped as stale. The exception is a key another device moved
 * since (see `overtaken`): there our save is what the server now holds.
 *
 * Deliberately does not queue an upload: the value came from the server, so
 * sending it back would bounce between devices forever. Keys whose value we
 * already hold are dropped, so a device never re-renders for nothing.
 */
export function applyRemotePreferences(
	incoming: Readonly<Record<string, string | null>>,
	origin?: string,
): void {
	if (origin !== tabOrigin) {
		applyServerValues(incoming, true);
		return;
	}
	const ours = Object.entries(incoming).filter(([key]) => overtaken.has(key));
	applyServerValues(Object.fromEntries(ours), false);
}

/**
 * `foreign`: the values are another device's saves, which mark the keys
 * they move as `overtaken`. Neither our own saves nor a snapshot read from
 * the server do.
 */
function applyServerValues(
	incoming: Readonly<Record<string, string | null>>,
	foreign: boolean,
): void {
	if (remote === null) return;
	const changed = new Set<string>();
	for (const [key, value] of Object.entries(incoming)) {
		if (!SYNCED_KEYS.has(key)) continue;
		if ((remote.get(key) ?? null) === value) continue;
		if (value === null) {
			remote.delete(key);
			removeLocal(key);
		} else {
			remote.set(key, value);
			writeLocal(key, value);
		}
		if (foreign) overtaken.add(key);
		changed.add(key);
		touch(key);
	}
	if (changed.size === 0) return;
	for (const listener of listeners) listener(changed);
}

/**
 * Re-reads the server's copy: changes made elsewhere while this tab was
 * asleep or disconnected never arrived as events, and each synced key is a
 * whole object, so the next local change would write the stale rest back
 * to every device. A key that changed here, or had a write queued or on
 * its way, at any point during the request keeps what it has: the answer
 * may predate it. Every other key takes the server's value.
 */
export async function refreshPreferences(): Promise<void> {
	if (remote === null) return;
	const busy = new Set([...pending.keys(), ...sendingKeys]);
	const before = new Map(keyChanges);
	try {
		const response = await apiFetch(ENDPOINT);
		if (!response.ok) return;
		const body = (await response.json()) as { preferences?: Record<string, string> };
		const served = body.preferences ?? {};
		const incoming: Record<string, string> = {};
		for (const key of SYNCED_KEYS) {
			const value = served[key];
			const raced = busy.has(key) || pending.has(key) || sendingKeys.has(key)
				|| keyChanges.get(key) !== before.get(key);
			if (value !== undefined && !raced) incoming[key] = value;
		}
		applyServerValues(incoming, false);
	} catch {
		// Offline again: the next reopen tries again.
	}
}

/** Test seam: forget the server's copy, queued writes and subscribers. */
export function resetPreferencesForTest(): void {
	remote = null;
	pending = new Map();
	if (flushTimer !== undefined) clearTimeout(flushTimer);
	flushTimer = undefined;
	consecutiveFailures = 0;
	listeners.clear();
	sendingKeys.clear();
	keyChanges.clear();
	overtaken.clear();
	flushing = false;
	flushDueAfterCurrent = false;
}
