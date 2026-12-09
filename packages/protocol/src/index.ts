import { z } from "zod";

/** A JSON wire value: what can travel over the Atomis WebSockets. */
export type JsonValue =
	| string
	| number
	| boolean
	| null
	| JsonValue[]
	| { [key: string]: JsonValue };

export const PROTOCOL_VERSION = 1 as const;
export const languages = ["zig", "rust", "go", "ts", "py", "c", "cpp"] as const;
export type Language = (typeof languages)[number];

export function entryFileFor(language: Language): string {
	if (language === "rust") return "main.rs";
	if (language === "go") return "main.go";
	if (language === "ts") return "main.ts";
	if (language === "py") return "main.py";
	if (language === "c") return "main.c";
	if (language === "cpp") return "main.cpp";
	return "main.zig";
}
export const MAX_SOURCE_BYTES = 1024 * 1024;
export const MAX_PROJECT_FILES = 64;
export const MAX_PROJECT_BYTES = 8 * 1024 * 1024;
export const MAX_RUNTIME_MESSAGE_BYTES = MAX_SOURCE_BYTES + 64 * 1024;
/** The Input text piped to a program's stdin (protocol.rs MAX_INPUT_BYTES). */
export const MAX_INPUT_BYTES = 512 * 1024;
/** One message of interactive input (protocol.rs MAX_TYPED_INPUT_BYTES). */
export const MAX_TYPED_INPUT_BYTES = 64 * 1024;
/**
 * The close code of a runtime socket a newer one for the same session
 * replaced (protocol.rs RUNTIME_REPLACED_CLOSE_CODE): reconnecting would
 * take the session back from it, and the two would trade it forever.
 */
export const RUNTIME_REPLACED_CLOSE_CODE = 4409;
/**
 * The close code of a runtime socket whose session's workspace is being
 * deleted (protocol.rs WORKSPACE_DELETING_CLOSE_CODE). Not the end: the
 * deletion can still fail. The client goes on as after any drop, and
 * recovering the session tells it how it ended — refused as gone, or a new
 * session of the workspace that is there after all.
 */
export const WORKSPACE_DELETING_CLOSE_CODE = 4411;

export const runStates = [
	"idle",
	"debouncing",
	"instrumenting",
	"compiling",
	"running",
	"testing",
	"succeeded",
	"compile_error",
	"runtime_error",
	"timed_out",
	"cancelled",
] as const;
export type RunState = (typeof runStates)[number];

export interface SourceRange {
	startLine: number;
	startColumn: number;
	endLine: number;
	endColumn: number;
	startByte: number;
	endByte: number;
}

export interface ProbeDescriptor {
	probeId: string;
	path?: string;
	name: string;
	supported: boolean;
	reason?: string;
	originalRange: SourceRange;
	insertionByte?: number;
	mode: "auto" | "manual";
}

export interface TestCase {
	testId: string;
	path: string;
	name: string;
	line: number;
	column: number;
}

export const testStatuses = [
	"passed",
	"failed",
	"skipped",
	"leaked",
	"timed_out",
] as const;
export type TestStatus = (typeof testStatuses)[number];

export interface TestResultEvent {
	type: "test.result";
	documentVersion: number;
	runId: string;
	testId?: string;
	name: string;
	status: TestStatus;
	durationMs: number;
	message?: string;
}

export interface TestSummaryEvent {
	type: "test.summary";
	documentVersion: number;
	runId: string;
	passed: number;
	failed: number;
	skipped: number;
	leaked: number;
	durationMs: number;
}

export interface AppDiagnostic {
	message: string;
	path?: string;
	severity: "error" | "warning" | "information" | "hint";
	line: number;
	column: number;
	endLine?: number;
	endColumn?: number;
	code?: string | number;
	source?: string;
}

export interface ProjectFile {
	path: string;
	uri: string;
	source: string;
}

export interface DocumentSnapshot {
	sessionId: string;
	version: number;
	uri: string;
	source: string;
	files: ProjectFile[];
	updatedAt: number;
}

