#!/usr/bin/env node
// Smoke test for a running Atomis image: one real run per language.
//
//   node scripts/image-smoke.mjs <base-url> [token]
//
// Building the image proves nothing about what it can run. A toolchain the
// server judges too old (bookworm's clang 14, a Node without type stripping)
// switches its language off, and a session asked for in that language comes
// back silently in another one — so this checks the language of every
// session it gets before trusting the run, then that the run succeeded and
// reported probe values. Then the editor half: each language's server must
// answer `initialize` — a launcher copied as a plain file instead of a link
// once left pyright and the TS server dead in the image while every run
// still passed. Exits non-zero naming what failed.

const LANGUAGES = {
	zig: "main.zig",
	rust: "main.rs",
	go: "main.go",
	ts: "main.ts",
	py: "main.py",
	c: "main.c",
	cpp: "main.cpp",
};
const RUN_TIMEOUT_MS = 180_000;

const [base, token] = process.argv.slice(2);
if (!base) {
	console.error("usage: node scripts/image-smoke.mjs <base-url> [token]");
	process.exit(2);
}
const headers = {
	origin: base,
	"content-type": "application/json",
	...(token ? { authorization: `Bearer ${token}` } : {}),
};

async function runOnce(language, entry) {
	const response = await fetch(`${base}/api/sessions`, {
		method: "POST",
		headers,
		body: JSON.stringify({ language, scaffold: "minimal" }),
	});
	if (!response.ok) return `session request failed (${response.status})`;
	const session = await response.json();
	if (session.language !== language) {
		const why = session.degraded?.[language] ?? "no reason given";
		return `switched off: got a ${session.language} session (${why})`;
	}
	const file = session.files.find((candidate) => candidate.path === entry);
	if (!file) return `the session has no ${entry}`;

	const url = new URL("/ws/runtime", base);
	url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
	url.searchParams.set("sessionId", session.sessionId);
	url.searchParams.set("token", session.authToken);
	if (token) url.searchParams.set("t", token);
	const socket = new WebSocket(url, { headers: { origin: base } });
	let values = 0;
	// TS: the type checker runs beside the program and was once dead in
	// the image (its platform package missing) while every run passed, so
	// a deliberate type error must come back as a compiler diagnostic.
	let typeErrors = 0;
	const finished = new Promise((resolve) => {
		socket.addEventListener("message", (event) => {
			const message = JSON.parse(String(event.data));
			if (message.type === "probe_value") values++;
			if (message.type === "diagnostics" && message.owner === "compiler")
				typeErrors += message.diagnostics.filter((item) => item.path === `src/${entry}`).length;
			if (message.type === "run.finished" && message.documentVersion === 2) resolve(message.result);
		});
		socket.addEventListener("close", () => resolve({ reason: "socket closed" }));
	});
	await new Promise((resolve, reject) => {
		socket.addEventListener("open", resolve, { once: true });
		socket.addEventListener("error", reject, { once: true });
	});
	const send = (message) => socket.send(JSON.stringify({ sessionId: session.sessionId, ...message }));
	send({ type: "settings.update", autoRun: false, autoInspect: true, debounceMs: 150, timeoutMs: 10_000, manualProbeIds: [] });
	const typeError = language === "ts" ? 'export const smokeTypeError: number = "not a number";\n' : "";
	send({ type: "document.update", version: 2, path: entry, source: `${file.source}\n${typeError}` });
	send({ type: "run.request", version: 2, reason: "manual", language });
	const timer = setTimeout(() => socket.close(), RUN_TIMEOUT_MS);
	const result = await finished;
	clearTimeout(timer);
	if (language === "ts" && typeErrors === 0) {
		// The diagnostics may trail the run by a moment.
		await new Promise((resolve) => {
			setTimeout(resolve, 5_000);
		});
	}
	socket.close();
	if (result.exitCode !== 0) return `run failed: exit ${result.exitCode} ${result.reason ?? ""}`.trim();
	if (values === 0) return "the run reported no probe values";
	if (language === "ts" && typeErrors === 0) return "the type checker reported no error for a deliberate one";
	return lspAnswers(session, file);
}

const LSP_TIMEOUT_MS = 120_000;

/** Opens the session's language server and waits for its `initialize` answer. */
async function lspAnswers(session, file) {
	const url = new URL("/ws/lsp", base);
	url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
	url.searchParams.set("sessionId", session.sessionId);
	url.searchParams.set("token", session.authToken);
	url.searchParams.set("lang", session.language);
	if (token) url.searchParams.set("t", token);
	const socket = new WebSocket(url, { headers: { origin: base } });
	const answer = new Promise((resolve) => {
		socket.addEventListener("message", (event) => {
			const message = JSON.parse(String(event.data));
			if (message.id === 1) resolve(message.error ? `language server refused initialize: ${message.error.message}` : undefined);
		});
		socket.addEventListener("close", (event) => resolve(`language server closed (${event.code} ${event.reason})`));
	});
	await new Promise((resolve, reject) => {
		socket.addEventListener("open", resolve, { once: true });
		socket.addEventListener("error", reject, { once: true });
	});
	const rootUri = file.uri.slice(0, file.uri.length - file.path.length - 1);
	socket.send(JSON.stringify({
		jsonrpc: "2.0", id: 1, method: "initialize",
		params: { processId: null, rootUri, capabilities: {}, workspaceFolders: [{ uri: rootUri, name: "smoke" }] },
	}));
	const timer = setTimeout(() => socket.close(), LSP_TIMEOUT_MS);
	const problem = await answer;
	clearTimeout(timer);
	socket.close();
	return problem;
}

/** A command the Dependencies tab runs must at least start. */
async function managers() {
	const { execFile } = await import("node:child_process");
	const container = process.env.ATOMIS_SMOKE_CONTAINER;
	if (!container) return [];
	const tools = ["npm", "uv"];
	const results = await Promise.all(tools.map((tool) => new Promise((resolve) => {
		execFile("docker", ["exec", "-u", "atomis", container, tool, "--version"], (error) => resolve(!error));
	})));
	return tools.filter((_, index) => !results[index]).map((tool) => `${tool} --version failed in the image`);
}

// All at once: each language runs in its own session.
const problems = await Promise.all(
	Object.entries(LANGUAGES).map(([language, entry]) => runOnce(language, entry).catch(String)),
);
const languages = Object.keys(LANGUAGES);
for (const [index, problem] of problems.entries())
	console.log(`${problem ? "✗" : "✓"} ${languages[index]}${problem ? ` — ${problem}` : ""}`);
const managerProblems = await managers();
for (const problem of managerProblems) console.log(`✗ ${problem}`);
process.exitCode = problems.some(Boolean) || managerProblems.length > 0 ? 1 : 0;
