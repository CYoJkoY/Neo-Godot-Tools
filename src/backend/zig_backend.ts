/**
 * Client for the Zig analysis sidecar.
 *
 * One adapter owns at most one child process. Requests are multiplexed over the
 * Content-Length framed JSON-RPC stream, and every failure path settles each
 * pending callback exactly once.
 */

import { type ChildProcessWithoutNullStreams, spawn } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import type { Writable } from "node:stream";

import type {
	GDScriptDeclaration,
	GDScriptDiagnostic,
	GDScriptEnumMember,
	GDScriptNodeKind,
	GDScriptParameter,
	GDScriptParseResult,
	GDScriptScript,
	SourcePosition,
	SourceRange,
} from "../analyzer/ast.js";
import type { GDScriptToken, GDScriptTokenKind } from "../analyzer/lexer.js";
import {
	createNativeDocumentClient,
	type NativeDocumentHighlight,
	type NativeDocumentHighlights,
	type NativeFoldingRange,
	type NativeFoldingRanges,
	type NativeDocumentClient,
	type NativeDocumentDefinition,
	type NativeDocumentDefinitions,
	type NativeDocumentCompletion,
	type NativeDocumentCompletions,
	type NativeDocumentHover,
	type NativeDocumentHovers,
	type NativeDocumentReference,
	type NativeDocumentReferences,
	type NativeDocumentRenameEdit,
	type NativeDocumentRenames,
	type NativeDocumentResponse,
	type NativeDocumentSignature,
	type NativeDocumentSignatures,
	type NativeDocumentSymbol,
} from "./native_documents.js";

const PROTOCOL_VERSION = 1;
const MAX_RESTART_ATTEMPTS = 3;
const RESTART_DELAY_MS = 250;
const HEALTH_TIMEOUT_MS = 5000;
const SHUTDOWN_GRACE_MS = 1000;
const STDERR_TAIL_LIMIT = 8192;
const MAX_RESPONSE_HEADER_BYTES = 8 * 1024;
const MAX_RESPONSE_BODY_BYTES = 256 * 1024 * 1024;
const MAX_REQUEST_BODY_BYTES = 16 * 1024 * 1024;
const BACKEND_EXECUTABLE_NAME = "neo-godot-backend";
const EXECUTABLE_ENVIRONMENT_KEY = "NEO_GODOT_TOOLS_ZIG_BACKEND";
const REQUIRE_BACKEND_ENVIRONMENT_KEY = "NEO_GODOT_TOOLS_REQUIRE_ZIG_BACKEND";
const LINE_FEED = 0x0a;
const CARRIAGE_RETURN = 0x0d;

export interface ZigBackendOptions {
	readonly onDiagnostic?: (message: string) => void;
	readonly workspace?: Promise<{ readonly rootUri?: string; readonly godotVersion?: string }>;
}

export interface ZigBackendTokenOptions {
	readonly signal?: AbortSignal;
}

export interface ZigBackendSymbolInput {
	readonly name: string;
	readonly start: number;
	readonly end: number;
}

export interface ZigBackendFileSymbols {
	readonly uri: string;
	readonly symbols: readonly ZigBackendSymbolInput[];
}

export interface ZigBackendIngestedFile {
	readonly uri: string;
	readonly ids: Uint32Array;
}

export interface ZigBackendIngestResult {
	readonly revision: number;
	readonly files: readonly ZigBackendIngestedFile[];
}

export interface ZigBackendDigest {
	readonly revision: number;
	readonly files: number;
	readonly symbols: number;
}

/** One row of the dashboard's module table. */
export interface ZigBackendModuleStatus {
	/** Stable wire identifier, for example `lexer`. */
	readonly name: string;
	/** Display name supplied by the backend, for example `Lexer`. */
	readonly label: string;
	/** Language that executes the module, for example `zig`. */
	readonly driver: string;
	readonly requests: number;
	readonly meanMicros: number;
	readonly maxMicros: number;
}

/** Self-report returned by the `status` method. */
export interface ZigBackendStatus {
	readonly backendVersion: string;
	readonly zigVersion: string;
	readonly protocolVersion: number;
	readonly uptimeMs: number;
	/** Scratch arena capacity of the most recent request, in bytes. */
	readonly scratchLastBytes: number;
	/** Largest scratch capacity any request has held, in bytes. */
	readonly scratchPeakBytes: number;
	readonly modules: readonly ZigBackendModuleStatus[];
}

export interface ZigBackendCapabilities {
	readonly lex: boolean;
	readonly parse: boolean;
	readonly symbols: boolean;
	readonly status: boolean;
	readonly documents?: boolean;
	readonly declarations?: boolean;
	readonly references?: boolean;
	readonly rename?: boolean;
	readonly highlights?: boolean;
	readonly definition?: boolean;
	readonly hover?: boolean;
	readonly signatureHelp?: boolean;
		readonly completion?: boolean;
	readonly foldingRange?: boolean;
	readonly workspace?: boolean;
	readonly workspaceMetadata?: boolean;
}

export interface ZigBackendFileChange {
	readonly uri: string;
	readonly type: 1 | 2 | 3;
}

const workspaceFileUri = (uri: string): string => {
	const url = new URL(uri);
	if (url.protocol !== "file:" || url.search || url.hash) return uri;
	const pathname = decodeURIComponent(url.pathname);
	return `file://${url.host}${encodeURI(pathname).replace(/[#?]/g, encodeURIComponent)}`;
};

/** One file's utf16 source for the Zig workspace index. */
export interface ZigWorkspaceFile {
	readonly uri: string;
	readonly source: string;
}

/** A location in the workspace index result set, decoded from the RPC range. */
export interface ZigWorkspaceLocation {
	readonly uri: string;
	readonly offset: number;
	readonly endOffset: number;
}

export interface ZigWorkspaceQueryResult {
	readonly resolved: boolean;
	readonly locations: readonly ZigWorkspaceLocation[];
}

