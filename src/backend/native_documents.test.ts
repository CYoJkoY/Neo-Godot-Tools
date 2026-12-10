import { strict as assert } from "node:assert";
import { test } from "node:test";
import {
	createNativeDocumentClient,
	nativeDocumentUpdate,
	type NativeDocumentResponse,
	type NativeDocumentResult,
} from "./native_documents.js";
import {
	decodeCompletionResult,
	decodeDefinitionResult,
	decodeDocumentResult,
	decodeFoldingResult,
} from "./zig_backend.js";

const snapshot = (source: string, version = 1) => ({ source, version, symbols: [] });

test("native text deltas reconstruct UTF-16 documents across insertion, deletion and surrogate boundaries", () => {
	const cases = [
		["", "var a = 1\r\n"],
		["var a = 1\r\n", ""],
		["same", "same"],
		["prefix suffix", "prefix changed suffix"],
		["prefix changed suffix", "prefix suffix"],
		['var a = "😀"\r\n', 'var a = "😁"\r\n'],
		['var a = "\uD800"', 'var a = "\uDC00"'],
		["left\r\nright", "left\nright"],
	];
	cases.map(([before, after]) => {
		const update = nativeDocumentUpdate(after, snapshot(before));
		const edit = update["edit"] as { start: number; end: number; textBase64: string };
		const reconstructed =
			before.slice(0, edit.start) +
			Buffer.from(edit.textBase64, "base64").toString("utf16le") +
			before.slice(edit.end);
		assert.equal(reconstructed, after);
		assert.equal(update["baseVersion"], 1);
	});
});

test("native document client serializes revisions and closes before reopening", async () => {
	const calls: Array<{ method: string; params: Readonly<Record<string, unknown>> }> = [];
	const client = createNativeDocumentClient(async (method, params) => {
		calls.push({ method, params });
		await Promise.resolve();
		return method === "documents/close" ? null : snapshot("", params["version"] as number);
	});
	await Promise.all([
		client.symbols("file:///a.gd", "var a = 1", 1),
		client.symbols("file:///a.gd", "var a = 2", 2),
		client.close("file:///a.gd"),
		client.symbols("file:///a.gd", "var b = 1", 1),
	]);
	assert.deepEqual(
		calls.map((call) => call.method),
		["documents/symbols", "documents/symbols", "documents/close", "documents/symbols"],
	);
	assert.equal(calls[1].params["baseVersion"], 1);
	assert.equal(typeof calls[3].params["sourceBase64"], "string");
	await client.symbols("file:///a.gd", "var b = 1", 1);
	assert.equal(calls.length, 4);
});

test("a failed or mismatched native response forces full synchronization", async () => {
	const calls: Readonly<Record<string, unknown>>[] = [];
	let closes = 0;
	const client = createNativeDocumentClient(async (method, params) => {
		if (method === "documents/close") {
			closes++;
			return null;
		}
		calls.push(params);
		if (calls.length === 2) return Promise.reject(new Error("process exited"));
		if (calls.length === 4) return { version: 99, symbols: [] };
		return { version: params["version"] as number, symbols: [] };
	});
	await client.symbols("uri", "var a = 1", 1);
	await assert.rejects(client.symbols("uri", "var a = 2", 2), /process exited/);
	await client.symbols("uri", "var a = 3", 3);
	await assert.rejects(client.symbols("uri", "var a = 4", 4), /version mismatch/);
	await client.symbols("uri", "var a = 5", 5);
	assert.equal(closes, 2);
	assert.equal(calls[2]["baseVersion"], undefined);
	assert.equal(calls[4]["baseVersion"], undefined);
});

test("replacement processes start with a full document snapshot", async () => {
	const calls: Readonly<Record<string, unknown>>[] = [];
	const request = async (
		_method: string,
		params: Readonly<Record<string, unknown>>,
	): Promise<NativeDocumentResult> => {
		calls.push(params);
		return { version: params["version"] as number, symbols: [] };
	};
	await createNativeDocumentClient(request).symbols("uri", "first", 1);
	await createNativeDocumentClient(request).symbols("uri", "second", 2);
	assert.ok(calls.every((params) => typeof params["sourceBase64"] === "string"));
});