export interface CreateSessionResponse {
	sessionId: string;
	authToken: string;
	language: Language;
	documentUri: string;
	zigVersion: string;
	zlsVersion: string;
	rustcVersion: string;
	cargoVersion: string;
	rustAnalyzerVersion: string;
	toolchains: Partial<Record<Language, { run: string; lsp: string }>>;
	initialSource: string;
	files: ProjectFile[];
	degraded: Partial<Record<string, string>>;
	/** What the kernel can enforce for this session. */
	sandboxSupport: SandboxSupport;
	/** Whether the session starts sandboxed. */
	sandbox: boolean;
	/** Set when the session is attached to a persistent workspace. */
	workspace?: WorkspaceMeta;
	/** The text piped to the program's stdin on every run. */
	input: string;
	/** The port the program listens on when run as a server (its PORT). */
	httpPort: number;
}

export const sandboxSupports = [
	"files+network",
	"files",
	"unsupported",
] as const;
export type SandboxSupport = (typeof sandboxSupports)[number];

export const workspaceScaffolds = ["demo", "minimal"] as const;
export type WorkspaceScaffold = (typeof workspaceScaffolds)[number];

/** The body of `POST /api/sessions` (protocol.rs `CreateSessionRequest`). */
export interface CreateSessionRequest {
	language?: Language;
	scaffold?: WorkspaceScaffold;
	/** Attach to a persistent workspace instead of a throwaway session. */
	workspace?: string;
	/** Restore a local mirror into a NEW scratch session only. */
	files?: { path: string; source: string }[];
	/** The new scratch session's Input text. Never a workspace's. */
	input?: string;
	/** Packages the new scratch session installs before its first run. */
	dependencies?: string[];
	/** The expired session of the same workspace this one replaces. */
	continues?: { sessionId: string; authToken: string };
}

/** A persistent workspace: files (and its toolchain caches) survive. */
export interface WorkspaceMeta {
	id: string;
	name: string;
	language: Language;
	createdAt: number;
	updatedAt: number;
}

/** Byte-accurate layout of one struct field, for the low-level peek panel. */
export interface ProbeFieldLayout {
	name: string;
	typeName: string;
	offset: number;
	size: number;
	preview: string;
}

export interface ProbeValueEvent {
	protocolVersion: 1;
	type: "probe_value";
	kind: "probe_value";
	sessionId: string;
	runId: string;
	documentVersion: number;
	probeId: string;
	path?: string;
	name: string;
	line: number;
	column: number;
	typeName: string;
	preview: string;
	truncated: boolean;
	sequence: number;
	timestamp: number;
	count: number;
	/** Bit width of integer/bool values (low-level languages only). */
	bits?: number;
	/** @sizeOf / sizeof of the value's type, when the runtime knows it. */
	sizeBytes?: number;
	/** @alignOf / alignof of the value's type, when the runtime knows it. */
	alignBytes?: number;
	/** Struct field layout with per-field previews (Zig runtime only). */
	fields?: ProbeFieldLayout[];
}

export interface LogSourceLocation {
	path?: string;
	line: number;
	column: number;
	executionIndex: number;
	loop?: {
		line: number;
		column: number;
		variable: string;
		value: string;
	};
}

export interface RunResult {
	instrumentationMs: number;
	compilationMs: number;
	executionMs: number;
	exitCode: number | null;
	signal: string | null;
	timedOut: boolean;
	cancelled: boolean;
	reason?: string;
}

const sessionId = z.string().regex(/^[a-f0-9]{32}$/);
export const projectPathSchema = z
	.string()
	.min(1)
	.max(240)
	.refine(
		(value) =>
			!value.startsWith("/") &&
			!value.includes("\\") &&
			// oxlint-disable-next-line no-control-regex -- rejecting control chars in paths is the point
			!/[\u0000-\u001F]/.test(value) &&
			value
				.split("/")
				.every((part) => part.length > 0 && part !== "." && part !== ".."),
		"Invalid project-relative path",
	);