export interface ZigBackend {
	documentSymbols?(
		uri: string,
		source: string,
		version: number,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentSymbol[]>;
	queryDeclarations?(
		uri: string,
		source: string,
		version: number,
		parent: number | null,
		name?: string,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentSymbol[]>;
	queryReferences?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		includeDeclaration: boolean,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentReference[]>;
	renameDocument?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		newName: string,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentRenameEdit[]>;
	queryHighlights?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentHighlight[]>;
	queryFoldingRanges?(
		uri: string,
		source: string,
		version: number,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeFoldingRange[]>;
	queryDefinition?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<NativeDocumentDefinition | undefined>;
	queryHover?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<NativeDocumentHover | undefined>;
	querySignatureHelp?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<NativeDocumentSignature | undefined>;
	queryCompletion?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<readonly NativeDocumentCompletion[]>;
	/**
	 * Mirrors the whole workspace into the Zig index at `revision`. Every
	 * mutation must move the revision forward; a stale revision is rejected.
	 */
	syncWorkspaceFiles?(
		revision: number,
		files: readonly ZigWorkspaceFile[],
		options?: ZigBackendTokenOptions,
	): Promise<void>;
	/** Removes files from the workspace index; the whole removal shares `revision`. */
	removeWorkspaceFiles?(
		revision: number,
		uris: readonly string[],
		options?: ZigBackendTokenOptions,
	): Promise<void>;
	queryWorkspaceDefinition?(
		revision: number,
		uri: string,
		offset: number,
		options?: ZigBackendTokenOptions,
	): Promise<ZigWorkspaceQueryResult>;
	queryWorkspaceReferences?(
		revision: number,
		uri: string,
		offset: number,
		includeDeclaration: boolean,
		options?: ZigBackendTokenOptions & { readonly newName?: string },
	): Promise<ZigWorkspaceQueryResult>;
	readEmbeddedScript?(uri: string, options?: ZigBackendTokenOptions): Promise<string | undefined>;
	notifyWorkspaceFiles?(changes: readonly ZigBackendFileChange[]): Promise<void>;
	closeDocument?(uri: string): Promise<void>;
	lex(source: string, options?: ZigBackendTokenOptions): Promise<GDScriptToken[]>;
	parse(source: string, options?: ZigBackendTokenOptions): Promise<GDScriptParseResult>;
	readonly capabilities: ZigBackendCapabilities;
	ingestSymbols(
		revision: number,
		files: readonly ZigBackendFileSymbols[],
		options?: ZigBackendTokenOptions,
	): Promise<ZigBackendIngestResult>;
	removeSymbols(revision: number, uri: string, options?: ZigBackendTokenOptions): Promise<number>;
	querySymbols(revision: number, query: string, options?: ZigBackendTokenOptions): Promise<Uint32Array>;
	digestSymbols(options?: ZigBackendTokenOptions): Promise<ZigBackendDigest>;
	clearSymbols(revision: number, options?: ZigBackendTokenOptions): Promise<number>;
	/** Runtime counters for the dashboard; requires the `status` capability. */
	status(options?: ZigBackendTokenOptions): Promise<ZigBackendStatus>;
	/** Spawns the sidecar and completes its health handshake without a request. */
	start(): Promise<void>;
	shutdown(): Promise<void>;
}

export type ZigBackendExecutableResolution =
	| { readonly kind: "resolved"; readonly executable: string }
	| { readonly kind: "missing"; readonly message: string; readonly candidates: readonly string[] }
	| { readonly kind: "invalid-environment"; readonly message: string };

interface PendingRequest {
	readonly resolve: (value: unknown) => void;
	readonly reject: (error: Error) => void;
	readonly cleanup: () => void;
}

interface RestartGate {
	readonly release: () => void;
	handle: ReturnType<typeof setTimeout> | undefined;
}

interface ResponseFrameState {
	headerBytes: number;
	contentLength: number | undefined;
	awaitingBody: boolean;
}

interface ProcessListeners {
	readonly onStdout: (chunk: Buffer) => void;
	readonly onStderr: (chunk: Buffer) => void;
	readonly onExit: (code: number | null, signal: NodeJS.Signals | null) => void;
	readonly onError: (error: Error) => void;
	readonly onStdinError: (error: Error) => void;
	readonly onStdoutError: (error: Error) => void;
	readonly onStderrError: (error: Error) => void;
}

interface BackendProcess {
	readonly child: ChildProcessWithoutNullStreams;
	lspInitialized?: boolean;
	finalized: boolean;
	stdoutChunks: Buffer[];
	stdoutBytes: number;
	stderrTail: Buffer;
	frame: ResponseFrameState;
	listeners: ProcessListeners | undefined;
}

interface Lifecycle {
	disposed: boolean;
	child: BackendProcess | undefined;
	startup: Promise<void> | undefined;
	readonly pending: Map<number, PendingRequest>;
	nextRequestId: number;
	startAttempts: number;
	restartsUsed: number;
	restartGate: RestartGate | undefined;
	shutdownPromise: Promise<void> | undefined;
	shutdownResolve: (() => void) | undefined;
	shutdownTimer: ReturnType<typeof setTimeout> | undefined;
	capabilities: ZigBackendCapabilities;
	capabilitiesKnown: boolean;
}

type SpawnResult =
	| { readonly kind: "spawned"; readonly child: ChildProcessWithoutNullStreams }
	| { readonly kind: "failed"; readonly error: Error };

type StartReservation =
	| { readonly kind: "reserved"; readonly restart: boolean }
	| { readonly kind: "exhausted"; readonly error: Error };

type JsonParseResult = { readonly kind: "parsed"; readonly value: unknown } | { readonly kind: "invalid" };

const isRecord = (value: unknown): value is Readonly<Record<string, unknown>> =>
	typeof value === "object" && value !== null && !Array.isArray(value);

const asError = (value: unknown): Error => (value instanceof Error ? value : new Error(String(value)));

const hasOwn = (record: Readonly<Record<string, unknown>>, key: string): boolean =>
	Object.prototype.hasOwnProperty.call(record, key);

const isDefined = <T>(value: T | undefined): value is T => value !== undefined;

const pathApiFor = (platform: NodeJS.Platform): path.PlatformPath => (platform === "win32" ? path.win32 : path.posix);

const executableNameFor = (platform: NodeJS.Platform): string =>
	platform === "win32" ? `${BACKEND_EXECUTABLE_NAME}.exe` : BACKEND_EXECUTABLE_NAME;

const withExecutableExtension = (candidate: string, platform: NodeJS.Platform): string => {
	if (platform !== "win32") return candidate;
	return candidate.toLowerCase().endsWith(".exe") ? candidate : `${candidate}.exe`;
};

const missingExecutableMessage = (candidates: readonly string[]): string =>
	`Zig backend executable was not found. Build it with "npm run build:backend" and checked: ${candidates.join(", ")}.`;

/**
 * Resolves the sidecar from an explicit environment and file lookup so tests can
 * exercise the security rules without depending on the host installation.
 */
export const resolveZigBackendExecutable = (
	baseDirectory: string,
	environment: Readonly<Record<string, string | undefined>>,
	platform: NodeJS.Platform,
	isFile: (candidate: string) => boolean,
): ZigBackendExecutableResolution => {
	const pathApi = pathApiFor(platform);
	const override = environment[EXECUTABLE_ENVIRONMENT_KEY];
	if (override !== undefined) {
		if (override.length === 0 || !pathApi.isAbsolute(override)) {
			return {
				kind: "invalid-environment",
				message: `${EXECUTABLE_ENVIRONMENT_KEY} must be an absolute path; received ${JSON.stringify(override)}.`,
			};
		}
		const executable = withExecutableExtension(override, platform);
		if (!isFile(executable)) {
			return { kind: "missing", message: missingExecutableMessage([executable]), candidates: [executable] };
		}
		return { kind: "resolved", executable };
	}

	const executableName = executableNameFor(platform);
	const candidates = Array.from(
		new Set([
			pathApi.resolve(baseDirectory, "../../../backend/zig-out/bin", executableName),
			pathApi.resolve(baseDirectory, "../../backend/zig-out/bin", executableName),
			pathApi.resolve(baseDirectory, "../backend/zig-out/bin", executableName),
		]),
	);
	const executable = candidates.find(isFile);
	if (executable === undefined) {
		return { kind: "missing", message: missingExecutableMessage(candidates), candidates };
	}
	return { kind: "resolved", executable };
};

const isRegularFile = (candidate: string): boolean => {
	try {
		return fs.statSync(candidate).isFile();
	} catch {
		return false;
	}
};

const resolveInstalledExecutable = (): ZigBackendExecutableResolution =>
	resolveZigBackendExecutable(__dirname, process.env, process.platform, isRegularFile);

const reportDiagnostic = (options: ZigBackendOptions, message: string): void => {
	const handler = options.onDiagnostic;
	if (handler === undefined) return;
	try {
		handler(message);
	} catch (error: unknown) {
		console.error("Zig backend diagnostic handler failed.", error);
	}
};

const createShutdownError = (): Error => new Error("Zig backend is shut down.");

const createAbortError = (): Error => {
	const error = new Error("Zig backend request was cancelled.");
	error.name = "AbortError";
	return error;
};

const createFrameState = (): ResponseFrameState => ({
	headerBytes: 0,
	contentLength: undefined,
	awaitingBody: false,
});

const createProcessState = (child: ChildProcessWithoutNullStreams): BackendProcess => ({
	child,
	finalized: false,
	stdoutChunks: [],
	stdoutBytes: 0,
	stderrTail: Buffer.alloc(0),
	frame: createFrameState(),
	listeners: undefined,
});

const appendStdout = (state: BackendProcess, chunk: Buffer): void => {
	if (chunk.length === 0) return;
	state.stdoutChunks.push(chunk);
	state.stdoutBytes += chunk.length;
};

const resetStdout = (state: BackendProcess): void => {
	state.stdoutChunks = [];
	state.stdoutBytes = 0;
};

interface StdoutPrefix {
	readonly parts: readonly Buffer[];
	readonly rest: Buffer[];
}

/**
 * Splits the leading `count` bytes off the retained chunks without copying
 * anything past that prefix.
 */
const collectStdoutPrefix = (chunks: readonly Buffer[], count: number): StdoutPrefix => {
	const split = chunks.reduce<{ parts: Buffer[]; rest: Buffer[]; remaining: number }>(
		(accumulator, chunk) => {
			if (accumulator.remaining === 0) {
				accumulator.rest.push(chunk);
				return accumulator;
			}
			if (chunk.length <= accumulator.remaining) {
				accumulator.parts.push(chunk);
				accumulator.remaining -= chunk.length;
				return accumulator;
			}
			accumulator.parts.push(chunk.subarray(0, accumulator.remaining));
			accumulator.rest.push(chunk.subarray(accumulator.remaining));
			accumulator.remaining = 0;
			return accumulator;
		},
		{ parts: [], rest: [], remaining: count },
	);
	return { parts: split.parts, rest: split.rest };
};

/** Removes and returns exactly `count` leading bytes, or undefined when they have not arrived yet. */
const takeStdout = (state: BackendProcess, count: number): Buffer | undefined => {
	if (count === 0) return Buffer.alloc(0);
	if (state.stdoutBytes < count) return undefined;
	const { parts, rest } = collectStdoutPrefix(state.stdoutChunks, count);
	const prefix = parts.length === 1 ? parts[0] : Buffer.concat(parts, count);
	state.stdoutChunks = rest;
	state.stdoutBytes -= count;
	return prefix;
};

interface LineFeedScan {
	readonly found: boolean;
	readonly offset: number;
}

/** Finds the first LF among retained chunks, stopping once the header size limit is passed. */
const findLineFeed = (chunks: readonly Buffer[], headerBytes: number): LineFeedScan =>
	chunks.reduce<LineFeedScan>(
		(scan, chunk) => {
			const withinLimit = scan.offset + headerBytes <= MAX_RESPONSE_HEADER_BYTES;
			if (scan.found || !withinLimit) return scan;
			const local = chunk.indexOf(LINE_FEED);
			if (local !== -1) return { found: true, offset: scan.offset + local };
			return { found: false, offset: scan.offset + chunk.length };
		},
		{ found: false, offset: 0 },
	);

const appendStderrTail = (tail: Buffer, chunk: Buffer): Buffer => {
	if (chunk.length >= STDERR_TAIL_LIMIT) return Buffer.from(chunk.subarray(chunk.length - STDERR_TAIL_LIMIT));
	const combined = Buffer.concat([tail, chunk]);
	if (combined.length <= STDERR_TAIL_LIMIT) return combined;
	return Buffer.from(combined.subarray(combined.length - STDERR_TAIL_LIMIT));
};

const reserveStartAttempt = (lifecycle: Lifecycle): StartReservation => {
	const restart = lifecycle.startAttempts > 0;
	if (restart && lifecycle.restartsUsed >= MAX_RESTART_ATTEMPTS) {
		return {
			kind: "exhausted",
			error: new Error(`Zig backend restarted ${MAX_RESTART_ATTEMPTS} times and is disabled for this session.`),
		};
	}
	lifecycle.startAttempts += 1;
	if (restart) lifecycle.restartsUsed += 1;
	return { kind: "reserved", restart };
};

const waitForRestartWindow = (lifecycle: Lifecycle): Promise<void> => {
	const gate = { release: (): void => {}, handle: undefined as ReturnType<typeof setTimeout> | undefined };
	const wait = new Promise<void>((resolve) => {
		const release = (): void => {
			if (gate.handle !== undefined) clearTimeout(gate.handle);
			gate.handle = undefined;
			if (lifecycle.restartGate === gate) lifecycle.restartGate = undefined;
			resolve();
		};
		gate.release = release;
		lifecycle.restartGate = gate;
		gate.handle = setTimeout(release, RESTART_DELAY_MS);
	});
	return wait;
};

const cancelRestartWindow = (lifecycle: Lifecycle): void => {
	const gate = lifecycle.restartGate;
	if (gate === undefined) return;
	lifecycle.restartGate = undefined;
	gate.release();
};

const attemptSpawn = (executable: string): SpawnResult => {
	try {
		const child = spawn(executable, [], { stdio: ["pipe", "pipe", "pipe"], windowsHide: true });
		return { kind: "spawned", child };
	} catch (error: unknown) {
		return { kind: "failed", error: asError(error) };
	}
};

const writeFramedBody = (stream: Writable, body: Buffer, onWriteError: (error: Error) => void): void => {
	if (stream.destroyed) {
		onWriteError(new Error("Zig backend stdin is closed."));
		return;
	}
	const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "ascii");
	const frame = Buffer.concat([header, body]);
	try {
		stream.write(frame, (error: Error | null | undefined) => {
			if (error !== null && error !== undefined) onWriteError(error);
		});
	} catch (error: unknown) {
		onWriteError(asError(error));
	}
};

const sendNotification = (state: BackendProcess, method: string, params?: object): void => {
	const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", method, params }), "utf8");
	writeFramedBody(state.child.stdin, body, (error) => state.child.stdin.destroy(error));
};

const takePending = (lifecycle: Lifecycle, id: number): PendingRequest | undefined => {
	const entry = lifecycle.pending.get(id);
	if (entry === undefined) return undefined;
	lifecycle.pending.delete(id);
	return entry;
};

const settlePending = (lifecycle: Lifecycle, id: number, value: unknown): void => {
	const entry = takePending(lifecycle, id);
	if (entry === undefined) return;
	entry.cleanup();
	entry.resolve(value);
};

const failPending = (lifecycle: Lifecycle, id: number, error: Error): void => {
	const entry = takePending(lifecycle, id);
	if (entry === undefined) return;
	entry.cleanup();
	entry.reject(error);
};

const rejectAllPending = (lifecycle: Lifecycle, error: Error): void => {
	const entries = Array.from(lifecycle.pending.values());
	lifecycle.pending.clear();
	entries.reduce<void>((accumulator, entry) => {
		entry.cleanup();
		entry.reject(error);
		return accumulator;
	}, undefined);
};

const allocateRequestId = (lifecycle: Lifecycle): number => {
	const id = lifecycle.nextRequestId;
	lifecycle.nextRequestId += 1;
	return id;
};

const writeCancelNotification = (lifecycle: Lifecycle, state: BackendProcess, id: number): void => {
	if (state.finalized || lifecycle.child !== state) return;
	const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", method: "$/cancelRequest", params: { id } }), "utf8");
	writeFramedBody(state.child.stdin, body, () => {
		/* The local promise is already settled; process failure is reported by the exit handler. */
	});
};

const sendRequestOnProcess = (
	lifecycle: Lifecycle,
	state: BackendProcess,
	method: string,
	params: Readonly<Record<string, unknown>> | undefined,
	timeoutMs: number | undefined,
	signal: AbortSignal | undefined,
): Promise<unknown> => {
	if (state.finalized || lifecycle.child !== state) {
		return Promise.reject(new Error("Zig backend process is not available."));
	}
	if (signal?.aborted === true) return Promise.reject(createAbortError());

	const id = allocateRequestId(lifecycle);
	const request: Record<string, unknown> = { jsonrpc: "2.0", id, method };
	if (params !== undefined) request["params"] = params;
	const serialized = JSON.stringify(request);
	if (serialized === undefined) return Promise.reject(new Error("Unable to serialize the Zig backend request."));
	const body = Buffer.from(serialized, "utf8");
	if (body.length > MAX_REQUEST_BODY_BYTES) {
		return Promise.reject(
			new Error(
				`Zig backend request body is ${body.length} bytes and exceeds the ${MAX_REQUEST_BODY_BYTES} byte limit.`,
			),
		);
	}

	return new Promise<unknown>((resolve, reject) => {
		const timer = { handle: undefined as ReturnType<typeof setTimeout> | undefined };
		const abort = { listener: undefined as (() => void) | undefined };
		const cleanup = (): void => {
			if (timer.handle !== undefined) clearTimeout(timer.handle);
			timer.handle = undefined;
			if (abort.listener !== undefined && signal !== undefined) {
				signal.removeEventListener("abort", abort.listener);
				abort.listener = undefined;
			}
		};
		const entry: PendingRequest = { resolve, reject, cleanup };
		lifecycle.pending.set(id, entry);

		if (signal !== undefined) {
			const listener = (): void => {
				const active = takePending(lifecycle, id);
				if (active === undefined) return;
				active.cleanup();
				active.reject(createAbortError());
				writeCancelNotification(lifecycle, state, id);
			};
			abort.listener = listener;
			signal.addEventListener("abort", listener, { once: true });
			if (signal.aborted) {
				listener();
				return;
			}
		}

		if (timeoutMs !== undefined) {
			timer.handle = setTimeout(() => {
				failPending(lifecycle, id, new Error(`Zig backend request timed out after ${timeoutMs} ms.`));
			}, timeoutMs);
		}

		writeFramedBody(state.child.stdin, body, (error) => failPending(lifecycle, id, error));
	});
};

const isTokenKind = (value: unknown): value is GDScriptTokenKind => {
	switch (value) {
		case "identifier":
		case "number":
		case "string":
		case "operator":
		case "punctuation":
		case "newline":
		case "eof":
			return true;
		default:
			return false;
	}
};

const readOffset = (record: Readonly<Record<string, unknown>>, key: string): number | undefined => {
	const value = record[key];
	return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : undefined;
};

const BASE64_PATTERN = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/;
const UTF16LE_BYTES_PER_CODE_UNIT = 2;

/** Decodes canonical base64 that must contain a whole number of UTF-16 code units. */
export const decodeBase64Utf16 = (encoded: unknown): string | undefined => {
	if (typeof encoded !== "string") return undefined;
	if (encoded.length % 4 !== 0 || !BASE64_PATTERN.test(encoded)) return undefined;
	const bytes = Buffer.from(encoded, "base64");
	if (bytes.length % UTF16LE_BYTES_PER_CODE_UNIT !== 0) return undefined;
	if (bytes.toString("base64") !== encoded) return undefined;
	return bytes.toString("utf16le");
};

const parseToken = (value: unknown): GDScriptToken | undefined => {
	if (!isRecord(value)) return undefined;
	const kind = value["kind"];
	const encoded = value["valueBase64"];
	const decodedValue = decodeBase64Utf16(encoded);
	const start = readOffset(value, "start");
	const end = readOffset(value, "end");
	const line = readOffset(value, "line");
	const character = readOffset(value, "character");
	const indent = readOffset(value, "indent");
	if (!isTokenKind(kind) || decodedValue === undefined) return undefined;
	if (start === undefined || end === undefined || line === undefined) return undefined;
	if (character === undefined || indent === undefined) return undefined;
	return {
		kind,
		value: decodedValue,
		start,
		end,
		line,
		character,
		indent,
	};
};

const parseLexResult = (value: unknown): GDScriptToken[] | undefined => {
	if (!isRecord(value)) return undefined;
	const encodedTokens = value["tokens"];
	if (!Array.isArray(encodedTokens)) return undefined;
	const tokens = encodedTokens.map((entry: unknown) => parseToken(entry)).filter(isDefined);
	if (tokens.length !== encodedTokens.length) return undefined;
	return tokens;
};

const isNodeKind = (value: unknown): value is GDScriptNodeKind => {
	switch (value) {
		case "script":
		case "class":
		case "class_name":
		case "extends":
		case "signal":
		case "enum":
		case "constant":
		case "variable":
		case "function":
			return true;
		default:
			return false;
	}
};

const decodePosition = (value: unknown): SourcePosition | undefined => {
	if (!isRecord(value)) return undefined;
	const offset = readOffset(value, "offset");
	const line = readOffset(value, "line");
	const character = readOffset(value, "character");
	if (offset === undefined || line === undefined || character === undefined) return undefined;
	return { offset, line, character };
};

const decodeRange = (value: unknown): SourceRange | undefined => {
	if (!isRecord(value)) return undefined;
	const start = decodePosition(value["start"]);
	const end = decodePosition(value["end"]);
	if (start === undefined || end === undefined) return undefined;
	return { start, end };
};

const decodeDocumentSymbol = (entry: unknown, index: number): NativeDocumentSymbol | undefined => {
	if (!isRecord(entry)) return undefined;
	const name = decodeBase64Utf16(entry["nameBase64"]);
	const detail = decodeBase64Utf16(entry["detailBase64"]);
	const kind = entry["kind"];
	const range = decodeRange(entry["range"]);
	const nameOffset = readOffset(entry, "nameOffset");
	const parent = entry["parent"] === null ? null : readOffset(entry, "parent");
	if (name === undefined || detail === undefined || range === undefined || nameOffset === undefined) return undefined;
	if (kind !== "enum_member" && (!isNodeKind(kind) || kind === "script" || kind === "extends")) return undefined;
	if (parent === undefined || (parent !== null && parent >= index)) return undefined;
	if (
		range.start.offset > range.end.offset ||
		nameOffset < range.start.offset ||
		nameOffset + name.length > range.end.offset
	)
		return undefined;
	return { name, detail, kind, range, nameOffset, parent };
};

export const decodeDocumentResult = (value: unknown): NativeDocumentResponse | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	if (version === undefined) return undefined;
	if (value["indices"] !== undefined) {
		if (!Array.isArray(value["indices"]) || value["symbols"] !== undefined || value["changes"] !== undefined) {
			return undefined;
		}
		const indices = value["indices"];
		if (indices.some((index: unknown) => typeof index !== "number" || !Number.isSafeInteger(index) || index < 0)) {
			return undefined;
		}
		return { version, indices: indices as number[] };
	}
	if (Array.isArray(value["symbols"]) && value["changes"] === undefined) {
		const symbols = value["symbols"].map((entry: unknown, index: number) => decodeDocumentSymbol(entry, index));
		if (symbols.includes(undefined)) return undefined;
		return { version, symbols: symbols.filter(isDefined) };
	}
	const baseVersion = readOffset(value, "baseVersion");
	if (
		baseVersion === undefined ||
		version <= baseVersion ||
		!Array.isArray(value["changes"]) ||
		value["symbols"] !== undefined
	)
		return undefined;
	const changes = value["changes"].map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const index = readOffset(entry, "index");
		if (index === undefined) return undefined;
		const symbol = decodeDocumentSymbol(entry["symbol"], index);
		if (symbol === undefined) return undefined;
		return { index, symbol };
	});
	if (changes.includes(undefined)) return undefined;
	const decoded = changes.filter(isDefined);
	if (new Set(decoded.map((change) => change.index)).size !== decoded.length) return undefined;
	return { version, baseVersion, changes: decoded };
};

