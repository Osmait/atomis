import type * as Monaco from "monaco-editor";
import {
	answerServerRequest,
	asShape,
	clientCommand,
	completionInsertText,
	fromMonacoBounds,
	normalizeHoverContents,
	toLocations,
	toMonacoPosition,
	toMonacoRange,
	workspaceEditsByUri,
	type JsonValue,
	type LspCommand,
	type LspDiagnostic,
	type LspLocation,
	type LspLocationLink,
	type LspPosition,
	type LspRange,
	type LspTextEdit,
	type LspWorkspaceEdit,
	type RpcMessage,
} from "./protocol.js";

function position(value: LspPosition): Monaco.Position {
	return toMonacoPosition(value) as Monaco.Position;
}
function range(value: LspRange): Monaco.Range {
	return toMonacoRange(value) as Monaco.Range;
}

function completionKind(
	monaco: typeof Monaco,
	kind: number | undefined,
): Monaco.languages.CompletionItemKind {
	const kinds = monaco.languages.CompletionItemKind;
	return (
		[
			kinds.Text,
			kinds.Method,
			kinds.Function,
			kinds.Constructor,
			kinds.Field,
			kinds.Variable,
			kinds.Class,
			kinds.Interface,
			kinds.Module,
			kinds.Property,
			kinds.Unit,
			kinds.Value,
			kinds.Enum,
			kinds.Keyword,
			kinds.Snippet,
			kinds.Color,
			kinds.File,
			kinds.Reference,
			kinds.Folder,
			kinds.EnumMember,
			kinds.Constant,
			kinds.Struct,
			kinds.Event,
			kinds.Operator,
			kinds.TypeParameter,
		][(kind ?? 6) - 1] ?? kinds.Variable
	);
}

/** A request pending longer than this is answered by no one: the server
 * died mid-call, and the promise would otherwise hang forever, stacking
 * every later request behind it. */
const REQUEST_TIMEOUT_MS = 15_000;

/**
 * The close code the server uses when it stops a language server nobody
 * has used for a while (`ATOMIS_LSP_IDLE_SECS`). Not a failure: the next
 * edit starts a fresh one.
 */
export const LSP_IDLE_CLOSE_CODE = 4000;

/**
 * What the client needs from the editor that owns it to act on other
 * project files: a definition, a peek or a server edit can name a file
 * that was never open in a tab.
 */
export interface LspWorkspaceHooks {
	/** The model of a project file, created when it has none yet and
	 * brought up to the file's current text when it is not on screen;
	 * undefined for a URI that is no project file. */
	ensureModel?: (uri: string) => Monaco.editor.ITextModel | undefined;
	/** A model this client edited outside the user's typing (a server
	 * edit): saved the way a keystroke is. */
	modelEdited?: (model: Monaco.editor.ITextModel) => void;
}

/** Monaco commands are global; each client registers its own ids. */
let commandSerial = 0;

/** A completion item as the server sent it, before mapping. */
interface LspCompletionItem {
	label: string;
	detail?: string;
	documentation?: string | { value?: string };
	kind?: number;
	insertText?: string;
	insertTextFormat?: number;
	textEdit?: LspTextEdit;
	additionalTextEdits?: LspTextEdit[];
	command?: LspCommand;
	sortText?: string;
	filterText?: string;
	data?: JsonValue;
}

/** A code action as the server sent it: a bare command is one too. */
interface LspCodeAction {
	title: string;
	kind?: string;
	isPreferred?: boolean;
	diagnostics?: LspDiagnostic[];
	edit?: LspWorkspaceEdit;
	command?: LspCommand | string;
	arguments?: JsonValue[];
	data?: JsonValue;
}

export class LspClient {
	private socket: WebSocket | undefined;
	private nextId = 1;
	private readonly pending = new Map<
		number,
		{
			method: string;
			/** Clears the timeout on its way; so does `reject`. */
			resolve: (value: JsonValue | null) => void;
			reject: (reason: Error) => void;
		}
	>();
	private readonly disposables: Monaco.IDisposable[] = [];
	private readonly openedModels = new Map<string, Monaco.editor.ITextModel>();
	private readonly pendingOpens = new Map<string, Monaco.editor.ITextModel>();
	private initialized = false;
	private generation = 0;
	private closed = false;
	private lastVersion = 0;
	/** Last didChange version on the wire; LSP versions must only grow. */
	private sentVersion = 0;
	private capabilities: Record<string, JsonValue> = {};
	/** The diagnostics as published, per URI: a quick fix request has to
	 * carry them back whole (code, source, data), not as Monaco markers. */
	private readonly published = new Map<string, LspDiagnostic[]>();
	/** What each mapped completion item and code action came from, for
	 * resolving it later. */
	private readonly rawItems = new WeakMap<object, JsonValue>();
	/** The document each code action was asked for: what its resolved edit
	 * is local to, whatever file that edit names first. */
	private readonly actionModels = new WeakMap<object, Monaco.editor.ITextModel>();
	private readonly executeCommandId: string;
	private readonly applyEditCommandId: string;

