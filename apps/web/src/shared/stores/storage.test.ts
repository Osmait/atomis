import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
	applyRemotePreferences,
	flushPreferencesNow,
	hydratePreferences,
	readStoredItem,
	refreshPreferences,
	resetPreferencesForTest,
	subscribeToPreferences,
	writeStoredItem,
} from "./storage.js";

const THEME = "atomis.appearance.v1";
const LAYOUT = "atomis.layout.v1";

let local: Map<string, string>;

function stubFetch(
	handler: (url: string, init?: RequestInit) => Response | Promise<Response>,
): void {
	vi.stubGlobal("fetch", vi.fn(handler));
}

function json(body: object, status = 200): Response {
	return new Response(JSON.stringify(body), {
		status,
		headers: { "content-type": "application/json" },
	});
}

beforeEach(() => {
	resetPreferencesForTest();
	local = new Map();
	vi.stubGlobal("localStorage", {
		getItem: (key: string) => local.get(key) ?? null,
		setItem: (key: string, value: string) => local.set(key, value),
		removeItem: (key: string) => local.delete(key),
	});
	vi.useFakeTimers();
});

afterEach(() => {
	vi.useRealTimers();
	vi.unstubAllGlobals();
});

describe("preferences shared across devices", () => {
	it("prefers the server's value over this browser's", async () => {
		local.set(THEME, '{"theme":"crust"}');
		stubFetch(() => json({ preferences: { [THEME]: '{"theme":"mocha"}' } }));
		await hydratePreferences();
		expect(readStoredItem(THEME)).toBe('{"theme":"mocha"}');
	});

	it("uploads what this browser already had when the server has nothing", async () => {
		local.set(THEME, '{"theme":"crust"}');
		const calls: RequestInit[] = [];
		stubFetch((_url, init) => {
			if (init?.method === "PUT") calls.push(init);
			return json({ preferences: {} });
		});
		await hydratePreferences();
		expect(calls).toHaveLength(1);
		expect(JSON.parse(String(calls[0]?.body))).toEqual({
			preferences: { [THEME]: '{"theme":"crust"}' },
			origin: expect.stringMatching(/^[\w-]{1,64}$/),
		});
	});

	it("sends only synced keys, and batches a burst into one request", async () => {
		let puts = 0;
		let sent: Record<string, string> = {};
		stubFetch((_url, init) => {
			if (init?.method === "PUT") {
				puts += 1;
				sent = (
					JSON.parse(String(init.body)) as {
						preferences: Record<string, string>;
					}
				).preferences;
			}
			return json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(LAYOUT, '{"dock":"bottom"}');
		writeStoredItem(THEME, '{"theme":"a"}');
		writeStoredItem(THEME, '{"theme":"b"}');
		await vi.runAllTimersAsync();

		expect(puts).toBe(1);
		expect(sent).toEqual({ [THEME]: '{"theme":"b"}' });
		// The device-local key still persists, just not to the server.
		expect(readStoredItem(LAYOUT)).toBe('{"dock":"bottom"}');
	});

	it("falls back to local storage when the server cannot be reached", async () => {
		local.set(THEME, '{"theme":"crust"}');
		stubFetch(() => Promise.reject(new Error("offline")));
		await hydratePreferences();
		expect(readStoredItem(THEME)).toBe('{"theme":"crust"}');
	});

	it("never uploads after a failed hydration, so defaults cannot overwrite the server", async () => {
		let puts = 0;
		stubFetch((_url, init) => {
			if (init?.method === "PUT") puts += 1;
			return Promise.reject(new Error("offline"));
		});
		await hydratePreferences();
		writeStoredItem(THEME, '{"theme":"mocha"}');
		await vi.runAllTimersAsync();
		expect(puts).toBe(0);
		expect(readStoredItem(THEME)).toBe('{"theme":"mocha"}');
	});

	it("re-sends a rejected write alongside whatever came after it", async () => {
		let failNext = true;
		const bodies: string[] = [];
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			bodies.push(String(init.body));
			if (failNext) {
				failNext = false;
				return json({ error: "nope" }, 500);
			}
			return json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(THEME, '{"theme":"a"}');
		// The retry after the failure and this write coalesce into one save.
		writeStoredItem("atomis.vim-mode.v1", "false");
		await vi.runAllTimersAsync();

		expect(bodies.length).toBeGreaterThanOrEqual(2);
		// Whatever the split, the rejected key is not lost: the last save
		// carries both.
		expect(JSON.parse(String(bodies.at(-1))).preferences).toEqual({
			[THEME]: '{"theme":"a"}',
			"atomis.vim-mode.v1": "false",
		});
	});
});

async function hydrated(
	preferences: Record<string, string> = {},
): Promise<void> {
	stubFetch(() => json({ preferences }));
	await hydratePreferences();
}

describe("coming back after being away", () => {
	it("takes what changed elsewhere meanwhile, but keeps a local change not yet sent", async () => {
		const SETTINGS = "atomis.settings.v1";
		await hydrated({ [THEME]: '{"theme":"mocha"}', [SETTINGS]: '{"autoRun":true}' });
		writeStoredItem(SETTINGS, '{"autoRun":false}');
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));
		stubFetch(() => json({ preferences: { [THEME]: '{"theme":"latte"}', [SETTINGS]: '{"autoRun":true}' } }));

		await refreshPreferences();

		expect(readStoredItem(THEME)).toBe('{"theme":"latte"}');
		expect(readStoredItem(SETTINGS)).toBe('{"autoRun":false}');
		expect(seen).toEqual([THEME]);
	});

	it("keeps a change whose save is still on its way", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		const put = { finish: (): void => {} };
		stubFetch((_url, init) => init?.method === "PUT"
			? new Promise<Response>((resolve) => { put.finish = () => resolve(json({})); })
			: json({ preferences: { [THEME]: '{"theme":"mocha"}' } }));
		writeStoredItem(THEME, '{"theme":"latte"}');
		await vi.advanceTimersByTimeAsync(500);

		await refreshPreferences();
		put.finish();

		expect(readStoredItem(THEME)).toBe('{"theme":"latte"}');
	});
});