export const decodeReferenceResult = (value: unknown): NativeDocumentReferences | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	const references = value["references"];
	if (version === undefined || typeof resolved !== "boolean" || !Array.isArray(references)) return undefined;
	const decoded = references.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const name = decodeBase64Utf16(entry["nameBase64"]);
		const range = decodeRange(entry["range"]);
		if (name === undefined || range === undefined) return undefined;
		return { name, range };
	});
	if (decoded.includes(undefined)) return undefined;
	return { version, resolved, references: decoded.filter(isDefined) };
};

export const decodeRenameResult = (value: unknown): NativeDocumentRenames | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	const edits = value["edits"];
	if (version === undefined || typeof resolved !== "boolean" || !Array.isArray(edits)) return undefined;
	const decoded = edits.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const newName = decodeBase64Utf16(entry["newNameBase64"]);
		const range = decodeRange(entry["range"]);
		if (newName === undefined || range === undefined) return undefined;
		return { newName, range };
	});
	if (decoded.includes(undefined)) return undefined;
	return { version, resolved, edits: decoded.filter(isDefined) };
};

export const decodeHighlightResult = (value: unknown): NativeDocumentHighlights | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	const highlights = value["highlights"];
	if (version === undefined || typeof resolved !== "boolean" || !Array.isArray(highlights)) return undefined;
	const decoded = highlights.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const range = decodeRange(entry["range"]);
		if (range === undefined) return undefined;
		return { range };
	});
	if (decoded.includes(undefined)) return undefined;
	return { version, resolved, highlights: decoded.filter(isDefined) };
};

