import { deepStrictEqual, ok, strictEqual } from "node:assert";
import { performance } from "node:perf_hooks";
import { createZigBackend, type ZigBackend } from "../src/backend/zig_backend.js";
import { createBindingIndex } from "../src/index/bindings.js";
import { createFileIndex } from "../src/index/file_index.js";
import { createSymbolIndex } from "../src/index/symbol_index.js";
import { createTypeResolutionIndex } from "../src/index/type_resolution.js";
import { SemanticQueryEngine } from "../src/language/semantic/query_engine.js";

interface Measurement {
	readonly p50ms: number;
	readonly p95ms: number;
}

/**
 * A class per file so cross-file resolution has real work: each `Type` file
 * declares a member and the caller file reaches it through a typed parameter.
 */
const workspaceFor = (files: number): ReadonlyMap<string, string> =>
	new Map<string, string>([
		...Array.from({ length: files }, (_unused, index): [string, string] => [
			`file:///type-${index}.gd`,
			[`class_name Type${index}`, "extends Base", `var member_${index}: int`, ""].join("\n"),
		]),
		["file:///base.gd", ["class_name Base", "var shared: int", "func touch():", "\tshared = 1", ""].join("\n")],
		[
			"file:///caller.gd",
			Array.from({ length: files }, (_unused, index) =>
				[`func use_${index}(value: Type${index}):`, `\tvalue.member_${index} = ${index}`, "\tshared = 2", ""].join("\n"),
			).join("\n"),
		],
	]);

const measure = async (action: () => unknown, iterations: number, warmup: number): Promise<Measurement> => {
	const samples: number[] = [];
	await Array.from({ length: iterations + warmup }).reduce(async (pending, _unused, index) => {
		await pending;
		const started = performance.now();
		await action();
		if (index >= warmup) samples.push(performance.now() - started);
	}, Promise.resolve());
	const ordered = samples.sort((left, right) => left - right);
	const percentile = (fraction: number): number =>
		Number((ordered[Math.min(ordered.length - 1, Math.floor(ordered.length * fraction))] ?? 0).toFixed(4));
	return { p50ms: percentile(0.5), p95ms: percentile(0.95) };
};

