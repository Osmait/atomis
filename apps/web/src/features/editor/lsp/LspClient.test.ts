// @vitest-environment jsdom
// The LSP client against a dead or slow server: a request must never hang
// forever (its promise resolved every later request into a pile-up), a
// closing socket must answer every pending caller, and no document
// notification may reach the server before the initialize handshake is done.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type * as Monaco from "monaco-editor";
import { LSP_IDLE_CLOSE_CODE, LspClient, type LspWorkspaceHooks } from "./LspClient.js";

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
/** The providers these tests drive, as Monaco calls them. */
interface AnyProvider {
	provideCompletionItems: (
		...args: object[]
	) => Promise<{ suggestions: Monaco.languages.CompletionItem[]; incomplete?: boolean }>;
	resolveCompletionItem: (
		item: Monaco.languages.CompletionItem,
		token: Monaco.CancellationToken,
	) => Promise<Monaco.languages.CompletionItem>;
	provideDefinition: (...args: object[]) => Promise<Monaco.languages.Location[]>;
	provideCodeActions: (...args: object[]) => Promise<{ actions: Monaco.languages.CodeAction[] }>;
}
const providers = {
	completion: [] as AnyProvider[],
	definition: [] as AnyProvider[],
	codeAction: [] as AnyProvider[],
};
/** Monaco commands registered, by id. */
const commands = new Map<string, (accessor: object, ...args: never[]) => void>();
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
		registerCompletionItemProvider: (_selector: object, provider: AnyProvider) => {
			providers.completion.push(provider);
			return disposable;
		},
		registerHoverProvider: (
			selector: string | readonly string[],
			provider: CapturedHoverProvider,
		) => {
			hoverProviders.push(provider);
			hoverSelectors.push(selector);
			return disposable;
		},
		registerDefinitionProvider: (_selector: object, provider: AnyProvider) => {
			providers.definition.push(provider);
			return disposable;
		},
		registerReferenceProvider: () => disposable,
		registerDocumentFormattingEditProvider: () => disposable,
		registerDocumentSemanticTokensProvider: () => disposable,
		registerInlayHintsProvider: () => disposable,
		registerCodeActionProvider: (_selector: object, provider: AnyProvider) => {
			providers.codeAction.push(provider);
			return disposable;
		},
		CompletionItemKind: {},
		CompletionItemInsertTextRule: { InsertAsSnippet: 4 },
	},
	editor: {
		registerCommand: (
			id: string,
			handler: (accessor: object, ...args: never[]) => void,
		) => {
			commands.set(id, handler);
			return { dispose: () => commands.delete(id) };
		},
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
): Monaco.editor.ITextModel & { edits: { text: string }[][] } {
	const edits: { text: string }[][] = [];
	return {
		uri: { toString: () => uri },
		getValue: () => text,
		getLanguageId: () => languageId,
		pushEditOperations: (_before: object, operations: { text: string }[]) => {
			edits.push(operations);
			return null;
		},
		edits,
	} as object as Monaco.editor.ITextModel & { edits: { text: string }[][] };
}

