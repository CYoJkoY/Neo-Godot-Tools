/**
 * Keeps the Zig workspace index in step with the TypeScript file index.
 *
 * The index stays authoritative: this module only mirrors its contents so a
 * cross-file query can be answered natively. Each sync sends changed files in
 * one batch and removes deleted files over a monotonically increasing
 * revision range (one revision per mutation), so a query names the exact
 * revision it was built from. A failed or timed-out sync still burns its range
 * and keeps the previous mirror conservatively mirrored, so the next sync
 * retries uncertain files and removals. Any failure leaves `query` returning
 * `undefined`, which keeps the TypeScript answer in charge.
 */

import type {
	ZigBackend,
	ZigBackendTokenOptions,
	ZigBackendFileChange,
	ZigWorkspaceQueryResult,
} from "../backend/zig_backend.js";
import { withTimeout } from "../utils/scheduling.js";

/** One indexed file as the bridge sees it. */
export interface ZigWorkspaceSource {
	readonly uri: string;
	readonly source: string;
}

/** What the bridge queries: one word at one offset of one file. */
export interface ZigWorkspaceTarget {
	readonly uri: string;
	readonly offset: number;
}

export interface ZigWorkspaceBridgeOptions {
	readonly backend: ZigBackend;
	readonly onDiagnostic?: (message: string) => void;
	readonly timeoutMs?: number;
}

export interface ZigWorkspaceBridge {
	notify?(changes: readonly ZigBackendFileChange[]): Promise<void>;
	readSource?(uri: string, options?: ZigBackendTokenOptions): Promise<string | undefined>;
	/**
	 * Synchronizes the mirrored index. Returns the revision the Zig index holds
	 * after the update, or `undefined` when the mirror is unavailable.
	 */
	sync(files: readonly ZigWorkspaceSource[], options?: ZigBackendTokenOptions): Promise<number | undefined>;
	/**
	 * Cross-file definition at `revision`. Returns `undefined` when the
	 * mirror is unavailable or the query fails; an answer that resolves
	 * nothing is returned as `resolved: false` so the mirror stays current.
	 */
	definition(
		revision: number,
		target: ZigWorkspaceTarget,
		options?: ZigBackendTokenOptions,
	): Promise<ZigWorkspaceQueryResult | undefined>;
	/** Cross-file references at `revision`; same fallback contract as `definition`. */
	references(
		revision: number,
		target: ZigWorkspaceTarget,
		includeDeclaration: boolean,
		options?: ZigBackendTokenOptions & { readonly newName?: string },
	): Promise<ZigWorkspaceQueryResult | undefined>;
}

/** Bounds a sync so a wedged sidecar cannot stall the editor request. */
const SYNC_TIMEOUT_MS = 2000;

const describeError = (error: unknown): string =>
	error instanceof Error ? error.message : String(error);

/** Mutable mirror bookkeeping, kept in one object so the closures stay `const`-bound. */
interface MirrorState {
	pending: Promise<unknown>;
	revision: number;
	readonly mirrored: Set<string>;
	snapshot: ReadonlyMap<string, string> | undefined;
	readyRevision: number | undefined;
	generation: number;
}

const createMirrorState = (): MirrorState => ({
	pending: Promise.resolve(),
	revision: 0,
	mirrored: new Set<string>(),
	snapshot: undefined,
	readyRevision: undefined,
	generation: 0,
});