	/**
	 * The Monaco languages this server answers for, providers included: the
	 * TypeScript server serves `.js` models too, which Monaco edits as
	 * "javascript".
	 */
	private readonly languageIds: string[];

	/**
	 * Fires once, when the socket closes for good. The owner caches clients
	 * by language; a dead one handed out of that cache answers nothing, so
	 * this is where the owner drops it and lets the next ensure build anew.
	 */
	public onClose: (() => void) | undefined;

	/** Whether the server stopped this client for being unused. */
	public pausedForIdle = false;

	public constructor(
		private readonly monaco: typeof Monaco,
		private readonly model: Monaco.editor.ITextModel,
		private readonly workspaceUri: string,
		private readonly onCapabilities: (
			capabilities: Record<string, JsonValue>,
		) => void,
		private readonly onDiagnostics: (
			uri: string,
			diagnostics: LspDiagnostic[],
		) => void,
		private readonly onStatus: (status: string) => void,
		languageIds: string | readonly string[] = "zig",
		private readonly serverName: string = "zls",
		/**
		 * Documents this language's servers have published diagnostics for.
		 * Owned by the caller and handed to each replacement: a client let
		 * go with `keepDiagnostics` leaves its markers in place, and
		 * whichever client next clears them has to know where they are.
		 */
		private readonly diagnosed: Set<string> = new Set(),
		private readonly workspace: LspWorkspaceHooks = {},
	) {
		this.languageIds =
			typeof languageIds === "string" ? [languageIds] : [...languageIds];
		const serial = ++commandSerial;
		this.executeCommandId = `atomis.lsp.${serial}.executeCommand`;
		this.applyEditCommandId = `atomis.lsp.${serial}.applyEdit`;
	}

	public connect(url: string, documentVersion: number): void {
		this.open(this.model, documentVersion);
		this.socket = new WebSocket(url);
		this.socket.addEventListener("open", () => {
			void this.initialize();
		});
		this.socket.addEventListener("message", (event) =>
			this.receive(String(event.data)),
		);
		this.socket.addEventListener("close", (event) => {
			// Closed from this side — disposed, or its initialize refused —
			// it has already been dealt with, and said why.
			if (this.closed) return;
			this.pausedForIdle = event.code === LSP_IDLE_CLOSE_CODE;
			this.onStatus(
				this.pausedForIdle
					? `${this.serverName} paused while idle; it resumes when you type`
					: `${this.serverName} disconnected`,
			);
			this.markClosed();
		});
		this.socket.addEventListener("error", () =>
			this.onStatus(`${this.serverName} unavailable`),
		);
	}

	private async initialize(): Promise<void> {
		const generation = ++this.generation;
		let result: { capabilities: Record<string, JsonValue> } | null = null;
		try {
			result = await this.request<{
				capabilities: Record<string, JsonValue>;
			}>("initialize", {
			processId: null,
			rootUri: this.workspaceUri,
			workspaceFolders: [{ uri: this.workspaceUri, name: "Atomis session" }],
			clientInfo: { name: "Atomis", version: "0.1.0" },
			capabilities: {
				workspace: {
					configuration: true,
					workspaceFolders: true,
					applyEdit: true,
					workspaceEdit: { documentChanges: true },
					executeCommand: { dynamicRegistration: false },
				},
				textDocument: {
					synchronization: { didSave: true, dynamicRegistration: false },
					completion: {
						completionItem: {
							snippetSupport: true,
							documentationFormat: ["markdown", "plaintext"],
							resolveSupport: {
								properties: ["additionalTextEdits", "documentation", "detail"],
							},
						},
					},
					hover: { contentFormat: ["markdown", "plaintext"] },
					definition: {},
					formatting: {},
					codeAction: {
						codeActionLiteralSupport: {
							codeActionKind: { valueSet: ["", "quickfix", "refactor", "source"] },
						},
						isPreferredSupport: true,
						dataSupport: true,
						resolveSupport: { properties: ["edit"] },
					},
					semanticTokens: {
						requests: { full: true },
						tokenTypes: [],
						tokenModifiers: [],
						formats: ["relative"],
					},
					inlayHint: { dynamicRegistration: false },
					publishDiagnostics: { relatedInformation: true },
				},
			},
		});
		} catch (error) {
			if (generation !== this.generation || this.closed) return;
			this.onStatus(
				`Language server initialize failed: ${error instanceof Error ? error.message : String(error)}`,
			);
			// Left as it is, the owner keeps handing out a client that queues
			// every document and answers nothing. Closed, it is dropped, and
			// the next file opened tries afresh.
			this.markClosed();
			this.socket?.close();
			return;
		}
		if (!result || generation !== this.generation || this.closed) return;
		this.capabilities = result.capabilities;
		this.onCapabilities(result.capabilities);
		this.notify("initialized", {});
		this.initialized = true;
		// Models opened while the socket was still connecting queued up: their
		// didOpen would have been dropped pre-initialize. Send them now.
		const queued = [...this.pendingOpens.values()];
		this.pendingOpens.clear();
		for (const model of queued) this.open(model, this.lastVersion);
		this.registerProviders();
		this.onStatus(`${this.serverName} connected`);
	}