export const decodeFoldingResult = (value: unknown): NativeFoldingRanges | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const ranges = value["ranges"];
	if (version === undefined || !Array.isArray(ranges)) return undefined;
	const decoded = ranges.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const startLine = readOffset(entry, "startLine");
		const endLine = readOffset(entry, "endLine");
		const kind = entry["kind"];
		if (startLine === undefined || endLine === undefined || endLine < startLine) return undefined;
		if (kind !== undefined && kind !== "region" && kind !== "comment" && kind !== "imports") return undefined;
		return { startLine, endLine };
	});
	if (decoded.includes(undefined)) return undefined;
	return { version, ranges: decoded.filter(isDefined) };
};

export const decodeDefinitionResult = (value: unknown): NativeDocumentDefinitions | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	if (version === undefined || typeof resolved !== "boolean") return undefined;
	const definition = value["definition"];
	if (definition === null) return { version, resolved, definition: null };
	if (!isRecord(definition)) return undefined;
	const name = decodeBase64Utf16(definition["nameBase64"]);
	const range = decodeRange(definition["range"]);
	if (name === undefined || range === undefined) return undefined;
	return { version, resolved, definition: { name, range } };
};

export const decodeHoverResult = (value: unknown): NativeDocumentHovers | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	if (version === undefined || typeof resolved !== "boolean") return undefined;
	const hover = value["hover"];
	if (hover === null) return { version, resolved, hover: null };
	if (!isRecord(hover)) return undefined;
	const name = decodeBase64Utf16(hover["nameBase64"]);
	const detail = decodeBase64Utf16(hover["detailBase64"]);
	const documentation = hover["documentationBase64"] === undefined
		? ""
		: decodeBase64Utf16(hover["documentationBase64"]);
	const kind = hover["kind"];
	const range = decodeRange(hover["range"]);
	if (name === undefined || detail === undefined || documentation === undefined || typeof kind !== "string" || range === undefined) return undefined;
	return { version, resolved, hover: { name, detail, documentation, kind, range } };
};

/**
 * Decodes a workspace definition/references response. Locations keep the
 * identifier's full UTF-16 offset range; the editor maps it back to lines
 * through the target file's own text.
 */
export const decodeWorkspaceQueryResult = (value: unknown): ZigWorkspaceQueryResult | undefined => {
	if (!isRecord(value)) return undefined;
	const resolved = value["resolved"];
	const locations = value["locations"];
	if (typeof resolved !== "boolean" || !Array.isArray(locations)) return undefined;
	const decoded = locations.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const uri = entry["uri"];
		const range = decodeRange(entry["range"]);
		if (typeof uri !== "string" || range === undefined || range.end.offset < range.start.offset) return undefined;
		return { uri, offset: range.start.offset, endOffset: range.end.offset };
	});
	if (decoded.includes(undefined)) return undefined;
	return { resolved, locations: decoded.filter(isDefined) };
};

export const decodeSignatureResult = (value: unknown): NativeDocumentSignatures | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	if (version === undefined || typeof resolved !== "boolean") return undefined;
	const signature = value["signature"];
	if (signature === null) return { version, resolved, signature: null };
	if (!isRecord(signature)) return undefined;
	const label = decodeBase64Utf16(signature["labelBase64"]);
	const activeParameter = readOffset(signature, "activeParameter");
	const returnType = signature["returnTypeBase64"] === null ? undefined : decodeBase64Utf16(signature["returnTypeBase64"]);
	const parameters = signature["parameters"];
	if (label === undefined || activeParameter === undefined || !Array.isArray(parameters)) return undefined;
	const decoded = parameters.map((parameter: unknown) => decodeBase64Utf16(parameter));
	if (decoded.includes(undefined)) return undefined;
	return {
		version,
		resolved,
		signature: {
			label,
			parameters: decoded.filter(isDefined),
			activeParameter,
			...(returnType === undefined ? {} : { returnType }),
		},
	};
};

export const decodeCompletionResult = (value: unknown): NativeDocumentCompletions | undefined => {
	if (!isRecord(value)) return undefined;
	const version = readOffset(value, "version");
	const resolved = value["resolved"];
	const completions = value["completions"];
	if (version === undefined || typeof resolved !== "boolean" || !Array.isArray(completions)) return undefined;
	const decoded = completions.map((entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const name = decodeBase64Utf16(entry["nameBase64"]);
		const detail = decodeBase64Utf16(entry["detailBase64"]);
		const kind = entry["kind"];
		if (name === undefined || detail === undefined || typeof kind !== "string") return undefined;
		return { name, detail, kind };
	});
	if (decoded.includes(undefined)) return undefined;
	return { version, resolved, completions: decoded.filter(isDefined) };
};

const decodeDocumentMethod = (method: string, result: unknown): NativeDocumentResponse | undefined => {
	switch (method) {
		case "documents/references":
			return decodeReferenceResult(result);
		case "documents/rename":
			return decodeRenameResult(result);
		case "documents/highlights":
			return decodeHighlightResult(result);
		case "documents/foldingRange":
			return decodeFoldingResult(result);
		case "documents/definition":
			return decodeDefinitionResult(result);
		case "documents/hover":
			return decodeHoverResult(result);
		case "documents/signatureHelp":
			return decodeSignatureResult(result);
		case "documents/completion":
			return decodeCompletionResult(result);
		default:
			return decodeDocumentResult(result);
	}
};

const decodeStringTable = (value: unknown): string[] | undefined => {
	if (!Array.isArray(value)) return undefined;
	const strings = value.map((entry: unknown) => decodeBase64Utf16(entry));
	if (strings.includes(undefined)) return undefined;
	return strings.filter(isDefined);
};

interface StringTableReader {
	read(index: unknown): string | undefined;
	readOrNull(index: unknown): string | null | undefined;
}

const createStringTableReader = (strings: readonly string[]): StringTableReader => {
	const read = (index: unknown): string | undefined => {
		if (typeof index !== "number" || !Number.isSafeInteger(index) || index < 0) return undefined;
		return strings[index];
	};
	return {
		read,
		readOrNull: (index: unknown): string | null | undefined => (index === null ? null : read(index)),
	};
};

const readRequiredString = (reader: StringTableReader, value: unknown): string | undefined => reader.read(value);

const readOptionalString = (reader: StringTableReader, value: unknown): string | null | undefined =>
	reader.readOrNull(value);

const decodeAll = <T>(value: unknown, decode: (entry: unknown) => T | undefined): T[] | undefined => {
	if (!Array.isArray(value)) return undefined;
	const decoded = value.map((entry: unknown) => decode(entry));
	return decoded.includes(undefined) ? undefined : decoded.filter(isDefined);
};

const decodeParameters = (value: unknown, reader: StringTableReader): GDScriptParameter[] | undefined =>
	decodeAll(value, (entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const name = readRequiredString(reader, entry["name"]);
		const type = readOptionalString(reader, entry["type"]);
		const defaultValue = readOptionalString(reader, entry["defaultValue"]);
		const parameterRange = decodeRange(entry["range"]);
		if (name === undefined) return undefined;
		if (type === undefined || defaultValue === undefined) return undefined;
		if (parameterRange === undefined) return undefined;
		return { name, type: type ?? undefined, defaultValue: defaultValue ?? undefined, range: parameterRange };
	});

const decodeEnumMembers = (value: unknown, reader: StringTableReader): GDScriptEnumMember[] | undefined =>
	decodeAll(value, (entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const name = readRequiredString(reader, entry["name"]);
		const memberValue = readOptionalString(reader, entry["value"]);
		const memberRange = decodeRange(entry["range"]);
		if (name === undefined || memberRange === undefined) return undefined;
		if (memberValue === undefined) return undefined;
		return { name, value: memberValue ?? undefined, range: memberRange };
	});

const decodeDeclarationFields = (value: unknown, reader: StringTableReader): GDScriptDeclaration | undefined => {
	if (!isRecord(value)) return undefined;
	const kind = value["kind"];
	if (!isNodeKind(kind) || kind === "script") return undefined;
	const declarationRange = decodeRange(value["range"]);
	if (declarationRange === undefined) return undefined;
	const nameOffsetValue = value["nameOffset"];
	if (kind === "extends") {
		if (nameOffsetValue !== undefined) return undefined;
		const name = readRequiredString(reader, value["name"]);
		if (name === undefined) return undefined;
		return { kind, name, range: declarationRange };
	}
	if (kind === "enum") {
		const name = reader.readOrNull(value["name"]);
		const members = decodeEnumMembers(value["members"], reader);
		if (name === undefined || members === undefined) return undefined;
		const enumNameOffset = nameOffsetValue === null ? undefined : readOffset(value, "nameOffset");
		if (enumNameOffset === undefined && nameOffsetValue !== null) return undefined;
		return { kind, name: name ?? undefined, nameOffset: enumNameOffset, members, range: declarationRange };
	}
	if (nameOffsetValue === null) return undefined;
	const nameOffset = readOffset(value, "nameOffset");
	if (nameOffset === undefined) return undefined;

	switch (kind) {
		case "class_name": {
			const name = readRequiredString(reader, value["name"]);
			if (name === undefined) return undefined;
			return { kind, name, nameOffset, range: declarationRange };
		}
		case "signal": {
			const name = readRequiredString(reader, value["name"]);
			const parameters = decodeParameters(value["parameters"], reader);
			if (name === undefined || parameters === undefined) return undefined;
			return { kind, name, nameOffset, parameters, range: declarationRange };
		}
		case "constant":
		case "variable": {
			const name = readRequiredString(reader, value["name"]);
			const type = reader.readOrNull(value["type"]);
			const declarationValue = reader.readOrNull(value["value"]);
			if (name === undefined) return undefined;
			if (type === undefined || declarationValue === undefined) return undefined;
			if (kind === "constant") {
				return {
					kind,
					name,
					nameOffset,
					type: type ?? undefined,
					value: declarationValue ?? undefined,
					range: declarationRange,
				};
			}
			const encodedStatic = value["static"];
			if (typeof encodedStatic !== "boolean") return undefined;
			return {
				kind,
				name,
				nameOffset,
				type: type ?? undefined,
				value: declarationValue ?? undefined,
				static: encodedStatic,
				range: declarationRange,
			};
		}
		case "function": {
			const name = readRequiredString(reader, value["name"]);
			const parameters = decodeParameters(value["parameters"], reader);
			const returnType = reader.readOrNull(value["returnType"]);
			const encodedStatic = value["static"];
			const indent = readOffset(value, "indent");
			const bodyRangeValue = value["bodyRange"];
			if (name === undefined || parameters === undefined) return undefined;
			if (returnType === undefined || indent === undefined) return undefined;
			if (typeof encodedStatic !== "boolean") return undefined;
			const bodyRange = bodyRangeValue === null ? undefined : decodeRange(bodyRangeValue);
			if (bodyRangeValue !== null && bodyRange === undefined) return undefined;
			return {
				kind,
				name,
				nameOffset,
				parameters,
				returnType: returnType ?? undefined,
				static: encodedStatic,
				indent,
				bodyRange,
				range: declarationRange,
			};
		}
		case "class": {
			const name = readRequiredString(reader, value["name"]);
			const extendsName = reader.readOrNull(value["extendsName"]);
			if (name === undefined || !Array.isArray(value["declarations"])) return undefined;
			if (extendsName === undefined) return undefined;
			return {
				kind,
				name,
				nameOffset,
				extendsName: extendsName ?? undefined,
				declarations: [],
				range: declarationRange,
			};
		}
		default:
			return undefined;
	}
};