test("native outline changes reuse unchanged symbols and validate their base version", async () => {
	const symbol = {
		name: "first",
		detail: "",
		kind: "variable" as const,
		nameOffset: 4,
		parent: null,
		range: { start: { offset: 0, line: 0, character: 0 }, end: { offset: 13, line: 0, character: 13 } },
	};
	const calls: Readonly<Record<string, unknown>>[] = [];
	const client = createNativeDocumentClient(async (method, params) => {
		if (method === "documents/close") return null;
		calls.push(params);
		const version = params["version"] as number;
		if (version === 1 || version === 6) return { version, symbols: [symbol] };
		if (version === 2) return { version, baseVersion: 1, changes: [] };
		if (version === 3)
			return { version, baseVersion: 2, changes: [{ index: 0, symbol: { ...symbol, name: "other" } }] };
		if (version === 4) return { version, baseVersion: 3, changes: [{ index: 99, symbol }] };
		return { version, baseVersion: 1, changes: [] };
	});
	const first = await client.symbols("uri", "first", 1);
	assert.equal(await client.symbols("uri", "second", 2), first);
	assert.equal((await client.symbols("uri", "third", 3))[0].name, "other");
	await assert.rejects(client.symbols("uri", "fourth", 4), /matching snapshot/);
	await assert.rejects(client.symbols("uri", "fifth", 5), /matching snapshot/);
	await client.symbols("uri", "sixth", 6);
	assert.equal(typeof calls[5]["sourceBase64"], "string");
});
test("native declaration queries match local outline filtering and preserve UTF-16 names", async () => {
	const symbols = [
		{
			name: "Box",
			detail: "",
			kind: "class" as const,
			nameOffset: 6,
			parent: null,
			range: { start: { offset: 0, line: 0, character: 0 }, end: { offset: 30, line: 3, character: 0 } },
		},
		{
			name: "value",
			detail: "",
			kind: "variable" as const,
			nameOffset: 15,
			parent: 0,
			range: { start: { offset: 10, line: 1, character: 1 }, end: { offset: 20, line: 1, character: 11 } },
		},
		{
			name: "value",
			detail: "",
			kind: "variable" as const,
			nameOffset: 25,
			parent: null,
			range: { start: { offset: 21, line: 2, character: 0 }, end: { offset: 29, line: 2, character: 8 } },
		},
	];
	const client = createNativeDocumentClient(async (method, params) => {
		if (method === "documents/close") return null;
		if (method === "documents/declarations") {
			assert.equal(params["nameBase64"], Buffer.from("value", "utf16le").toString("base64"));
			return {
				version: 1,
				indices: symbols.flatMap((symbol, index) =>
					symbol.parent === params["parent"] && symbol.name === "value" ? [index] : [],
				),
			};
		}
		return { version: 1, symbols };
	});
	const source = "class Box:\n\tvar value = 1\nvar value = 2";
	const outline = await client.symbols("uri", source, 1);
	const matches = outline.filter((symbol) => symbol.parent === null && symbol.name === "value");
	assert.deepEqual(await client.declarations("uri", source, 1, null, "value"), { kind: "ok", value: matches });
	const member = await client.declarations("uri", source, 1, 0, "value");
	assert.deepEqual(member.kind === "ok" ? member.value.map((symbol) => symbol.name) : [], ["value"]);
	assert.deepEqual(await client.declarations("other", source, 1, null, "value"), { kind: "ok", value: matches });
});

test("declaration queries keep synchronization and lookup atomic across queued edits and close", async () => {
	const calls: string[] = [];
	const client = createNativeDocumentClient(async (method, params) => {
		calls.push(`${method}:${params["version"] ?? "close"}`);
		await Promise.resolve();
		if (method === "documents/close") return null;
		const version = params["version"] as number;
		return method === "documents/declarations" ? { version, indices: [] } : { version, symbols: [] };
	});
	await Promise.all([
		client.declarations("uri", "first", 1, null),
		client.declarations("uri", "second", 2, null),
		client.close("uri"),
		client.declarations("uri", "reopened", 1, null),
	]);
	assert.deepEqual(calls, [
		"documents/symbols:1",
		"documents/declarations:1",
		"documents/symbols:2",
		"documents/declarations:2",
		"documents/close:close",
		"documents/symbols:1",
		"documents/declarations:1",
	]);
});

test("declaration queries validate revision, indices, order, container and exact UTF-16 names", async () => {
	const symbol = {
		name: "中文\uD800",
		detail: "",
		kind: "variable" as const,
		nameOffset: 0,
		parent: null,
		range: { start: { offset: 0, line: 0, character: 0 }, end: { offset: 3, line: 0, character: 3 } },
	};
	const cases = [
		{ version: 2, indices: [0] },
		{ version: 1, indices: [-1] },
		{ version: 1, indices: [1] },
		{ version: 1, indices: [0, 0] },
		{ version: 1, symbols: [] },
	];
	await Promise.all(
		cases.map(async (response) => {
			const client = createNativeDocumentClient(async (method) =>
				method === "documents/symbols" ? { version: 1, symbols: [symbol] } : response,
			);
			assert.equal((await client.declarations("uri", "text", 1, null, symbol.name)).kind, "error");
		}),
	);
	const client = createNativeDocumentClient(async (method, params) => {
		if (method === "documents/symbols") return { version: 1, symbols: [symbol] };
		assert.equal(
			params["nameBase64"],
			Buffer.from(params["parent"] === null ? symbol.name : "other", "utf16le").toString("base64"),
		);
		return { version: 1, indices: [0] };
	});
	assert.deepEqual(await client.declarations("uri", "text", 1, null, symbol.name), { kind: "ok", value: [symbol] });
	assert.equal((await client.declarations("uri", "text", 1, 0, "other")).kind, "error");
});