	public open(model: Monaco.editor.ITextModel, version: number): void {
		const uri = model.uri.toString();
		this.lastVersion = Math.max(this.lastVersion, version);
		this.sentVersion = Math.max(this.sentVersion, version);
		if (!this.initialized) {
			// The server ignores anything before initialize completes; queue the
			// model so the real didOpen goes out right after the handshake.
			if (!this.openedModels.has(uri)) this.pendingOpens.set(uri, model);
			return;
		}
		if (this.openedModels.has(uri)) return;
		this.openedModels.set(uri, model);
		this.notify("textDocument/didOpen", {
			textDocument: {
				uri,
				// The model's own: a `.js` file sent as "typescript" is
				// checked as TypeScript (strict, implicit any and all).
				languageId: model.getLanguageId(),
				version,
				text: model.getValue(),
			},
		});
	}

	public change(
		model: Monaco.editor.ITextModel,
		version: number,
		source: string,
	): void {
		this.open(model, version);
		// Between the socket opening and initialize completing, the didOpen
		// above is only queued — a didChange now would describe a document
		// the server never saw open. The queued didOpen sends the model's
		// current text after the handshake, which already carries this change.
		if (!this.initialized) return;
		// The runtime's document counter usually grows, but a remote edit
		// re-announced to the LSP re-serves the last value; pad the wire
		// version monotonic instead of trusting the caller's.
		this.sentVersion = Math.max(version, this.sentVersion + 1);
		this.notify("textDocument/didChange", {
			textDocument: { uri: model.uri.toString(), version: this.sentVersion },
			contentChanges: [{ text: source }],
		});
	}

	public close(uri: string): void {
		this.pendingOpens.delete(uri);
		if (!this.openedModels.delete(uri)) return;
		this.notify("textDocument/didClose", { textDocument: { uri } });
	}

