// @vitest-environment jsdom
// The file operations' local half: what must be validated BEFORE the
// optimistic apply, and what state a delete leaves behind.
import { afterEach, describe, expect, it, vi } from "vitest";
import { act, renderHook } from "@testing-library/react";
import {
	MAX_PROJECT_FILES,
	type CreateSessionResponse,
	type Language,
} from "@atomis/protocol";
import { useProjectFiles } from "./useProjectFiles.js";
import { confirmAction } from "../../shared/ui/confirm.js";

vi.mock("../../shared/ui/confirm.js", () => ({ confirmAction: vi.fn() }));
import type { ProjectFile } from "../../shared/types.js";

/** Just enough of a Monaco model to count how often its text is read. */
function fakeModel(text: string) {
	let value = text;
	let versionId = 1;
	const model = {
		reads: 0,
		getValue: () => {
			model.reads += 1;
			return value;
		},
		setValue: (next: string) => {
			value = next;
			versionId += 1;
		},
		getVersionId: () => versionId,
	};
	return model;
}

interface FakeMonaco {
	Uri: { parse: (uri: string) => string };
	editor: { getModel: (uri: string) => ReturnType<typeof fakeModel> | undefined };
}

function mount(initialFiles: ProjectFile[], monaco?: FakeMonaco) {
	const session = {
		sessionId: "s".repeat(32),
		documentUri: "file:///ws/src/main.zig",
	} as object as CreateSessionResponse;
	const filesRef = { current: initialFiles };
	const activeLanguageRef = { current: "zig" as Language };
	const sent: { type?: string }[] = [];
	const statuses: string[] = [];
	const pruned: string[] = [];
	const rendered = renderHook(() =>
		useProjectFiles({
			session,
			sendRuntime: (message) => sent.push(message as { type?: string }),
			versionRef: { current: 1 },
			entryRef: { current: "main.zig" },
			activeLanguageRef,
			filesRef,
			setProjectFiles: (next) => {
				filesRef.current =
					typeof next === "function" ? next(filesRef.current) : next;
			},
			lspClientsRef: { current: {} },
			monacoRef: { current: monaco as never },
			openInLsp: () => undefined,
			pinnedLogLocationRef: { current: undefined },
			logSourceDecorationsRef: { current: undefined },
			setStatus: (status) => statuses.push(status),
			pruneDiagnosticsFor: (path) => pruned.push(path),
		}),
	);
	return { rendered, filesRef, activeLanguageRef, sent, statuses, pruned };
}

const file = (path: string): ProjectFile => ({
	path,
	uri: `file:///ws/src/${path}`,
	source: "",
});

const catalog = (main: string, b = "b"): ProjectFile[] => [
	{ ...file("main.zig"), source: main },
	{ ...file("a.zig"), source: "a" },
	{ ...file("b.zig"), source: b },
];

afterEach(() => vi.unstubAllGlobals());

