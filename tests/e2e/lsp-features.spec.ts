import { writeFile } from "node:fs/promises";
import { expect, test, type Page } from "@playwright/test";
import { resetPreferences } from "./reset.js";

// The server's language and template win over what openCpp() writes locally.
test.beforeEach(async ({ request, baseURL }) => {
	await resetPreferences(request, baseURL);
});

/*
 * Editor features of a real language server, end to end: clangd, which
 * spells URIs its own way (`(` as `%28`), inserts `#include`s with its
 * completions, and runs its refactorings as a command that asks the
 * client to apply an edit.
 */

/** The LSP socket's traffic, both ways, as parsed JSON-RPC messages. */
type Frames = { sent: { method?: string; params?: object }[]; received: { method?: string }[] };

/** The current test's traffic, attached to its report when it fails. */
let lastFrames: Frames | undefined;

test.afterEach(async ({ page }, testInfo) => {
	if (testInfo.status !== testInfo.expectedStatus && lastFrames)
		await writeFile(
			testInfo.outputPath("lsp-frames.json"),
			JSON.stringify({ page: page.url(), ...lastFrames }, null, 1),
		);
	lastFrames = undefined;
});

function parse(payload: string | Buffer): { method?: string } {
	try {
		return JSON.parse(String(payload)) as { method?: string };
	} catch {
		return {};
	}
}

function recordLsp(page: Page): Frames {
	const frames: Frames = { sent: [], received: [] };
	lastFrames = frames;
	page.on("websocket", (socket) => {
		if (!socket.url().includes("/ws/lsp")) return;
		socket.on("framesent", (frame) => frames.sent.push(parse(frame.payload)));
		socket.on("framereceived", (frame) => frames.received.push(parse(frame.payload)));
	});
	return frames;
}

/** A fresh C++ session holding only main.cpp, or false without clangd. */
async function openCpp(page: Page): Promise<boolean> {
	await page.goto("/");
	const available = await page.evaluate(async () => {
		const response = await fetch("/api/doctor");
		const body = (await response.json()) as { checks: { name: string; detected: string }[] };
		const ok = (name: string) =>
			body.checks.some((check) => check.name === name && !check.detected.includes("degraded"));
		return ok("C++ clang++") || ok("C clang");
	});
	if (!available) return false;
	await page.evaluate(() => {
		localStorage.clear();
		localStorage.setItem("atomis.scaffold.v1", "minimal");
		localStorage.setItem("atomis.language.v1", "cpp");
		// Vim's normal mode would take Ctrl+Space and F12 for itself.
		localStorage.setItem("atomis.vim-mode.v1", "false");
	});
	await page.reload();
	await expect(page.locator(".file-tree")).toBeVisible();
	await expect(page.locator(".monaco-editor")).toBeVisible();
	await expect(page.getByRole("tab", { name: /main\.cpp/ })).toBeVisible();
	return true;
}

async function replaceEditor(page: Page, source: string): Promise<void> {
	await page
		.context()
		.grantPermissions(["clipboard-read", "clipboard-write"], { origin: new URL(page.url()).origin });
	await page.evaluate(async (text) => await navigator.clipboard.writeText(text), source);
	await page.getByRole("textbox", { name: "Editor content" }).focus();
	await page.keyboard.press("ControlOrMeta+A");
	await page.keyboard.press("ControlOrMeta+V");
}

async function newFile(page: Page, name: string, source: string): Promise<void> {
	await page.locator(".tree-menu-btn").click();
	await page.getByRole("menuitem", { name: "New file", exact: true }).click();
	const input = page.locator(".tree-draft input");
	await input.fill(name);
	await input.press("Enter");
	await expect(page.getByRole("tab", { name, exact: false })).toHaveAttribute("aria-selected", "true");
	await replaceEditor(page, source);
}

/** The editor's visible text, with Monaco's non-breaking spaces as spaces. */
function editorText(page: Page): Promise<string> {
	return page
		.locator(".monaco-editor .view-lines")
		.first()
		.evaluate((lines) =>
			[...lines.querySelectorAll(".view-line")]
				.toSorted((a, b) => (a as HTMLElement).offsetTop - (b as HTMLElement).offsetTop)
				.map((line) => (line.textContent ?? "").replaceAll("\u00A0", " "))
				.join("\n"),
		);
}

/** Puts the cursor on a token of the code. Matched whole, give or take
 * the spaces Monaco renders in the same span: inlay hints (`twice(x:21)`)
 * sit between tokens, never inside one. */
async function clickOn(page: Page, token: string): Promise<void> {
	const span = page
		.locator(".view-lines .view-line span span")
		.filter({ hasText: new RegExp(`^[\\s\u00A0]*${token}[\\s\u00A0]*$`) })
		.first();
	const box = await span.boundingBox();
	// Its last letters: a leading space would put the cursor before it.
	await span.click({ position: { x: Math.max(1, (box?.width ?? 8) - 6), y: (box?.height ?? 10) / 2 } });
}

