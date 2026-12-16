// @vitest-environment jsdom
// The LSP client against a dead or slow server: a request must never hang
// forever (its promise resolved every later request into a pile-up), a
// closing socket must answer every pending caller, and no document
// notification may reach the server before the initialize handshake is done.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type * as Monaco from "monaco-editor";
import { LSP_IDLE_CLOSE_CODE, LspClient } from "./LspClient.js";

class FakeWebSocket {
	static instances: FakeWebSocket[] = [];
	static readonly OPEN = 1;
	static readonly CONNECTING = 0;
	readyState = FakeWebSocket.CONNECTING;
	sent: string[] = [];
	listeners = new Map<
		string,
		((event: { data?: string; code?: number }) => void)[]
	>();
	constructor(public url: string) {
		FakeWebSocket.instances.push(this);
	}
	addEventListener(
		name: string,
		handler: (event: { data?: string; code?: number }) => void,
	): void {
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
	receives(message: object): void {
		for (const handler of this.listeners.get("message") ?? [])
			handler({ data: JSON.stringify(message) });
	}
	/** The server-side close: readyState drops and the close event fires. */
	drops(code = 1006): void {
		this.readyState = 3;
		for (const handler of this.listeners.get("close") ?? []) handler({ code });
	}
}

/** The one hover provider shape these tests drive. */
interface CapturedHoverProvider {
	provideHover: (
		model: Monaco.editor.ITextModel,
		at: { lineNumber: number; column: number },
	) => Promise<{ contents: { value: string }[] } | null>;
}

const hoverProviders: CapturedHoverProvider[] = [];
/** The language selector each hover provider was registered for. */
const hoverSelectors: (string | readonly string[])[] = [];
/** Provider disposals, and the markers set, since the test began. */
const registry = {
	disposals: 0,
	markers: [] as { uri: string; owner: string; count: number }[],
	models: new Map<string, Monaco.editor.ITextModel>(),
};
const disposable = {
	dispose: (): void => {
		registry.disposals += 1;
	},
};
const fakeMonaco = {
	languages: {
		registerCompletionItemProvider: () => disposable,
		registerHoverProvider: (
			selector: string | readonly string[],
			provider: CapturedHoverProvider,
		) => {
			hoverProviders.push(provider);
			hoverSelectors.push(selector);
			return disposable;
		},
		registerDefinitionProvider: () => disposable,
		registerReferenceProvider: () => disposable,
		registerDocumentFormattingEditProvider: () => disposable,
		registerDocumentSemanticTokensProvider: () => disposable,
		registerInlayHintsProvider: () => disposable,
		registerCodeActionProvider: () => disposable,
	},
	editor: {
		getModel: (uri: { toString: () => string }) =>
			registry.models.get(uri.toString()) ?? null,
		setModelMarkers: (
			model: Monaco.editor.ITextModel,
			owner: string,
			markers: object[],
		) => {
			registry.markers.push({
				uri: model.uri.toString(),
				owner,
				count: markers.length,
			});
		},
	},
	Uri: { parse: (value: string) => ({ toString: () => value }) },
	MarkerSeverity: { Error: 8, Warning: 4, Info: 2, Hint: 1 },
} as object as typeof Monaco;

function fakeModel(
	uri: string,
	text: string,
	languageId = "zig",
): Monaco.editor.ITextModel {
	return {
		uri: { toString: () => uri },
		getValue: () => text,
		getLanguageId: () => languageId,
	} as object as Monaco.editor.ITextModel;
}

/** Lets the async initialize continuation run to completion. */
async function settle(): Promise<void> {
	await Promise.resolve();
	await Promise.resolve();
	await Promise.resolve();
}

const sentMessages = (
	socket: FakeWebSocket,
): { id?: number; method?: string; params?: { textDocument?: { uri?: string; version?: number; text?: string } } }[] =>
	socket.sent.map(
		(raw) =>
			JSON.parse(raw) as {
				id?: number;
				method?: string;
				params?: {
					textDocument?: { uri?: string; version?: number; text?: string };
				};
			},
	);

function connectClient(
	languageIds: string | readonly string[] = "zig",
	model = fakeModel("file:///ws/src/main.zig", "const x = 1;"),
	diagnosed?: Set<string>,
) {
	const statuses: string[] = [];
	/** Every publish the owner heard, in order. */
	const published: { uri: string; count: number }[] = [];
	const client = new LspClient(
		fakeMonaco,
		model,
		"file:///ws/src",
		() => undefined,
		(uri, items) => published.push({ uri, count: items.length }),
		(status) => statuses.push(status),
		languageIds,
		"zls",
		diagnosed,
	);
	client.connect("ws://fake/lsp", 1);
	const socket = FakeWebSocket.instances.at(-1)!;
	const completeHandshake = async (capabilities?: object): Promise<void> => {
		const initialize = sentMessages(socket).findLast(
			(message) => message.method === "initialize",
		);
		socket.receives({
			jsonrpc: "2.0",
			id: initialize?.id,
			result: { capabilities: capabilities ?? { hoverProvider: true } },
		});
		await settle();
	};
	return { client, model, socket, statuses, published, completeHandshake };
}

const hover = (): Promise<{ contents: { value: string }[] } | null> =>
	hoverProviders.at(-1)!.provideHover(
		fakeModel("file:///ws/src/main.zig", ""),
		{ lineNumber: 1, column: 1 },
	);

beforeEach(() => {
	vi.stubGlobal("WebSocket", FakeWebSocket as object as typeof WebSocket);
	FakeWebSocket.instances = [];
	hoverProviders.length = 0;
	hoverSelectors.length = 0;
	registry.disposals = 0;
	registry.markers = [];
	registry.models.clear();
});

afterEach(() => {
	vi.useRealTimers();
	vi.unstubAllGlobals();
});

describe("LspClient", () => {
	it("reinitializes after a restart and reopens only live models", async () => {
		const { client, socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();
		const extra = fakeModel("file:///ws/src/util.zig", "updated");
		client.open(extra, 2);
		const pending = hover();
		const before = sentMessages(socket).length;
		socket.receives({ jsonrpc: "2.0", method: "atomis/lspRestarted", params: {} });
		await expect(pending).resolves.toBeNull();
		client.close("file:///ws/src/main.zig");
		client.change(extra, 3, "updated");
		expect(sentMessages(socket).slice(before).map(m => m.method)).toEqual(["initialize"]);
		await completeHandshake();
		const messages = sentMessages(socket).slice(before);
		expect(messages.map(m => m.method)).toEqual(["initialize", "initialized", "textDocument/didOpen"]);
		expect(messages[2]?.params?.textDocument).toMatchObject({ uri: extra.uri.toString(), text: "updated", version: 3 });
		client.dispose();
	});

	it("no document notification precedes the initialize handshake", async () => {
		const { client, socket, completeHandshake } = connectClient();
		socket.opens();
		const extra = fakeModel("file:///ws/src/util.zig", "the latest text");
		// An edit arriving between the socket opening and initialize
		// completing: the server has seen no didOpen yet, so a didChange
		// now would describe a document it never opened.
		client.change(extra, 2, "the latest text");
		const preHandshake = sentMessages(socket).map((message) => message.method);
		expect(preHandshake).toEqual(["initialize"]);

		await completeHandshake();
		const methods = sentMessages(socket).map((message) => message.method);
		expect(methods).not.toContain("textDocument/didChange");
		const opens = sentMessages(socket).filter(
			(message) => message.method === "textDocument/didOpen",
		);
		// Both documents opened, and the queued one carries its latest text.
		expect(opens.map((message) => message.params?.textDocument?.uri)).toEqual([
			"file:///ws/src/main.zig",
			"file:///ws/src/util.zig",
		]);
		expect(opens[1]?.params?.textDocument?.text).toBe("the latest text");

		// After the handshake, changes flow as didChange with growing versions.
		client.change(extra, 3, "v3");
		client.change(extra, 3, "v3 again");
		const changes = sentMessages(socket).filter(
			(message) => message.method === "textDocument/didChange",
		);
		expect(changes).toHaveLength(2);
		const versions = changes.map(
			(message) => message.params?.textDocument?.version ?? 0,
		);
		expect(versions[1]).toBeGreaterThan(versions[0]!);
	});

	it("opens each document as its own language and serves every one", async () => {
		const { client, socket, completeHandshake } = connectClient(
			["typescript", "javascript"],
			fakeModel("file:///ws/src/main.ts", "export {};", "typescript"),
		);
		socket.opens();
		await completeHandshake();
		client.open(fakeModel("file:///ws/src/util.js", "export const a = 1;", "javascript"), 2);
		const opens = sentMessages(socket)
			.filter((message) => message.method === "textDocument/didOpen")
			.map(
				(message) =>
					(message.params?.textDocument as { languageId?: string } | undefined)
						?.languageId,
			);
		// A `.js` file sent as "typescript" is type-checked as TypeScript.
		expect(opens).toEqual(["typescript", "javascript"]);
		// And `.js` models get hover, completion and the rest as well.
		expect(hoverSelectors).toEqual([["typescript", "javascript"]]);
	});

	it("a request nobody answers resolves null after the timeout", async () => {
		vi.useFakeTimers();
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();

		const pendingHover = hover();
		const sentBefore = socket.sent.length;
		await vi.advanceTimersByTimeAsync(15_000);
		await expect(pendingHover).resolves.toBeNull();
		// And the slot is free again: the next request goes on the wire.
		void hover();
		expect(socket.sent.length).toBe(sentBefore + 1);
	});

	it("a socket closing mid-request answers every pending caller", async () => {
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();

		const pendingHover = hover();
		socket.drops();
		await expect(pendingHover).resolves.toBeNull();

		// Dead client: later requests short-circuit without touching the wire.
		const sentBefore = socket.sent.length;
		await expect(hover()).resolves.toBeNull();
		expect(socket.sent.length).toBe(sentBefore);
	});

	it("notifies its owner exactly once when the socket closes", async () => {
		const { client, socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();
		let closures = 0;
		client.onClose = () => {
			closures += 1;
		};
		socket.drops();
		socket.drops();
		expect(closures).toBe(1);
	});

	it("tells an idle stop from a lost connection", async () => {
		const idle = connectClient();
		idle.socket.opens();
		await idle.completeHandshake();
		idle.socket.drops(LSP_IDLE_CLOSE_CODE);
		expect(idle.client.pausedForIdle).toBe(true);

		const lost = connectClient();
		lost.socket.opens();
		await lost.completeHandshake();
		lost.socket.drops();
		expect(lost.client.pausedForIdle).toBe(false);
	});

	it("dispose does not re-notify the owner through onClose", async () => {
		const { client, socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();
		let closures = 0;
		client.onClose = () => {
			closures += 1;
		};
		client.dispose();
		// A real socket fires its close event after dispose closed it.
		socket.drops();
		expect(closures).toBe(0);
	});

	it("a server that goes takes its providers and its diagnostics along", async () => {
		const { model, socket, published, completeHandshake } = connectClient();
		registry.models.set("file:///ws/src/main.zig", model);
		socket.opens();
		await completeHandshake();
		socket.receives({
			jsonrpc: "2.0",
			method: "textDocument/publishDiagnostics",
			params: {
				uri: "file:///ws/src/main.zig",
				diagnostics: [
					{
						range: {
							start: { line: 0, character: 0 },
							end: { line: 0, character: 1 },
						},
						message: "unused",
					},
				],
			},
		});
		expect(registry.markers.at(-1)?.count).toBe(1);
		socket.drops(1011);
		// The hover provider leaves Monaco's global registry...
		expect(registry.disposals).toBe(1);
		// ...and the crashed server's diagnostics leave the editor and the
		// problems list.
		expect(registry.markers.at(-1)).toEqual({
			uri: "file:///ws/src/main.zig",
			owner: "zls",
			count: 0,
		});
		expect(published.at(-1)).toEqual({ uri: "file:///ws/src/main.zig", count: 0 });
	});

	it("an idle stop keeps the diagnostics, which still hold", async () => {
		const { model, socket, published, completeHandshake } = connectClient();
		registry.models.set("file:///ws/src/main.zig", model);
		socket.opens();
		await completeHandshake();
		socket.receives({
			jsonrpc: "2.0",
			method: "textDocument/publishDiagnostics",
			params: { uri: "file:///ws/src/main.zig", diagnostics: [] },
		});
		const markersBefore = registry.markers.length;
		socket.drops(LSP_IDLE_CLOSE_CODE);
		expect(registry.disposals).toBe(1);
		expect(registry.markers).toHaveLength(markersBefore);
		expect(published).toHaveLength(1);
	});

	it("a refused initialize closes the client, so its owner builds a new one", async () => {
		const { client, socket, statuses } = connectClient();
		const closures = { count: 0 };
		client.onClose = () => {
			closures.count += 1;
		};
		socket.opens();
		// The server is initialized already (a reconnect), and says so.
		const initialize = sentMessages(socket).find(
			(message) => message.method === "initialize",
		);
		socket.receives({
			jsonrpc: "2.0",
			id: initialize?.id,
			error: { code: -32600, message: "server already initialized" },
		});
		await settle();
		expect(closures.count).toBe(1);
		expect(socket.readyState).toBe(3);
		// The socket's own close event, when it comes, changes nothing: the
		// reason stays on the status bar.
		socket.drops(1000);
		expect(closures.count).toBe(1);
		expect(statuses.at(-1)).toContain("server already initialized");
	});

	it("dispose clears what it published, unless told to keep it", async () => {
		const publish = {
			jsonrpc: "2.0",
			method: "textDocument/publishDiagnostics",
			params: {
				uri: "file:///ws/src/main.zig",
				diagnostics: [
					{
						range: {
							start: { line: 0, character: 0 },
							end: { line: 0, character: 1 },
						},
						message: "unused",
					},
				],
			},
		};
		// Leaving the session: its diagnostics leave with it.
		const left = connectClient();
		registry.models.set("file:///ws/src/main.zig", left.model);
		left.socket.opens();
		await left.completeHandshake();
		left.socket.receives(publish);
		left.client.dispose();
		expect(registry.markers.at(-1)).toEqual({
			uri: "file:///ws/src/main.zig",
			owner: "zls",
			count: 0,
		});
		expect(left.published.at(-1)).toEqual({ uri: "file:///ws/src/main.zig", count: 0 });

		// A dropped runtime socket: the server lives on, and so do they.
		const kept = connectClient();
		kept.socket.opens();
		await kept.completeHandshake();
		kept.socket.receives(publish);
		const markersBefore = registry.markers.length;
		kept.client.dispose({ keepDiagnostics: true });
		expect(registry.markers).toHaveLength(markersBefore);
		expect(kept.published).toHaveLength(1);
	});

	it("a replacement clears what a kept client left, when its own start fails", async () => {
		const ledger = new Set<string>();
		const model = fakeModel("file:///ws/src/main.zig", "const x = 1;");
		registry.models.set("file:///ws/src/main.zig", model);
		const first = connectClient("zig", model, ledger);
		first.socket.opens();
		await first.completeHandshake();
		first.socket.receives({
			jsonrpc: "2.0",
			method: "textDocument/publishDiagnostics",
			params: {
				uri: "file:///ws/src/main.zig",
				diagnostics: [
					{
						range: {
							start: { line: 0, character: 0 },
							end: { line: 0, character: 1 },
						},
						message: "unused",
					},
				],
			},
		});
		// A dropped runtime socket: the markers stay, for now.
		first.client.dispose({ keepDiagnostics: true });
		expect(registry.markers.at(-1)?.count).toBe(1);

		// Its replacement is refused: nothing will publish over them.
		const second = connectClient("zig", model, ledger);
		second.socket.opens();
		const initialize = sentMessages(second.socket).find(
			(message) => message.method === "initialize",
		);
		second.socket.receives({
			jsonrpc: "2.0",
			id: initialize?.id,
			error: { code: -32600, message: "refused" },
		});
		await settle();
		expect(registry.markers.at(-1)).toEqual({
			uri: "file:///ws/src/main.zig",
			owner: "zls",
			count: 0,
		});
		expect(second.published.at(-1)).toEqual({ uri: "file:///ws/src/main.zig", count: 0 });
		expect(ledger.size).toBe(0);
	});
});