const settings = z
	.object({
		autoRun: z.boolean(),
		autoInspect: z.boolean(),
		debounceMs: z.number().int().min(100).max(500),
		timeoutMs: z.number().int().min(100).max(10_000),
		manualProbeIds: z.array(z.string().min(1).max(128)).max(1000),
		/** Confine spawned processes to the workspace (Linux/Landlock). */
		sandbox: z.boolean().optional(),
		/** Let the program open outbound connections while confined. */
		network: z.boolean().optional(),
		/** Run the program as a server, reached through the session's HTTP proxy. */
		serve: z.boolean().optional(),
	})
	.strict();

/** A dependency as the workspace's manifest declares it. */
export interface Dependency {
	name: string;
	/** Empty when the manifest pins no version (path deps, zon URLs). */
	version: string;
	/** Required only through another module as far as the manifest says
	 * (Go's `// indirect`, which is also how `go get` writes a module the
	 * code does not import yet). */
	indirect?: boolean;
}

export type DepsState = "idle" | "installing" | "removing" | "failed";

/**
 * Package names reach a command line (as one argv entry, never through a
 * shell): no leading `-`, nothing a shell would read. Version specifiers
 * are part of a name — `requests>=2.31`, `fastapi[standard]>=0.115`.
 * Mirrors protocol.rs `DependencyName`, control characters included.
 */