const decodeDeclaration = (value: unknown, reader: StringTableReader): GDScriptDeclaration | undefined => {
	if (!isRecord(value)) return undefined;
	const declaration = decodeDeclarationFields(value, reader);
	if (declaration === undefined || value["annotationStartLine"] === undefined) return declaration;
	const annotationStartLine = readOffset(value, "annotationStartLine");
	if (annotationStartLine === undefined || annotationStartLine > declaration.range.start.line) return undefined;
	return { ...declaration, annotationStartLine };
};

interface DeclarationDecodeFrame {
	readonly encoded: readonly unknown[];
	readonly decoded: GDScriptDeclaration[];
}

const decodeDeclarationFrame = (
	frame: DeclarationDecodeFrame,
	reader: StringTableReader,
): readonly DeclarationDecodeFrame[] | undefined => {
	const children: DeclarationDecodeFrame[] = [];
	const decoded = decodeAll(frame.encoded, (entry: unknown) => {
		const declaration = decodeDeclaration(entry, reader);
		if (declaration?.kind === "class" && isRecord(entry) && Array.isArray(entry["declarations"])) {
			children.push({ encoded: entry["declarations"], decoded: declaration.declarations });
		}
		if (declaration !== undefined) frame.decoded.push(declaration);
		return declaration;
	});
	if (decoded === undefined) return undefined;
	return children;
};

const decodeDeclarationLevel = (
	frames: readonly DeclarationDecodeFrame[] | undefined,
	reader: StringTableReader,
): readonly DeclarationDecodeFrame[] | undefined => {
	if (frames === undefined || frames.length === 0) return frames;
	const next = frames.map((frame) => decodeDeclarationFrame(frame, reader));
	if (next.includes(undefined)) return undefined;
	return next.filter(isDefined).flat();
};

const decodeDeclarationLevels = (
	frames: readonly DeclarationDecodeFrame[] | undefined,
	reader: StringTableReader,
): readonly DeclarationDecodeFrame[] | undefined => {
	const pending = Array.from({ length: 1024 }).reduce(
		(current: readonly DeclarationDecodeFrame[] | undefined) =>
			current === undefined || current.length === 0 ? current : decodeDeclarationLevel(current, reader),
		frames,
	);
	return pending === undefined || pending.length === 0 ? pending : decodeDeclarationLevels(pending, reader);
};

const decodeDeclarations = (value: unknown, reader: StringTableReader): GDScriptDeclaration[] | undefined => {
	if (!Array.isArray(value)) return undefined;
	const declarations: GDScriptDeclaration[] = [];
	const pending = decodeDeclarationLevels([{ encoded: value, decoded: declarations }], reader);
	return pending === undefined ? undefined : declarations;
};

const decodeDiagnostics = (value: unknown, reader: StringTableReader): GDScriptDiagnostic[] | undefined =>
	decodeAll(value, (entry: unknown) => {
		if (!isRecord(entry)) return undefined;
		const message = readRequiredString(reader, entry["message"]);
		const diagnosticRange = decodeRange(entry["range"]);
		const severity = entry["severity"];
		if (message === undefined || diagnosticRange === undefined) return undefined;
		if (severity !== "error" && severity !== "warning") return undefined;
		return { message, range: diagnosticRange, severity };
	});

const parseParseResult = (value: unknown): GDScriptParseResult | undefined => {
	if (!isRecord(value)) return undefined;
	const strings = decodeStringTable(value["strings"]);
	if (strings === undefined) return undefined;
	const reader = createStringTableReader(strings);
	const encodedAst = value["ast"];
	if (!isRecord(encodedAst)) return undefined;
	if (encodedAst["kind"] !== "script") return undefined;
	const scriptRange = decodeRange(encodedAst["range"]);
	const declarations = decodeDeclarations(encodedAst["declarations"], reader);
	const diagnostics = decodeDiagnostics(value["diagnostics"], reader);
	if (scriptRange === undefined || declarations === undefined) return undefined;
	if (diagnostics === undefined) return undefined;
	const ast: GDScriptScript = { kind: "script", range: scriptRange, declarations };
	return { ast, diagnostics };
};

const requestParse = (
	lifecycle: Lifecycle,
	state: BackendProcess,
	source: string,
	signal: AbortSignal | undefined,
): Promise<GDScriptParseResult> => {
	const params = {
		sourceBase64: Buffer.from(source, "utf16le").toString("base64"),
		encoding: "utf16le",
	};
	return sendRequestOnProcess(lifecycle, state, "parse", params, undefined, signal).then((result) => {
		const parsed = parseParseResult(result);
		if (parsed !== undefined) return parsed;
		return Promise.reject(new Error("Zig backend returned a malformed parse result."));
	});
};

const requestLex = (
	lifecycle: Lifecycle,
	state: BackendProcess,
	source: string,
	signal: AbortSignal | undefined,
): Promise<GDScriptToken[]> => {
	const params = {
		sourceBase64: Buffer.from(source, "utf16le").toString("base64"),
		encoding: "utf16le",
	};
	return sendRequestOnProcess(lifecycle, state, "lex", params, undefined, signal).then((result) => {
		const tokens = parseLexResult(result);
		if (tokens !== undefined) return tokens;
		return Promise.reject(new Error("Zig backend returned malformed lex tokens."));
	});
};

const decodeIds = (encoded: unknown): Uint32Array | undefined => {
	if (typeof encoded !== "string") return undefined;
	if (encoded.length === 0) return new Uint32Array(0);
	const bytes = Buffer.from(encoded, "base64");
	if (bytes.length % 4 !== 0) return undefined;
	return Uint32Array.from({ length: bytes.length / 4 }, (_value, index) => bytes.readUInt32LE(index * 4));
};

const parseIngestedFile = (expected: string, entry: unknown): ZigBackendIngestedFile | undefined => {
	if (!isRecord(entry)) return undefined;
	if (entry["uri"] !== expected) return undefined;
	const ids = decodeIds(entry["idsBase64"]);
	if (ids === undefined) return undefined;
	return { uri: expected, ids };
};

const parseIngestResult = (expectedUris: readonly string[], value: unknown): ZigBackendIngestResult | undefined => {
	if (!isRecord(value)) return undefined;
	const revision = readOffset(value, "revision");
	if (revision === undefined) return undefined;
	const encodedFiles = value["files"];
	if (!Array.isArray(encodedFiles)) return undefined;
	if (encodedFiles.length !== expectedUris.length) return undefined;
	const files = encodedFiles.map((entry, index) => parseIngestedFile(expectedUris[index], entry));
	if (files.includes(undefined)) return undefined;
	return { revision, files: files.filter(isDefined) };
};

const parseRevisionResult = (value: unknown): number | undefined => {
	if (!isRecord(value)) return undefined;
	return readOffset(value, "revision");
};

const parseDigestResult = (value: unknown): ZigBackendDigest | undefined => {
	if (!isRecord(value)) return undefined;
	const revision = readOffset(value, "revision");
	const files = readOffset(value, "files");
	const symbols = readOffset(value, "symbols");
	if (revision === undefined || files === undefined || symbols === undefined) return undefined;
	return { revision, files, symbols };
};

const readText = (record: Readonly<Record<string, unknown>>, key: string): string | undefined => {
	const value = record[key];
	return typeof value === "string" ? value : undefined;
};

const parseModuleStatus = (value: unknown): ZigBackendModuleStatus | undefined => {
	if (!isRecord(value)) return undefined;
	const name = readText(value, "name");
	const label = readText(value, "label");
	const driver = readText(value, "driver");
	const requests = readOffset(value, "requests");
	const meanMicros = readOffset(value, "meanMicros");
	const maxMicros = readOffset(value, "maxMicros");
	if (name === undefined || label === undefined || driver === undefined) return undefined;
	if (requests === undefined || meanMicros === undefined || maxMicros === undefined) return undefined;
	return { name, label, driver, requests, meanMicros, maxMicros };
};

const parseStatusResult = (value: unknown): ZigBackendStatus | undefined => {
	if (!isRecord(value)) return undefined;
	const backendVersion = readText(value, "backendVersion");
	const zigVersion = readText(value, "zigVersion");
	const protocolVersion = readOffset(value, "protocolVersion");
	const uptimeMs = readOffset(value, "uptimeMs");
	const scratch = value["scratch"];
	const modules = value["modules"];
	if (backendVersion === undefined || zigVersion === undefined) return undefined;
	if (protocolVersion === undefined || uptimeMs === undefined) return undefined;
	if (!isRecord(scratch) || !Array.isArray(modules)) return undefined;
	const scratchLastBytes = readOffset(scratch, "lastBytes");
	const scratchPeakBytes = readOffset(scratch, "peakBytes");
	if (scratchLastBytes === undefined || scratchPeakBytes === undefined) return undefined;
	const parsedModules = modules.map((entry: unknown) => parseModuleStatus(entry)).filter(isDefined);
	if (parsedModules.length !== modules.length) return undefined;
	return {
		backendVersion,
		zigVersion,
		protocolVersion,
		uptimeMs,
		scratchLastBytes,
		scratchPeakBytes,
		modules: parsedModules,
	};
};

const requestSymbols = <T>(
	lifecycle: Lifecycle,
	state: BackendProcess,
	method: string,
	params: Readonly<Record<string, unknown>> | undefined,
	signal: AbortSignal | undefined,
	malformed: string,
	parse: (value: unknown) => T | undefined,
): Promise<T> =>
	sendRequestOnProcess(lifecycle, state, `symbols/${method}`, params, undefined, signal).then((result) => {
		const parsed = parse(result);
		if (parsed !== undefined) return parsed;
		return Promise.reject(new Error(malformed));
	});

const isCompatibleHealth = (value: unknown): boolean => {
	if (!isRecord(value)) return false;
	if (value["protocolVersion"] !== PROTOCOL_VERSION) return false;
	const capabilities = value["capabilities"];
	if (!Array.isArray(capabilities)) return false;
	return capabilities.some((entry: unknown) => entry === "lex");
};

