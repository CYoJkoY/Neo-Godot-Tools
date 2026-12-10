import { strict as assert } from "node:assert";
import { statSync } from "node:fs";
import * as path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { createBindingIndex } from "../index/bindings.js";
import { createFileIndex } from "../index/file_index.js";
import { createSymbolIndex } from "../index/symbol_index.js";
import { createTypeResolutionIndex } from "../index/type_resolution.js";
import { SemanticQueryEngine } from "../language/semantic/query_engine.js";
import { createZigBackend, resolveZigBackendExecutable, zigBackendRequiresBuiltBinary } from "./zig_backend.js";

const isRegularFile = (candidate: string): boolean => {
	try {
		return statSync(candidate).isFile();
	} catch {
		return false;
	}
};

const availability = resolveZigBackendExecutable(__dirname, process.env, process.platform, isRegularFile);
const requiresBinary = zigBackendRequiresBuiltBinary(process.env);
const binarySkip =
	availability.kind === "resolved" || requiresBinary
		? false
		: 'Zig backend binary not built. Run "npm run build:backend", set NEO_GODOT_TOOLS_REQUIRE_ZIG_BACKEND=1 to fail instead of skipping.';

/**
 * One workspace where `player.speed` in caller.gd is reached through a typed
 * parameter, child.gd inherits the member, and the declaration lives in base.gd.
 */
const workspace: ReadonlyMap<string, string> = new Map([
	["file:///base.gd", "class_name Base\nvar speed: int\n"],
	["file:///child.gd", "class_name Child\nextends Base\nfunc run():\n\tspeed = 2\n"],
	["file:///caller.gd", "func run(player: Base):\n\tplayer.speed = 1\n"],
]);

const createEngine = (files: ReadonlyMap<string, string>): SemanticQueryEngine => {
	const fileIndex = createFileIndex();
	const symbols = createSymbolIndex(fileIndex);
	const bindings = createBindingIndex(fileIndex);
	for (const [uri, source] of files) fileIndex.update(uri, source, 1);
	for (const uri of files.keys()) {
		symbols.update(uri);
		bindings.update(uri);
	}
	const types = createTypeResolutionIndex(fileIndex, symbols, bindings);
	return new SemanticQueryEngine(fileIndex, symbols, bindings, types);
};

const offsetOf = (source: string, needle: string, from = 0): number => {
	const offset = source.indexOf(needle, from);
	assert.ok(offset >= 0, `missing ${needle}`);
	return offset;
};

test("workspace definition and references agree with the TypeScript index", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		assert.ok(adapter.syncWorkspaceFiles);
		assert.ok(adapter.queryWorkspaceDefinition);
		assert.ok(adapter.queryWorkspaceReferences);

		// Each file update consumes one revision, so the last written one is the
		// revision queries must carry.
		const firstRevision = 1;
		const revision = firstRevision + workspace.size - 1;
		await adapter.syncWorkspaceFiles(
			firstRevision,
			[...workspace].map(([uri, source]) => ({ uri, source })),
		);
		assert.equal(adapter.capabilities.workspace, true);
		const engine = createEngine(workspace);

		const callerUri = "file:///caller.gd";
		const callerSource = workspace.get(callerUri) ?? "";
		const memberOffset = offsetOf(callerSource, "speed");

		const definition = await adapter.queryWorkspaceDefinition(revision, callerUri, memberOffset);
		assert.equal(definition.resolved, true);
		const expectedDefinition = engine.getDefinition(callerUri, { offset: memberOffset });
		assert.equal(expectedDefinition.confidence, "exact");
		const expectedUri = expectedDefinition.value?.uri;
		assert.ok(expectedUri !== undefined);
		assert.deepEqual(
			definition.locations.map((location) => location.uri),
			[expectedUri],
		);
		if (expectedDefinition.value?.nameOffset !== undefined) {
			assert.equal(definition.locations[0]?.offset, expectedDefinition.value.nameOffset);
		}

		const references = await adapter.queryWorkspaceReferences(revision, callerUri, memberOffset, false);
		const expectedReferences = engine.getReferences(callerUri, { offset: memberOffset }, false);
		assert.equal(expectedReferences.confidence, "exact");
		const expectedLocations = new Set(
			(expectedReferences.value ?? []).map((reference) => `${reference.uri}:${reference.range.start.offset}`),
		);
		for (const location of references.locations) {
			assert.ok(
				expectedLocations.has(`${location.uri}:${location.offset}`),
				`Zig reference ${location.uri}:${location.offset} is not in the TypeScript set`,
			);
		}
		assert.ok(references.locations.length > 0);

		// The base declaration resolves from the file that declares it too.
		const baseUri = "file:///base.gd";
		const baseSource = workspace.get(baseUri) ?? "";
		const declarationOffset = offsetOf(baseSource, "speed");
		const baseDefinition = await adapter.queryWorkspaceDefinition(revision, baseUri, declarationOffset);
		assert.deepEqual(
			baseDefinition.locations.map((location) => location.uri),
			[baseUri],
		);
	} finally {
		await adapter.shutdown();
	}
});

