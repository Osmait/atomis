import { describe, expect, it } from "vitest";
import {
	languageForPath,
	lspLanguageForPath,
	lspUnavailable,
	monacoIdsServedBy,
	monacoLanguageFor,
} from "./features/editor/languagePacks.js";

describe("languageForPath", () => {
	it("routes by extension", () => {
		expect(languageForPath("main.zig")).toBe("zig");
		expect(languageForPath("deep/aoc.rs")).toBe("rust");
		expect(languageForPath("input.txt")).toBeUndefined();
	});
});

describe("monacoLanguageFor", () => {
	it("uses each pack's monaco id, with plain js as javascript", () => {
		expect(monacoLanguageFor("main.zig")).toBe("zig");
		expect(monacoLanguageFor("main.ts")).toBe("typescript");
		expect(monacoLanguageFor("script.mjs")).toBe("javascript");
		// `.cjs` was in the javascript regex but not in the ts pack's
		// extensions, and the regex only runs once a pack matched — so a
		// `.cjs` file edited as plaintext.
		expect(languageForPath("script.cjs")).toBe("ts");
		expect(monacoLanguageFor("script.cjs")).toBe("javascript");
	});
	it("covers asset types and falls back to plaintext", () => {
		expect(monacoLanguageFor("config.json")).toBe("json");
		expect(monacoLanguageFor("README.md")).toBe("markdown");
		expect(monacoLanguageFor("lib.h")).toBe("c");
		expect(monacoLanguageFor("lib.hpp")).toBe("cpp");
		expect(monacoLanguageFor("input.txt")).toBe("plaintext");
	});
});

describe("lspLanguageForPath", () => {
	it("sends headers to clangd, as the session's C or C++", () => {
		expect(lspLanguageForPath("lib.h")).toBe("c");
		expect(lspLanguageForPath("lib.h", "c")).toBe("c");
		expect(lspLanguageForPath("lib.h", "cpp")).toBe("cpp");
		expect(lspLanguageForPath("lib.hpp", "c")).toBe("cpp");
		// A header runs nothing: run routing does not see it.
		expect(languageForPath("lib.h")).toBeUndefined();
		// And it edits as the language that serves it.
		expect(monacoLanguageFor("lib.h", "cpp")).toBe("cpp");
		expect(monacoLanguageFor("lib.h", "c")).toBe("c");
	});
	it("leaves everything else to the packs", () => {
		expect(lspLanguageForPath("main.py", "cpp")).toBe("py");
		expect(lspLanguageForPath("input.txt", "cpp")).toBeUndefined();
	});
});

describe("monacoIdsServedBy", () => {
	it("covers javascript files under the TypeScript server", () => {
		expect(monacoIdsServedBy("ts")).toEqual(["typescript", "javascript"]);
		expect(monacoIdsServedBy("cpp")).toEqual(["cpp"]);
	});
});

describe("lspUnavailable", () => {
	it("reads the session's degraded language servers", () => {
		const session = { degraded: { "py-lsp": "pyright not installed", go: "no go" } };
		expect(lspUnavailable(session, "py")).toBe(true);
		// A missing toolchain is not a missing language server.
		expect(lspUnavailable(session, "go")).toBe(false);
		expect(lspUnavailable(session, "zig")).toBe(false);
	});
});