/** Reads the declared capability list; older binaries simply omit `parse`. */
export const readZigBackendCapabilities = (health: unknown): ZigBackendCapabilities | undefined => {
	if (!isRecord(health)) return undefined;
	const declared = health["capabilities"];
	if (!Array.isArray(declared)) return undefined;
	const supports = (name: string): boolean => declared.some((entry: unknown) => entry === name);
	return {
		lex: supports("lex"),
		parse: supports("parse"),
		symbols: supports("symbols"),
		status: supports("status"),
		...(supports("documents") ? { documents: true } : {}),
		...(supports("declarations") ? { declarations: true } : {}),
		...(supports("references") ? { references: true } : {}),
		...(supports("rename") ? { rename: true } : {}),
		...(supports("highlights") ? { highlights: true } : {}),
		...(supports("definition") ? { definition: true } : {}),
		...(supports("hover") ? { hover: true } : {}),
		...(supports("signatureHelp") ? { signatureHelp: true } : {}),
		...(supports("completion") ? { completion: true } : {}),
		...(supports("foldingRange") ? { foldingRange: true } : {}),
		...(supports("workspace") ? { workspace: true } : {}),
		...(supports("workspaceMetadata") ? { workspaceMetadata: true } : {}),
	};
};

const recordCapabilities = (lifecycle: Lifecycle, health: unknown): void => {
	const capabilities = readZigBackendCapabilities(health);
	if (capabilities === undefined) return;
	lifecycle.capabilities = capabilities;
	lifecycle.capabilitiesKnown = true;
};

const completeHandshake = (lifecycle: Lifecycle, state: BackendProcess): Promise<Error | undefined> =>
	sendRequestOnProcess(lifecycle, state, "health", undefined, HEALTH_TIMEOUT_MS, undefined).then(
		(health) => {
			if (isCompatibleHealth(health)) {
				recordCapabilities(lifecycle, health);
				return undefined;
			}
			return new Error(`Zig backend failed the protocol ${PROTOCOL_VERSION} health check with lex capability.`);
		},
		(error: unknown) => asError(error),
	);

const parseJson = (text: string): JsonParseResult => {
	try {
		const value: unknown = JSON.parse(text);
		return { kind: "parsed", value };
	} catch {
		return { kind: "invalid" };
	}
};

const parseResponseError = (value: unknown): Error => {
	if (!isRecord(value)) return new Error("Zig backend returned an invalid error response.");
	const code = typeof value["code"] === "number" ? value["code"] : undefined;
	const message = typeof value["message"] === "string" ? value["message"] : undefined;
	const data = value["data"];
	const detail = isRecord(data) && typeof data["detail"] === "string" ? data["detail"] : undefined;
	const heading = code === undefined ? "Zig backend error" : `Zig backend error ${code}`;
	const withMessage = message === undefined ? heading : `${heading}: ${message}`;
	const withDetail = detail === undefined ? withMessage : `${withMessage} (${detail})`;
	return new Error(withDetail);
};

const numericResponseId = (value: unknown): number | undefined =>
	typeof value === "number" && Number.isSafeInteger(value) ? value : undefined;

const handleResponseBody = (lifecycle: Lifecycle, body: Buffer): string | undefined => {
	const parsed = parseJson(body.toString("utf8"));
	if (parsed.kind === "invalid") return "Zig backend response body is not valid JSON.";
	if (!isRecord(parsed.value)) return "Zig backend response is not a JSON object.";
	const id = numericResponseId(parsed.value["id"]);
	if (id === undefined) return undefined;
	if (!lifecycle.pending.has(id)) return undefined;
	const errorValue = parsed.value["error"];
	if (errorValue !== undefined) {
		failPending(lifecycle, id, parseResponseError(errorValue));
		return undefined;
	}
	if (!hasOwn(parsed.value, "result")) {
		failPending(lifecycle, id, new Error("Zig backend response has neither result nor error."));
		return undefined;
	}
	settlePending(lifecycle, id, parsed.value["result"]);
	return undefined;
};

const parseContentLength = (line: Buffer, colon: number): number | string => {
	const raw = line
		.subarray(colon + 1)
		.toString("ascii")
		.trim();
	if (!/^[0-9]+$/.test(raw)) return "Zig backend response has an invalid Content-Length header.";
	const length = Number(raw);
	if (!Number.isSafeInteger(length)) return "Zig backend response Content-Length is not a safe integer.";
	return length;
};

const drainResponseFrames = (lifecycle: Lifecycle, state: BackendProcess): string | undefined => {
	if (state.finalized) return undefined;
	if (state.frame.awaitingBody) {
		const length = state.frame.contentLength;
		if (length === undefined) return "Zig backend response is missing Content-Length.";
		const body = takeStdout(state, length);
		if (body === undefined) return undefined;
		state.frame = createFrameState();
		const bodyError = handleResponseBody(lifecycle, body);
		if (bodyError !== undefined) return bodyError;
		return drainResponseFrames(lifecycle, state);
	}

	const scan = findLineFeed(state.stdoutChunks, state.frame.headerBytes);
	if (!scan.found) {
		if (state.frame.headerBytes + state.stdoutBytes > MAX_RESPONSE_HEADER_BYTES) {
			return "Zig backend response headers exceed the size limit.";
		}
		return undefined;
	}

	const lineBreak = scan.offset;
	const headerBytes = state.frame.headerBytes + lineBreak + 1;
	if (headerBytes > MAX_RESPONSE_HEADER_BYTES) return "Zig backend response headers exceed the size limit.";
	state.frame.headerBytes = headerBytes;
	const rawHeaderLine = takeStdout(state, lineBreak + 1);
	if (rawHeaderLine === undefined) return "Zig backend response header bytes were not retained.";
	const rawLine = rawHeaderLine.subarray(0, lineBreak);
	const line =
		rawLine.length > 0 && rawLine[rawLine.length - 1] === CARRIAGE_RETURN ? rawLine.subarray(0, -1) : rawLine;

	if (line.length === 0) {
		const length = state.frame.contentLength;
		if (length === undefined) return "Zig backend response is missing Content-Length.";
		if (length > MAX_RESPONSE_BODY_BYTES) return "Zig backend response body exceeds the size limit.";
		state.frame.awaitingBody = true;
		return drainResponseFrames(lifecycle, state);
	}

	const colon = line.indexOf(0x3a);
	if (colon <= 0) return "Zig backend response has a malformed header.";
	const name = line.subarray(0, colon).toString("ascii").trim().toLowerCase();
	if (name === "content-length") {
		const parsed = parseContentLength(line, colon);
		if (typeof parsed === "string") return parsed;
		if (state.frame.contentLength !== undefined && state.frame.contentLength !== parsed) {
			return "Zig backend response has conflicting Content-Length headers.";
		}
		state.frame.contentLength = parsed;
	}
	return drainResponseFrames(lifecycle, state);
};

const detachProcess = (state: BackendProcess): void => {
	const listeners = state.listeners;
	if (listeners !== undefined) {
		const { child } = state;
		child.removeListener("exit", listeners.onExit);
		child.removeListener("error", listeners.onError);
		child.stdout.removeListener("data", listeners.onStdout);
		child.stdout.removeListener("error", listeners.onStdoutError);
		child.stderr.removeListener("data", listeners.onStderr);
		child.stderr.removeListener("error", listeners.onStderrError);
		child.stdin.removeListener("error", listeners.onStdinError);
		state.listeners = undefined;
	}
	state.child.stdin.destroy();
	state.child.stdout.destroy();
	state.child.stderr.destroy();
};

const completeShutdown = (lifecycle: Lifecycle): void => {
	const timer = lifecycle.shutdownTimer;
	lifecycle.shutdownTimer = undefined;
	if (timer !== undefined) clearTimeout(timer);
	const resolve = lifecycle.shutdownResolve;
	lifecycle.shutdownResolve = undefined;
	if (resolve !== undefined) resolve();
};

const finalizeProcess = (lifecycle: Lifecycle, state: BackendProcess, error: Error): void => {
	if (state.finalized) return;
	state.finalized = true;
	detachProcess(state);
	const wasActive = lifecycle.child === state;
	if (wasActive) lifecycle.child = undefined;
	resetStdout(state);
	state.stderrTail = Buffer.alloc(0);
	state.frame = createFrameState();
	// Capabilities describe the process that answered the handshake; a restart
	// reports a fresh set once its own health check completes.
	if (wasActive) {
		lifecycle.capabilities = { lex: false, parse: false, symbols: false, status: false };
		lifecycle.capabilitiesKnown = false;
	}
	rejectAllPending(lifecycle, error);
	completeShutdown(lifecycle);
};

const terminateProcess = (
	lifecycle: Lifecycle,
	options: ZigBackendOptions,
	state: BackendProcess,
	reason: string,
	diagnose: boolean,
): void => {
	if (diagnose) reportDiagnostic(options, reason);
	finalizeProcess(lifecycle, state, new Error(reason));
	if (state.child.exitCode !== null || state.child.signalCode !== null) return;
	try {
		const killed = state.child.kill();
		if (!killed && diagnose) reportDiagnostic(options, "Zig backend process could not be terminated.");
	} catch (error: unknown) {
		if (diagnose) reportDiagnostic(options, `Zig backend termination failed: ${asError(error).message}`);
	}
};

const attachProcess = (lifecycle: Lifecycle, options: ZigBackendOptions, state: BackendProcess): void => {
	const onStdout = (chunk: Buffer): void => {
		if (state.finalized) return;
		appendStdout(state, chunk);
		const error = drainResponseFrames(lifecycle, state);
		if (error === undefined) return;
		terminateProcess(lifecycle, options, state, error, true);
	};
	const onStderr = (chunk: Buffer): void => {
		if (state.finalized) return;
		state.stderrTail = appendStderrTail(state.stderrTail, chunk);
		const message = chunk.toString("utf8").trim();
		if (message.length > 0) reportDiagnostic(options, message);
	};
	const onExit = (code: number | null, signal: NodeJS.Signals | null): void => {
		if (state.finalized) return;
		if (lifecycle.disposed) {
			finalizeProcess(lifecycle, state, createShutdownError());
			return;
		}
		const tail = state.stderrTail.toString("utf8").trim();
		const heading = `Zig backend exited unexpectedly (code ${String(code)}, signal ${String(signal)}).`;
		const reason = tail.length === 0 ? heading : `${heading} ${tail}`;
		reportDiagnostic(options, reason);
		finalizeProcess(lifecycle, state, new Error(reason));
	};
	const onError = (error: Error): void => {
		if (state.finalized) return;
		terminateProcess(lifecycle, options, state, `Zig backend process error: ${error.message}`, true);
	};
	const onStdinError = (error: Error): void => {
		if (state.finalized) return;
		terminateProcess(lifecycle, options, state, `Zig backend stdin error: ${error.message}`, true);
	};
	const onStdoutError = (error: Error): void => {
		if (state.finalized) return;
		terminateProcess(lifecycle, options, state, `Zig backend stdout error: ${error.message}`, true);
	};
	const onStderrError = (error: Error): void => {
		if (state.finalized) return;
		terminateProcess(lifecycle, options, state, `Zig backend stderr error: ${error.message}`, true);
	};
	const listeners: ProcessListeners = {
		onStdout,
		onStderr,
		onExit,
		onError,
		onStdinError,
		onStdoutError,
		onStderrError,
	};
	state.listeners = listeners;
	state.child.stdout.on("data", onStdout);
	state.child.stderr.on("data", onStderr);
	state.child.stdin.on("error", onStdinError);
	state.child.stdout.on("error", onStdoutError);
	state.child.stderr.on("error", onStderrError);
	state.child.on("exit", onExit);
	state.child.on("error", onError);
};

