import type { Language } from "@atomis/protocol";
import type * as Monaco from "monaco-editor";
import { registerC } from "./languages/cLanguage.js";
import { registerGo } from "./languages/goLanguage.js";
import { registerPy } from "./languages/pyLanguage.js";
import { registerTs } from "./languages/tsLanguage.js";
import { registerRust } from "./languages/rustLanguage.js";
import { registerZig } from "./languages/zigLanguage.js";

export interface WebLanguagePack {
	id: Language;
	label: string;
	extensions: readonly string[];
	entryFile: string;
	/** Monaco language id used for models and providers */
	monacoId: string;
	/** Other Monaco ids of files this pack's language server serves. */
	alsoServes?: readonly string[];
	serverName: string;
	runCommand: string;
	testCommand: string;
	register(monaco: typeof Monaco): void;
}

export const WEB_LANGUAGE_PACKS: Record<Language, WebLanguagePack> = {
	zig: {
		id: "zig",
		label: "Zig",
		extensions: [".zig"],
		entryFile: "main.zig",
		monacoId: "zig",
		serverName: "zls",
		runCommand: "zig build run",
		testCommand: "zig test",
		register: registerZig,
	},
	rust: {
		id: "rust",
		label: "Rust",
		extensions: [".rs"],
		entryFile: "main.rs",
		monacoId: "rust",
		serverName: "rust-analyzer",
		runCommand: "cargo run",
		testCommand: "cargo test",
		register: registerRust,
	},
	go: {
		id: "go",
		label: "Go",
		extensions: [".go"],
		entryFile: "main.go",
		monacoId: "go",
		serverName: "gopls",
		runCommand: "go run",
		testCommand: "go test",
		register: registerGo,
	},
	ts: {
		id: "ts",
		label: "TypeScript",
		extensions: [".ts", ".js", ".mjs", ".cjs"],
		entryFile: "main.ts",
		monacoId: "typescript",
		alsoServes: ["javascript"],
		serverName: "tsserver",
		runCommand: "node main.ts",
		testCommand: "node --test",
		register: registerTs,
	},
	py: {
		id: "py",
		label: "Python",
		extensions: [".py"],
		entryFile: "main.py",
		monacoId: "python",
		serverName: "pyright",
		runCommand: "python3 main.py",
		testCommand: "python3 tests",
		register: registerPy,
	},
	c: {
		id: "c",
		label: "C",
		extensions: [".c"],
		entryFile: "main.c",
		monacoId: "c",
		serverName: "clangd",
		runCommand: "clang main.c && ./a.out",
		testCommand: "tests",
		register: registerC,
	},
	cpp: {
		id: "cpp",
		label: "C++",
		extensions: [".cpp", ".cc"],
		entryFile: "main.cpp",
		monacoId: "cpp",
		serverName: "clangd",
		runCommand: "clang++ main.cpp && ./a.out",
		testCommand: "tests",
		register: () => {},
	},
};

export function languageForPath(path: string): Language | undefined {
	return Object.values(WEB_LANGUAGE_PACKS).find((pack) =>
		pack.extensions.some((extension) => path.endsWith(extension)),
	)?.id;
}

/**
 * The language whose server a file goes to. A header belongs to no pack —
 * it does not run — but clangd serves it: a `.hpp` always as C++, a `.h`
 * as the session's C or C++.
 */
export function lspLanguageForPath(
	path: string,
	sessionLanguage?: Language,
): Language | undefined {
	const language = languageForPath(path);
	if (language) return language;
	if (path.endsWith(".hpp")) return "cpp";
	if (path.endsWith(".h")) return sessionLanguage === "cpp" ? "cpp" : "c";
	return undefined;
}

/**
 * Whether the session reported no usable language server for a language
 * (`degraded["<language>-lsp"]`): the server refuses its socket.
 */
export function lspUnavailable(
	session: { degraded: Partial<Record<string, string>> },
	language: Language,
): boolean {
	return session.degraded[`${language}-lsp`] !== undefined;
}

/** Every Monaco language id a language's server answers for. */
export function monacoIdsServedBy(language: Language): string[] {
	const pack = WEB_LANGUAGE_PACKS[language];
	return [pack.monacoId, ...(pack.alsoServes ?? [])];
}

export function registerAllLanguages(monaco: typeof Monaco): void {
	for (const pack of Object.values(WEB_LANGUAGE_PACKS)) pack.register(monaco);
}

/**
 * Monaco language id for any project path: session languages by extension
 * (plain `.js`/`.mjs` files edit as javascript), plus the asset types the
 * tree can hold. A header edits as the language whose server serves it.
 */
export function monacoLanguageFor(
	path: string,
	sessionLanguage?: Language,
): string {
	const language = languageForPath(path);
	if (language)
		return /\.(js|mjs|cjs)$/.test(path)
			? "javascript"
			: WEB_LANGUAGE_PACKS[language].monacoId;
	if (path.endsWith(".json")) return "json";
	if (path.endsWith(".md")) return "markdown";
	const header = lspLanguageForPath(path, sessionLanguage);
	if (header) return WEB_LANGUAGE_PACKS[header].monacoId;
	return "plaintext";
}