	private registerProviders(): void {
		const capabilities = this.capabilities;
		const completionProvider = asShape<
			{ triggerCharacters?: string[]; resolveProvider?: boolean } | undefined
		>(capabilities.completionProvider);
		if (completionProvider)
			this.disposables.push(
				this.monaco.languages.registerCompletionItemProvider(this.languageIds, {
					...(completionProvider.triggerCharacters
						? { triggerCharacters: completionProvider.triggerCharacters }
						: {}),
					provideCompletionItems: async (model, at, _context, token) => {
						let response:
							| { items?: JsonValue[]; isIncomplete?: boolean }
							| JsonValue[]
							| null;
						try {
							response = await this.request<
								{ items?: JsonValue[]; isIncomplete?: boolean } | JsonValue[] | null
							>("textDocument/completion", this.documentPosition(model, at), token);
						} catch (error) {
							this.onStatus(
								`${this.serverName} completion failed: ${error instanceof Error ? error.message : String(error)}`,
							);
							return { suggestions: [] };
						}
						const items = Array.isArray(response)
							? response
							: (response?.items ?? []);
						return {
							suggestions: items.map((raw) => {
								const suggestion = this.completionItem(asShape<LspCompletionItem>(raw));
								this.rawItems.set(suggestion, raw);
								return suggestion;
							}),
							// A truncated list (rust-analyzer always says so) is asked
							// for again as the word grows; otherwise what it left out
							// never appears.
							...(!Array.isArray(response) && response?.isIncomplete
								? { incomplete: true }
								: {}),
						};
					},
					// typescript-language-server adds an auto-import's edits only
					// here, and most servers send documentation only here.
					...(completionProvider.resolveProvider
						? {
								resolveCompletionItem: async (item, token) => {
									const raw = this.rawItems.get(item);
									if (raw === undefined) return item;
									const resolved = await this.request<JsonValue | null>(
										"completionItem/resolve",
										asShape<object>(raw),
										token,
									);
									if (!resolved) return item;
									const full = this.completionItem(asShape<LspCompletionItem>(resolved));
									return {
										...item,
										...(full.detail === undefined ? {} : { detail: full.detail }),
										...(full.documentation === undefined
											? {}
											: { documentation: full.documentation }),
										...(full.additionalTextEdits
											? { additionalTextEdits: full.additionalTextEdits }
											: {}),
										...(full.command && !item.command ? { command: full.command } : {}),
									};
								},
							}
						: {}),
				}),
			);

		if (capabilities.hoverProvider)
			this.disposables.push(
				this.monaco.languages.registerHoverProvider(this.languageIds, {
					provideHover: async (model, at, token) => {
						const hover = await this.request<{
							contents?: JsonValue;
							range?: LspRange;
						} | null>("textDocument/hover", this.documentPosition(model, at), token);
						if (!hover) return null;
						const contents = normalizeHoverContents(hover.contents);
						return {
							contents,
							...(hover.range ? { range: range(hover.range) } : {}),
						};
					},
				}),
			);

		if (capabilities.definitionProvider)
			this.disposables.push(
				this.monaco.languages.registerDefinitionProvider(this.languageIds, {
					provideDefinition: async (model, at, token) =>
						this.locations(
							await this.request<
								LspLocation | LspLocationLink | (LspLocation | LspLocationLink)[] | null
							>("textDocument/definition", this.documentPosition(model, at), token),
						),
				}),
			);

		if (capabilities.referencesProvider)
			this.disposables.push(
				this.monaco.languages.registerReferenceProvider(this.languageIds, {
					provideReferences: async (model, at, _context, token) =>
						this.locations(
							await this.request<LspLocation[] | null>(
								"textDocument/references",
								{
									...(this.documentPosition(model, at) as object),
									context: { includeDeclaration: true },
								},
								token,
							),
						),
				}),
			);

		if (capabilities.documentFormattingProvider)
			this.disposables.push(
				this.monaco.languages.registerDocumentFormattingEditProvider(this.languageIds, {
					provideDocumentFormattingEdits: async (model, _options, token) =>
						this.textEdits(
							await this.request<LspTextEdit[] | null>(
								"textDocument/formatting",
								{
									textDocument: { uri: model.uri.toString() },
									options: { tabSize: 4, insertSpaces: true },
								},
								token,
							),
						),
				}),
			);

		const semantic = asShape<
			| {
					legend?: { tokenTypes?: string[]; tokenModifiers?: string[] };
					full?: JsonValue;
			  }
			| undefined
		>(capabilities.semanticTokensProvider);
		if (semantic?.legend && semantic.full)
			this.disposables.push(
				this.monaco.languages.registerDocumentSemanticTokensProvider(this.languageIds, {
					getLegend: () => ({
						tokenTypes: semantic.legend?.tokenTypes ?? [],
						tokenModifiers: semantic.legend?.tokenModifiers ?? [],
					}),
					provideDocumentSemanticTokens: async (model, _lastResultId, token) => {
						const response = await this.request<{
							data: number[];
							resultId?: string;
						} | null>(
							"textDocument/semanticTokens/full",
							{ textDocument: { uri: model.uri.toString() } },
							token,
						);
						if (!response) return null;
						return {
							data: new Uint32Array(response.data),
							...(response.resultId ? { resultId: response.resultId } : {}),
						};
					},
					releaseDocumentSemanticTokens: () => undefined,
				}),
			);

		if (capabilities.inlayHintProvider)
			this.disposables.push(
				this.monaco.languages.registerInlayHintsProvider(this.languageIds, {
					provideInlayHints: async (model, requestedRange, token) => {
						const hints = await this.request<
							| {
									position: LspPosition;
									label: string | { value: string }[];
									tooltip?: string;
							  }[]
							| null
						>(
							"textDocument/inlayHint",
							{
								textDocument: { uri: model.uri.toString() },
								range: fromMonacoBounds(
									requestedRange.startLineNumber,
									requestedRange.startColumn,
									requestedRange.endLineNumber,
									requestedRange.endColumn,
								),
							},
							token,
						);
						return {
							hints: (hints ?? []).map((hint) => ({
								position: position(hint.position),
								label:
									typeof hint.label === "string"
										? hint.label
										: hint.label.map((part) => part.value).join(""),
								...(hint.tooltip ? { tooltip: hint.tooltip } : {}),
								kind: this.monaco.languages.InlayHintKind.Type,
							})),
							dispose: () => undefined,
						};
					},
				}),
			);

		// One Monaco command runs a server command; another applies an edit
		// that reaches past the current model, which Monaco's own edit
		// service would apply to no file it has no model for, and save none.
		this.disposables.push(
			this.monaco.editor.registerCommand(
				this.executeCommandId,
				(_accessor, command: string, args?: JsonValue[]) =>
					void this.request("workspace/executeCommand", {
						command,
						...(args ? { arguments: args } : {}),
					}),
			),
			this.monaco.editor.registerCommand(
				this.applyEditCommandId,
				(_accessor, edit: LspWorkspaceEdit) => {
					if (!this.applyWorkspaceEdit(edit))
						this.onStatus(`${this.serverName}: the edit could not be applied`);
				},
			),
		);

		const codeActionProvider = asShape<{ resolveProvider?: boolean } | boolean | undefined>(
			capabilities.codeActionProvider,
		);
		if (codeActionProvider)
			this.disposables.push(
				this.monaco.languages.registerCodeActionProvider(this.languageIds, {
					provideCodeActions: async (model, selectedRange, context, token) => {
						const actions = await this.request<LspCodeAction[] | null>(
							"textDocument/codeAction",
							{
								textDocument: { uri: model.uri.toString() },
								range: fromMonacoBounds(
									selectedRange.startLineNumber,
									selectedRange.startColumn,
									selectedRange.endLineNumber,
									selectedRange.endColumn,
								),
								context: {
									diagnostics: this.diagnosticsFor(model, context.markers),
								},
							},
							token,
						);
						return {
							actions: (actions ?? []).flatMap((raw) => {
								const action = this.codeAction(model, raw);
								if (action) {
									this.rawItems.set(action, raw as object as JsonValue);
									this.actionModels.set(action, model);
								}
								return action ? [action] : [];
							}),
							dispose: () => undefined,
						};
					},
					// rust-analyzer computes a fix's edit only when it is picked.
					...(typeof codeActionProvider === "object" && codeActionProvider.resolveProvider
						? {
								resolveCodeAction: async (action, token) => {
									const raw = this.rawItems.get(action);
									const model = this.actionModels.get(action);
									if (raw === undefined || !model || action.edit) return action;
									const resolved = await this.request<LspCodeAction | null>(
										"codeAction/resolve",
										asShape<object>(raw),
										token,
									);
									const full = resolved ? this.codeAction(model, resolved) : undefined;
									return full ? { ...action, ...full } : action;
								},
							}
						: {}),
				}),
			);
	}