test("workspace index rejects stale revisions", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		assert.ok(adapter.syncWorkspaceFiles);
		assert.ok(adapter.queryWorkspaceDefinition);
		await adapter.syncWorkspaceFiles(10, [{ uri: "file:///only.gd", source: "var value = 1\n" }]);
		await assert.rejects(adapter.syncWorkspaceFiles(5, [{ uri: "file:///only.gd", source: "var value = 2\n" }]));
		await assert.rejects(adapter.queryWorkspaceDefinition(4, "file:///only.gd", 4));
	} finally {
		await adapter.shutdown();
	}
});

test("the workspace rename request validates replacements natively", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		assert.ok(adapter.syncWorkspaceFiles);
		assert.ok(adapter.queryWorkspaceReferences);
		await adapter.syncWorkspaceFiles(
			1,
			[...workspace].map(([uri, source]) => ({ uri, source })),
		);
		const revision = workspace.size;
		const callerUri = "file:///caller.gd";
		const memberOffset = offsetOf(workspace.get(callerUri) ?? "", "speed");

		const accepted = await adapter.queryWorkspaceReferences(revision, callerUri, memberOffset, true, { newName: "velocity" });
		assert.equal(accepted.resolved, true);
		assert.ok(accepted.locations.length > 0);
		await assert.rejects(adapter.queryWorkspaceReferences(revision, callerUri, memberOffset, true, { newName: "if" }));
		await assert.rejects(adapter.queryWorkspaceReferences(revision, callerUri, memberOffset, true, { newName: "2fast" }));
	} finally {
		await adapter.shutdown();
	}
});

for (const version of ["3.6.2", "4.5.1"]) {
	test(`mirrored workspace keeps embedded ${version} resource scripts queryable across reloads`, { skip: binarySkip }, async () => {
		const root = path.resolve(process.cwd(), "test_fixtures", "scene_semantics");
		const adapter = createZigBackend({ workspace: Promise.resolve({ rootUri: pathToFileURL(root).href, godotVersion: version }) });
		try {
			await adapter.start();
			assert.equal(adapter.capabilities.workspaceMetadata, true);
			assert.ok(adapter.syncWorkspaceFiles);
			assert.ok(adapter.queryWorkspaceDefinition);
			assert.ok(adapter.readEmbeddedScript);
			const generation = version.startsWith("4.") ? "4" : "3";
			const probeUri = pathToFileURL(path.join(root, "resources", "probe.gd")).href;
			const probe = `extends Node\nconst STYLE = preload("embedded_style${generation}.tres")\nfunc probe():\n\tSTYLE.embedded_marker\n`;
			await adapter.syncWorkspaceFiles(1, [{ uri: probeUri, source: probe }]);
			const offset = probe.indexOf("embedded_marker");
			const definition = await adapter.queryWorkspaceDefinition(1, probeUri, offset);
			assert.equal(definition.resolved, true);
			const embedded = definition.locations[0]?.uri;
			assert.ok(embedded !== undefined);
			const owner = pathToFileURL(path.join(root, "resources", `embedded_style${generation}.tres`)).href;
			assert.equal(embedded.split("#")[0], owner);
			assert.equal(embedded.split("#")[1], generation === "4" ? "GDScript_style" : "1");
			const source = await adapter.readEmbeddedScript(embedded);
			assert.equal(source?.replaceAll("\r\n", "\n"), "extends StyleBoxFlat\nvar embedded_marker = 42\n");
			// A reload notification refreshes native metadata without moving the
			// mirrored workspace revision, so the source stays queryable at the
			// revision the bridge last synced.
			await adapter.notifyWorkspaceFiles?.([{ uri: owner, type: 2 }]);
			assert.equal(await adapter.readEmbeddedScript(embedded), source);
			const stillThere = await adapter.queryWorkspaceDefinition(1, probeUri, offset);
			assert.deepEqual(stillThere.locations.map((location) => location.uri), definition.locations.map((location) => location.uri));
		} finally {
			await adapter.shutdown();
		}
	});
}
