// @vitest-environment jsdom
// The socket hook's offline contract: what is typed while the socket is
// away must reach the server after the reattach — before this queue, only
// the entry file was re-pushed and every other file's edits (and every
// file created offline) were silently gone, so the next run compiled code
// the editor no longer showed.
import { afterEach, describe, expect, test, vi } from "vitest";
import { act, cleanup, renderHook } from "@testing-library/react";
import type { CreateSessionResponse, Language, RuntimeServerEvent } from "@atomis/protocol";
import { MAX_RUNTIME_MESSAGE_BYTES, MAX_SOURCE_BYTES, RUNTIME_REPLACED_CLOSE_CODE, WORKSPACE_DELETING_CLOSE_CODE } from "@atomis/protocol";
import {
	runtimeLimitRefusal,
	HIDDEN_PAUSE_MS,
	INACTIVE_PAUSE_MS,
	shouldPauseForIdle,
	useRuntimeSocket,
	WorkspaceGoneError,
} from "./useRuntimeSocket.js";

interface SentMessage {
	type?: string;
	path?: string;
	source?: string;
	baseRevision?: number;
	version?: number;
}

class FakeWebSocket {
	static instances: FakeWebSocket[] = [];
	static readonly OPEN = 1;
	static readonly CONNECTING = 0;
	readonly OPEN = 1;
	readyState = FakeWebSocket.CONNECTING;
	sent: string[] = [];
	listeners = new Map<string, ((event: object) => void)[]>();
	constructor(public url: string) {
		FakeWebSocket.instances.push(this);
	}
	addEventListener(name: string, handler: (event: object) => void): void {
		const bucket = this.listeners.get(name) ?? [];
		bucket.push(handler);
		this.listeners.set(name, bucket);
	}
	send(payload: string): void {
		this.sent.push(payload);
	}
	close(): void {
		this.readyState = 3;
	}
	opens(): void {
		this.readyState = FakeWebSocket.OPEN;
		for (const handler of this.listeners.get("open") ?? []) handler({});
	}
	disconnects(code = 1006): void {
		this.readyState = 3;
		for (const handler of this.listeners.get("close") ?? []) handler({ code });
	}
	receives(event: object): void {
		for (const handler of this.listeners.get("message") ?? []) handler({data: JSON.stringify(event)});
	}
}

afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals(); });

interface MountExtras {
	busyRef?: { current: boolean };
	onIdlePause?: (languages: Language[]) => void;
	lspClientsRef?: { current: Record<string, { dispose: () => void }> };
	handleRuntimeEvent?: (event: RuntimeServerEvent) => void;
	workspace?: string;
	setStatus?: (status: string) => void;
}

function mount(onSessionExpired?: (dirty: readonly string[]) => Promise<void>, extras: MountExtras = {}) {
	vi.stubGlobal("WebSocket", FakeWebSocket as never);
	FakeWebSocket.instances = [];
	const session = {
		sessionId: "s".repeat(32),
		authToken: "t",
		initialSource: "initial",
		...(extras.workspace ? { workspace: { id: extras.workspace, name: "W" } } : {}),
	} as never as CreateSessionResponse;
	const files = [{ path: "main.zig", uri: "u", source: "edited" }];
	const revisionRef = { current: undefined as number | undefined };
	const options = {
			session,
			handleRuntimeEvent: extras.handleRuntimeEvent ?? (() => {}),
			settingsRef: { current: { autoRun: true } as never },
			filesRef: { current: files as never },
			entryRef: { current: "main.zig" },
			versionRef: { current: 1 },
			revisionRef,
			lspClientsRef: (extras.lspClientsRef ?? { current: {} }) as never,
			setStatus: extras.setStatus ?? (() => {}),
			...(onSessionExpired ? { onSessionExpired } : {}),
			...(extras.busyRef ? { busyRef: extras.busyRef } : {}),
			...(extras.onIdlePause ? { onIdlePause: extras.onIdlePause } : {}),
	};
	const rendered = renderHook(() => useRuntimeSocket(options));
	return { rendered, options, revisionRef, socket: () => FakeWebSocket.instances.at(-1) };
}

const parsed = (socket: FakeWebSocket | undefined) =>
	(socket?.sent ?? []).map((raw) => JSON.parse(raw) as SentMessage);