	/** One completion item, mapped for Monaco. */
	private completionItem(item: LspCompletionItem): Monaco.languages.CompletionItem {
		const documentation =
			typeof item.documentation === "string"
				? item.documentation
				: item.documentation?.value;
		const command = item.command ? this.monacoCommand(item.command) : undefined;
		return {
			label: item.label,
			detail: item.detail,
			documentation,
			kind: completionKind(this.monaco, item.kind),
			insertText: completionInsertText(item),
			...(item.insertTextFormat === 2
				? {
						insertTextRules:
							this.monaco.languages.CompletionItemInsertTextRule.InsertAsSnippet,
					}
				: {}),
			...(item.textEdit ? { range: range(item.textEdit.range) } : {}),
			// An auto-import's `import` line (gopls, pyright send it here).
			...(item.additionalTextEdits?.length
				? { additionalTextEdits: this.textEdits(item.additionalTextEdits) }
				: {}),
			...(command ? { command } : {}),
			sortText: item.sortText,
			filterText: item.filterText,
		} as Monaco.languages.CompletionItem;
	}

	/**
	 * A server's command as a Monaco one: the matching editor action for a
	 * client-side command, the execute bridge for one the server runs, and
	 * nothing for one neither can run — Monaco only logs "not found".
	 */
	private monacoCommand(command: LspCommand): Monaco.languages.Command | undefined {
		const local = clientCommand(command.command);
		if (local) return { id: local, title: command.title };
		const served = asShape<{ commands?: string[] } | undefined>(
			this.capabilities.executeCommandProvider,
		)?.commands;
		if (!served?.includes(command.command)) return undefined;
		return {
			id: this.executeCommandId,
			title: command.title,
			arguments: [command.command, command.arguments ?? []],
		};
	}