describe("useProjectFiles", () => {
	it("deleting the active file re-adds the entry's tab when it was closed", async () => {
		vi.mocked(confirmAction).mockResolvedValue(true);
		const { rendered, pruned } = mount([file("main.zig"), file("extra.zig")]);
		act(() => rendered.result.current.selectFile("extra.zig"));
		// The entry's own tab goes away…
		act(() => rendered.result.current.closeTab("main.zig"));
		expect(rendered.result.current.openTabs).toEqual(["extra.zig"]);
		// …then the active file is deleted: the fallback to the entry must
		// bring its tab back, or the tab strip would be empty around an
		// active file.
		await act(() => rendered.result.current.deleteFile("extra.zig"));
		expect(rendered.result.current.activePath).toBe("main.zig");
		expect(rendered.result.current.openTabs).toEqual(["main.zig"]);
		// And the deleted file's diagnostics were pruned at operation time.
		expect(pruned).toEqual(["extra.zig"]);
	});

	it("reconciling the catalog reads back only the models whose file changed", () => {
		const models = new Map([
			["file:///ws/src/main.zig", fakeModel("main")],
			["file:///ws/src/a.zig", fakeModel("a")],
			["file:///ws/src/b.zig", fakeModel("b")],
		]);
		const monaco = {
			Uri: { parse: (uri: string) => uri },
			editor: { getModel: (uri: string) => models.get(uri) },
		};
		const { rendered } = mount([], monaco);
		act(() => rendered.result.current.reconcileCatalog(catalog("main")));
		const reads = () => [...models.values()].map((model) => model.reads);
		expect(reads()).toEqual([1, 1, 1]);
		// A keystroke in main.zig: the editor's model has the new text, and
		// so does the catalog. Every other model used to be read whole on
		// every keystroke.
		const main = models.get("file:///ws/src/main.zig");
		main?.setValue("main!");
		act(() => rendered.result.current.reconcileCatalog(catalog("main!")));
		expect(reads()).toEqual([2, 1, 1]);
		// A peer's edit of b.zig still reaches b's model.
		act(() => rendered.result.current.reconcileCatalog(catalog("main!", "b2")));
		expect(models.get("file:///ws/src/b.zig")?.getValue()).toBe("b2");
		// And a model changed behind the catalog's back is put right.
		models.get("file:///ws/src/a.zig")?.setValue("typed while away");
		act(() => rendered.result.current.reconcileCatalog(catalog("main!", "b2")));
		expect(models.get("file:///ws/src/a.zig")?.getValue()).toBe("a");
	});

	it("deletes nothing when the confirmation is cancelled", async () => {
		vi.mocked(confirmAction).mockResolvedValue(false);
		const { rendered, filesRef, sent } = mount([file("main.zig"), file("extra.zig")]);
		await act(() => rendered.result.current.deleteFile("extra.zig"));
		expect(vi.mocked(confirmAction)).toHaveBeenCalledWith(
			expect.objectContaining({ title: "Delete src/extra.zig?" }),
		);
		expect(filesRef.current.map((each) => each.path)).toEqual(["main.zig", "extra.zig"]);
		expect(sent.some((message) => message.type === "file.delete")).toBe(false);
	});

	it("refuses to create past the server's file cap, before the optimistic apply", () => {
		const many = Array.from({ length: MAX_PROJECT_FILES }, (_, index) =>
			file(`f${index}.zig`),
		);
		const { rendered, filesRef, sent, statuses } = mount(many);
		let created = true;
		act(() => {
			created = rendered.result.current.createFileNamed("uno-mas.zig");
		});
		expect(created).toBe(false);
		expect(statuses.at(-1)).toContain(`${MAX_PROJECT_FILES}`);
		expect(filesRef.current).toHaveLength(MAX_PROJECT_FILES);
		expect(sent.some((message) => message.type === "file.create")).toBe(false);
	});

	it("refuses an invalid path with the reason, before the optimistic apply", () => {
		const { rendered, filesRef, sent, statuses } = mount([file("main.zig")]);
		let created = true;
		act(() => {
			created = rendered.result.current.createFileNamed("bad#name.zig");
		});
		expect(created).toBe(false);
		expect(statuses.at(-1)).toBe("Invalid file path");
		expect(filesRef.current).toHaveLength(1);
		expect(sent).toHaveLength(0);
	});

	it("refuses a folder, a path through a file and a case variant, before the optimistic apply", () => {
		const { rendered, filesRef, sent, statuses } = mount([
			file("main.zig"),
			file("lib/a.zig"),
			file("util.zig"),
		]);
		const attempts: [string, boolean][] = [];
		act(() => {
			// Each of these the server refuses (EISDIR, ENOTDIR, or on macOS
			// a silent replace of main.zig); applied first, the phantom stayed
			// active and every keystroke errored.
			for (const path of ["lib", "main.zig/x.zig", "Main.zig", "LIB/A.zig"])
				attempts.push([path, rendered.result.current.createFileNamed(path)]);
		});
		expect(attempts.every(([, created]) => !created)).toBe(true);
		expect(statuses).toEqual([
			"lib is a folder",
			"main.zig is a file, not a folder",
			"File main.zig already exists",
			"File lib/a.zig already exists",
		]);
		expect(filesRef.current).toHaveLength(3);
		expect(sent).toHaveLength(0);
		expect(rendered.result.current.activePath).toBe("main.zig");
	});

	it("refuses a rename onto a case variant of another file, and allows one of its own name", () => {
		const { rendered, filesRef, sent, statuses } = mount([
			file("main.zig"),
			file("util.zig"),
		]);
		const { result } = rendered;
		act(() => result.current.renameFile("util.zig"));
		act(() => result.current.commitTreeDraft("Main.zig"));
		expect(result.current.treeDraftInvalid).toBe(true);
		expect(statuses.at(-1)).toBe("File main.zig already exists");
		expect(sent).toHaveLength(0);
		act(() => result.current.commitTreeDraft("Util.zig"));
		expect(filesRef.current.map((each) => each.path)).toEqual(["main.zig", "Util.zig"]);
		expect(sent.map((message) => message.type)).toEqual(["file.rename"]);
	});

	it("switches the active language without changing the default template", () => {
		const store = new Map([["atomis.language.v1", "rust"]]);
		vi.stubGlobal("localStorage", {
			getItem: (key: string) => store.get(key) ?? null,
			setItem: (key: string, value: string) => void store.set(key, value),
		});
		const { rendered, activeLanguageRef } = mount([
			file("main.zig"),
			file("main.go"),
		]);

		act(() => rendered.result.current.selectFile("main.go"));

		expect(activeLanguageRef.current).toBe("go");
		expect(store.get("atomis.language.v1")).toBe("rust");
	});
});