describe("useRuntimeSocket", () => {
	test("interleaved offline A-B-A edits flush in increasing version order", () => {
		const { rendered, socket } = mount();
		act(() => {
			for (const [version, path, source] of [[3, "main.zig", "A1"], [4, "helper.zig", "B1"], [5, "main.zig", "A2"]])
				rendered.result.current.sendRuntime({ type: "document.update", version, path, source });
		});
		act(() => socket()?.opens());
		expect(parsed(socket()).filter(m => m.type === "document.update").map(m => [m.version, m.source])).toEqual([[4, "B1"], [5, "A2"]]);
	});

	test("coalescing never crosses a rename or delete/create boundary", () => {
		const { rendered, socket } = mount();
		act(() => {
			for (const message of [
				{ type: "document.update", version: 2, path: "helper.zig", source: "before rename" },
				{ type: "file.rename", version: 3, path: "helper.zig", newPath: "renamed.zig" },
				{ type: "file.create", version: 4, path: "helper.zig", source: "new file" },
				{ type: "document.update", version: 5, path: "helper.zig", source: "new text" },
			]) rendered.result.current.sendRuntime(message);
		});
		act(() => socket()?.opens());
		expect(parsed(socket()).filter(m => m.path === "helper.zig").map(m => m.version)).toEqual([2, 3, 4, 5]);
	});

	test("an expired session triggers recovery with unacknowledged edits", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		const recover = vi.fn().mockResolvedValue(undefined);
		const { rendered, socket } = mount(recover);
		act(() => socket()?.opens());
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 9, path: "helper.zig", source: "keep me"}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		// The open handler's push of the entry (version 2) was never saved either.
		expect(recover).toHaveBeenCalledWith(["main.zig", "helper.zig"]);
	});

	test("a refused edit is not unsaved work", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		const recover = vi.fn().mockResolvedValue(undefined);
		const { rendered, socket } = mount(recover);
		act(() => socket()?.opens());
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 9, path: "helper.zig", source: "stale"}));
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		act(() => socket()?.receives({type: "document.refused", documentVersion: 9}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenCalledWith([]);
	});

	test("a workspace session that expired replays its unsaved edits into the one that reopens it", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		const reopening = { run: (): void => {} };
		const recover = vi.fn(() => { reopening.run(); return Promise.resolve(); });
		const { rendered, options, socket } = mount(recover, { workspace: "w1" });
		reopening.run = () => {
			(options as { session: CreateSessionResponse }).session = {
				...options.session, sessionId: "n".repeat(32), workspace: { id: "w1", name: "W" },
			} as never as CreateSessionResponse;
			options.versionRef.current = 1;
			rendered.rerender();
		};
		act(() => socket()?.opens());
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 9, path: "helper.zig", source: "keep me", baseRevision: 4}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenCalledWith(["helper.zig"]);
		// Typed while the replacement opens: newer than the replay.
		// Version 4: two earlier keystrokes were coalesced away.
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 4, path: "helper.zig", source: "newer", baseRevision: 4}));
		act(() => socket()?.opens());
		const replayed = parsed(socket()).filter(m => m.type === "document.update");
		expect(replayed).toEqual([
			expect.objectContaining({ sessionId: "n".repeat(32), version: 2, path: "helper.zig", source: "keep me", baseRevision: 4 }),
			expect.objectContaining({ sessionId: "n".repeat(32), version: 3, path: "helper.zig", source: "newer" }),
		]);
		// The next run is asked at the server's current version.
		expect(options.versionRef.current).toBe(3);
	});

	test("acknowledged edits do not require a recovery copy", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		const recover = vi.fn().mockResolvedValue(undefined);
		const { socket } = mount(recover);
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenCalledWith([]);
	});

	test("every open asks for the dependency catalog, and installs wait out a reconnect", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 200}));
		const { rendered, socket } = mount(vi.fn().mockResolvedValue(undefined));
		act(() => socket()?.opens());
		expect(parsed(socket()).map(m => m.type)).toContain("deps.list");
		act(() => socket()?.disconnects());
		act(() => rendered.result.current.sendRuntime({type: "deps.add", name: "requests"}));
		// Refused here: the server would answer with no completion event.
		act(() => rendered.result.current.sendRuntime({type: "deps.add", name: "foo bar"}));
		act(() => rendered.result.current.sendRuntime({type: "deps.add", name: "flask"}));
		await act(() => vi.advanceTimersByTimeAsync(1000));
		act(() => socket()?.opens());
		const adds = () => parsed(socket()).filter(m => m.type === "deps.add").map(m => (m as {name?: string}).name);
		expect(parsed(socket()).map(m => m.type)).toContain("deps.list");
		// One at a time: the server refuses the next while one runs.
		expect(adds()).toEqual(["requests"]);
		act(() => socket()?.receives({type: "deps.state", state: "installing"}));
		expect(adds()).toEqual(["requests"]);
		act(() => socket()?.receives({type: "deps.state", state: "idle"}));
		expect(adds()).toEqual(["requests", "flask"]);
	});

	test("an edit too large to send stays unsaved without taking a version", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		let reopen = { run: (): void => {} };
		const recover = vi.fn(() => { reopen.run(); return Promise.resolve(); });
		const { rendered, options, socket } = mount(recover, { workspace: "w1" });
		reopen = { run: () => {
			(options as { session: CreateSessionResponse }).session = {
				...options.session, sessionId: "n".repeat(32), workspace: { id: "w1", name: "W" },
			} as never as CreateSessionResponse;
			options.versionRef.current = 1;
			rendered.rerender();
		} };
		act(() => socket()?.opens());
		const huge = "é".repeat(MAX_SOURCE_BYTES / 2 + 1);
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 9, path: "big.zig", source: huge}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenCalledWith(["big.zig"]);
		act(() => socket()?.opens());
		// Nothing sent for it, and the next run is asked at the server's version.
		expect(parsed(socket()).filter(m => m.type === "document.update")).toEqual([]);
		expect(options.versionRef.current).toBe(1);
		// Still unsaved: a second expiry recovers it again.
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenLastCalledWith(["big.zig"]);
	});

	test("a file shrunk while the replacement connects is saved, not left unsaved", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 404}));
		let reopen = { run: (): void => {} };
		const recover = vi.fn(() => { reopen.run(); return Promise.resolve(); });
		const { rendered, options, socket } = mount(recover, { workspace: "w1" });
		reopen = { run: () => {
			(options as { session: CreateSessionResponse }).session = {
				...options.session, sessionId: "n".repeat(32), workspace: { id: "w1", name: "W" },
			} as never as CreateSessionResponse;
			options.versionRef.current = 1;
			rendered.rerender();
		} };
		act(() => socket()?.opens());
		const huge = "é".repeat(MAX_SOURCE_BYTES / 2 + 1);
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 9, path: "big.zig", source: huge}));
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenCalledWith(["big.zig"]);
		// Shrunk before the new socket opens.
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 2, path: "big.zig", source: "small"}));
		act(() => socket()?.opens());
		expect(parsed(socket()).filter(m => m.type === "document.update")).toEqual([
			expect.objectContaining({ path: "big.zig", source: "small", version: 2 }),
		]);
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		// Saved: nothing is left to carry over a further expiry.
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).toHaveBeenLastCalledWith([]);
	});

	test("a catalog never replaces text the server does not have", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		(options.filesRef.current as { path: string; source: string }[]).push(
			{ path: "big.zig", source: "local big" }, { path: "clash.zig", source: "local clash" });
		act(() => socket()?.opens());
		const huge = "é".repeat(MAX_SOURCE_BYTES / 2 + 1);
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 5, path: "helper.zig", source: huge}));
		// Renamed: the record of the oversized text follows the file.
		act(() => rendered.result.current.sendRuntime({type: "file.rename", version: 6, path: "helper.zig", newPath: "big.zig"}));
		act(() => socket()?.receives({type: "document.saved", documentVersion: 6}));
		// Refused: never sent again, but still not the server's text.
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 7, path: "clash.zig", source: "local clash"}));
		act(() => socket()?.receives({type: "document.refused", documentVersion: 7}));
		act(() => socket()?.receives({type: "project.files", documentVersion: 7, files: [
			{ path: "big.zig", uri: "u", source: "" },
			{ path: "clash.zig", uri: "u", source: "theirs" },
			{ path: "new.zig", uri: "u", source: "added" },
		]}));
		const catalog = events.find(event => event.type === "project.files") as { files: { path: string; source: string }[] };
		expect(Object.fromEntries(catalog.files.map(file => [file.path, file.source]))).toEqual({
			// main.zig: the open pushed it, and nothing confirmed it yet.
			"main.zig": "edited", "big.zig": "local big", "clash.zig": "local clash", "new.zig": "added",
		});
	});

	test("a refused create is undone by the catalog it carries, edits of the phantom included", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		// Applied ahead of the answer, as useProjectFiles does, then typed in.
		(options.filesRef.current as { path: string; source: string }[]).push({ path: "lib", source: "typed" });
		act(() => {
			rendered.result.current.sendRuntime({type: "file.create", version: 3, path: "lib", source: ""});
			rendered.result.current.sendRuntime({type: "document.update", version: 4, path: "lib", source: "typed"});
		});
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "lib/a.zig", uri: "u", source: "a" }];
		act(() => {
			socket()?.receives({type: "server.error", recoverable: true, message: "lib is a folder"});
			socket()?.receives({type: "document.refused", documentVersion: 3, files: server});
			// The edit of the phantom is refused in its turn, after.
			socket()?.receives({type: "document.refused", documentVersion: 4});
		});
		const undo = events.find(event => event.type === "document.refused") as { files?: { path: string }[] } | undefined;
		// Pre-fix the edit of "lib" still counted as unsaved local work and
		// the phantom was kept in — or no catalog came at all.
		expect(undo?.files?.map(file => file.path)).toEqual(["main.zig", "lib/a.zig"]);
		// Nor is it held as conflicted text a later catalog must preserve.
		act(() => socket()?.receives({type: "project.files", documentVersion: 4, files: server}));
		const catalog = events.find(event => event.type === "project.files") as { files: { path: string }[] };
		expect(catalog.files.map(file => file.path)).toEqual(["main.zig", "lib/a.zig"]);
	});

	test("a refused rename goes back to its old name with the local text it carried", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		files.push({ path: "util.zig", uri: "file:///ws/src/util.zig", source: "mine" });
		// Typed before the rename, refused (a conflict): held, never resent.
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 3, path: "util.zig", source: "mine"}));
		act(() => socket()?.receives({type: "document.refused", documentVersion: 3}));
		// Renamed ahead of the answer, as useProjectFiles does, then typed in.
		files[1] = { path: "Main.zig", uri: "file:///ws/src/Main.zig", source: "mine, more" };
		act(() => {
			rendered.result.current.sendRuntime({type: "file.rename", version: 4, path: "util.zig", newPath: "Main.zig"});
			rendered.result.current.sendRuntime({type: "document.update", version: 5, path: "Main.zig", source: "mine, more"});
		});
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "util.zig", uri: "file:///ws/src/util.zig", source: "older" }];
		act(() => {
			socket()?.receives({type: "document.refused", documentVersion: 4, files: server});
			socket()?.receives({type: "document.refused", documentVersion: 5});
		});
		const undo = events.find(event => event.type === "document.refused") as { files?: { path: string; uri: string; source: string }[] } | undefined;
		// Pre-fix the held text was dropped with the phantom name, and the
		// server's older text came back under the old one.
		expect(undo?.files?.find(file => file.path === "util.zig")).toEqual({ path: "util.zig", uri: "file:///ws/src/util.zig", source: "mine, more" });
		expect(undo?.files?.some(file => file.path === "Main.zig")).toBe(false);
		// Still unsaved work afterwards: a later catalog does not replace it.
		files[1] = { path: "util.zig", uri: "file:///ws/src/util.zig", source: "mine, more" };
		act(() => socket()?.receives({type: "project.files", documentVersion: 5, files: server}));
		const catalog = events.find(event => event.type === "project.files") as { files: { path: string; source: string }[] };
		expect(catalog.files.find(file => file.path === "util.zig")?.source).toBe("mine, more");
	});

	test("a refused rename of a file deleted since brings back the server's file", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		// a.zig renamed to b.zig (a folder on disk), edited, then deleted —
		// all before the refusal arrives.
		files.push({ path: "b.zig", uri: "u", source: "typed" });
		act(() => {
			rendered.result.current.sendRuntime({type: "file.rename", version: 3, path: "a.zig", newPath: "b.zig"});
			rendered.result.current.sendRuntime({type: "document.update", version: 4, path: "b.zig", source: "typed"});
		});
		files.pop();
		act(() => rendered.result.current.sendRuntime({type: "file.delete", version: 5, path: "b.zig"}));
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "a.zig", uri: "u", source: "server a" }];
		act(() => {
			socket()?.receives({type: "document.refused", documentVersion: 3, files: server});
			socket()?.receives({type: "document.refused", documentVersion: 4});
			socket()?.receives({type: "document.refused", documentVersion: 5, files: server});
		});
		const undone = events.filter(event => event.type === "document.refused") as { files: { path: string }[] }[];
		// Pre-fix the edit was held as a.zig's with no file to show it, and
		// that hid the server's a.zig from this and every later catalog.
		for (const undo of undone) expect(undo.files.map(file => file.path)).toEqual(["main.zig", "a.zig"]);
		act(() => socket()?.receives({type: "project.files", documentVersion: 5, files: server}));
		const catalog = events.find(event => event.type === "project.files") as { files: { path: string }[] };
		expect(catalog.files.map(file => file.path)).toEqual(["main.zig", "a.zig"]);
	});

	test("a refused rename leaves alone the file that took its new name since", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		// a.zig renamed to b.zig, then b.zig deleted, and another b.zig
		// created and typed into — all before the rename's answer.
		files.push({ path: "b.zig", uri: "u", source: "a's text" });
		act(() => rendered.result.current.sendRuntime({type: "file.rename", version: 3, path: "a.zig", newPath: "b.zig"}));
		files.pop();
		act(() => rendered.result.current.sendRuntime({type: "file.delete", version: 4, path: "b.zig"}));
		files.push({ path: "b.zig", uri: "file:///b.zig", source: "another file" });
		act(() => {
			rendered.result.current.sendRuntime({type: "file.create", version: 5, path: "b.zig", source: ""});
			rendered.result.current.sendRuntime({type: "document.update", version: 6, path: "b.zig", source: "another file"});
		});
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "a.zig", uri: "file:///a.zig", source: "server a" }];
		act(() => socket()?.receives({type: "document.refused", documentVersion: 3, files: server}));
		const undo = events.find(event => event.type === "document.refused") as { files: { path: string; source: string }[] };
		// Pre-fix the new b.zig's text was moved to a.zig, and b.zig was gone.
		expect(undo.files.map(file => [file.path, file.source])).toEqual([
			["main.zig", "edited"], ["a.zig", "server a"], ["b.zig", "another file"],
		]);
		// Its delete is refused in turn; the new file is still unsaved work,
		// and its create and edit go through.
		act(() => socket()?.receives({type: "document.refused", documentVersion: 4, files: server}));
		const again = events.findLast(event => event.type === "document.refused") as { files: { path: string; source: string }[] };
		expect(again.files.map(file => [file.path, file.source])).toEqual([
			["main.zig", "edited"], ["a.zig", "server a"], ["b.zig", "another file"],
		]);
		act(() => socket()?.receives({type: "project.files", documentVersion: 5, files: [...server, { path: "b.zig", uri: "file:///b.zig", source: "" }]}));
		const catalog = events.findLast(event => event.type === "project.files") as { files: { path: string; source: string }[] };
		expect(catalog.files.find(file => file.path === "b.zig")?.source).toBe("another file");
	});

	test("renames built on a refused one are undone with it, to the server's name", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		// a.zig → b.zig → c.zig, then typed in; b.zig is a folder on disk.
		files.push({ path: "c.zig", uri: "u", source: "latest" });
		act(() => {
			rendered.result.current.sendRuntime({type: "file.rename", version: 3, path: "a.zig", newPath: "b.zig"});
			rendered.result.current.sendRuntime({type: "file.rename", version: 4, path: "b.zig", newPath: "c.zig"});
			rendered.result.current.sendRuntime({type: "document.update", version: 5, path: "c.zig", source: "latest"});
		});
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "a.zig", uri: "file:///a.zig", source: "older" }];
		act(() => {
			socket()?.receives({type: "document.refused", documentVersion: 3, files: server});
			socket()?.receives({type: "document.refused", documentVersion: 4, files: server});
			socket()?.receives({type: "document.refused", documentVersion: 5});
		});
		const undone = events.filter(event => event.type === "document.refused") as { files: { path: string; source: string }[] }[];
		// One undo, for the whole chain: pre-fix the second put c.zig back
		// as b.zig, a phantom beside the server's a.zig.
		expect(undone).toHaveLength(1);
		expect(undone[0]?.files.map(file => [file.path, file.source])).toEqual([["main.zig", "edited"], ["a.zig", "latest"]]);
	});

	test("undoing a refused create keeps local work on files it never touched", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		// A peer deleted kept.zig; the oversized edit made here is still only
		// in this editor, held as unsaved work.
		const huge = "é".repeat(MAX_SOURCE_BYTES / 2 + 1);
		files.push({ path: "kept.zig", uri: "u", source: huge });
		act(() => rendered.result.current.sendRuntime({type: "document.update", version: 3, path: "kept.zig", source: huge}));
		files.push({ path: "lib", uri: "u", source: "" });
		act(() => rendered.result.current.sendRuntime({type: "file.create", version: 3, path: "lib", source: ""}));
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "lib/a.zig", uri: "u", source: "a" }];
		act(() => socket()?.receives({type: "document.refused", documentVersion: 3, files: server}));
		const undo = events.find(event => event.type === "document.refused") as { files: { path: string }[] };
		// Pre-fix the undo kept only local files a pending operation creates.
		expect(undo.files.map(file => file.path)).toEqual(["main.zig", "lib/a.zig", "kept.zig"]);
	});

	test("a create refused after a rename it collides with leaves the restored work alone", () => {
		const events: RuntimeServerEvent[] = [];
		const { rendered, options, socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({type: "document.saved", documentVersion: 2}));
		const files = options.filesRef.current as { path: string; uri: string; source: string }[];
		// a.zig renamed to b.zig (a folder on disk), a new a.zig created,
		// then an oversized edit of b.zig — before any answer.
		const huge = "é".repeat(MAX_SOURCE_BYTES / 2 + 1);
		files.push({ path: "b.zig", uri: "u", source: huge }, { path: "a.zig", uri: "file:///a.zig", source: "" });
		act(() => {
			rendered.result.current.sendRuntime({type: "file.rename", version: 3, path: "a.zig", newPath: "b.zig"});
			rendered.result.current.sendRuntime({type: "file.create", version: 4, path: "a.zig", source: ""});
			rendered.result.current.sendRuntime({type: "document.update", version: 5, path: "b.zig", source: huge});
		});
		const server = [{ path: "main.zig", uri: "u", source: "edited" }, { path: "a.zig", uri: "file:///a.zig", source: "older" }];
		act(() => {
			socket()?.receives({type: "document.refused", documentVersion: 3, files: server});
			socket()?.receives({type: "document.refused", documentVersion: 4, files: server});
		});
		const undone = events.filter(event => event.type === "document.refused") as { files: { path: string; source: string }[] }[];
		// Pre-fix the create's undo cleared the held edit and a.zig came back
		// with the server's older text.
		expect(undone.at(-1)?.files.map(file => [file.path, file.source.length])).toEqual([["main.zig", 6], ["a.zig", huge.length]]);
		act(() => socket()?.receives({type: "project.files", documentVersion: 5, files: server}));
		files.splice(1, 2, { path: "a.zig", uri: "file:///a.zig", source: huge });
		act(() => socket()?.receives({type: "project.files", documentVersion: 5, files: server}));
		const catalog = events.findLast(event => event.type === "project.files") as { files: { path: string; source: string }[] };
		expect(catalog.files.find(file => file.path === "a.zig")?.source).toBe(huge);
	});

	test("a network failure retries instead of treating the session as expired", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockRejectedValue(new Error("offline")));
		const recover = vi.fn().mockResolvedValue(undefined);
		const { socket } = mount(recover);
		act(() => socket()?.opens());
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(recover).not.toHaveBeenCalled();
		expect(FakeWebSocket.instances).toHaveLength(2);
	});
	test("every socket names its tab, the same one across reconnects", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({status: 200}));
		const { socket } = mount(vi.fn().mockResolvedValue(undefined));
		act(() => socket()?.opens());
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(1000));
		const tabs = FakeWebSocket.instances.map(instance => new URL(instance.url).searchParams.get("tab"));
		expect(tabs).toHaveLength(2);
		// Pre-fix no tab was named, and the server could not tell a tab
		// that was replaced coming back from the same tab reconnecting.
		expect(tabs[0]).toMatch(/^[0-9a-f]{24}$/);
		expect(tabs[1]).toBe(tabs[0]);
		cleanup();
		const other = mount();
		expect(new URL(other.socket()?.url ?? "").searchParams.get("tab")).not.toBe(tabs[0]);
	});

	test("a socket a newer connection replaced does not reconnect to take the session back", async () => {
		vi.useFakeTimers();
		const fetch = vi.fn();
		vi.stubGlobal("fetch", fetch);
		const setStatus = vi.fn();
		const handleRuntimeEvent = vi.fn();
		const { socket, options } = mount(vi.fn().mockResolvedValue(undefined), { setStatus, handleRuntimeEvent });
		options.versionRef.current = 7;
		act(() => socket()?.opens());
		act(() => socket()?.disconnects(RUNTIME_REPLACED_CLOSE_CODE));
		// Its run was stopped with it: the tab must not go on showing it.
		expect(handleRuntimeEvent).toHaveBeenCalledWith({ type: "run.state", documentVersion: options.versionRef.current, state: "cancelled" });
		await act(() => vi.advanceTimersByTimeAsync(60_000));
		expect(FakeWebSocket.instances).toHaveLength(1);
		expect(fetch).not.toHaveBeenCalled();
		expect(setStatus).toHaveBeenLastCalledWith(expect.stringContaining("reload"));
	});

	test("a socket closed for its workspace's deletion waits for the outcome: stays down once it is gone", async () => {
		vi.useFakeTimers();
		// Still stopping the workspace's sessions: this one is alive. Then
		// it is gone, and so is the workspace.
		const fetch = vi.fn().mockResolvedValueOnce({ status: 200 }).mockResolvedValue({ status: 404 });
		vi.stubGlobal("fetch", fetch);
		const setStatus = vi.fn();
		const handleRuntimeEvent = vi.fn();
		const recover = vi.fn().mockRejectedValue(new WorkspaceGoneError());
		const { socket, options } = mount(recover, { setStatus, handleRuntimeEvent });
		options.versionRef.current = 3;
		act(() => socket()?.opens());
		act(() => socket()?.disconnects(WORKSPACE_DELETING_CLOSE_CODE));
		// Not the end yet: the deletion may fail.
		expect(setStatus).toHaveBeenLastCalledWith(expect.stringContaining("being deleted"));
		// But its run was stopped with the socket, and nothing will say so.
		expect(handleRuntimeEvent).toHaveBeenCalledWith({ type: "run.state", documentVersion: options.versionRef.current, state: "cancelled" });
		await act(() => vi.advanceTimersByTimeAsync(1000));
		expect(FakeWebSocket.instances).toHaveLength(2);
		act(() => socket()?.disconnects(WORKSPACE_DELETING_CLOSE_CODE));
		await act(() => vi.advanceTimersByTimeAsync(2000));
		// Pre-fix a recovery refused as gone was retried forever, saying
		// "Recovery pending".
		expect(recover).toHaveBeenCalledTimes(1);
		expect(handleRuntimeEvent).toHaveBeenCalledWith({ type: "run.state", documentVersion: options.versionRef.current, state: "cancelled" });
		expect(setStatus).toHaveBeenLastCalledWith("This workspace was deleted — open another one to go on");
		await act(() => vi.advanceTimersByTimeAsync(60_000));
		expect(FakeWebSocket.instances).toHaveLength(2);
		expect(recover).toHaveBeenCalledTimes(1);
	});

	test("a socket closed for a deletion that failed gets its session back", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 404 }));
		const recover = vi.fn().mockResolvedValue(undefined);
		const setStatus = vi.fn();
		const { socket } = mount(recover, { setStatus, workspace: "w" });
		act(() => socket()?.opens());
		act(() => socket()?.disconnects(WORKSPACE_DELETING_CLOSE_CODE));
		await act(() => vi.advanceTimersByTimeAsync(1000));
		// Pre-fix the 4410 it was sent left it down for good, though the
		// workspace was still there.
		expect(recover).toHaveBeenCalledTimes(1);
		expect(setStatus).not.toHaveBeenCalledWith(expect.stringContaining("was deleted"));
	});

	test("a tab paused while its workspace was deleted says so when it wakes", async () => {
		vi.useFakeTimers();
		vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 404 }));
		const setStatus = vi.fn();
		const recover = vi.fn().mockRejectedValue(new WorkspaceGoneError());
		const { socket } = mount(recover, { setStatus, workspace: "w" });
		act(() => socket()?.opens());
		hide(true);
		await act(() => vi.advanceTimersByTimeAsync(HIDDEN_PAUSE_MS + 30_000));
		act(() => hide(false));
		// The session went with the workspace: the server refuses the socket.
		expect(FakeWebSocket.instances).toHaveLength(2);
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(2000));
		expect(recover).toHaveBeenCalledTimes(1);
		// Pre-fix: "Recovery pending: …", retried forever.
		expect(setStatus).toHaveBeenLastCalledWith("This workspace was deleted — open another one to go on");
		await act(() => vi.advanceTimersByTimeAsync(60_000));
		expect(FakeWebSocket.instances).toHaveLength(2);
	});

	test("a replaced socket stays down through an idle pause and the wake after it", async () => {
		vi.useFakeTimers();
		const { rendered, options, socket } = mount();
		act(() => socket()?.opens());
		act(() => socket()?.disconnects(RUNTIME_REPLACED_CLOSE_CODE));
		hide(true);
		await act(() => vi.advanceTimersByTimeAsync(HIDDEN_PAUSE_MS + 30_000));
		act(() => hide(false));
		await act(() => vi.advanceTimersByTimeAsync(60_000));
		// Nor does a re-render that re-runs the connection effect.
		act(() => rendered.rerender());
		expect(FakeWebSocket.instances).toHaveLength(1);
		// A different session is a fresh start.
		act(() => {
			(options as { session: CreateSessionResponse }).session = {
				...options.session, sessionId: "n".repeat(32),
			} as never as CreateSessionResponse;
			rendered.rerender();
		});
		expect(FakeWebSocket.instances).toHaveLength(2);
	});

	test("messages sent while connecting queue and flush on open, in order", () => {
		const { rendered, socket } = mount();
		act(() => {
			rendered.result.current.sendRuntime({
				type: "file.create",
				sessionId: "x",
				version: 2,
				path: "utils.zig",
				source: "a",
			});
			rendered.result.current.sendRuntime({
				type: "document.update",
				sessionId: "x",
				version: 3,
				path: "utils.zig",
				source: "b",
			});
		});
		expect(socket()?.sent ?? []).toHaveLength(0);
		act(() => socket()?.opens());
		const messages = parsed(socket());
		const kinds = messages.map((message) => message.type);
		// settings first, then the offline work in the order it happened.
		expect(kinds.indexOf("file.create")).toBeGreaterThan(
			kinds.indexOf("settings.update"),
		);
		expect(kinds.indexOf("document.update")).toBeGreaterThan(
			kinds.indexOf("file.create"),
		);
	});

	test("offline edits to one file coalesce to the newest", () => {
		const { rendered, socket } = mount();
		act(() => {
			for (const source of ["v1", "v2", "v3"])
				rendered.result.current.sendRuntime({
					type: "document.update",
					sessionId: "x",
					version: 5,
					path: "utils.zig",
					source,
				});
		});
		act(() => socket()?.opens());
		const updates = parsed(socket()).filter(
			(message) => message.type === "document.update" && message.path === "utils.zig",
		);
		expect(updates).toHaveLength(1);
		expect(updates[0]?.source).toBe("v3");
	});

	test("moments do not replay: run and cancel are dropped while away", () => {
		const { rendered, socket } = mount();
		act(() => {
			rendered.result.current.sendRuntime({ type: "run.request", version: 1 });
			rendered.result.current.sendRuntime({ type: "run.cancel" });
		});
		act(() => socket()?.opens());
		const kinds = parsed(socket()).map((message) => message.type);
		expect(kinds).not.toContain("run.request");
		expect(kinds).not.toContain("run.cancel");
	});

	test("the entry push carries the shared-workspace base revision", () => {
		const { rendered, revisionRef, socket } = mount();
		revisionRef.current = 17;
		expect(rendered.result.current).toBeDefined();
		act(() => socket()?.opens());
		const update = parsed(socket()).find(
			(message) => message.type === "document.update",
		);
		// Without it the server skips the conflict check entirely and the
		// reconnect overwrites whatever a peer wrote in the meantime.
		expect(update?.baseRevision).toBe(17);
	});

	test("an oversized source is refused instead of poisoning the socket", () => {
		const { rendered, socket } = mount();
		act(() => socket()?.opens());
		const before = socket()?.sent.length ?? 0;
		act(() => {
			rendered.result.current.sendRuntime({
				type: "document.update",
				sessionId: "x",
				version: 9,
				path: "main.zig",
				source: "x".repeat(1024 * 1024 + 1),
			});
		});
		expect(socket()?.sent.length).toBe(before);
	});

	test("a dropped socket marks the language clients it closed for restart", () => {
		vi.useFakeTimers();
		const dispose = vi.fn();
		const onIdlePause = vi.fn();
		const lspClientsRef = { current: { py: { dispose }, c: { dispose } } };
		const { socket } = mount(undefined, { onIdlePause, lspClientsRef });
		act(() => socket()?.opens());
		// A screen lock or a network blip: not an idle pause, but the
		// clients go all the same, and dispose() fires no onClose of theirs.
		act(() => socket()?.disconnects());
		expect(dispose).toHaveBeenCalledTimes(2);
		// The servers live on: what they said still holds until the
		// replacement clients publish over it.
		expect(dispose).toHaveBeenCalledWith({ keepDiagnostics: true });
		expect(onIdlePause).toHaveBeenCalledWith(["py", "c"]);
		expect(lspClientsRef.current).toEqual({});
	});

	test("a tab hidden for a while lets go of its socket, without a retry", async () => {
		vi.useFakeTimers();
		const dispose = vi.fn();
		const onIdlePause = vi.fn();
		const lspClientsRef = { current: { py: { dispose } } };
		const { socket } = mount(undefined, { onIdlePause, lspClientsRef });
		act(() => socket()?.opens());
		hide(true);
		await act(() => vi.advanceTimersByTimeAsync(HIDDEN_PAUSE_MS + 30_000));
		expect(socket()?.readyState).toBe(3);
		expect(dispose).toHaveBeenCalledWith({ keepDiagnostics: true });
		expect(onIdlePause).toHaveBeenCalledWith(["py"]);
		expect(lspClientsRef.current).toEqual({});
		// Its close is not a crash: no reconnect, however long it waits.
		act(() => socket()?.disconnects());
		await act(() => vi.advanceTimersByTimeAsync(60_000));
		expect(FakeWebSocket.instances).toHaveLength(1);
		hide(false);
	});

	test.each(["42", ""])("a reconnect sends only the latest Input %j", async (text) => {
		vi.useFakeTimers();
		const { rendered, socket } = mount();
		act(() => socket()?.opens());
		act(() => {
			socket()?.disconnects();
			rendered.result.current.sendRuntime({ type: "input.update", text: "old" });
			rendered.result.current.sendRuntime({ type: "input.update", text });
		});
		await act(() => vi.advanceTimersByTimeAsync(1000));
		act(() => socket()?.opens());
		expect(parsed(socket()).filter(m => m.type === "input.update"))
			.toEqual([expect.objectContaining({ text })]);
	});

	test("coming back reattaches, pushes the screen and sends the run that woke it", async () => {
		vi.useFakeTimers();
		const { rendered, socket } = mount();
		act(() => socket()?.opens());
		hide(true);
		await act(() => vi.advanceTimersByTimeAsync(HIDDEN_PAUSE_MS + 30_000));
		act(() => {
			hide(false);
			rendered.result.current.sendRuntime({ type: "input.update", text: "42" });
			rendered.result.current.sendRuntime({ type: "deps.add", name: "requests" });
			rendered.result.current.sendRuntime({ type: "run.request", version: 2 });
		});
		expect(FakeWebSocket.instances).toHaveLength(2);
		act(() => socket()?.opens());
		const sent = parsed(socket()) as (SentMessage & { text?: string })[];
		const kinds = sent.map((message) => message.type);
		expect(kinds.slice(-3)).toEqual(["input.update", "deps.add", "run.request"]);
		expect(sent.at(-3)?.text).toBe("42");
		// The run is of the version the reattach pushed, or the server refuses it.
		const pushed = sent.findLast((message) => message.type === "document.update");
		expect(pushed?.version).toBeGreaterThan(2);
		expect(sent.at(-1)?.version).toBe(pushed?.version);
	});

	test("a dropped socket ends the install it was running", () => {
		vi.useFakeTimers();
		const events: RuntimeServerEvent[] = [];
		const { socket } = mount(undefined, { handleRuntimeEvent: (event) => events.push(event) });
		act(() => socket()?.opens());
		act(() => socket()?.receives({ type: "deps.state", state: "installing", name: "requests" }));
		act(() => socket()?.disconnects());
		// The server cancelled it; a stale "installing" would hold the tab awake.
		expect(events.at(-1)).toEqual({ type: "deps.state", state: "idle" });
	});

	test("a run in flight holds an idle tab open", async () => {
		vi.useFakeTimers();
		const busyRef = { current: true };
		const { socket } = mount(undefined, { busyRef });
		act(() => socket()?.opens());
		hide(true);
		await act(() => vi.advanceTimersByTimeAsync(HIDDEN_PAUSE_MS + 60_000));
		expect(socket()?.readyState).toBe(1);
		busyRef.current = false;
		await act(() => vi.advanceTimersByTimeAsync(30_000));
		expect(socket()?.readyState).toBe(3);
		hide(false);
	});
});

