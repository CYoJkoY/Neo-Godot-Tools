import { deepStrictEqual, ok } from "node:assert";
import { performance } from "node:perf_hooks";
import { parseGDScript } from "../src/analyzer/parser.js";
import { createZigBackend, type ZigBackend } from "../src/backend/zig_backend.js";
import { collectSymbols } from "../src/index/symbol.js";

interface Measurement {
	readonly p50ms: number;
	readonly p95ms: number;
}

const sourceFor = (declarations: number, revision: number): string =>
	[
		"class_name Generated",
		"extends Node",
		`var revision: int = ${revision}`,
		...Array.from({ length: declarations }, (_unused, index) =>
			[
				`var field_${index}: int = ${index}`,
				`func method_${index}(value: int, amount: int = ${index}) -> int:`,
				"\tvar next_value: int = value + amount",
				"\treturn next_value",
				"",
			].join("\n"),
		),
	].join("\n");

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
	declarations: number,
	iterations: number,
	warmup: number,
): Promise<Readonly<Record<string, unknown>>> => {
	const query = backend.documentSymbols;
	ok(query, "backend adapter must expose document symbols");
	const uri = `file:///profile-${declarations}.gd`;
	const source = sourceFor(declarations, 1);
	const first = await query(uri, source, 1);
	deepStrictEqual(
		first.map((symbol) => symbol.name),
		collectSymbols(parseGDScript(source).ast, uri).map((symbol) => symbol.name),
	);
	const fullAstRpc = await measure(() => backend.parse(source), iterations, warmup);
	const cachedOutline = await measure(() => query(uri, source, 1), iterations, warmup);
	const revision = { value: 1 };
	const nativeEdits = await measure(
		() => {
			revision.value++;
			return query(uri, sourceFor(declarations, revision.value), revision.value);
		},
		iterations,
		warmup,
	);
	const typeScriptEdits = await measure(
		() => {
			revision.value++;
			const edited = sourceFor(declarations, revision.value);
			return collectSymbols(parseGDScript(edited).ast, uri);
		},
		iterations,
		warmup,
	);
	const insertionSource = (): string => {
		revision.value++;
		return sourceFor(declarations, 1).replace(
			"value + amount",
			`value + amount${" + 1".repeat((revision.value % 8) + 1)}`,
		);
	};
	const nativeInsertions = await measure(() => query(uri, insertionSource(), revision.value), iterations, warmup);
	const typeScriptInsertions = await measure(
		() => collectSymbols(parseGDScript(insertionSource()).ast, uri),
		iterations,
		warmup,
	);
	await backend.closeDocument?.(uri);
	return {
		declarations,
		utf16Units: source.length,
		fullAstRpc,
		cachedOutline,
		nativeEdits,
		typeScriptEdits,
		nativeInsertions,
		typeScriptInsertions,
	};
};

async function main(): Promise<void> {
	const iterations = Number(process.env["PROFILE_ITERATIONS"] ?? 40);
	const warmup = Number(process.env["PROFILE_WARMUP"] ?? 10);
	ok(Number.isInteger(iterations) && iterations > 0, "PROFILE_ITERATIONS must be a positive integer");
	ok(Number.isInteger(warmup) && warmup >= 0, "PROFILE_WARMUP must be a non-negative integer");
	const backend = createZigBackend();
	try {
		await backend.start();
		ok(backend.capabilities.documents, "build the backend with documents capability first");
		const results: Readonly<Record<string, unknown>>[] = [];
		await [4, 64, 512, 2048].reduce(async (pending, declarations) => {
			await pending;
			results.push(await profile(backend, declarations, iterations, warmup));
		}, Promise.resolve());
		console.log(
			JSON.stringify({ node: process.version, platform: process.platform, iterations, warmup, results }, null, 2),
		);
	} finally {
		await backend.shutdown();
	}
}

main().catch((error: unknown) => {
	console.error(error instanceof Error ? error.message : String(error));
	process.exitCode = 1;
});