test("native outline decoder rejects invalid kinds, parents and selection offsets", () => {
	const entry = {
		nameBase64: Buffer.from("value", "utf16le").toString("base64"),
		detailBase64: "",
		kind: "variable",
		range: { start: { offset: 0, line: 0, character: 0 }, end: { offset: 13, line: 0, character: 13 } },
		nameOffset: 4,
		parent: null,
	};
	const decoded = decodeDocumentResult({ version: 1, symbols: [entry] });
	assert.ok(decoded && "symbols" in decoded);
	assert.equal(decoded.symbols[0].name, "value");
	assert.equal(decodeDocumentResult({ version: 1, symbols: [{ ...entry, parent: 0 }] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, symbols: [{ ...entry, kind: "script" }] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, symbols: [{ ...entry, nameOffset: 99 }] }), undefined);
	assert.equal(decodeDocumentResult({ version: -1, symbols: [] }), undefined);
	assert.deepEqual(decodeDocumentResult({ version: 1, indices: [0, 2] }), { version: 1, indices: [0, 2] });
	assert.equal(decodeDocumentResult({ version: 1, indices: [-1] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, indices: [0.5] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, indices: ["0"] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, indices: [], symbols: [] }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, indices: null }), undefined);
	assert.equal(decodeDocumentResult({ version: 1, indices: [Number.MAX_SAFE_INTEGER + 1] }), undefined);
	assert.deepEqual(decodeDocumentResult({ version: 2, baseVersion: 1, changes: [] }), {
		version: 2,
		baseVersion: 1,
		changes: [],
	});
	assert.equal(decodeDocumentResult({ version: 2, baseVersion: 2, changes: [] }), undefined);
	assert.equal(
		decodeDocumentResult({
			version: 2,
			baseVersion: 1,
			changes: [
				{ index: 0, symbol: entry },
				{ index: 0, symbol: entry },
			],
		}),
		undefined,
	);
});

test("native definition queries validate the response and decode declaration ranges", async () => {
	const range = { start: { offset: 4, line: 0, character: 4 }, end: { offset: 5, line: 0, character: 5 } };
	const responses: (NativeDocumentResponse | null)[] = [
		{ version: 1, resolved: true, definition: { name: "a", range } },
		{ version: 1, resolved: false, definition: null },
		{ version: 2, resolved: true, definition: null } as unknown as NativeDocumentResponse,
		{ version: 1, resolved: true } as unknown as NativeDocumentResponse,
	];
	let index = 0;
	const client = createNativeDocumentClient(async (method) => {
		if (method === "documents/symbols") return { version: 1, symbols: [] };
		return responses[index++];
	});
	assert.deepEqual(await client.definition("uri", "var a = 1", 1, 4), {
		kind: "ok",
		value: { name: "a", range },
	});
	assert.deepEqual(await client.definition("uri", "var a = 1", 1, 4), { kind: "ok", value: undefined });
	assert.equal((await client.definition("uri", "var a = 1", 1, 4)).kind, "error");
	assert.equal((await client.definition("uri", "var a = 1", 1, 4)).kind, "error");

	const definition = {
		nameBase64: Buffer.from("a", "utf16le").toString("base64"),
		range,
	};
	assert.deepEqual(decodeDefinitionResult({ version: 1, resolved: true, definition }), {
		version: 1,
		resolved: true,
		definition: { name: "a", range },
	});
	assert.deepEqual(decodeDefinitionResult({ version: 1, resolved: false, definition: null }), {
		version: 1,
		resolved: false,
		definition: null,
	});
	assert.equal(decodeDefinitionResult({ version: 1, resolved: true, definition: { ...definition, range: null } }), undefined);
	assert.equal(decodeDefinitionResult({ version: 1, resolved: "yes", definition }), undefined);
});
test("native rename queries synchronize and validate revisions", async () => {
	const range = { start: { offset: 4, line: 0, character: 4 }, end: { offset: 9, line: 0, character: 9 } };
	const calls: Array<{ method: string; params: Readonly<Record<string, unknown>> }> = [];
	let response: NativeDocumentResponse | null = {
		version: 1,
		resolved: true,
		edits: [{ newName: "velocity", range }],
	};
	const client = createNativeDocumentClient(async (method, params) => {
		calls.push({ method, params });
		if (method === "documents/symbols") return { version: params["version"] as number, symbols: [] };
		return response;
	});
	assert.deepEqual(await client.rename("uri", "var speed = 1", 1, 4, "velocity"), {
		kind: "ok",
		value: [{ newName: "velocity", range }],
	});
	assert.equal(calls[1].method, "documents/rename");
	assert.equal(calls[1].params["newName"], "velocity");
	response = { version: 2, resolved: true, edits: [] };
	assert.equal((await client.rename("uri", "var speed = 1", 1, 4, "velocity")).kind, "error");
});

