import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import * as vscode from "vscode";
import { createFileIndex } from "../index/file_index.js";
import { createLocalDiagnostics } from "./diagnostics.js";

const URI = "file:///game/main.gd";

describe("local parser diagnostics without Godot", () => {
	it("publishes syntax errors, clears repaired and removed files and disposes subscriptions", () => {
		const files = createFileIndex();
		const changes = new vscode.EventEmitter<string>();
		const context = { subscriptions: [] as vscode.Disposable[] };
		files.update(URI, "extends\n", 1);
		const collection = createLocalDiagnostics(context as unknown as vscode.ExtensionContext, {
			files, onDidChangeIndex: changes.event,
		});
		try {
			const reported = collection.get(vscode.Uri.parse(URI));
			assert.ok(reported?.length);
			assert.equal(reported[0].severity, vscode.DiagnosticSeverity.Error);
			assert.equal(reported[0].source, "Neo Godot Tools (local parser)");
			assert.match(reported[0].message, /base class|script path/i);
			files.update(URI, "extends Node\n", 2);
			changes.fire(URI);
			assert.deepEqual(collection.get(vscode.Uri.parse(URI)), []);
			files.remove(URI);
			changes.fire(URI);
			assert.equal(collection.get(vscode.Uri.parse(URI)), undefined);
			context.subscriptions.map((subscription) => subscription.dispose());
			files.update(URI, "extends\n", 3);
			changes.fire(URI);
			assert.equal(collection.get(vscode.Uri.parse(URI)), undefined);
		} finally { context.subscriptions.map((subscription) => subscription.dispose()); changes.dispose(); }
	});
	it("skips stale indexed text and publishes only the changed URI", () => {
		const files = createFileIndex();
		const changes = new vscode.EventEmitter<string>();
		const context = { subscriptions: [] as vscode.Disposable[] };
		const workspace = vscode.workspace as unknown as { textDocuments: vscode.TextDocument[] };
		const previous = workspace.textDocuments;
		files.update(URI, "extends\n", 1);
		workspace.textDocuments = [{ uri: vscode.Uri.parse(URI), getText: () => "extends Node\n" } as vscode.TextDocument];
		const collection = createLocalDiagnostics(context as unknown as vscode.ExtensionContext, {
			files, onDidChangeIndex: changes.event,
		});
		try {
			assert.equal(collection.get(vscode.Uri.parse(URI)), undefined);
			files.update(URI, "extends Node\n", 2);
			const other = "file:///game/other.gd";
			files.update(other, "extends\n", 1);
			changes.fire(URI);
			assert.deepEqual(collection.get(vscode.Uri.parse(URI)), []);
			assert.equal(collection.get(vscode.Uri.parse(other)), undefined);
			changes.fire(other);
			assert.ok(collection.get(vscode.Uri.parse(other))?.length);
		} finally {
			workspace.textDocuments = previous;
			context.subscriptions.map((subscription) => subscription.dispose());
			changes.dispose();
		}
	});
});