	/** One code action (or bare command), mapped; undefined when it would
	 * do nothing here. */
	private codeAction(
		model: Monaco.editor.ITextModel,
		raw: LspCodeAction,
	): Monaco.languages.CodeAction | undefined {
		if (typeof raw.command === "string") {
			const command = this.monacoCommand({
				title: raw.title,
				command: raw.command,
				...(raw.arguments ? { arguments: raw.arguments } : {}),
			});
			return command ? { title: raw.title, command } : undefined;
		}
		const byUri = workspaceEditsByUri(raw.edit);
		if (raw.edit && !byUri) return undefined;
		const self = model.uri.toString();
		const local = [...(byUri?.keys() ?? [])].every(
			(uri) => this.monaco.Uri.parse(uri).toString() === self,
		);
		const command = raw.command ? this.monacoCommand(raw.command) : undefined;
		const edit =
			byUri && byUri.size > 0
				? local
					? {
							edits: [...byUri].flatMap(([uri, edits]) =>
								edits.map((one) => ({
									resource: this.monaco.Uri.parse(uri),
									textEdit: { range: range(one.range), text: one.newText },
									versionId: undefined,
								})),
							),
						}
					: undefined
				: undefined;
		// An edit to other files goes through the apply bridge, which can
		// open and save them; a command after it still runs (Monaco runs an
		// action's edit, then its command).
		const bridged =
			byUri && byUri.size > 0 && !local
				? { id: this.applyEditCommandId, title: raw.title, arguments: [raw.edit] }
				: undefined;
		// An action with only `data` gets its edit on resolve, which a server
		// without resolveProvider never answers: shown, it would do nothing.
		const resolvable =
			raw.data !== undefined &&
			asShape<{ resolveProvider?: boolean } | undefined>(this.capabilities.codeActionProvider)
				?.resolveProvider === true;
		if (!edit && !bridged && !command && !resolvable) return undefined;
		return {
			title: raw.title,
			...(raw.kind ? { kind: raw.kind } : {}),
			...(raw.isPreferred ? { isPreferred: true } : {}),
			...(edit ? { edit } : {}),
			...(bridged ?? command ? { command: bridged ?? command } : {}),
		} as Monaco.languages.CodeAction;
	}

	/**
	 * The diagnostics a code action request carries: this server's own, as
	 * it published them. gopls and rust-analyzer find their fixes through
	 * `code`, `source` and `data`, which Monaco markers do not keep.
	 */
	private diagnosticsFor(
		model: Monaco.editor.ITextModel,
		markers: Monaco.editor.IMarkerData[],
	): LspDiagnostic[] {
		const published = this.published.get(model.uri.toString()) ?? [];
		return markers.flatMap((marker) => {
			const owner = (marker as Monaco.editor.IMarkerData & { owner?: string }).owner;
			if (owner !== undefined && owner !== this.serverName) return [];
			const at = fromMonacoBounds(
				marker.startLineNumber,
				marker.startColumn,
				marker.endLineNumber,
				marker.endColumn,
			);
			const original = published.find(
				(diagnostic) =>
					diagnostic.message === marker.message &&
					diagnostic.range.start.line === at.start.line &&
					diagnostic.range.start.character === at.start.character &&
					diagnostic.range.end.line === at.end.line &&
					diagnostic.range.end.character === at.end.character,
			);
			return [original ?? { message: marker.message, range: at }];
		});
	}

	/**
	 * Locations a definition or reference answer names. Each target gets a
	 * model first: peek reads from one, and a project file never opened in a
	 * tab has none ("Model not found").
	 */
	private locations(
		response: LspLocation | LspLocationLink | (LspLocation | LspLocationLink)[] | null,
	): Monaco.languages.Location[] {
		return toLocations(response).map((item) => {
			this.workspace.ensureModel?.(item.uri);
			return { uri: this.monaco.Uri.parse(item.uri), range: range(item.range) };
		});
	}