const profile = async (
	backend: ZigBackend,
	files: number,
	iterations: number,
	warmup: number,
	revision: { value: number },
): Promise<Readonly<Record<string, unknown>>> => {
	const sync = backend.syncWorkspaceFiles;
	const queryDefinition = backend.queryWorkspaceDefinition;
	const queryReferences = backend.queryWorkspaceReferences;
	ok(sync && queryDefinition && queryReferences, "backend adapter must expose the workspace queries");
	const workspace = workspaceFor(files);
	const entries = [...workspace].map(([uri, source]) => ({ uri, source }));
	const callerUri = "file:///caller.gd";
	const callerSource = workspace.get(callerUri) ?? "";
	const memberOffset = callerSource.indexOf("member_") + "member_".length;

	// `revision.value` is the last revision written. Each sync consumes one
	// revision per file, and the index is monotonic for the whole session, so
	// the counter is shared across sizes rather than reset.
	const syncWorkspace = (): Promise<void> => {
		const first = revision.value + 1;
		revision.value += entries.length;
		return sync.call(backend, first, entries);
	};

	await syncWorkspace();
	const definition = await queryDefinition.call(backend, revision.value, callerUri, memberOffset);
	ok(definition.resolved, "workspace definition must resolve");

	const buildEngine = () => {
		const fileIndex = createFileIndex();
		const symbols = createSymbolIndex(fileIndex);
		const bindings = createBindingIndex(fileIndex);
		const entries = [...workspace];
		entries.reduce((index, [uri, source]) => {
			index.update(uri, source, 1);
			return index;
		}, fileIndex);
		entries.reduce((indexes, [uri]) => {
			indexes.symbols.update(uri);
			indexes.bindings.update(uri);
			return indexes;
		}, { symbols, bindings });
		const types = createTypeResolutionIndex(fileIndex, symbols, bindings);
		return {
			engine: new SemanticQueryEngine(fileIndex, symbols, bindings, types),
			fileIndex,
			symbols,
			bindings,
		};
	};
	const maintainable = buildEngine();
	const engine = maintainable.engine;
    const expectedDefinition = engine.getDefinition(callerUri, { offset: memberOffset });
    strictEqual(expectedDefinition.confidence, "exact");
    ok(expectedDefinition.value);
    deepStrictEqual(
        definition.locations.map(({ uri, offset }) => ({ uri, offset })),
        [{ uri: expectedDefinition.value.uri, offset: expectedDefinition.value.nameOffset }],
    );
    ok(definition.locations.every((location) => location.endOffset >= location.offset));
    const references = await queryReferences.call(backend, revision.value, callerUri, memberOffset, true);
    ok(references.resolved);
    const expectedReferences = engine.getReferences(callerUri, { offset: memberOffset }, true);
    strictEqual(expectedReferences.confidence, "exact");
    ok(expectedReferences.value);
    deepStrictEqual(
        references.locations.map((location) => `${location.uri}:${location.offset}`).sort(),
        expectedReferences.value.map((location) => `${location.uri}:${location.range.start.offset}`).sort(),
    );
	const zigSync = await measure(syncWorkspace, iterations, warmup);
    const zigDefinition = await measure(
        () => queryDefinition.call(backend, revision.value, callerUri, memberOffset), iterations, warmup,
    );
    const zigReferences = await measure(
        () => queryReferences.call(backend, revision.value, callerUri, memberOffset, true), iterations, warmup,
    );
    const zigSyncAndDefinition = await measure(async () => {
        await syncWorkspace();
        await queryDefinition.call(backend, revision.value, callerUri, memberOffset);
    }, iterations, warmup);
	const zigEdit = { version: 0 };
	const zigIncrementalSyncAndDefinition = await measure(async () => {
		const source = `${callerSource}# incremental edit ${zigEdit.version++ & 1}\n`;
		const first = revision.value + 1;
		revision.value = first;
		await sync.call(backend, first, [{ uri: callerUri, source }]);
		const answer = await queryDefinition.call(backend, revision.value, callerUri, memberOffset);
		ok(answer.resolved, "incremental workspace definition must resolve");
	}, iterations, warmup);
	const typeScriptRebuild = await measure(() => buildEngine(), iterations, warmup);
	const typeScriptDefinition = await measure(
		() => engine.getDefinition(callerUri, { offset: memberOffset }),
		iterations,
		warmup,
	);
	const typeScriptReferences = await measure(
		() => engine.getReferences(callerUri, { offset: memberOffset }, true),
		iterations,
		warmup,
	);
    const typeScriptRebuildAndDefinition = await measure(
		() => buildEngine().engine.getDefinition(callerUri, { offset: memberOffset }), iterations, warmup,
    );
	const typeScriptEdit = { version: 0, document: 2 };
	const typeScriptIncrementalSyncAndDefinition = await measure(() => {
		const source = `${callerSource}# incremental edit ${typeScriptEdit.version++ & 1}\n`;
		maintainable.fileIndex.update(callerUri, source, typeScriptEdit.document++);
		maintainable.symbols.update(callerUri);
		maintainable.bindings.update(callerUri);
		const answer = maintainable.engine.getDefinition(callerUri, { offset: memberOffset });
		strictEqual(answer.confidence, "exact");
		ok(answer.value);
	}, iterations, warmup);

	return {
		files: workspace.size,
		utf16Units: [...workspace.values()].reduce((total, source) => total + source.length, 0),
        verifiedResults: { definitions: definition.locations.length, references: references.locations.length },
		zigSync,
		zigDefinition,
		zigReferences,
        zigSyncAndDefinition,
		zigIncrementalSyncAndDefinition,
		typeScriptRebuild,
		typeScriptDefinition,
		typeScriptReferences,
        typeScriptRebuildAndDefinition,
		typeScriptIncrementalSyncAndDefinition,
	};
};

async function main(): Promise<void> {
	const iterations = Number(process.env["PROFILE_ITERATIONS"] ?? 20);
	const warmup = Number(process.env["PROFILE_WARMUP"] ?? 5);
	ok(Number.isInteger(iterations) && iterations > 0, "PROFILE_ITERATIONS must be a positive integer");
	ok(Number.isInteger(warmup) && warmup >= 0, "PROFILE_WARMUP must be a non-negative integer");
	const backend = createZigBackend();
	try {
		await backend.start();
		ok(backend.capabilities.workspace, "build the backend with workspace capability first");
		const results: Readonly<Record<string, unknown>>[] = [];
		const revision = { value: 0 };
		await [8, 64, 256].reduce(async (pending, files) => {
			await pending;
			results.push(await profile(backend, files, iterations, warmup, revision));
		}, Promise.resolve());
		console.log(
			JSON.stringify({ node: process.version, platform: process.platform, iterations, warmup, results }, null, 2),
		);
	} finally {
		await backend.shutdown();
	}
}

main().catch((error: unknown) => {
	console.error(error instanceof Error ? error.stack : String(error));
	process.exitCode = 1;
});
