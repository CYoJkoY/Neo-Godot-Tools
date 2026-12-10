import { strict as assert } from "node:assert";
import { test } from "node:test";
import type { ZigBackend, ZigWorkspaceFile } from "../backend/zig_backend.js";
import { createZigWorkspaceBridge } from "./zig_workspace_bridge.js";

const base = { uri: "file:///base.gd", source: "class_name Base\nvar speed: int\n" };
const caller = { uri: "file:///caller.gd", source: "func run(actor: Base):\n\tactor.speed = 1\n" };
const target = { uri: caller.uri, offset: caller.source.indexOf("speed") };

function fixture() {
	let revision = 0;
	let failAfter = -1;
	let failQuery = false;
	let unresolved = false;
	const sources = new Map<string, string>();
	const mutations: number[] = [];
	const put = async (first: number, files: readonly ZigWorkspaceFile[]): Promise<void> => {
		for (const [index, file] of files.entries()) {
			assert.ok(first + index > revision, "revision must advance even after partial failures");
			revision = first + index;
			mutations.push(revision);
			sources.set(file.uri, file.source);
			if (index === failAfter) throw new Error("partial write");
		}
	};
	const backend = {
		capabilities: { workspace: true },
		notifyWorkspaceFiles: async () => undefined,
		syncWorkspaceFiles: put,
		removeWorkspaceFiles: async (next: number, uris: readonly string[]) => {
			assert.ok(next > revision);
			revision = next;
			mutations.push(next);
			for (const uri of uris) sources.delete(uri);
		},
		queryWorkspaceDefinition: async (at: number) => {
			if (failQuery) throw new Error("process restarted");
			assert.equal(at, revision);
			if (unresolved) return { resolved: false, locations: [] };
			return { resolved: true, locations: [{ uri: base.uri, offset: 24, endOffset: 29 }] };
		},
		queryWorkspaceReferences: async (at: number) => {
			assert.equal(at, revision);
			return { resolved: true, locations: [] };
		},
	} as unknown as ZigBackend;
	return {
		backend, sources, mutations,
		failAfter: (index: number) => { failAfter = index; },
		failQuery: (value: boolean) => { failQuery = value; },
		unresolvedQuery: (value: boolean) => { unresolved = value; },
	};
}

test("workspace bridge reuses a clean revision and serializes concurrent syncs", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	assert.deepEqual(await Promise.all([bridge.sync([base, caller]), bridge.sync([base, caller])]), [2, 2]);
	assert.equal(await bridge.sync([base, caller]), 2);
	assert.deepEqual(state.mutations, [1, 2]);
	assert.ok(await bridge.definition(2, target));
	assert.deepEqual(await bridge.references(2, target, false), { resolved: true, locations: [] });
	assert.equal(await bridge.definition(1, target), undefined);
});

test("workspace bridge sends only changed files after a successful sync", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	assert.equal(await bridge.sync([base, caller]), 2);
	const changedCaller = { ...caller, source: `${caller.source}func extra():\n\tpass\n` };
	assert.equal(await bridge.sync([base, changedCaller]), 3);
	assert.equal(state.sources.get(base.uri), base.source);
	assert.equal(state.sources.get(caller.uri), changedCaller.source);
	assert.deepEqual(state.mutations, [1, 2, 3]);
});

test("workspace bridge retries changed files after deletion without losing removed files", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	await bridge.sync([base, caller]);
	const changedCaller = { ...caller, source: `${caller.source}func extra():\n\tpass\n` };
	state.failAfter(0);
	assert.equal(await bridge.sync([changedCaller]), undefined);
	assert.equal(await bridge.definition(2, target), undefined);
	state.failAfter(-1);
	const revision = await bridge.sync([changedCaller]);
	assert.equal(revision, 6);
	assert.deepEqual([...state.sources.keys()], [changedCaller.uri]);
	assert.equal(state.sources.get(changedCaller.uri), changedCaller.source);
	assert.ok(await bridge.references(revision, target, true));
});

test("workspace bridge remembers files introduced by a partial batch and burns the full revision range", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	state.failAfter(0);
	assert.equal(await bridge.sync([base, caller]), undefined);
	state.failAfter(-1);
	assert.equal(await bridge.sync([caller]), 4);
	assert.deepEqual([...state.sources.keys()], [caller.uri]);
	assert.deepEqual(state.mutations, [1, 3, 4]);
});

test("workspace bridge bounds a wedged sync, aborts it and retries", async () => {
	const state = fixture();
	let signal: AbortSignal | undefined;
	const original = state.backend.syncWorkspaceFiles;
	state.backend.syncWorkspaceFiles = async (_revision, _files, options) => {
		signal = options?.signal;
		await new Promise<void>(() => {});
	};
	const bridge = createZigWorkspaceBridge({ backend: state.backend, timeoutMs: 10 });
	assert.equal(await bridge.sync([base, caller]), undefined);
	assert.equal(signal?.aborted, true);
	state.backend.syncWorkspaceFiles = original;
	assert.equal(await bridge.sync([base, caller]), 4);
});

test("workspace bridge invalidates its snapshot after a failed query", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	await bridge.sync([base, caller]);
	state.failQuery(true);
	assert.equal(await bridge.definition(2, target), undefined);
	state.failQuery(false);
	assert.equal(await bridge.sync([base, caller]), 4);
	assert.ok(await bridge.definition(4, target));
});

test("workspace bridge keeps the mirror current when a query resolves nothing", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	await bridge.sync([base, caller]);
	state.unresolvedQuery(true);
	assert.deepEqual(await bridge.definition(2, target), { resolved: false, locations: [] });
	state.unresolvedQuery(false);
	assert.ok(await bridge.definition(2, target));
	assert.deepEqual(state.mutations, [1, 2]);
});

test("workspace bridge ignores cancelled queries and unavailable capabilities", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	await bridge.sync([base, caller]);
	assert.equal(await bridge.definition(2, target, { signal: AbortSignal.abort() }), undefined);
	const unavailable = createZigWorkspaceBridge({ backend: { capabilities: {} } as ZigBackend });
	assert.equal(await unavailable.sync([base]), undefined);
});

test("workspace bridge clears the final file without issuing an empty batch", async () => {
	const state = fixture();
	const bridge = createZigWorkspaceBridge({ backend: state.backend });
	await bridge.sync([base]);
	assert.equal(await bridge.sync([]), 2);
	assert.equal(await bridge.sync([]), 2);
	assert.equal(state.sources.size, 0);
});