	/**
	 * Applies a workspace edit to the models it names, creating those of
	 * project files that have none, and saves each through the owner. All
	 * or nothing: a URI outside the project refuses the edit before any
	 * model changes.
	 */
	private applyWorkspaceEdit(edit: LspWorkspaceEdit | null | undefined): boolean {
		const byUri = workspaceEditsByUri(edit);
		if (!byUri) return false;
		const targets: [Monaco.editor.ITextModel, LspTextEdit[]][] = [];
		for (const [uri, edits] of byUri) {
			// Through the owner first: it brings a background model up to the
			// file's current text, which the server's edit was computed on.
			const model =
				this.workspace.ensureModel?.(uri) ??
				this.monaco.editor.getModel(this.monaco.Uri.parse(uri));
			if (!model) return false;
			targets.push([model, edits]);
		}
		for (const [model, edits] of targets) {
			model.pushEditOperations(
				[],
				edits.map((one) => ({ range: range(one.range), text: one.newText })),
				() => null,
			);
			this.workspace.modelEdited?.(model);
		}
		return true;
	}

	private textEdits(edits: LspTextEdit[] | null): Monaco.languages.TextEdit[] {
		return (edits ?? []).map((edit) => ({
			range: range(edit.range),
			text: edit.newText,
		}));
	}
	private documentPosition(
		model: Monaco.editor.ITextModel,
		at: Monaco.Position,
	): object {
		return {
			textDocument: { uri: model.uri.toString() },
			position: { line: at.lineNumber - 1, character: at.column - 1 },
		};
	}

	private receive(raw: string): void {
		let message: RpcMessage;
		try {
			message = JSON.parse(raw) as RpcMessage;
		} catch {
			return;
		}
		if (typeof message.id === "number" && !message.method) {
			const pending = this.pending.get(message.id);
			if (!pending) return;
			this.pending.delete(message.id);
			if (message.error) {
				// Transient server errors (e.g. rust-analyzer before its VFS
				// loads) resolve to null so feature requests degrade silently;
				// only a failed initialize is worth surfacing.
				if (pending.method === "initialize")
					pending.reject(new Error(message.error.message ?? "LSP error"));
				else pending.resolve(null);
			} else pending.resolve(message.result ?? null);
			return;
		}
		if (message.method === "textDocument/publishDiagnostics") {
			const params = asShape<{
				uri?: string;
				diagnostics?: LspDiagnostic[];
			}>(message.params);
			if (!params.uri) return;
			const model = this.monaco.editor.getModel(
				this.monaco.Uri.parse(params.uri),
			);
			if (!model) return;
			const diagnostics = params.diagnostics ?? [];
			this.diagnosed.add(params.uri);
			this.published.set(model.uri.toString(), diagnostics);
			this.monaco.editor.setModelMarkers(
				model,
				this.serverName,
				diagnostics.map((diagnostic) => ({
					...range(diagnostic.range),
					message: diagnostic.message,
					...(diagnostic.code !== undefined
						? { code: String(diagnostic.code) }
						: {}),
					source: diagnostic.source ?? this.serverName,
					severity:
						[
							0,
							this.monaco.MarkerSeverity.Error,
							this.monaco.MarkerSeverity.Warning,
							this.monaco.MarkerSeverity.Info,
							this.monaco.MarkerSeverity.Hint,
						][diagnostic.severity ?? 1] ?? this.monaco.MarkerSeverity.Error,
				})),
			);
			this.onDiagnostics(params.uri, diagnostics);
		} else if (message.method === "window/showMessage") {
			this.onStatus(
				String(
					asShape<{ message?: string } | undefined>(message.params)?.message ??
						"Language server message",
				),
			);
		} else if (message.method === "atomis/lspRestarted") {
			if (this.closed) return;
			// The socket survives the process. Requests and providers belong
			// to the old server, but the open models belong to the editor.
			this.initialized = false;
			this.failPending();
			this.disposeProviders();
			this.clearDiagnostics();
			for (const [uri, model] of this.openedModels)
				this.pendingOpens.set(uri, model);
			this.openedModels.clear();
			this.onStatus(`${this.serverName} restarting`);
			void this.initialize();
		}
		if (message.id !== undefined && message.method === "workspace/applyEdit") {
			// Servers that run a command then ask for its edit (gopls
			// apply_fix, tsserver refactors) used to be refused here.
			const applied = this.applyWorkspaceEdit(
				asShape<{ edit?: LspWorkspaceEdit }>(message.params)?.edit,
			);
			this.socket?.send(
				JSON.stringify({
					jsonrpc: "2.0",
					id: message.id,
					result: applied
						? { applied: true }
						: { applied: false, failureReason: "The edit names a file outside the project" },
				}),
			);
			return;
		}
		if (message.id !== undefined && message.method)
			this.answerServerRequest(message);
	}

