import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import * as vscode from "vscode";
import type { NotificationMessage } from "vscode-jsonrpc";
import { make_docs_uri } from "../utils/index.js";
import { createDocumentationProvider } from "./documentation.js";
import type { GodotNativeClassInfo, GodotNativeSymbol } from "./documentation_types.js";

function fakeContext(): vscode.ExtensionContext {
	return { subscriptions: [] } as unknown as vscode.ExtensionContext;
}

function capabilities(native_classes: GodotNativeClassInfo[]): NotificationMessage {
	return {
		jsonrpc: "2.0",
		method: "gdscript/capabilities",
		params: { native_classes },
	} as unknown as NotificationMessage;
}

function fakePanel(): vscode.WebviewPanel {
	return {
		webview: {
			html: "",
			options: {},
			postMessage: async () => true,
			asWebviewUri: (uri: vscode.Uri) => uri,
			onDidReceiveMessage: () => ({ dispose: () => {} }),
		},
	} as unknown as vscode.WebviewPanel;
}

const SYMBOL = {
	name: "Node",
	kind: 4,
	range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
	selectionRange: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
	native_class: "Node",
	documentation: "Plain text.",
	children: [],
} as unknown as GodotNativeSymbol;

describe("documentation provider", () => {
	it("renders local builtin documentation without waiting for engine capabilities", async () => {
		const provider = createDocumentationProvider(fakeContext());
		const panel = fakePanel();
		await provider.resolveCustomEditor(
			{ uri: make_docs_uri("@GlobalScope", "method-abs") } as vscode.CustomDocument,
			panel,
			{ isCancellationRequested: false, onCancellationRequested: () => assert.fail("must not wait for Godot") } as unknown as vscode.CancellationToken,
		);
		assert.match(panel.webview.html, /method-abs/);
		assert.match(panel.webview.html, /absolute value/);
		assert.match(panel.webview.html, /Global scope constants and functions/);
		const unknown = fakePanel();
		await provider.resolveCustomEditor(
			{ uri: make_docs_uri("NotAThing") } as vscode.CustomDocument,
			unknown,
			{ isCancellationRequested: false } as vscode.CancellationToken,
		);
		assert.match(unknown.webview.html, /Documentation unavailable locally/);
	});
	it("indexes the reported classes and their bases", () => {
		const provider = createDocumentationProvider(fakeContext());
		const reported = {
			native_classes: [
				{ name: "Object", inherits: "" },
				{ name: "Node", inherits: "Object" },
				{ name: "Node2D", inherits: "Node" },
				{ name: "MissingBase", inherits: "NotReported" },
			],
		};
		const message = capabilities(reported.native_classes);
		const asSent = JSON.stringify(message);
		provider.register_capabilities(message);

		// The local catalog seeds the index; reported classes merge into it.
		for (const name of ["MissingBase", "Node", "Node2D", "NotReported", "Object"])
			assert.ok(provider.classInfo.has(name), `${name} is indexed`);
		const objectSubclasses = provider.classInfo.get("Object")?.extended_classes ?? [];
		const nodeSubclasses = provider.classInfo.get("Node")?.extended_classes ?? [];
		assert.ok(objectSubclasses.includes("Node"), "Object keeps Node as a subclass");
		assert.ok(nodeSubclasses.includes("Node2D"), "Node keeps Node2D as a subclass");
		assert.equal(new Set(objectSubclasses).size, objectSubclasses.length, "no duplicate subclasses");
		assert.equal(new Set(nodeSubclasses).size, nodeSubclasses.length, "no duplicate subclasses");
		assert.deepEqual(provider.classInfo.get("MissingBase")?.extended_classes, undefined);
		assert.equal(JSON.stringify(message), asSent, "the capabilities message of the client is left untouched");
	});

	it("renders the class page once per class and focuses the fragment", async () => {
		const requests: string[] = [];
		const provider = createDocumentationProvider(fakeContext(), {
			lsp: () => ({
				sendRequest: async (method: string) => {
					requests.push(method);
					return SYMBOL;
				},
			}),
		});
		provider.register_capabilities(capabilities([{ name: "Node", inherits: "" }]));

		const panel = fakePanel();
		const document = { uri: make_docs_uri("Node", "speed") } as unknown as vscode.CustomDocument;
		await provider.resolveCustomEditor(document, panel, {
			isCancellationRequested: false,
			onCancellationRequested: () => ({ dispose: () => {} }),
		} as unknown as vscode.CancellationToken);

		assert.deepEqual(requests, ["textDocument/nativeSymbol"]);
		assert.match(panel.webview.html, /Class: Node/, "the class page is rendered");
		assert.match(panel.webview.html, /ngdtFocus\("speed"\)/, "the fragment is focused on load");

		const second = fakePanel();
		await provider.resolveCustomEditor(document, second, {
			isCancellationRequested: false,
			onCancellationRequested: () => ({ dispose: () => {} }),
		} as unknown as vscode.CancellationToken);
		assert.deepEqual(requests, ["textDocument/nativeSymbol"], "the page and symbol are cached");
		assert.equal(second.webview.html, panel.webview.html);

		const unknown = fakePanel();
		await provider.resolveCustomEditor(
			{ uri: make_docs_uri("NotAThing") } as unknown as vscode.CustomDocument,
			unknown,
			{
				isCancellationRequested: false,
				onCancellationRequested: () => ({ dispose: () => {} }),
			} as unknown as vscode.CancellationToken,
		);
		assert.deepEqual(requests, ["textDocument/nativeSymbol"], "an unknown class is never requested");
		assert.equal(unknown.webview.html, "", "and leaves the panel empty");
	});
});
