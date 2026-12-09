// @vitest-environment jsdom
import { act, renderHook } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CreateSessionResponse } from "@atomis/protocol";
import { useHttpPanel } from "./useHttpPanel.js";

afterEach(() => vi.unstubAllGlobals());

const sessionNamed = (id: string): CreateSessionResponse =>
	({ sessionId: id.repeat(32), authToken: `token-${id}` }) as CreateSessionResponse;

describe("useHttpPanel", () => {
	it("never puts an answer from the previous session in the new one's history", async () => {
		let answer: ((response: Response) => void) | undefined;
		vi.stubGlobal(
			"fetch",
			vi.fn(
				() =>
					new Promise<Response>((resolve) => {
						answer = resolve;
					}),
			),
		);
		const { result, rerender } = renderHook(({ session }) => useHttpPanel(session), {
			initialProps: { session: sessionNamed("a") },
		});
		let sent: Promise<void> = Promise.resolve();
		act(() => {
			sent = result.current.send();
		});
		expect(result.current.sending).toBe(true);
		// The user switches workspace while the request is out.
		rerender({ session: sessionNamed("b") });
		await act(async () => {
			answer?.(new Response("from a"));
			await sent;
		});
		expect(result.current.history).toEqual([]);
		expect(result.current.sending).toBe(false);
	});
});
