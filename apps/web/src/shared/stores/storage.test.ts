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

describe("the echo of our own earlier save", () => {
	const CHROME = "atomis.chrome.v1";
	const statusOff = '{"toolbar":true,"statusBar":false}';
	const bothOff = '{"toolbar":false,"statusBar":false}';

	it("never undoes a newer write of ours", async () => {
		await hydrated({ [CHROME]: '{"toolbar":true,"statusBar":true}' });
		let notified = 0;
		subscribeToPreferences(() => {
			notified += 1;
		});
		// Status bar off, saved; then the toolbar off a moment later…
		writeStoredItem(CHROME, statusOff);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(CHROME, bothOff);
		// …and only now does the first save's echo come back.
		applyRemotePreferences({ [CHROME]: statusOff });

		expect(readStoredItem(CHROME)).toBe(bothOff);
		expect(notified).toBe(0);
		// The second save's own echo changes nothing either.
		await vi.advanceTimersByTimeAsync(400);
		applyRemotePreferences({ [CHROME]: bothOff });
		expect(readStoredItem(CHROME)).toBe(bothOff);
		expect(notified).toBe(0);
	});

	it("still lands when another device's save came in between", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		writeStoredItem(THEME, '{"theme":"latte"}');
		await vi.advanceTimersByTimeAsync(400);
		// The server took theirs first, then ours: ours is the last word.
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		expect(readStoredItem(THEME)).toBe('{"theme":"crust"}');
		applyRemotePreferences({ [THEME]: '{"theme":"latte"}' });
		expect(readStoredItem(THEME)).toBe('{"theme":"latte"}');
	});

	it("does not hide another device's change that matches nothing we wrote", async () => {
		await hydrated({ [THEME]: '{"theme":"mocha"}' });
		writeStoredItem(THEME, '{"theme":"latte"}');
		writeStoredItem(THEME, '{"theme":"frappe"}');
		applyRemotePreferences({ [THEME]: '{"theme":"crust"}' });
		expect(readStoredItem(THEME)).toBe('{"theme":"crust"}');
	});
});

describe("echo history after batching and reconnects", () => {
	const VIM = "atomis.vim-mode.v1";
	const SETTINGS = "atomis.settings.v1";

	it("forgets values a burst replaced before they were sent", async () => {
		let puts = 0;
		stubFetch((_url, init) => {
			if (init?.method === "PUT") puts += 1;
			return json({ preferences: { [VIM]: "true" } });
		});
		await hydratePreferences();
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));
		// Off, on, off inside one debounce: only the last "false" is sent.
		writeStoredItem(VIM, "false");
		writeStoredItem(VIM, "true");
		writeStoredItem(VIM, "false");
		await vi.advanceTimersByTimeAsync(400);
		expect(puts).toBe(1);
		applyRemotePreferences({ [VIM]: "false" });
		expect(seen).toEqual([]);
		// Another device turns it on: a real change, not an echo of ours.
		applyRemotePreferences({ [VIM]: "true" });
		expect(readStoredItem(VIM)).toBe("true");
		expect(seen).toEqual([VIM]);
	});

	it("takes the server's snapshot on reconnect over echoes that never came", async () => {
		const confined = '{"sandbox":true,"network":false}';
		const open = '{"sandbox":false,"network":true}';
		let served: Record<string, string> = { [SETTINGS]: confined };
		stubFetch((_url, init) => (init?.method === "PUT" ? json({}) : json({ preferences: served })));
		await hydratePreferences();
		// Two saves whose echoes went to a socket that then dropped.
		writeStoredItem(SETTINGS, open);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(SETTINGS, confined);
		await vi.advanceTimersByTimeAsync(400);
		writeStoredItem(SETTINGS, open);
		await vi.advanceTimersByTimeAsync(400);
		// Meanwhile another device confined runs again.
		served = { [SETTINGS]: confined };
		const seen: string[] = [];
		subscribeToPreferences((changed) => seen.push(...changed));

		await refreshPreferences();

		expect(readStoredItem(SETTINGS)).toBe(confined);
		expect(seen).toEqual([SETTINGS]);
		// And the stale history is gone: a later broadcast of a value we once
		// sent is another device's change, not an echo of ours.
		applyRemotePreferences({ [SETTINGS]: open });
		expect(readStoredItem(SETTINGS)).toBe(open);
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