export function createZigWorkspaceBridge(options: ZigWorkspaceBridgeOptions): ZigWorkspaceBridge {
	const { backend } = options;
	/**
	 * Serializes syncs so two overlapping callers cannot interleave their
	 * revisions; the last requested contents win because each task re-reads
	 * its own snapshot when it starts.
	 */
	const mirror = createMirrorState();
	const { mirrored } = mirror;
	const timeoutMs = options.timeoutMs ?? SYNC_TIMEOUT_MS;

	const report = (message: string): void => {
		const handler = options.onDiagnostic;
		if (handler === undefined) return;
		try {
			handler(message);
		} catch (error: unknown) {
			console.error("Zig workspace bridge diagnostic handler failed.", error);
		}
	};

	const supportsWorkspace = (): boolean =>
		backend.capabilities.workspace === true &&
		backend.syncWorkspaceFiles !== undefined &&
		backend.removeWorkspaceFiles !== undefined &&
		backend.queryWorkspaceDefinition !== undefined &&
		backend.queryWorkspaceReferences !== undefined;

	const notify = (changes: readonly ZigBackendFileChange[]): Promise<void> => {
		mirror.generation++;
		const task = mirror.pending.then(async () => {
			if (backend.notifyWorkspaceFiles === undefined || changes.length === 0) return;
			try {
				await backend.notifyWorkspaceFiles(changes);
			} catch (error: unknown) {
				mirror.readyRevision = undefined;
				report(`Zig workspace metadata refresh failed: ${describeError(error)}`);
			}
		});
		mirror.pending = task;
		return task;
	};

	const readSource = async (uri: string, tokenOptions: ZigBackendTokenOptions = {}): Promise<string | undefined> => {
		await mirror.pending;
		if (tokenOptions.signal?.aborted) return undefined;
		return backend.readEmbeddedScript?.(uri, tokenOptions);
	};

	const advance = async (
		count: number,
		request: (atRevision: number, signal: AbortSignal | undefined) => Promise<void>,
		signal: AbortSignal | undefined,
	): Promise<boolean> => {
		const atRevision = mirror.revision + 1;
		mirror.revision += count;
		const controller = new AbortController();
		const abort = (): void => controller.abort();
		signal?.addEventListener("abort", abort, { once: true });
		if (signal?.aborted) controller.abort();
		const outcome: { failure?: unknown } = {};
		const settled = Promise.resolve().then(() => request(atRevision, controller.signal))
			.then(() => true)
			.catch((error: unknown) => {
				outcome.failure = error;
				return false;
			});
		const completed = await withTimeout(settled, timeoutMs, abort);
		signal?.removeEventListener("abort", abort);
		if (completed === true && !controller.signal.aborted) return true;
		report(`Zig workspace index is off: ${outcome.failure === undefined ? "request timed out" : describeError(outcome.failure)}`);
		return false;
	};

	const syncNow = async (
		files: readonly ZigWorkspaceSource[],
		signal: AbortSignal | undefined,
	): Promise<number | undefined> => {
		if (!supportsWorkspace() || signal?.aborted) return undefined;
		const syncFiles = backend.syncWorkspaceFiles;
		const removeFiles = backend.removeWorkspaceFiles;
		if (syncFiles === undefined || removeFiles === undefined) return undefined;
		const incoming = new Map(files.map((file) => [file.uri, file.source]));
		if (mirror.readyRevision !== undefined && mirror.snapshot?.size === incoming.size &&
			[...incoming].every(([uri, source]) => mirror.snapshot?.get(uri) === source)) return mirror.readyRevision;
		const changed = mirror.readyRevision === undefined || mirror.snapshot === undefined
			? files
			: files.filter((file) => mirror.snapshot?.get(file.uri) !== file.source);
		mirror.readyRevision = undefined;
		const removed = [...mirrored].filter((uri) => !incoming.has(uri));
		const removalsDone = await removed.reduce<Promise<boolean>>(async (pending, uri) => {
			if (!(await pending)) return false;
			const ok = await advance(
				1,
				(atRevision, atSignal) => removeFiles.call(backend, atRevision, [uri], { signal: atSignal }),
				signal,
			);
			return ok;
		}, Promise.resolve(true));
		if (!removalsDone) return undefined;
		const entries = changed.map((file) => ({ uri: file.uri, source: file.source }));
		entries.reduce((set, file) => set.add(file.uri), mirrored);
		if (entries.length > 0 && !await advance(entries.length,
			(atRevision, atSignal) => syncFiles.call(backend, atRevision, entries, { signal: atSignal }), signal)) return undefined;
		mirrored.clear();
		[...incoming.keys()].reduce((set, uri) => set.add(uri), mirrored);
		mirror.snapshot = incoming;
		mirror.readyRevision = mirror.revision;
		return mirror.revision;
	};

	const sync = (
		files: readonly ZigWorkspaceSource[],
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<number | undefined> => {
		mirror.generation++;
		const sources = files.map((file) => ({ ...file }));
		const task = mirror.pending.then(() => syncNow(sources, tokenOptions.signal));
		mirror.pending = task.catch(() => undefined);
		return task;
	};

	const query = async (
		atRevision: number,
		signal: AbortSignal | undefined,
		run: (signal: AbortSignal) => Promise<ZigWorkspaceQueryResult>,
	): Promise<ZigWorkspaceQueryResult | undefined> => {
		const atGeneration = mirror.generation;
		await mirror.pending;
		if (signal?.aborted || mirror.readyRevision !== atRevision || atGeneration !== mirror.generation) return undefined;
		const controller = new AbortController();
		const abort = (): void => controller.abort();
		signal?.addEventListener("abort", abort, { once: true });
		try {
			const result = await withTimeout(Promise.resolve().then(() => run(controller.signal)), timeoutMs, abort);
			if (signal?.aborted || atGeneration !== mirror.generation) return undefined;
			if (result === undefined) mirror.readyRevision = undefined;
			// An unresolved but well-formed answer still proves the mirror is
			// current, so it must not force the next query to re-sync.
			return result;
		} catch {
			// An unavailable sidecar, a stale revision or a malformed answer only
			// removes the native contribution; the TypeScript index still answers.
			mirror.readyRevision = undefined;
			return undefined;
		} finally {
			signal?.removeEventListener("abort", abort);
		}
	};

	const definition = (
		atRevision: number,
		target: ZigWorkspaceTarget,
		tokenOptions: ZigBackendTokenOptions = {},
	): Promise<ZigWorkspaceQueryResult | undefined> => {
		const queryDefinition = backend.queryWorkspaceDefinition;
		if (!supportsWorkspace() || queryDefinition === undefined) return Promise.resolve(undefined);
		return query(atRevision, tokenOptions.signal, (signal) =>
			queryDefinition.call(backend, atRevision, target.uri, target.offset, { signal }),
		);
	};

	const references = (
		atRevision: number,
		target: ZigWorkspaceTarget,
		includeDeclaration: boolean,
		tokenOptions: ZigBackendTokenOptions & { readonly newName?: string } = {},
	): Promise<ZigWorkspaceQueryResult | undefined> => {
		const queryReferences = backend.queryWorkspaceReferences;
		if (!supportsWorkspace() || queryReferences === undefined) return Promise.resolve(undefined);
		return query(atRevision, tokenOptions.signal, (signal) =>
			queryReferences.call(backend, atRevision, target.uri, target.offset, includeDeclaration, { ...tokenOptions, signal }),
		);
	};

	return { sync, definition, references, notify, readSource };
}