describe("changes arriving live from another device", () => {
	it("applies the new value and reports which keys moved", async () => {
		await hydrated();
		const seen: ReadonlySet<string>[] = [];
		subscribeToPreferences((changed) => seen.push(changed));

		applyRemotePreferences({ [THEME]: '{"theme":"macchiato"}' });

		expect(readStoredItem(THEME)).toBe('{"theme":"macchiato"}');
		expect(seen).toHaveLength(1);
		expect([...(seen[0] ?? [])]).toEqual([THEME]);
	});

	it("ignores the echo of a value we already hold, so no re-render", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		let notified = 0;
		subscribeToPreferences(() => {
			notified += 1;
		});

		applyRemotePreferences({ [THEME]: '{"theme":"mocha"}' });

		expect(notified).toBe(0);
	});

	it("never sends an incoming change back, so two devices cannot loop", async () => {
		let puts = 0;
		stubFetch((_url, init) => {
			if (init?.method === "PUT") puts += 1;
			return json({ preferences: {} });
		});
		await hydratePreferences();

		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		await vi.runAllTimersAsync();

		expect(puts).toBe(0);
	});

	it("drops keys that are not synced", async () => {
		await hydrated();
		let notified = 0;
		subscribeToPreferences(() => {
			notified += 1;
		});

		applyRemotePreferences({ [LAYOUT]: '{"dock":"bottom"}' });

		expect(notified).toBe(0);
		expect(readStoredItem(LAYOUT)).toBeNull();
	});

	it("a null removes the key and falls back to the default", async () => {
		await hydrated({ [THEME]: '{"theme":"crust"}' });
		applyRemotePreferences({ [THEME]: null });
		expect(readStoredItem(THEME)).toBeNull();
	});

	it("stays quiet when the store was never hydrated", () => {
		let notified = 0;
		subscribeToPreferences(() => {
			notified += 1;
		});
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		expect(notified).toBe(0);
	});

	it("stops notifying after unsubscribing", async () => {
		await hydrated();
		let notified = 0;
		const stop = subscribeToPreferences(() => {
			notified += 1;
		});
		stop();
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		expect(notified).toBe(0);
	});
});

