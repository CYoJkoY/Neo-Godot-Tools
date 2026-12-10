import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { describe, it } from "node:test";
import * as vscode from "vscode";
import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";
import { LanguageService } from "../language/service.js";
import { SceneParser } from "../scene_tools/index.js";
import { type InlayHintSource, createInlayHintsProvider, gdscriptHints, sceneHints } from "./inlay_hints.js";

function fakeDocument(file: string, source: string, version = 1): vscode.TextDocument {
	const lineStarts = [0];
	for (let index = 0; index < source.length; index++) if (source[index] === "\n") lineStarts.push(index + 1);
	const offsetAt = (position: vscode.Position): number => lineStarts[position.line] + position.character;
	return {
		uri: vscode.Uri.file(file), fileName: file, languageId: file.endsWith(".gd") ? "gdscript" : "gdscene", version,
		getText: (range?: vscode.Range) => range ? source.slice(offsetAt(range.start), offsetAt(range.end)) : source,
		offsetAt,
		positionAt: (offset: number) => {
			const line = lineStarts.reduce((found, start, index) => start <= offset ? index : found, 0);
			return new vscode.Position(line, offset - lineStarts[line]);
		},
		lineAt: (lineOrPosition: number | vscode.Position) => {
			const line = typeof lineOrPosition === "number" ? lineOrPosition : lineOrPosition.line;
			return { lineNumber: line, text: source.split("\n")[line] ?? "" };
		},
	} as unknown as vscode.TextDocument;
}

function sceneDocument(source: string): { document: vscode.TextDocument; dispose: () => void } {
	const directory = fs.mkdtempSync(path.join(os.tmpdir(), "ngdt-inlay-"));
	const file = path.join(directory, "scene.tscn");
	fs.writeFileSync(file, source);
	return { document: fakeDocument(file, source), dispose: () => fs.rmSync(directory, { recursive: true, force: true }) };
}

function localService(): LanguageService {
	const fallbacks = [new DefinitionFallback(), new ReferencesFallback(), new RenameFallback()] as const;
	fallbacks.map((fallback) => { fallback.provide = async (): Promise<never> => assert.fail("Godot must not be requested"); });
	return new LanguageService(...fallbacks);
}

const TOKEN = { isCancellationRequested: false } as vscode.CancellationToken;

function whole(document: vscode.TextDocument): vscode.Range {
	return new vscode.Range(document.positionAt(0), document.positionAt(document.getText().length));
}

async function labels(source: string): Promise<string[]> {
	const service = localService();
	const document = fakeDocument("/game/player.gd", source);
	try {
		return (await gdscriptHints(document, whole(document), TOKEN, service)).map((hint) => String(hint.label));
	} finally {
		service.dispose();
	}
}