const dependencyName = z
	.string()
	.min(1)
	.max(214)
	.regex(/^[^-\s"'`$;&|()\p{Cc}][^\s"'`$;&|()\p{Cc}]*$/u);

/** Whether the server would take `name` for an add (protocol.rs). */
export const isDependencyName = (name: string): boolean =>
	dependencyName.safeParse(name).success;

export const runtimeClientMessageSchema = z.discriminatedUnion("type", [
	z
		.object({
			type: z.literal("document.update"),
			sessionId,
			version: z.number().int().positive(),
			path: projectPathSchema.default("main.zig"),
			source: z.string().max(MAX_SOURCE_BYTES),
			/** The shared workspace revision this edit was built on. */
			baseRevision: z.number().int().nonnegative().optional(),
		})
		.strict(),
	z
		.object({
			type: z.literal("file.create"),
			sessionId,
			version: z.number().int().positive(),
			path: projectPathSchema,
			source: z.string().max(MAX_SOURCE_BYTES),
			baseRevision: z.number().int().nonnegative().optional(),
		})
		.strict(),
	z
		.object({
			type: z.literal("file.rename"),
			sessionId,
			version: z.number().int().positive(),
			path: projectPathSchema,
			newPath: projectPathSchema,
			baseRevision: z.number().int().nonnegative().optional(),
		})
		.strict(),
	z
		.object({
			type: z.literal("file.delete"),
			sessionId,
			version: z.number().int().positive(),
			path: projectPathSchema,
			baseRevision: z.number().int().nonnegative().optional(),
		})
		.strict(),
	z.object({
		type: z.literal("workspace.reset"), sessionId,
		version: z.number().int().positive(), scaffold: z.enum(["minimal", "demo"]),
		baseRevision: z.number().int().nonnegative().optional(),
	}).strict(),
	z
		.object({
			type: z.literal("run.request"),
			sessionId,
			version: z.number().int().positive(),
			reason: z.enum(["manual", "auto"]),
			language: z.enum(languages).optional(),
			// The program reads what is typed (stdin.write), not the Input.
			interactive: z.boolean().optional(),
		})
		.strict(),
	z
		.object({
			type: z.literal("stdin.write"),
			sessionId,
			data: z
				.string()
				.refine(
					(data) => new TextEncoder().encode(data).length <= MAX_TYPED_INPUT_BYTES,
					"Typed input exceeds 64 KiB",
				),
			eof: z.boolean().optional(),
		})
		.strict(),
	z.object({ type: z.literal("run.cancel"), sessionId }).strict(),
	z
		.object({
			type: z.literal("input.update"),
			sessionId,
			// Bytes, as the server counts them, not UTF-16 code units.
			text: z
				.string()
				.refine(
					(text) => new TextEncoder().encode(text).length <= MAX_INPUT_BYTES,
					"Input exceeds 512 KiB",
				),
		})
		.strict(),
	z
		.object({ type: z.literal("settings.update"), sessionId })
		.extend(settings.shape)
		.strict(),
	z.object({ type: z.literal("deps.list"), sessionId }).strict(),
	z
		.object({
			type: z.literal("deps.add"),
			sessionId,
			name: dependencyName,
		})
		.strict(),
	z
		.object({
			type: z.literal("deps.remove"),
			sessionId,
			name: dependencyName,
		})
		.strict(),
]);
export type RuntimeClientMessage = z.infer<typeof runtimeClientMessageSchema>;

export type RuntimeServerEvent =
	| { type: "document.saved"; documentVersion: number }
	/**
	 * An edit or file operation was not applied. A refused create, rename or
	 * delete carries the files the server holds, to undo it by.
	 */
	| { type: "document.refused"; documentVersion: number; files?: ProjectFile[] }
	| { type: "project.changed"; files: ProjectFile[]; revision: number }
	| {
			type: "deps.catalog";
			language: Language;
			supported: boolean;
			manifest?: string;
			inputHint?: string;
			runsUntrustedCode: boolean;
			dependencies: Dependency[];
	  }
	| {
			type: "deps.state";
			state: DepsState;
			name?: string;
			error?: string;
	  }
	| { type: "deps.output"; stream: "stdout" | "stderr"; chunk: string }
	/** How many sessions have this persistent workspace open, this one too. */
	| { type: "workspace.peers"; count: number }
	/** Another session sharing this workspace changed a file. */
	| { type: "document.changed"; path: string; source: string; revision: number }
	/** A write was refused: the workspace moved on underneath it. */
	| { type: "document.conflict"; path: string; revision: number }
	/**
	 * A setting changed on a device sharing this server. Carries only the
	 * keys that moved; a null value means the key was removed. `origin` is
	 * the id the saving tab sent with its save, so that tab can tell its own
	 * change from another device's; absent when the save carried none.
	 */
	| {
			type: "preferences.changed";
			preferences: Record<string, string | null>;
			origin?: string;
	  }
	| {
			type: "run.state";
			documentVersion: number;
			runId?: string;
			state: RunState;
	  }
	| {
			type: "project.files";
			documentVersion: number;
			files: ProjectFile[];
	  }
	| {
			type: "probe.catalog";
			documentVersion: number;
			probes: ProbeDescriptor[];
	  }
	| {
			type: "test.catalog";
			documentVersion: number;
			tests: TestCase[];
	  }
	| TestResultEvent
	| TestSummaryEvent
	| ProbeValueEvent
	| {
			type: "output";
			documentVersion: number;
			runId: string;
			stream: "stdout" | "stderr";
			category: "program" | "error";
			chunk: string;
			sourceLocation?: LogSourceLocation;
	  }
	| {
			type: "diagnostics";
			documentVersion: number;
			owner: string;
			diagnostics: AppDiagnostic[];
	  }
	| {
			/** This run's program reads typed input (stdin.write) while it runs. */
			type: "stdin.open";
			documentVersion: number;
			runId: string;
	  }
	| {
			type: "run.finished";
			documentVersion: number;
			runId: string;
			result: RunResult;
	  }
	| { type: "lsp.capabilities"; capabilities: Record<string, JsonValue> }
	| {
			type: "server.error";
			recoverable: boolean;
			message: string;
			details?: string;
	  };

export const defaultCSource = `#include <stdio.h>

int apply_tax(int price, int tax) {
	return price + tax;
}

int main(void) {
	int price = 40;
	int tax = 3;
	int total = apply_tax(price, tax);
	int values[3] = {price, tax, total};

	printf("total: %d\\n", values[2]);
	return 0;
}
`;

export const defaultCTestSource = `#include <assert.h>

int apply_tax(int price, int tax);

// test_* functions run after main(): check the tests panel →
void test_apply_tax_adds_the_tax(void) {
	assert(apply_tax(40, 3) == 43);
}

void test_apply_tax_with_zero_tax(void) {
	assert(apply_tax(40, 0) == 40);
}
`;

export const defaultCppSource = `#include <iostream>
#include <string>

int apply_tax(int price, int tax) {
	return price + tax;
}

int main() {
	int price = 40;
	int tax = 3;
	int total = apply_tax(price, tax);
	std::string label = "total";

	std::cout << label << ": " << total << "\\n";
	return 0;
}
`;

export const defaultCppTestSource = `#include <cassert>

int apply_tax(int price, int tax);

// test_* functions run after main(): check the tests panel →
void test_apply_tax_adds_the_tax() {
	assert(apply_tax(40, 3) == 43);
}

void test_apply_tax_with_zero_tax() {
	assert(apply_tax(40, 0) == 40);
}
`;

export const defaultPySource = `def apply_tax(price, tax):
    return price + tax


price = 40
tax = 3
total = apply_tax(price, tax)
values = [price, tax, total]

print("total:", values[2])
`;

export const defaultPyTestSource = `from main import apply_tax


# test_* functions run after the program: check the panel →
def test_apply_tax_adds_the_tax():
    assert apply_tax(40, 3) == 43


def test_apply_tax_with_zero_tax():
    assert apply_tax(40, 0) == 40
`;

export const defaultTsSource = `export function applyTax(price: number, tax: number): number {
	return price + tax;
}

const price: number = 40;
const tax: number = 3;
const total = applyTax(price, tax);
const values = [price, tax, total];

console.log("total:", values[2]);
`;

export const defaultTsTestSource = `import { test } from "node:test";
import assert from "node:assert/strict";
import { applyTax } from "./main.ts";

// node:test tests run after the program: check the panel →
test("applyTax adds the tax", () => {
	assert.equal(applyTax(40, 3), 43);
});

test("applyTax with zero tax", () => {
	assert.equal(applyTax(40, 0), 40);
});
`;

export const defaultGoSource = `package main

import "fmt"

func main() {
	price := 40
	tax := 3
	total := applyTax(price, tax)
	values := []int{price, tax, total}

	fmt.Println("total:", values[2])
}

func applyTax(price int, tax int) int {
	return price + tax
}
`;

export const defaultGoTestSource = `package main

import "testing"

// TestXxx functions run after main(): check the tests panel →
func TestApplyTaxAddsTheTax(t *testing.T) {
	if applyTax(40, 3) != 43 {
		t.Fatalf("esperado 43, recibido %d", applyTax(40, 3))
	}
}

func TestApplyTaxWithZeroTax(t *testing.T) {
	if applyTax(40, 0) != 40 {
		t.Fatalf("esperado 40, recibido %d", applyTax(40, 0))
	}
}
`;

export const defaultRustSource = `fn main() {
    let price: i32 = 40;
    let tax: i32 = 3;
    let total = apply_tax(price, tax);
    let values = [price, tax, total];

    let _ = values;
}

fn apply_tax(price: i32, tax: i32) -> i32 {
    price + tax
}

// #[test] blocks run after main(): check the tests panel →
#[test]
fn apply_tax_adds_the_tax() {
    assert_eq!(43, apply_tax(40, 3));
}

#[test]
fn apply_tax_with_zero_tax() {
    assert_eq!(40, apply_tax(40, 0));
}
`;

export const defaultSource = `const std = @import("std");

pub fn main() void {
    const price: i32 = 40;
    const tax: i32 = 3;
    const total = price + tax;
    const values = [_]i32{ price, tax, total };

    _ = values;
}

fn applyTax(price: i32, tax: i32) i32 {
    return price + tax;
}

// Test blocks run after main(): check the tests panel →
test "applyTax adds the tax" {
    try std.testing.expectEqual(@as(i32, 43), applyTax(40, 3));
}

test "applyTax with zero tax" {
    try std.testing.expectEqual(@as(i32, 40), applyTax(40, 0));
}
`;