	private answerServerRequest(message: RpcMessage): void {
		this.socket?.send(
			JSON.stringify({
				jsonrpc: "2.0",
				id: message.id,
				result: answerServerRequest(message.method, message.params),
			}),
		);
	}

	private notify(method: string, params: object): void {
		if (this.socket?.readyState === WebSocket.OPEN)
			this.socket.send(JSON.stringify({ jsonrpc: "2.0", method, params }));
	}

	/**
	 * One request. Monaco cancels a hover when the mouse moves on, a
	 * completion when typing goes on, inlay hints when the text changes: a
	 * cancelled request answers null at once and the server is told with
	 * `$/cancelRequest`, so a server that handles one request at a time
	 * (pyright, tsserver, ZLS) does not work through stale ones first.
	 */
	private request<T>(
		method: string,
		params: object,
		token?: Monaco.CancellationToken,
	): Promise<T> {
		// A dead socket answers nothing: short-circuit with the same value a
		// transient server error resolves to, so providers degrade silently.
		if (this.closed || token?.isCancellationRequested)
			return Promise.resolve(asShape<T>(null));
		const id = this.nextId++;
		return new Promise<T>((resolve, reject) => {
			let cancellation: Monaco.IDisposable | undefined;
			const settle = (): void => {
				clearTimeout(timer);
				cancellation?.dispose();
			};
			const timer = setTimeout(() => {
				if (!this.pending.delete(id)) return;
				cancellation?.dispose();
				if (method === "initialize")
					reject(new Error(`${this.serverName} initialize timed out`));
				else resolve(asShape<T>(null));
			}, REQUEST_TIMEOUT_MS);
			this.pending.set(id, {
				method,
				resolve: (value) => {
					settle();
					resolve(asShape<T>(value));
				},
				reject: (reason) => {
					settle();
					reject(reason);
				},
			});
			cancellation = token?.onCancellationRequested(() => {
				if (!this.pending.delete(id)) return;
				settle();
				this.notify("$/cancelRequest", { id });
				resolve(asShape<T>(null));
			});
			this.socket?.send(JSON.stringify({ jsonrpc: "2.0", id, method, params }));
		});
	}

	/**
	 * The server is gone: every caller still waiting gets its answer now —
	 * null, the transient-failure value — because nothing will ever arrive.
	 * Before this, one hover against a dead server left its promise pending
	 * forever, and every later request piled up behind it in `pending`.
	 */
	private failPending(): void {
		const entries = [...this.pending.values()];
		this.pending.clear();
		for (const entry of entries) {
			if (entry.method === "initialize")
				entry.reject(new Error(`${this.serverName} connection closed`));
			else entry.resolve(null);
		}
	}

	private markClosed(): void {
		if (this.closed) return;
		this.closed = true;
		this.failPending();
		// Monaco's registry is global: left there, these answered nothing,
		// and every replacement client stacked its own on top of them.
		this.disposeProviders();
		// A server that went says nothing true about the text from here on.
		// One paused for idleness still does — nothing has been edited since
		// it stopped — and its replacement publishes over it.
		if (!this.pausedForIdle) this.clearDiagnostics();
		this.onClose?.();
	}

	private disposeProviders(): void {
		for (const disposable of this.disposables.splice(0)) disposable.dispose();
	}

	private clearDiagnostics(): void {
		this.published.clear();
		for (const uri of this.diagnosed) {
			const model = this.monaco.editor.getModel(this.monaco.Uri.parse(uri));
			if (model) this.monaco.editor.setModelMarkers(model, this.serverName, []);
			this.onDiagnostics(uri, []);
		}
		this.diagnosed.clear();
	}

	/**
	 * Closes the client for good. Its diagnostics go with it — the session
	 * they describe is being left — unless `keepDiagnostics`: a client let go
	 * while its server lives on (a dropped runtime socket, an idle tab) has
	 * nothing wrong to show, and its replacement publishes over it.
	 */
	public dispose({ keepDiagnostics = false }: { keepDiagnostics?: boolean } = {}): void {
		for (const uri of this.openedModels.keys())
			this.notify("textDocument/didClose", { textDocument: { uri } });
		this.openedModels.clear();
		this.pendingOpens.clear();
		this.disposeProviders();
		if (!keepDiagnostics) this.clearDiagnostics();
		// Closed by the owner, who is already dropping this client from its
		// cache — flip the flag first so the socket's own close event cannot
		// re-enter through onClose while the owner iterates that cache.
		this.closed = true;
		this.socket?.close();
		this.failPending();
	}
}