describe("local inlay hints without Godot", () => {
	it("infers literals and constructors and accepts hints as valid annotations", async () => {
		const source = 'var speed := 10\r\nconst NAME := "😀 # text"\r\nfunc run():\r\n\tvar direction := Vector2(1, 2)\r\n';
		const document = fakeDocument("/game/player.gd", source);
		const service = localService();
		try {
			const hints = await gdscriptHints(document, whole(document), TOKEN, service);
			assert.deepEqual(hints.map((hint) => hint.label), ["int", "String", "Vector2"]);
			assert.deepEqual(hints.map((hint) => [hint.position.line, hint.position.character]), [[0, 11], [1, 12], [3, 16]]);
			const annotated = [...hints].reverse().reduce((text, hint) => {
				const offset = document.offsetAt(hint.position);
				assert.equal(source[offset - 1], ":");
				assert.equal(source[offset], "=");
				return text.slice(0, offset) + hint.textEdits?.[0].newText + text.slice(offset);
			}, source);
			assert.ok(annotated.includes("var speed : int = 10"));
			assert.ok(annotated.includes('const NAME : String = "😀 # text"'));
		} finally { service.dispose(); }
	});

	it("agrees with reference type details on the supported expression corpus", async () => {
		const fixtures = [
			["42", "int"], ["-42", "int"], ["1.25", "float"], ["true", "bool"],
			['"hello"', "String"], ["Vector2.ZERO", "Vector2"], ["Color.RED", "Color"], ["[]", "Array"], ["{}", "Dictionary"],
		];
		for (const [expression, expected] of fixtures) assert.deepEqual(await labels(`var value := ${expression}\n`), [expected], expression);
	});

	it("handles annotated, multiline and semicolon declarations without matching strings or comments", async () => {
		const source = [
			'# var fake := 1', 'var text := "var fake := 2;"', 'var block := """var fake := 3\nvar other := 4"""',
			"@export var speed := 1.5; var enabled := true", "var points := [", "\tVector2(1, 2),", "]",
			'var lookup := {"nested": [1, 2]}', "var typed: int = 1", "var explicit = 1", "",
		].join("\n");
		assert.deepEqual(await labels(source), ["String", "String", "float", "bool", "Array", "Dictionary"]);
	});

	it("resolves typed containers, scoped aliases and project function returns", async () => {
		const source = [
			'var value: String = "global"', "func names() -> Array[String]:", "\treturn []", "func run():",
			"\tvar value := 1", "\tvar copy := value", "\tvar items := names()",
			"\tvar lookup: Dictionary[String, Array[int]] = {}", "\tvar alias := lookup", "",
		].join("\n");
		assert.deepEqual(await labels(source), ["int", "int", "Array[String]", "Dictionary[String, Array[int]]"]);
	});

	it("resolves indexed classes and excludes anonymous script paths from accepting edits", async () => {
		const service = localService();
		try {
			await service.ensureDocumentIndexed(fakeDocument("/game/actors/player.gd", "class_name Player\nextends Node\n"));
			await service.ensureDocumentIndexed(fakeDocument("/game/actors/anonymous.gd", "extends Node\n"));
			const document = fakeDocument("/game/main.gd", 'var hero := preload("res://actors/player.gd").new()\nvar hidden := preload("res://actors/anonymous.gd").new()\n');
			assert.deepEqual((await gdscriptHints(document, whole(document), TOKEN, service)).map((hint) => hint.label), ["Player"]);
		} finally { service.dispose(); }
	});

	it("omits dynamic, cyclic and unsupported expressions instead of guessing a suffix", async () => {
		assert.deepEqual(await labels('var missing := unknown()\nvar empty := null\nvar broken := 1 + Vector2.ZERO\nvar first := second\nvar second := first\n'), []);
	});

	it("uses the requested range even when it starts inside a declaration", async () => {
		const service = localService();
		const document = fakeDocument("/game/player.gd", "var first := 1; var second := 2\n");
		try {
			const range = new vscode.Range(document.positionAt(document.getText().indexOf("second") + 2), whole(document).end);
			assert.deepEqual((await gdscriptHints(document, range, TOKEN, service)).map((hint) => hint.position.character), [document.getText().lastIndexOf("=")]);
		} finally { service.dispose(); }
	});

	it("does not publish hints after cancellation, version changes or stale indexing", async () => {
		const service = localService();
		const document = fakeDocument("/game/player.gd", "var value := 1\n");
		try {
			assert.deepEqual(await gdscriptHints(document, whole(document), TOKEN, undefined), []);
			assert.deepEqual(await gdscriptHints(document, whole(document), { isCancellationRequested: true } as vscode.CancellationToken, service), []);
			assert.equal(service.files.size, 0);
			await service.ensureDocumentIndexed(document);
			const stale: InlayHintSource = { files: service.files, types: service.types, onDidChangeIndex: service.onDidChangeIndex, ensureDocumentIndexed: async () => {} };
			const edited = fakeDocument(document.fileName, "var value := false\n", 2);
			assert.deepEqual(await gdscriptHints(edited, whole(edited), TOKEN, stale), []);
			const mutable = document as unknown as { version: number };
			const changing: InlayHintSource = { ...stale, ensureDocumentIndexed: async () => { mutable.version++; } };
			assert.deepEqual(await gdscriptHints(document, whole(document), TOKEN, changing), []);
			const pending = { isCancellationRequested: false };
			const cancelling: InlayHintSource = { ...stale, ensureDocumentIndexed: async () => { pending.isCancellationRequested = true; } };
			assert.deepEqual(await gdscriptHints(document, whole(document), pending as vscode.CancellationToken, cancelling), []);
		} finally { service.dispose(); }
	});

	it("reindexes unsaved edits and refreshes after index publication", async () => {
		const service = localService();
		const context = { subscriptions: [] as vscode.Disposable[] };
		const provider = createInlayHintsProvider(context as unknown as vscode.ExtensionContext, { languageService: service, refreshDelayMs: 1 });
		let refreshes = 0;
		provider.onDidChangeInlayHints(() => { refreshes++; });
		try {
			const document = fakeDocument("/game/player.gd", "var value := 1\n");
			assert.deepEqual((await provider.provideInlayHints(document, whole(document), TOKEN))?.map((hint) => hint.label), ["int"]);
			const edited = fakeDocument(document.fileName, 'var value := "now text"\n', 2);
			assert.deepEqual((await provider.provideInlayHints(edited, whole(edited), TOKEN))?.map((hint) => hint.label), ["String"]);
			await new Promise((resolve) => setTimeout(resolve, 10));
			assert.ok(refreshes >= 1);
			const previous = refreshes;
			await service.ensureDocumentIndexed(edited);
			await new Promise((resolve) => setTimeout(resolve, 10));
			assert.equal(refreshes, previous, "unchanged source must not trigger refresh loops");
		} finally {
			context.subscriptions.map((subscription) => subscription.dispose());
			service.dispose();
		}
	});

	it("labels scene resources without a language service", async () => {
		const scene = '[gd_scene load_steps=3 format=3]\n[ext_resource type="Script" path="res://player.gd" id="1_abc"]\n[sub_resource type="RectangleShape2D" id="shape"]\n[node name="Player" type="Node"]\nscript = ExtResource("1_abc")\nshape = SubResource("shape")\n';
		const { document, dispose } = sceneDocument(scene);
		const context = { subscriptions: [] as vscode.Disposable[] };
		try {
			const hints = sceneHints(document, scene, 0, new SceneParser());
			assert.deepEqual(hints.map((hint) => hint.label), ['Script: "res://player.gd"', "RectangleShape2D"]);
			const provider = createInlayHintsProvider(context as unknown as vscode.ExtensionContext);
			assert.deepEqual(await provider.provideInlayHints(document, whole(document), TOKEN), hints);
		} finally {
			context.subscriptions.map((subscription) => subscription.dispose());
			dispose();
		}
	});
});