const update = (source: string) => ({ type: "document.update", version: 2, path: "main.zig", source });

describe("runtimeLimitRefusal", () => {
	test("measures the escaped JSON frame, not just the source", () => {
		// 600 KiB of control characters: inside the 1 MiB source limit, but
		// each one is six bytes once escaped (\u0001), far past the frame.
		const source = "\u0001".repeat(600 * 1024);
		expect(new TextEncoder().encode(source).length).toBeLessThan(MAX_SOURCE_BYTES);
		expect(JSON.stringify(update(source)).length).toBeGreaterThan(MAX_RUNTIME_MESSAGE_BYTES);
		expect(runtimeLimitRefusal(update(source))).toMatch(/^File too large to send/);
	});

	test("still refuses a source past 1 MiB", () => {
		expect(runtimeLimitRefusal(update("é".repeat(MAX_SOURCE_BYTES / 2 + 1)))).toMatch(/^File exceeds 1 MiB/);
	});

	test("lets ordinary and large-but-fitting files through", () => {
		expect(runtimeLimitRefusal(update("const x = 1;\n"))).toBeUndefined();
		expect(runtimeLimitRefusal(update("a".repeat(MAX_SOURCE_BYTES - 1024)))).toBeUndefined();
	});

	test("an oversized edit is never sent", () => {
		const { rendered, socket } = mount();
		act(() => socket()?.opens());
		act(() => rendered.result.current.sendRuntime(update("\u0001".repeat(600 * 1024))));
		expect(parsed(socket()).filter(m => (m.source?.length ?? 0) > 1024)).toEqual([]);
	});
});