describe("a save the server refused", () => {
	it("retries on its own instead of waiting for another change", async () => {
		let attempts = 0;
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			attempts += 1;
			// Fail the first two saves, then accept.
			return attempts <= 2
				? json({ error: "down" }, 503)
				: json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(THEME, '{"theme":"crust"}');
		// Nothing else is written; only the retries can move this along.
		await vi.runAllTimersAsync();

		expect(attempts).toBe(3);
	});
});

describe("a setting changed just before the page goes away", () => {
	it("is sent immediately instead of waiting out the debounce", async () => {
		const saved: string[] = [];
		stubFetch((_url, init) => {
			if (init?.method === "PUT") saved.push(String(init.body));
			return json({ preferences: {} });
		});
		await hydratePreferences();

		// What "Load demo workspace" does: save, then reload at once.
		writeStoredItem("atomis.scaffold.v1", "demo");
		flushPreferencesNow();

		expect(saved).toHaveLength(1);
		const sent = JSON.parse(String(saved[0])) as {
			preferences: Record<string, string>;
		};
		expect(sent.preferences["atomis.scaffold.v1"]).toBe("demo");
	});

	it("keeps a refused save queued and retries it — hidden is not gone", async () => {
		// visibilitychange→hidden flushes too, and the page usually comes
		// back. Before, the queue was emptied before the request, so a
		// refusal lost the change in silence.
		let puts = 0;
		const bodies: string[] = [];
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			puts += 1;
			bodies.push(String(init.body));
			return puts === 1 ? json({ error: "down" }, 500) : json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(THEME, '{"theme":"crust"}');
		flushPreferencesNow();
		await vi.runAllTimersAsync();

		expect(puts).toBeGreaterThanOrEqual(2);
		expect(JSON.parse(String(bodies.at(-1))).preferences).toEqual({
			[THEME]: '{"theme":"crust"}',
		});
	});

	it("handles a rejected keepalive request without an unhandled rejection", async () => {
		let puts = 0;
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			puts += 1;
			return puts === 1
				? Promise.reject(new Error("connection lost"))
				: json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(THEME, '{"theme":"crust"}');
		flushPreferencesNow();
		await vi.runAllTimersAsync();

		// The rejection was caught and the save retried.
		expect(puts).toBeGreaterThanOrEqual(2);
	});
});

interface Save {
	preferences: Record<string, string>;
	origin?: string;
}

/** Records every save's body; GETs answer with `served()`. */
function recordSaves(
	saves: Save[],
	served: () => Record<string, string>,
	keepalive: boolean[] = [],
): void {
	stubFetch((_url, init) => {
		if (init?.method !== "PUT") return json({ preferences: served() });
		saves.push(JSON.parse(String(init.body)) as Save);
		keepalive.push(init.keepalive === true);
		return json({});
	});
}

const CHROME = "atomis.chrome.v1";
const SETTINGS = "atomis.settings.v1";
const confined = '{"sandbox":true,"network":false}';
const open = '{"sandbox":false,"network":true}';