const runStartup = async (lifecycle: Lifecycle, options: ZigBackendOptions, restart: boolean): Promise<void> => {
	if (restart) await waitForRestartWindow(lifecycle);
	if (lifecycle.disposed) return Promise.reject(createShutdownError());

	const resolution = resolveInstalledExecutable();
	if (resolution.kind !== "resolved") {
		reportDiagnostic(options, resolution.message);
		return Promise.reject(new Error(resolution.message));
	}
	const spawned = attemptSpawn(resolution.executable);
	if (spawned.kind === "failed") {
		reportDiagnostic(options, spawned.error.message);
		return Promise.reject(spawned.error);
	}

	const state = createProcessState(spawned.child);
	lifecycle.child = state;
	attachProcess(lifecycle, options, state);
	const handshakeError = await completeHandshake(lifecycle, state);
	if (handshakeError !== undefined) {
		terminateProcess(lifecycle, options, state, handshakeError.message, !lifecycle.disposed);
		return Promise.reject(handshakeError);
	}
	const metadataFailure = await initializeWorkspaceMetadata(lifecycle, options, state);
	if (metadataFailure !== undefined) return Promise.reject(metadataFailure);
	if (lifecycle.disposed) {
		terminateProcess(lifecycle, options, state, createShutdownError().message, false);
		return Promise.reject(createShutdownError());
	}
	return;
};

const releaseStartup = (lifecycle: Lifecycle, startup: Promise<void>): void => {
	if (lifecycle.startup === startup) lifecycle.startup = undefined;
};

/**
 * Runs the workspace-metadata LSP handshake when the backend supports it.
 * Returns the error to reject with after terminating the process, or
 * `undefined` on success or when the capability is absent.
 */
const initializeWorkspaceMetadata = async (
	lifecycle: Lifecycle,
	options: ZigBackendOptions,
	state: BackendProcess,
): Promise<Error | undefined> => {
	if (options.workspace === undefined || !lifecycle.capabilities.workspaceMetadata) return undefined;
	const { rootUri, godotVersion } = await options.workspace;
	const result = await sendRequestOnProcess(lifecycle, state, "initialize", {
		rootUri: rootUri === undefined ? null : workspaceFileUri(rootUri),
		capabilities: {},
		initializationOptions: { godotVersion, workspaceMode: "mirror" },
	}, HEALTH_TIMEOUT_MS, undefined).catch(asError);
	const failure = result instanceof Error
		? result
		: isRecord(result) && isRecord(result["capabilities"])
			? undefined
			: new Error("Zig backend returned a malformed LSP initialize result.");
	if (failure !== undefined) {
		terminateProcess(lifecycle, options, state, failure.message, !lifecycle.disposed);
		return failure;
	}
	state.lspInitialized = true;
	sendNotification(state, "initialized", {});
	return undefined;
};

const beginStartup = (lifecycle: Lifecycle, options: ZigBackendOptions): Promise<void> => {
	const reservation = reserveStartAttempt(lifecycle);
	if (reservation.kind === "exhausted") {
		reportDiagnostic(options, reservation.error.message);
		return Promise.reject(reservation.error);
	}
	const startup = runStartup(lifecycle, options, reservation.restart);
	lifecycle.startup = startup;
	startup.then(
		() => releaseStartup(lifecycle, startup),
		() => releaseStartup(lifecycle, startup),
	);
	return startup;
};

const ensureProcess = (lifecycle: Lifecycle, options: ZigBackendOptions): Promise<void> => {
	if (lifecycle.disposed) return Promise.reject(createShutdownError());
	if (lifecycle.startup !== undefined) return lifecycle.startup;
	if (lifecycle.child !== undefined && !lifecycle.child.finalized) return Promise.resolve();
	return beginStartup(lifecycle, options);
};

const sendShutdownRequest = (lifecycle: Lifecycle, state: BackendProcess): void => {
	if (state.lspInitialized) {
		void sendRequestOnProcess(lifecycle, state, "shutdown", undefined, SHUTDOWN_GRACE_MS, undefined)
			.then(() => sendNotification(state, "exit"))
			.catch(() => undefined)
			.finally(() => state.child.stdin.end());
		return;
	}
	const id = allocateRequestId(lifecycle);
	const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", id, method: "shutdown" }), "utf8");
	writeFramedBody(state.child.stdin, body, () => {
		/* The grace timer remains the authority for a process that cannot answer. */
	});
	state.child.stdin.end();
};

