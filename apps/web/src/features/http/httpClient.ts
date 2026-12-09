import { accessToken } from "../../shared/api/client.js";

export const HTTP_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE"] as const;
export type HttpMethod = (typeof HTTP_METHODS)[number];

/** A request as the panel edits it. */
export interface HttpDraft {
	method: HttpMethod;
	path: string;
	/** "Name: value" per line. */
	headers: string;
	body: string;
}

export interface HttpExchange {
	id: number;
	request: HttpDraft;
	at: number;
	ms: number;
	status?: number;
	statusText?: string;
	headers: [string, string][];
	body: string;
	bytes: number;
	/** Atomis could not get an answer: nothing listening, a timeout. */
	error?: string;
}

/** Shown in full up to this much; the rest is counted, not rendered. */
const BODY_PREVIEW_CHARS = 200_000;

/**
 * How long an exchange may take, answer and body. Longer than the proxy's
 * own 30 s, so a program that never answers gets the proxy's message; this
 * one is for a body that never ends, like a server-sent event stream.
 */
export const HTTP_TIMEOUT_MS = 60_000;

export const EMPTY_DRAFT: HttpDraft = { method: "GET", path: "/", headers: "", body: "" };

/** `"/items"` from what was typed: `items`, `/items`, a full URL's path. */
export function normalizePath(path: string): string {
	const trimmed = path.trim();
	try {
		const url = new URL(trimmed);
		return `${url.pathname}${url.search}`;
	} catch {
		return trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
	}
}

/**
 * Whether the path has a `.` or `..` segment, spelled out or percent-encoded.
 *
 * The browser resolves those before the request leaves it, so they can never
 * reach the program as typed — and `..` would climb out of the session's
 * proxy prefix into Atomis's own API (`/../../../workspaces/<id>`).
 */
export function hasDotSegment(path: string): boolean {
	const pathname = path.split(/[?#]/, 1)[0] ?? "";
	// A browser reads `\` as `/` in an http URL's path.
	return pathname.split(/[\\/]/).some((segment) => /^(?:\.|%2e){1,2}$/i.test(segment));
}

/** Whether `url`, resolved the way the browser will, is still under `prefix`. */
export function staysUnder(url: string, prefix: string): boolean {
	const { pathname } = new URL(url, "http://atomis.invalid");
	return pathname === prefix || pathname.startsWith(`${prefix}/`);
}

/** "Name: value" lines; anything else is skipped rather than guessed at. */
export function parseHeaderLines(text: string): [string, string][] {
	return text.split("\n").flatMap((line): [string, string][] => {
		const colon = line.indexOf(":");
		if (colon <= 0) return [];
		const name = line.slice(0, colon).trim();
		if (!/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(name)) return [];
		return [[name, line.slice(colon + 1).trim()]];
	});
}

/** JSON re-indented; anything else as it came. */
export function prettyBody(body: string, contentType: string | undefined): string {
	const looksJson = contentType?.includes("json") || /^\s*[[{]/.test(body);
	if (!looksJson) return body;
	try {
		return JSON.stringify(JSON.parse(body), null, 2);
	} catch {
		return body;
	}
}

/**
 * Sends `draft` to the session's program through the Atomis proxy.
 *
 * Atomis's credentials go in its own headers, never `Authorization`: that
 * one is the program's, for whatever auth it is practising.
 */
export async function sendHttp(
	session: { sessionId: string; authToken: string },
	draft: HttpDraft,
	id: number,
	fetcher: (url: string, init: RequestInit) => Promise<Response> = fetch,
	timeoutMs = HTTP_TIMEOUT_MS,
): Promise<HttpExchange> {
	const started = performance.now();
	const at = Date.now();
	const headers = new Headers();
	for (const [name, value] of parseHeaderLines(draft.headers)) headers.append(name, value);
	headers.set("x-atomis-session", session.authToken);
	const token = accessToken();
	if (token) headers.set("x-atomis-token", token);
	const hasBody = draft.method !== "GET" && draft.body !== "";
	if (hasBody && !headers.has("content-type"))
		headers.set("content-type", /^\s*[[{]/.test(draft.body) ? "application/json" : "text/plain");
	const request = { ...draft, path: normalizePath(draft.path) };
	const prefix = `/api/sessions/${session.sessionId}/http`;
	if (hasDotSegment(request.path) || !staysUnder(`${prefix}${request.path}`, prefix)) {
		return {
			id,
			request,
			at,
			ms: 0,
			headers: [],
			body: "",
			bytes: 0,
			error: "Paths with . or .. segments are resolved by the browser before they are sent, so they cannot reach the program. Remove them from the path.",
		};
	}
	const controller = new AbortController();
	const timer = setTimeout(() => controller.abort(), timeoutMs);
	// Raced as well as passed on: a body read that ignores the signal must
	// still give up.
	const timedOut = new Promise<never>((_resolve, reject) => {
		controller.signal.addEventListener("abort", () => reject(new Error("timed out")), { once: true });
	});
	try {
		const response = await Promise.race([
			fetcher(`${prefix}${request.path}`, {
				method: draft.method,
				headers,
				signal: controller.signal,
				...(hasBody ? { body: draft.body } : {}),
			}),
			timedOut,
		]);
		const text = await Promise.race([response.text(), timedOut]);
		const ms = Math.round(performance.now() - started);
		const responseHeaders = [...response.headers.entries()];
		if (response.headers.get("x-atomis-proxy-error")) {
			let error = text;
			try {
				error = (JSON.parse(text) as { error?: string }).error ?? text;
			} catch {
				// Not JSON: the text is the message.
			}
			return { id, request, at, ms, headers: responseHeaders, body: "", bytes: 0, error };
		}
		return {
			id,
			request,
			at,
			ms,
			status: response.status,
			statusText: response.statusText,
			headers: responseHeaders,
			body: prettyBody(text.slice(0, BODY_PREVIEW_CHARS), response.headers.get("content-type") ?? undefined),
			bytes: new TextEncoder().encode(text).length,
		};
	} catch (failure) {
		const ms = Math.round(performance.now() - started);
		return {
			id,
			request,
			at,
			ms,
			headers: [],
			body: "",
			bytes: 0,
			error: controller.signal.aborted
				? `No complete answer within ${Math.round(timeoutMs / 1000)} s. A response that never ends, like a stream of server-sent events, cannot be shown here.`
				: failure instanceof Error
					? failure.message
					: String(failure),
		};
	} finally {
		clearTimeout(timer);
	}
}