describe("this tab's own saves coming back over the socket", () => {
	const bothOn = '{"toolbar":true,"statusBar":true}';
	const statusOff = '{"toolbar":true,"statusBar":false}';
	const bothOff = '{"toolbar":false,"statusBar":false}';

	it("never undo a newer write, and the newer save is still sent", async () => {
		const saves: Save[] = [];
		recordSaves(saves, () => ({ [CHROME]: bothOn }));
		await hydratePreferences();
		let notified = 0;
		subscribeToPreferences(() => {
			notified += 1;
		});
		// Status bar off, saved; then the toolbar off a moment later…
		writeStoredItem(CHROME, statusOff);
		await vi.advanceTimersByTimeAsync(400);
		expect(saves).toHaveLength(1);
		writeStoredItem(CHROME, bothOff);
		// …and only now does the first save come back.
		applyRemotePreferences({ [CHROME]: statusOff }, saves[0]?.origin);

		expect(readStoredItem(CHROME)).toBe(bothOff);
		expect(notified).toBe(0);
		await vi.runAllTimersAsync();
		expect(saves.map((save) => save.preferences[CHROME])).toEqual([statusOff, bothOff]);
		// The second save coming back changes nothing either.
		applyRemotePreferences({ [CHROME]: bothOff }, saves[1]?.origin);
		expect(readStoredItem(CHROME)).toBe(bothOff);
		expect(notified).toBe(0);
	});

	it("go out one at a time, so the server commits them in the order they were made", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		const sent: string[] = [];
		const finish: Array<() => void> = [];
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			sent.push(String(init.body));
			return new Promise<Response>((resolve) => {
				finish.push(() => resolve(json({})));
			});
		});
		writeStoredItem(THEME, '{"theme":"latte"}');
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(THEME, '{"theme":"frappe"}');
		await vi.advanceTimersByTimeAsync(400);
		// The second save waits for the first instead of racing it.
		expect(sent).toHaveLength(1);
		finish[0]?.();
		await vi.advanceTimersByTimeAsync(0);
		expect(sent).toHaveLength(2);
		expect(sent[1]).toContain("frappe");
		finish[1]?.();
		await vi.runAllTimersAsync();
	});

	it("give up a stalled save and retry it, so the queue is never held for good", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		const sent: string[] = [];
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			sent.push(String(init.body));
			if (sent.length > 1) return json({});
			// The first save never answers until it is aborted.
			return new Promise<Response>((_resolve, reject) => {
				init.signal?.addEventListener("abort", () => reject(new Error("aborted")));
			});
		});
		writeStoredItem(THEME, '{"theme":"latte"}');
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(CHROME, '{"toolbar":false}');
		await vi.advanceTimersByTimeAsync(400);
		expect(sent).toHaveLength(1);
		await vi.runAllTimersAsync();
		expect(sent).toHaveLength(2);
		expect(sent[1]).toContain("latte");
		expect(sent[1]).toContain("toolbar");
	});

	it("are skipped however many saves carried the same value", async () => {
		const saves: Save[] = [];
		recordSaves(saves, () => ({ [CHROME]: bothOn }));
		await hydratePreferences();
		// On, off, on: two saves of the same value with another in between.
		writeStoredItem(CHROME, statusOff);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(CHROME, bothOn);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(CHROME, statusOff);
		await vi.advanceTimersByTimeAsync(400);
		expect(saves).toHaveLength(3);
		for (const save of saves) applyRemotePreferences(save.preferences, save.origin);
		expect(readStoredItem(CHROME)).toBe(statusOff);
	});

	it("land when another device's save came in between", async () => {
		const saves: Save[] = [];
		recordSaves(saves, () => ({ [THEME]: '{"theme":"mocha"}' }));
		await hydratePreferences();
		writeStoredItem(THEME, '{"theme":"latte"}');
		await vi.advanceTimersByTimeAsync(400);
		// The server took theirs first, then ours: ours is the last word.
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' }, "another-tab");
		expect(readStoredItem(THEME)).toBe('{"theme":"crust"}');
		applyRemotePreferences({ [THEME]: '{"theme":"latte"}' }, saves[0]?.origin);
		expect(readStoredItem(THEME)).toBe('{"theme":"latte"}');
		// Until this tab writes the key again: then its older saves are
		// behind what it holds once more.
		writeStoredItem(THEME, '{"theme":"frappe"}');
		applyRemotePreferences({ [THEME]: '{"theme":"latte"}' }, saves[0]?.origin);
		expect(readStoredItem(THEME)).toBe('{"theme":"frappe"}');
	});
});

describe("another device's change", () => {
	it("is applied and notifies, whether tagged with another origin or none", async () => {
		const saves: Save[] = [];
		recordSaves(saves, () => ({ [THEME]: '{"theme":"mocha"}' }));
		await hydratePreferences();
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));

		applyRemotePreferences({ [THEME]: '{"theme":"latte"}' }, "another-tab");
		expect(readStoredItem(THEME)).toBe('{"theme":"latte"}');
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		expect(readStoredItem(THEME)).toBe('{"theme":"crust"}');
		expect(seen).toEqual([THEME, THEME]);
	});

	it("restores confinement even when it equals a value this tab once sent", async () => {
		const saves: Save[] = [];
		recordSaves(saves, () => ({ [SETTINGS]: open }));
		await hydratePreferences();
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));
		// This tab confines runs, then opens them again; neither save's
		// broadcast ever reaches it.
		writeStoredItem(SETTINGS, confined);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(SETTINGS, open);
		await vi.advanceTimersByTimeAsync(400);
		expect(saves).toHaveLength(2);

		// Another device confines them again: the same value as our first
		// save, and still not ours.
		applyRemotePreferences({ [SETTINGS]: confined }, "another-tab");

		expect(readStoredItem(SETTINGS)).toBe(confined);
		expect(seen).toEqual([SETTINGS]);
	});
});