export const createZigBackend = (options: ZigBackendOptions = {}): ZigBackend => {
	const documentClients = new WeakMap<BackendProcess, NativeDocumentClient>();
	const lifecycle: Lifecycle = {
		disposed: false,
		child: undefined,
		startup: undefined,
		pending: new Map(),
		nextRequestId: 1,
		startAttempts: 0,
		restartsUsed: 0,
		restartGate: undefined,
		shutdownPromise: undefined,
		shutdownResolve: undefined,
		shutdownTimer: undefined,
		capabilities: { lex: false, parse: false, symbols: false, status: false },
		capabilitiesKnown: false,
	};

	const withProcess = <T>(
		signal: AbortSignal | undefined,
		run: (state: BackendProcess) => Promise<T>,
	): Promise<T> => {
		if (signal?.aborted === true) return Promise.reject(createAbortError());
		return ensureProcess(lifecycle, options).then(() => {
			if (lifecycle.disposed) return Promise.reject(createShutdownError());
			const state = lifecycle.child;
			if (state === undefined) return Promise.reject(new Error("Zig backend process is not available."));
			return run(state);
		});
	};

	/** Health advertises `symbols` only for builds that carry the native store. */
	const symbolsUnavailable = (): Promise<never> =>
		Promise.reject(new Error("Zig backend does not advertise the symbols capability."));

	const lex = (source: string, tokenOptions: ZigBackendTokenOptions = {}): Promise<GDScriptToken[]> => {
		const signal = tokenOptions.signal;
		if (signal?.aborted === true) return Promise.reject(createAbortError());
		return ensureProcess(lifecycle, options).then(() => {
			if (lifecycle.disposed) return Promise.reject(createShutdownError());
			const state = lifecycle.child;
			if (state === undefined) return Promise.reject(new Error("Zig backend process is not available."));
			return requestLex(lifecycle, state, source, signal);
		});
	};

	/** `parse` arrived in backend 0.3.0; older binaries fail the handshake check here. */
	const parseUnavailable = (): Promise<never> =>
		Promise.reject(new Error("Zig backend does not advertise the parse capability."));

	const statusUnavailable = (): Promise<never> =>
		Promise.reject(new Error("Zig backend does not advertise the status capability."));

	const status = (tokenOptions: ZigBackendTokenOptions = {}): Promise<ZigBackendStatus> => {
		// Capabilities describe the process that answered the handshake, so a
		// fresh adapter has to start the sidecar before it can read this one.
		return withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.status) return statusUnavailable();
			return sendRequestOnProcess(lifecycle, state, "status", undefined, undefined, tokenOptions.signal).then(
				(result) => {
					const parsed = parseStatusResult(result);
					if (parsed !== undefined) return parsed;
					return Promise.reject(new Error("Zig backend returned a malformed status result."));
				},
			);
		});
	};

	const start = (): Promise<void> => ensureProcess(lifecycle, options);
	const documentsFor = (state: BackendProcess): NativeDocumentClient => {
		const existing = documentClients.get(state);
		if (existing !== undefined) return existing;
		const client = createNativeDocumentClient(async (method, params) => {
			const result = await sendRequestOnProcess(lifecycle, state, method, params, HEALTH_TIMEOUT_MS, undefined);
			if (method === "documents/close" && result === null) return null;
			const decoded = decodeDocumentMethod(method, result);
			if (decoded !== undefined) return decoded;
			return Promise.reject(new Error("Zig backend returned a malformed document result."));
		});
		documentClients.set(state, client);
		return client;
	};
	const documentSymbols = (
		uri: string,
		source: string,
		version: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentSymbol[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.documents)
				return Promise.reject(new Error("Zig backend does not advertise the documents capability."));
			return documentsFor(state)
				.symbols(uri, source, version)
				.then((symbols) => (tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : symbols));
		});
	const closeDocument = (uri: string): Promise<void> => {
		const state = lifecycle.child;
		if (state === undefined || !lifecycle.capabilities.documents) return Promise.resolve();
		return documentsFor(state).close(uri);
	};
	const queryDeclarations = (
		uri: string,
		source: string,
		version: number,
		parent: number | null,
		name?: string,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentSymbol[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.declarations) {
				return Promise.reject(new Error("Zig backend does not advertise the declarations capability."));
			}
			const client = documentsFor(state);
			return client.declarations(uri, source, version, parent, name).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const queryReferences = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		includeDeclaration: boolean,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentReference[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.references) {
				return Promise.reject(new Error("Zig backend does not advertise the references capability."));
			}
			const client = documentsFor(state);
			return client.references(uri, source, version, offset, includeDeclaration).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const renameDocument = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		newName: string,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentRenameEdit[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.rename) {
				return Promise.reject(new Error("Zig backend does not advertise the rename capability."));
			}
			const client = documentsFor(state);
			return client.rename(uri, source, version, offset, newName).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});
	const queryHighlights = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentHighlight[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.highlights) {
				return Promise.reject(new Error("Zig backend does not advertise the highlights capability."));
			}
			const client = documentsFor(state);
			return client.highlights(uri, source, version, offset).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const queryFoldingRanges = (
		uri: string,
		source: string,
		version: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeFoldingRange[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.foldingRange) {
				return Promise.reject(new Error("Zig backend does not advertise the foldingRange capability."));
			}
			const client = documentsFor(state);
			return client.folding(uri, source, version).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const queryDefinition = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<NativeDocumentDefinition | undefined> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.definition) {
				return Promise.reject(new Error("Zig backend does not advertise the definition capability."));
			}
			const client = documentsFor(state);
			return client.definition(uri, source, version, offset).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const queryHover = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<NativeDocumentHover | undefined> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.hover) {
				return Promise.reject(new Error("Zig backend does not advertise the hover capability."));
			}
			const client = documentsFor(state);
			return client.hover(uri, source, version, offset).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const querySignatureHelp = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<NativeDocumentSignature | undefined> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.signatureHelp) {
				return Promise.reject(new Error("Zig backend does not advertise the signatureHelp capability."));
			}
			const client = documentsFor(state);
			return client.signature(uri, source, version, offset).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const queryCompletion = (
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<readonly NativeDocumentCompletion[]> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.completion) {
				return Promise.reject(new Error("Zig backend does not advertise the completion capability."));
			}
			const client = documentsFor(state);
			return client.completion(uri, source, version, offset).then((outcome) => {
				if (outcome.kind === "error") return Promise.reject(new Error(outcome.message));
				return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : outcome.value;
			});
		});

	const encodeSource = (source: string): string => Buffer.from(source, "utf16le").toString("base64");

	const workspaceUnavailable = (): Promise<never> =>
		Promise.reject(new Error("Zig backend does not advertise the workspace capability."));

	/**
	 * Pushes the given files into the Zig workspace index. The index upserts by
	 * URI, so a caller may send one changed file or a full mirror; unchanged
	 * sources are cheap no-ops that only advance the revision. Each file
	 * consumes one revision in input order, starting at the supplied revision;
	 * the index rejects stale revisions, so the caller owns ordering and must
	 * reserve a range past every attempted batch.
	 */
	const syncWorkspaceFiles = (
		revision: number,
		files: readonly ZigWorkspaceFile[],
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<void> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.workspace) return workspaceUnavailable();
			return sendRequestOnProcess(
				lifecycle,
				state,
				"workspace/updateBatch",
				{
					revision,
					files: files.map((file) => ({
						uri: state.lspInitialized ? workspaceFileUri(file.uri) : file.uri,
						encoding: "utf16le",
						sourceBase64: encodeSource(file.source),
					})),
				},
				HEALTH_TIMEOUT_MS,
				tokenOptions.signal,
			).then(() => undefined);
		});

	const queryWorkspace = (
		method: "workspace/definition" | "workspace/references" | "workspace/rename",
		revision: number,
		uri: string,
		offset: number,
		includeDeclaration: boolean | undefined,
		tokenOptions: ZigBackendTokenOptions & { readonly newName?: string },
	): Promise<ZigWorkspaceQueryResult> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.workspace) return workspaceUnavailable();
			const params: Record<string, unknown> = {
				revision, uri: state.lspInitialized ? workspaceFileUri(uri) : uri, offset,
			};
			if (includeDeclaration !== undefined) params["includeDeclaration"] = includeDeclaration;
			if (tokenOptions.newName !== undefined) params["newName"] = tokenOptions.newName;
			return sendRequestOnProcess(lifecycle, state, method, params, HEALTH_TIMEOUT_MS, tokenOptions.signal).then(
				(result) => {
					const decoded = decodeWorkspaceQueryResult(result);
					if (decoded === undefined) {
						return Promise.reject(new Error("Zig backend returned a malformed workspace result."));
					}
					return tokenOptions.signal?.aborted ? Promise.reject(createAbortError()) : decoded;
				},
			);
		});

	const queryWorkspaceDefinition = (
		revision: number,
		uri: string,
		offset: number,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<ZigWorkspaceQueryResult> =>
		queryWorkspace("workspace/definition", revision, uri, offset, undefined, tokenOptions);

	/**
	 * Removes files under one revision. The protocol removes one uri per
	 * request, so this sends `revision, revision + 1, ...` in order; the last
	 * written revision is the requested one.
	 */
	const removeWorkspaceFiles = (
		revision: number,
		uris: readonly string[],
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<void> =>
		withProcess(tokenOptions.signal, (state) => {
			if (!lifecycle.capabilities.workspace) return workspaceUnavailable();
			const send = (index: number): Promise<void> => {
				const uri = uris[index];
				if (uri === undefined) return Promise.resolve();
				return sendRequestOnProcess(
					lifecycle,
					state,
					"workspace/remove",
					{ revision: revision + index, uri: state.lspInitialized ? workspaceFileUri(uri) : uri },
					HEALTH_TIMEOUT_MS,
					tokenOptions.signal,
				).then(() => send(index + 1));
			};
			return send(0);
		});

	const queryWorkspaceReferences = (
		revision: number,
		uri: string,
		offset: number,
		includeDeclaration: boolean,
		tokenOptions: ZigBackendTokenOptions & { readonly newName?: string } = {},
	): Promise<ZigWorkspaceQueryResult> =>
		queryWorkspace(tokenOptions.newName === undefined ? "workspace/references" : "workspace/rename", revision, uri, offset, includeDeclaration, tokenOptions);

	const readEmbeddedScript = (uri: string, tokenOptions: ZigBackendTokenOptions = {}): Promise<string | undefined> =>
		withProcess(tokenOptions.signal, (state): Promise<string | undefined> => {
			if (!state.lspInitialized) return Promise.resolve(undefined);
			return sendRequestOnProcess(
				lifecycle, state, "gdscript/embeddedScript", { textDocument: { uri } }, HEALTH_TIMEOUT_MS, tokenOptions.signal,
			).then((result) => {
				if (result === null) return undefined;
				if (isRecord(result) && typeof result["text"] === "string") return result["text"];
				return Promise.reject(new Error("Zig backend returned a malformed embedded script result."));
			});
		});

	const notifyWorkspaceFiles = (changes: readonly ZigBackendFileChange[]): Promise<void> =>
		withProcess(undefined, async (state) => {
			if (!state.lspInitialized || changes.length === 0) return;
			sendNotification(state, "workspace/didChangeWatchedFiles", {
				changes: changes.map(({ uri, type }) => ({ uri: workspaceFileUri(uri), type })),
			});
		});

	const parse = (source: string, tokenOptions: ZigBackendTokenOptions = {}): Promise<GDScriptParseResult> => {
		const signal = tokenOptions.signal;
		if (signal?.aborted === true) return Promise.reject(createAbortError());
		return ensureProcess(lifecycle, options).then(() => {
			if (lifecycle.disposed) return Promise.reject(createShutdownError());
			const state = lifecycle.child;
			if (state === undefined) return Promise.reject(new Error("Zig backend process is not available."));
			if (!lifecycle.capabilities.parse) return parseUnavailable();
			return requestParse(lifecycle, state, source, signal);
		});
	};

	const ingestSymbols = (
		revision: number,
		files: readonly ZigBackendFileSymbols[],
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<ZigBackendIngestResult> => {
		if (!lifecycle.capabilities.symbols) return symbolsUnavailable();
		return withProcess(tokenOptions.signal, (state) => {
			const expectedUris = files.map((file) => file.uri);
			return requestSymbols(
				lifecycle,
				state,
				"ingest",
				{ revision, files },
				tokenOptions.signal,
				"Zig backend returned a malformed symbol ingest result.",
				(value: unknown) => parseIngestResult(expectedUris, value),
			);
		});
	};

	const removeSymbols = (
		revision: number,
		uri: string,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<number> => {
		if (!lifecycle.capabilities.symbols) return symbolsUnavailable();
		return withProcess(tokenOptions.signal, (state) =>
			requestSymbols(
				lifecycle,
				state,
				"remove",
				{ revision, uri },
				tokenOptions.signal,
				"Zig backend returned a malformed symbol remove result.",
				parseRevisionResult,
			),
		);
	};

	const parseQueryIds = (value: unknown): Uint32Array | undefined => {
		if (!isRecord(value)) return undefined;
		if (readOffset(value, "revision") === undefined) return undefined;
		return decodeIds(value["idsBase64"]);
	};

	const querySymbols = (
		revision: number,
		query: string,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<Uint32Array> => {
		if (!lifecycle.capabilities.symbols) return symbolsUnavailable();
		return withProcess(tokenOptions.signal, (state) =>
			requestSymbols(
				lifecycle,
				state,
				"query",
				{ revision, query },
				tokenOptions.signal,
				"Zig backend returned a malformed symbol query result.",
				parseQueryIds,
			),
		);
	};

	const digestSymbols = (tokenOptions: ZigBackendTokenOptions = {}): Promise<ZigBackendDigest> => {
		if (!lifecycle.capabilities.symbols) return symbolsUnavailable();
		return withProcess(tokenOptions.signal, (state) =>
			requestSymbols(
				lifecycle,
				state,
				"digest",
				undefined,
				tokenOptions.signal,
				"Zig backend returned a malformed symbol digest result.",
				parseDigestResult,
			),
		);
	};

	const clearSymbols = (revision: number, tokenOptions: ZigBackendTokenOptions = {}): Promise<number> => {
		if (!lifecycle.capabilities.symbols) return symbolsUnavailable();
		return withProcess(tokenOptions.signal, (state) =>
			requestSymbols(
				lifecycle,
				state,
				"clear",
				{ revision },
				tokenOptions.signal,
				"Zig backend returned a malformed symbol clear result.",
				parseRevisionResult,
			),
		);
	};

	const shutdown = (): Promise<void> => {
		if (lifecycle.shutdownPromise !== undefined) return lifecycle.shutdownPromise;
		lifecycle.disposed = true;
		const promise = new Promise<void>((resolve) => {
			lifecycle.shutdownResolve = resolve;
		});
		lifecycle.shutdownPromise = promise;
		cancelRestartWindow(lifecycle);
		rejectAllPending(lifecycle, createShutdownError());

		const state = lifecycle.child;
		if (state === undefined) {
			completeShutdown(lifecycle);
			return promise;
		}
		sendShutdownRequest(lifecycle, state);
		lifecycle.shutdownTimer = setTimeout(() => {
			lifecycle.shutdownTimer = undefined;
			if (state.finalized) return;
			terminateProcess(
				lifecycle,
				options,
				state,
				"Zig backend did not exit within the shutdown grace period.",
				false,
			);
		}, SHUTDOWN_GRACE_MS);
		return promise;
	};

	return {
		lex,
		parse,
		documentSymbols,
		queryDeclarations,
		queryReferences,
		renameDocument,
		queryHighlights,
		queryFoldingRanges,
		queryDefinition,
		queryHover,
		querySignatureHelp,
		queryCompletion,
		syncWorkspaceFiles,
		removeWorkspaceFiles,
		queryWorkspaceDefinition,
		queryWorkspaceReferences,
		readEmbeddedScript,
		notifyWorkspaceFiles,
		closeDocument,
		get capabilities(): ZigBackendCapabilities {
			return { ...lifecycle.capabilities };
		},
		ingestSymbols,
		removeSymbols,
		querySymbols,
		digestSymbols,
		clearSymbols,
		status,
		start,
		shutdown,
	};
};

export const zigBackendRequiresBuiltBinary = (environment: Readonly<Record<string, string | undefined>>): boolean =>
	environment[REQUIRE_BACKEND_ENVIRONMENT_KEY] === "1";