/** A Monaco cancellation token, with the switch that cancels it. */
function cancellable() {
	const listeners: (() => void)[] = [];
	const token = {
		isCancellationRequested: false,
		onCancellationRequested: (listener: () => void) => {
			listeners.push(listener);
			return { dispose: () => listeners.splice(listeners.indexOf(listener), 1) };
		},
	};
	return {
		token: token as object as Monaco.CancellationToken,
		cancel: () => {
			token.isCancellationRequested = true;
			for (const listener of listeners.slice()) listener();
		},
	};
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
	model: Monaco.editor.ITextModel = fakeModel("file:///ws/src/main.zig", "const x = 1;"),
	diagnosed?: Set<string>,
	workspace?: LspWorkspaceHooks,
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
		workspace,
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
	providers.completion.length = 0;
	providers.definition.length = 0;
	providers.codeAction.length = 0;
	commands.clear();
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

/** Answers the last request of `method` the client sent. */
function answer(socket: FakeWebSocket, method: string, result: object | null): void {
	const request = sentMessages(socket).findLast((message) => message.method === method);
	socket.receives({ jsonrpc: "2.0", id: request?.id, result });
}

const at = { lineNumber: 1, column: 1 };
const edit = (line: number, newText: string) => ({
	range: { start: { line, character: 0 }, end: { line, character: 0 } },
	newText,
});

describe("#120 cancellation", () => {
	it("a cancelled request answers null at once and tells the server", async () => {
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();
		const { token, cancel } = cancellable();
		const pending = hoverProviders.at(-1)!.provideHover(
			fakeModel("file:///ws/src/main.zig", ""),
			at,
			// @ts-expect-error the captured shape omits the token
			token,
		);
		const request = sentMessages(socket).findLast((m) => m.method === "textDocument/hover");
		cancel();
		await expect(pending).resolves.toBeNull();
		const cancelled = sentMessages(socket).at(-1) as { method?: string; params?: { id?: number } };
		expect(cancelled).toMatchObject({ method: "$/cancelRequest", params: { id: request?.id } });
		// The late answer finds nothing pending.
		socket.receives({ jsonrpc: "2.0", id: request?.id, result: { contents: "late" } });
	});

	it("a request cancelled before it is made is never sent", async () => {
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake();
		const { token, cancel } = cancellable();
		cancel();
		const before = socket.sent.length;
		await expect(
			// @ts-expect-error the captured shape omits the token
			hoverProviders.at(-1)!.provideHover(fakeModel("file:///ws/src/main.zig", ""), at, token),
		).resolves.toBeNull();
		expect(socket.sent.length).toBe(before);
	});
});

describe("#118 completion", () => {
	it("keeps auto-import edits, client commands and an incomplete list", async () => {
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake({ completionProvider: {} });
		const result = providers.completion.at(-1)!.provideCompletionItems(
			fakeModel("file:///ws/src/main.zig", ""),
			at,
			{},
			cancellable().token,
		);
		answer(socket, "textDocument/completion", {
			isIncomplete: true,
			items: [
				{
					label: "Println",
					additionalTextEdits: [edit(0, 'import "fmt"\n')],
					command: { title: "hints", command: "editor.action.triggerParameterHints" },
				},
				{ label: "other", command: { title: "x", command: "server.only" } },
			],
		});
		const { suggestions, incomplete } = await result;
		expect(incomplete).toBe(true);
		expect(suggestions[0]?.additionalTextEdits).toEqual([
			{
				range: { startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1 },
				text: 'import "fmt"\n',
			},
		]);
		expect(suggestions[0]?.command).toEqual({
			id: "editor.action.triggerParameterHints",
			title: "hints",
		});
		// A command neither side can run is left off, not handed to Monaco.
		expect(suggestions[1]?.command).toBeUndefined();
	});

	it("resolves an item for the edits a server adds only on resolve", async () => {
		const { socket, completeHandshake } = connectClient();
		socket.opens();
		await completeHandshake({ completionProvider: { resolveProvider: true } });
		const listed = providers.completion.at(-1)!.provideCompletionItems(
			fakeModel("file:///ws/src/main.zig", ""),
			at,
			{},
			cancellable().token,
		);
		answer(socket, "textDocument/completion", [{ label: "readFile", data: { id: 7 } }]);
		const [item] = (await listed).suggestions;
		const resolving = providers.completion.at(-1)!.resolveCompletionItem(item!, cancellable().token);
		const request = sentMessages(socket).findLast((m) => m.method === "completionItem/resolve") as {
			params?: { data?: { id?: number } };
		};
		expect(request.params?.data).toEqual({ id: 7 });
		answer(socket, "completionItem/resolve", {
			label: "readFile",
			documentation: "Reads a file",
			additionalTextEdits: [edit(0, 'import { readFile } from "fs";\n')],
		});
		const resolved = await resolving;
		expect(resolved.documentation).toBe("Reads a file");
		expect(resolved.additionalTextEdits).toHaveLength(1);
	});
});

describe("#119 definitions in other files", () => {
	it("creates a model for a target file before returning it", async () => {
		const created: string[] = [];
		const { socket, completeHandshake } = connectClient("zig", undefined, undefined, {
			ensureModel: (uri) => {
				created.push(uri);
				return fakeModel(uri, "");
			},
		});
		socket.opens();
		await completeHandshake({ definitionProvider: true });
		const result = providers.definition.at(-1)!.provideDefinition(
			fakeModel("file:///ws/src/main.zig", ""),
			at,
			cancellable().token,
		);
		const range = { start: { line: 3, character: 4 }, end: { line: 3, character: 9 } };
		answer(socket, "textDocument/definition", [
			{ targetUri: "file:///ws/src/util.zig", targetRange: range, targetSelectionRange: range },
		]);
		const locations = await result;
		expect(created).toEqual(["file:///ws/src/util.zig"]);
		expect(locations[0]?.uri.toString()).toBe("file:///ws/src/util.zig");
		expect(locations[0]?.range.startLineNumber).toBe(4);
	});
});

describe("#121 code actions and server edits", () => {
	it("runs a server command through executeCommand and sends the diagnostics whole", async () => {
		const model = fakeModel("file:///ws/src/main.zig", "x");
		registry.models.set(model.uri.toString(), model);
		const { socket, completeHandshake } = connectClient("zig", model);
		socket.opens();
		await completeHandshake({
			codeActionProvider: true,
			executeCommandProvider: { commands: ["gopls.apply_fix"] },
		});
		const diagnostic = {
			range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } },
			message: "unused",
			code: "UnusedVar",
			source: "compiler",
			data: { fix: 1 },
		};
		socket.receives({
			jsonrpc: "2.0",
			method: "textDocument/publishDiagnostics",
			params: { uri: model.uri.toString(), diagnostics: [diagnostic] },
		});
		const result = providers.codeAction.at(-1)!.provideCodeActions(
			model,
			{ startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 2 },
			{
				markers: [
					{ owner: "zls", message: "unused", startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 2 },
					{ owner: "other", message: "theirs", startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 2 },
				],
			},
			cancellable().token,
		);
		const request = sentMessages(socket).findLast((m) => m.method === "textDocument/codeAction") as {
			params?: { context?: { diagnostics?: object[] } };
		};
		expect(request.params?.context?.diagnostics).toEqual([diagnostic]);
		answer(socket, "textDocument/codeAction", [
			{ title: "Fix it", command: { title: "Fix it", command: "gopls.apply_fix", arguments: [1] } },
			{ title: "Unknown", command: "client.only" },
		]);
		const { actions } = await result;
		expect(actions).toHaveLength(1);
		const command = actions[0]!.command!;
		commands.get(command.id)!({}, ...((command.arguments ?? []) as never[]));
		expect(sentMessages(socket).at(-1)).toMatchObject({
			method: "workspace/executeCommand",
			params: { command: "gopls.apply_fix", arguments: [1] },
		});
	});

	it("applies a server's workspace/applyEdit to its models and saves them", async () => {
		const model = fakeModel("file:///ws/src/main.zig", "x");
		registry.models.set(model.uri.toString(), model);
		const other = fakeModel("file:///ws/src/util.zig", "y");
		const saved: string[] = [];
		const { socket, completeHandshake } = connectClient("zig", model, undefined, {
			ensureModel: (uri) => (uri === other.uri.toString() ? other : undefined),
			modelEdited: (edited) => saved.push(edited.uri.toString()),
		});
		socket.opens();
		await completeHandshake();
		socket.receives({
			jsonrpc: "2.0",
			id: 41,
			method: "workspace/applyEdit",
			params: {
				edit: {
					documentChanges: [
						{ textDocument: { uri: model.uri.toString(), version: 1 }, edits: [edit(0, "a")] },
						{ textDocument: { uri: other.uri.toString(), version: 1 }, edits: [edit(0, "b")] },
					],
				},
			},
		});
		expect(JSON.parse(socket.sent.at(-1)!)).toMatchObject({ id: 41, result: { applied: true } });
		expect(model.edits).toEqual([[{ range: expect.any(Object), text: "a" }]]);
		expect(other.edits).toEqual([[{ range: expect.any(Object), text: "b" }]]);
		expect(saved).toEqual([model.uri.toString(), other.uri.toString()]);

		// A file outside the project refuses the whole edit, touching nothing.
		socket.receives({
			jsonrpc: "2.0",
			id: 42,
			method: "workspace/applyEdit",
			params: {
				edit: {
					changes: { [model.uri.toString()]: [edit(0, "c")], "file:///elsewhere/x.zig": [edit(0, "d")] },
				},
			},
		});
		expect(JSON.parse(socket.sent.at(-1)!)).toMatchObject({ id: 42, result: { applied: false } });
		expect(model.edits).toHaveLength(1);
	});

	it("resolves a lazy action's edit against the file that asked for it", async () => {
		const model = fakeModel("file:///ws/src/main.zig", "x");
		registry.models.set(model.uri.toString(), model);
		const { socket, completeHandshake } = connectClient("zig", model);
		socket.opens();
		await completeHandshake({ codeActionProvider: { resolveProvider: true } });
		const provider = providers.codeAction.at(-1)!;
		const listed = provider.provideCodeActions(
			model,
			{ startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1 },
			{ markers: [] },
			cancellable().token,
		);
		answer(socket, "textDocument/codeAction", [{ title: "Lazy", data: { id: 3 } }]);
		const [action] = (await listed).actions;
		expect(action?.title).toBe("Lazy");
		const resolving = (
			provider as AnyProvider & {
				resolveCodeAction: (
					action: Monaco.languages.CodeAction,
					token: Monaco.CancellationToken,
				) => Promise<Monaco.languages.CodeAction>;
			}
		).resolveCodeAction(action!, cancellable().token);
		answer(socket, "codeAction/resolve", {
			title: "Lazy",
			edit: { changes: { [model.uri.toString()]: [edit(0, "a")] } },
		});
		const resolved = await resolving;
		// Its own file: Monaco applies it, no bridge needed.
		expect(resolved.edit?.edits).toHaveLength(1);
		expect(resolved.command).toBeUndefined();
	});

	it("drops an action with only data when the server cannot resolve it", async () => {
		const model = fakeModel("file:///ws/src/main.zig", "x");
		const { socket, completeHandshake } = connectClient("zig", model);
		socket.opens();
		await completeHandshake({ codeActionProvider: true });
		const listed = providers.codeAction.at(-1)!.provideCodeActions(
			model,
			{ startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1 },
			{ markers: [] },
			cancellable().token,
		);
		answer(socket, "textDocument/codeAction", [{ title: "Lazy", data: { id: 3 } }]);
		expect((await listed).actions).toEqual([]);
	});

	it("routes an action's edit to another file through the apply bridge", async () => {
		const model = fakeModel("file:///ws/src/main.zig", "x");
		registry.models.set(model.uri.toString(), model);
		const { socket, completeHandshake } = connectClient("zig", model);
		socket.opens();
		await completeHandshake({ codeActionProvider: true });
		const result = providers.codeAction.at(-1)!.provideCodeActions(
			model,
			{ startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1 },
			{ markers: [] },
			cancellable().token,
		);
		const own = { changes: { [model.uri.toString()]: [edit(0, "a")] } };
		const elsewhere = { changes: { "file:///ws/src/util.zig": [edit(0, "b")] } };
		answer(socket, "textDocument/codeAction", [
			{ title: "Here", edit: own },
			{ title: "There", edit: elsewhere },
		]);
		const { actions } = await result;
		expect(actions[0]?.edit?.edits).toHaveLength(1);
		expect(actions[0]?.command).toBeUndefined();
		expect(actions[1]?.edit).toBeUndefined();
		expect(actions[1]?.command?.arguments).toEqual([elsewhere]);
	});
});