describe("the snapshot read on reconnect", () => {
	it("is applied even over values this tab sent, except keys still queued or on their way", async () => {
		const VIM = "atomis.vim-mode.v1";
		let served: Record<string, string> = { [SETTINGS]: confined, [THEME]: "a", [VIM]: "true" };
		const put = { finish: (): void => {}, started: false };
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: served });
			// The first save goes through; the next one hangs until told.
			if (!put.started) {
				put.started = true;
				return json({});
			}
			return new Promise<Response>((resolve) => {
				put.finish = () => resolve(json({}));
			});
		});
		await hydratePreferences();
		// Saved, but the broadcast went to the socket that then dropped.
		writeStoredItem(SETTINGS, open);
		await vi.advanceTimersByTimeAsync(400);
		// On its way when the socket comes back.
		writeStoredItem(VIM, "false");
		await vi.advanceTimersByTimeAsync(400);
		// Queued.
		writeStoredItem(THEME, "b");
		// Meanwhile another device confined runs again, and moved the rest.
		served = { [SETTINGS]: confined, [THEME]: "c", [VIM]: "true" };
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));

		await refreshPreferences();
		put.finish();

		expect(readStoredItem(SETTINGS)).toBe(confined);
		expect(readStoredItem(VIM)).toBe("false");
		expect(readStoredItem(THEME)).toBe("b");
		expect(seen).toEqual([SETTINGS]);
		// A later broadcast of a value this tab once sent is another device's.
		applyRemotePreferences({ [SETTINGS]: open }, "another-tab");
		expect(readStoredItem(SETTINGS)).toBe(open);
	});
});

describe("the origin on every save", () => {
	it("is this tab's own id, on debounced and keepalive saves alike", async () => {
		const saves: Save[] = [];
		const keepalive: boolean[] = [];
		recordSaves(saves, () => ({}), keepalive);
		await hydratePreferences();

		writeStoredItem(THEME, "a");
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(THEME, "b");
		flushPreferencesNow();

		expect(keepalive).toEqual([false, true]);
		const [debounced, beforeUnload] = saves;
		expect(debounced?.origin).toMatch(/^[\w-]{1,64}$/);
		expect(beforeUnload?.origin).toBe(debounced?.origin);
		// Which is what makes the keepalive save's broadcast our own.
		writeStoredItem(THEME, "c");
		applyRemotePreferences({ [THEME]: "b" }, beforeUnload?.origin);
		expect(readStoredItem(THEME)).toBe("c");
	});
});

describe("a retry racing a newer value from another device", () => {
	it("drops the stale retry once the other device's value is acked", async () => {
		let failPuts = true;
		const bodies: string[] = [];
		stubFetch((_url, init) => {
			if (init?.method !== "PUT") return json({ preferences: {} });
			bodies.push(String(init.body));
			return failPuts ? json({ error: "down" }, 503) : json({ preferences: {} });
		});
		await hydratePreferences();

		writeStoredItem(THEME, '{"theme":"old"}');
		// The debounced save fails once…
		await vi.advanceTimersByTimeAsync(400);
		expect(bodies).toHaveLength(1);
		// …and before the retry fires, the other device's newer value lands.
		applyRemotePreferences({ [THEME]: '{"theme":"newer"}' });
		failPuts = false;
		await vi.runAllTimersAsync();

		// The stale retry was discarded rather than resent over the newer value.
		expect(bodies).toHaveLength(1);
		expect(readStoredItem(THEME)).toBe('{"theme":"newer"}');
	});
});