describe("shouldPauseForIdle", () => {
	const base = { now: 10_000_000, hiddenSince: undefined, lastInput: 10_000_000, busy: false };
	test("hidden long enough pauses; hidden briefly does not", () => {
		expect(shouldPauseForIdle({ ...base, hiddenSince: base.now - HIDDEN_PAUSE_MS })).toBe(true);
		expect(shouldPauseForIdle({ ...base, hiddenSince: base.now - HIDDEN_PAUSE_MS + 1 })).toBe(false);
	});
	test("visible but untouched for long pauses", () => {
		expect(shouldPauseForIdle({ ...base, lastInput: base.now - INACTIVE_PAUSE_MS })).toBe(true);
		expect(shouldPauseForIdle({ ...base, lastInput: base.now - INACTIVE_PAUSE_MS + 1 })).toBe(false);
	});
	test("never while busy", () => {
		expect(shouldPauseForIdle({ ...base, busy: true, hiddenSince: 0, lastInput: 0 })).toBe(false);
	});
});

/** Flips the page's visibility the way a browser does: state, then event. */
function hide(hidden: boolean): void {
	Object.defineProperty(document, "visibilityState", { configurable: true, get: () => (hidden ? "hidden" : "visible") });
	document.dispatchEvent(new Event("visibilitychange"));
}