test("native completion queries synchronize source and reject mismatched responses", async () => {
	const calls: Array<{ method: string; params: Readonly<Record<string, unknown>> }> = [];
	const completions = [{ name: "speed", detail: "int", kind: "variable" }];
	let response: NativeDocumentResponse | null = { version: 1, resolved: true, completions };
	const client = createNativeDocumentClient(async (method, params) => {
		calls.push({ method, params });
		if (method === "documents/symbols") return { version: params["version"] as number, symbols: [] };
		return response;
	});
	assert.deepEqual(await client.completion("uri", "var speed = 1", 1, 4), { kind: "ok", value: completions });
	assert.deepEqual(calls.map((call) => call.method), ["documents/symbols", "documents/completion"]);
	assert.deepEqual(calls[1].params, { uri: "uri", version: 1, offset: 4 });
	response = { version: 2, resolved: true, completions };
	assert.equal((await client.completion("uri", "var speed = 1", 1, 4)).kind, "error");
	response = { version: 1, symbols: [] };
	assert.equal((await client.completion("uri", "var speed = 1", 1, 4)).kind, "error");
	response = null;
	assert.equal((await client.completion("uri", "var speed = 1", 1, 4)).kind, "error");
});

test("native completion decoder preserves UTF-16 details and rejects malformed fields", () => {
	const name = "speed";
	const detail = "String 😀\ud800";
	const completion = {
		nameBase64: Buffer.from(name, "utf16le").toString("base64"),
		detailBase64: Buffer.from(detail, "utf16le").toString("base64"),
		kind: "variable",
	};
	assert.deepEqual(decodeCompletionResult({ version: 1, resolved: true, completions: [completion] }), {
		version: 1,
		resolved: true,
		completions: [{ name, detail, kind: "variable" }],
	});
	for (const malformed of [
		{ ...completion, nameBase64: null },
		{ ...completion, detailBase64: "!" },
		{ ...completion, kind: null },
	]) {
		assert.equal(decodeCompletionResult({ version: 1, resolved: true, completions: [malformed] }), undefined);
	}
	assert.equal(decodeCompletionResult({ version: -1, resolved: true, completions: [] }), undefined);
	assert.equal(decodeCompletionResult({ version: 1, resolved: "yes", completions: [] }), undefined);
});

test("native folding queries synchronize and validate revisions and ranges", async () => {
	const calls: Array<{ method: string; params: Readonly<Record<string, unknown>> }> = [];
	let response: NativeDocumentResponse | null = { version: 1, ranges: [{ startLine: 0, endLine: 2 }] };
	const client = createNativeDocumentClient(async (method, params) => {
		calls.push({ method, params });
		if (method === "documents/symbols") return { version: params["version"] as number, symbols: [] };
		return response;
	});
	assert.deepEqual(await client.folding("uri", "func run():\n\tpass\n", 1), {
		kind: "ok",
		value: [{ startLine: 0, endLine: 2 }],
	});
	assert.deepEqual(calls.map((call) => call.method), ["documents/symbols", "documents/foldingRange"]);
	assert.deepEqual(calls[1].params, { uri: "uri", version: 1 });
	response = { version: 2, ranges: [] };
	assert.equal((await client.folding("uri", "func run():\n\tpass\n", 1)).kind, "error");
	response = { version: 1, symbols: [] };
	assert.equal((await client.folding("uri", "func run():\n\tpass\n", 1)).kind, "error");
});

test("folding decoder rejects inverted, negative or malformed ranges", () => {
	assert.deepEqual(decodeFoldingResult({ version: 1, ranges: [{ startLine: 0, endLine: 2, kind: "region" }] }), {
		version: 1,
		ranges: [{ startLine: 0, endLine: 2 }],
	});
	assert.deepEqual(decodeFoldingResult({ version: 1, ranges: [] }), { version: 1, ranges: [] });
	for (const malformed of [
		{ version: -1, ranges: [] },
		{ version: 1 },
		{ version: 1, ranges: [{ startLine: 2, endLine: 1 }] },
		{ version: 1, ranges: [{ startLine: -1, endLine: 1 }] },
		{ version: 1, ranges: [{ startLine: 0, endLine: 1.5 }] },
		{ version: 1, ranges: [{ startLine: 0, endLine: 1, kind: "block" }] },
		{ version: 1, ranges: [{ startLine: 0 }] },
	]) {
		assert.equal(decodeFoldingResult(malformed), undefined);
	}
});