test("#116 diagnostics of a file whose name the server encodes differently land on that file", async ({
	page,
}) => {
	recordLsp(page);
	test.skip(!(await openCpp(page)), "clang not available");
	await replaceEditor(page, "int main() { return 0; }\n");
	await newFile(page, "broken (1).h", "int broken = ;\n");
	await page.locator(".term-menu-btn").click();
	await page.getByRole("menuitem", { name: /Problems/ }).click();
	const problem = page.locator(".panel-content").getByText(/expected expression/i).first();
	await expect(problem).toBeVisible({ timeout: 30_000 });
	// Attributed to its own file, never to the entry at the same line.
	await expect(page.locator(".panel-content")).toContainText("broken (1).h");
	await expect(page.locator(".panel-content")).not.toContainText(/main\.cpp · clang/);
});

test("#119 go to definition opens another project file at the symbol", async ({ page }) => {
	// Listening before the page loads: the LSP socket opens with it.
	const frames = recordLsp(page);
	test.skip(!(await openCpp(page)), "clang not available");
	await newFile(page, "util (2).h", "#pragma once\n\nint twice(int x) { return x * 2; }\n");
	await page.getByRole("tab", { name: /main\.cpp/ }).click();
	await replaceEditor(page, '#include "util (2).h"\n\nint main() { return twice(21); }\n');
	await expect
		.poll(() => frames.received.some((m) => m.method === "textDocument/publishDiagnostics"), { timeout: 30_000 })
		.toBe(true);
	await expect(async () => {
		await clickOn(page, "twice");
		await page.keyboard.press("F12");
		await expect(page.getByRole("tab", { name: /util \(2\)\.h/ })).toHaveAttribute("aria-selected", "true", {
			timeout: 2_000,
		});
	}).toPass({ timeout: 20_000 });
	await expect(page.locator(".global-status")).toContainText(/[^0-9]3:5$/);
});

test("#118 accepting a completion from another header inserts its #include", async ({ page }) => {
	const frames = recordLsp(page);
	test.skip(!(await openCpp(page)), "clang not available");
	// <cstdio> declares namespace std; <vector> is what the completion adds.
	// Pasted unfinished, so the cursor is where the completion goes.
	await replaceEditor(page, "#include <cstdio>\n\nint main() {\n    std::vecto");
	await expect
		.poll(() => frames.received.some((m) => m.method === "textDocument/publishDiagnostics"), { timeout: 30_000 })
		.toBe(true);
	await expect(async () => {
		await page.keyboard.press("Escape");
		await page.keyboard.press("Control+Space");
		await expect(page.locator(".suggest-widget.visible")).toContainText("vector", { timeout: 2_000 });
	}).toPass({ timeout: 20_000 });
	await page.keyboard.press("Enter");
	await expect.poll(() => editorText(page)).toContain("#include <vector>");
	expect(await editorText(page)).toContain("std::vector");
});

test("#121 a refactoring run as a server command applies its edit", async ({ page }) => {
	// Listening before the page loads: the LSP socket opens with it.
	const frames = recordLsp(page);
	/** Every source the runtime socket sent the server. */
	const runtimeSources: string[] = [];
	page.on("websocket", (socket) => {
		if (!socket.url().includes("/ws/runtime")) return;
		socket.on("framesent", (frame) => {
			const message = JSON.parse(String(frame.payload)) as { type?: string; source?: string };
			if (message.type === "document.update" && message.source) runtimeSources.push(message.source);
		});
	});
	test.skip(!(await openCpp(page)), "clang not available");
	await replaceEditor(page, "int main() {\n    auto answer = 42;\n    return answer;\n}\n");
	await expect
		.poll(() => frames.received.some((m) => m.method === "textDocument/publishDiagnostics"), { timeout: 30_000 })
		.toBe(true);
	// Ctrl+. is Atomis' zen mode, so the menu opens from Monaco's light bulb.
	await expect(async () => {
		await clickOn(page, "auto");
		await page.locator(".lightBulbWidget").click({ timeout: 2_000 });
		await expect(page.locator(".action-widget").first()).toContainText(/deduced type/i, { timeout: 2_000 });
	}).toPass({ timeout: 20_000 });
	await page.locator(".action-widget").first().getByText(/deduced type/i).click();
	await expect.poll(() => editorText(page)).toContain("int answer = 42;");
	expect(frames.sent.some((m) => m.method === "workspace/executeCommand")).toBe(true);
	// The edit reached the server's copy of the file, not just the screen.
	await expect
		.poll(() => runtimeSources.some((source) => source.includes("int answer = 42;")))
		.toBe(true);
});
