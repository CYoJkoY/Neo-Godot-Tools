import { strict as assert } from "node:assert";
import { test } from "node:test";
import * as vscode from "vscode";
import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";
import { LanguageService } from "./service.js";
import type { ZigWorkspaceBridge } from "./zig_workspace_bridge.js";

const source = "func run(actor):\n\tactor.speed = 1\n";
const baseSource = "# 😀\r\nclass_name Base\r\nvar speed: int\r\n";
const baseUri = "file:///project/base.gd";
const uri = vscode.Uri.parse("file:///project/caller.gd");
const offset = source.indexOf("speed");
const location = { uri: baseUri, offset: baseSource.indexOf("speed"), endOffset: baseSource.indexOf("speed") + 5 };
const result = { resolved: true, locations: [location, location] };
const token = { isCancellationRequested: false, onCancellationRequested: () => ({ dispose() {} }) } as vscode.CancellationToken;
const textOffset = (text: string, at: vscode.Position): number => {
	const lines = text.split("\n");
	let offset = 0;
	for (let line = 0; line < at.line; line++) offset += (lines[line] ?? "").length + 1;
	return offset + at.character;
};
const document = {
	uri, version: 1, languageId: "gdscript",
	getText: (range?: vscode.Range) => range === undefined ? source
		: source.slice(textOffset(source, range.start), textOffset(source, range.end)),
	offsetAt: (at: vscode.Position) => textOffset(source, at),
	positionAt: (at: number) => {
		const lines = source.split("\n");
		let remaining = at;
		for (let line = 0; line < lines.length; line++) {
			const length = (lines[line] ?? "").length;
			if (remaining <= length) return new vscode.Position(line, remaining);
			remaining -= length + 1;
		}
		return new vscode.Position(lines.length - 1, (lines[lines.length - 1] ?? "").length);
	},
	getWordRangeAtPosition: (at: vscode.Position) => {
		const line = source.split("\n")[at.line] ?? "";
		const match = /[A-Za-z_][A-Za-z0-9_]*/g;
		for (let found = match.exec(line); found; found = match.exec(line)) {
			if (found.index <= at.character && at.character < found.index + found[0].length)
				return new vscode.Range(new vscode.Position(at.line, found.index),
					new vscode.Position(at.line, found.index + found[0].length));
		}
		return undefined;
	},
} as unknown as vscode.TextDocument;
const position = document.positionAt(offset);

async function withService(run: (service: LanguageService) => Promise<void>): Promise<void> {
	const workspace = vscode.workspace as unknown as { findFiles: () => Promise<vscode.Uri[]> };
	const previous = workspace.findFiles;
	workspace.findFiles = async () => [];
	const service = new LanguageService(
		{ provide: async () => undefined } as unknown as DefinitionFallback,
		{ provide: async () => undefined } as unknown as ReferencesFallback,
		new RenameFallback(),
	);
	try {
		await service.ensureDocumentIndexed(document);
		await service.ensureDocumentIndexed({ ...document, uri: vscode.Uri.parse(baseUri), getText: () => baseSource });
		await service.ensureDocumentIndexed({ ...document, uri: vscode.Uri.parse("file:///project/other.gd"),
			getText: () => "class_name Other\nvar speed: float\n" });
		await run(service);
	} finally {
		service.dispose();
		workspace.findFiles = previous;
	}
}

test("service maps cross-file Zig definitions and reuses a clean sync", async () => {
	await withService(async (service) => {
		let syncs = 0;
		const bridge: ZigWorkspaceBridge = {
			sync: async (files) => { syncs++; assert.equal(files.length, 3); return 3; },
			definition: async (revision, target) => {
				assert.equal(revision, 3);
				assert.deepEqual(target, { uri: uri.toString(), offset });
				return result;
			},
			references: async () => result,
		};
		service.attachWorkspaceBridge(bridge);
		const definition = await service.getDefinition(document, position, token) as vscode.Location;
		assert.equal(definition.uri.toString(), baseUri);
		assert.deepEqual(definition.range, new vscode.Range(2, 4, 2, 9));
		await service.getNativeDefinition(document, position, token);
		assert.equal(syncs, 1);
	});
});

test("service maps embedded-script definitions to a virtual document with UTF-16 ranges", async () => {
	await withService(async (service) => {
		// 😀 is one UTF-16 surrogate pair, so positions after it differ from
		// the code-point columns of the decoded source.
		const embeddedSource = "extends Node\nvar note = \"😀\"\nvar marker = 1\n";
		const embeddedUri = `${baseUri}#script`;
		service.attachWorkspaceBridge({
			readSource: async (requested) => {
				assert.equal(requested, embeddedUri);
				return embeddedSource;
			},
			sync: async () => 4,
			definition: async (_revision, target) => {
				assert.deepEqual(target, { uri: embeddedUri, offset: embeddedSource.indexOf("marker") });
				const offset = embeddedSource.indexOf("marker");
				return { resolved: true, locations: [{ uri: embeddedUri, offset, endOffset: offset + 6 }] };
			},
			references: async () => result,
		});
		const virtual = {
			...document,
			uri: vscode.Uri.from({ scheme: "neo-godot-embedded", path: "/embedded.gd", fragment: embeddedUri }),
			getText: () => embeddedSource,
			offsetAt: (at: vscode.Position) => textOffset(embeddedSource, at),
			positionAt: (at: number) => {
				const lines = embeddedSource.split("\n");
				let remaining = at;
				for (let line = 0; line < lines.length; line++) {
					const length = (lines[line] ?? "").length;
					if (remaining <= length) return new vscode.Position(line, remaining);
					remaining -= length + 1;
				}
				return new vscode.Position(lines.length - 1, (lines[lines.length - 1] ?? "").length);
			},
		};
		const definition = await service.getNativeDefinition(virtual, virtual.positionAt(embeddedSource.indexOf("marker")), token);
		assert.ok(definition);
		assert.equal(definition.uri.scheme, "neo-godot-embedded");
		assert.equal(definition.uri.fragment, embeddedUri);
		assert.deepEqual([definition.range.start.line, definition.range.start.character], [2, 4]);
		assert.deepEqual([definition.range.end.line, definition.range.end.character], [2, 10]);
	});
});

test("service skips an embedded query when the editor text is stale", async () => {
	await withService(async (service) => {
		let queried = false;
		service.attachWorkspaceBridge({
			readSource: async () => "extends Node\nvar marker = 1\n",
			sync: async () => 4,
			definition: async () => {
				queried = true;
				return result;
			},
			references: async () => result,
		});
		const virtual = {
			...document,
			uri: vscode.Uri.from({ scheme: "neo-godot-embedded", path: "/embedded.gd", fragment: `${baseUri}#script` }),
			getText: () => "extends Node\nvar stale = 1\n",
		};
		assert.equal(await service.getNativeDefinition(virtual, new vscode.Position(1, 5), token), undefined);
		assert.equal(queried, false);
	});
});

test("service merges and deduplicates cross-file references and forwards declaration choice", async () => {
	await withService(async (service) => {
		service.attachWorkspaceBridge({
			sync: async () => 2,
			definition: async () => undefined,
			references: async (_revision, target, includeDeclaration) => {
				assert.deepEqual(target, { uri: uri.toString(), offset });
				assert.equal(includeDeclaration, false);
				return result;
			},
		});
		const references = await service.getReferences(document, position, false, token);
		assert.equal(references?.length, 1);
		assert.equal(references?.[0].uri.toString(), baseUri);
		assert.deepEqual(references?.[0].range, new vscode.Range(2, 4, 2, 9));
	});
});

test("service retries failed syncs and rejects locations for deleted files", async () => {
	await withService(async (service) => {
		let syncs = 0;
		service.attachWorkspaceBridge({
			sync: async () => ++syncs === 1 ? undefined : 2,
			definition: async () => result,
			references: async () => result,
		});
		assert.equal(await service.getNativeDefinition(document, position, token), undefined);
		assert.ok(await service.getNativeDefinition(document, position, token));
		(service as unknown as { remove(uri: string): void }).remove(baseUri);
		assert.equal(await service.getNativeDefinition(document, position, token), undefined);
		assert.equal(syncs, 3);
	});
});

test("service drops a query when the workspace changes while it is in flight", async () => {
	await withService(async (service) => {
		service.attachWorkspaceBridge({
			sync: async () => 2,
			definition: async () => {
				await service.ensureDocumentIndexed({ ...document, version: 2, getText: () => `${source}# edited\n` });
				return result;
			},
			references: async () => undefined,
		});
		assert.equal(await service.getNativeDefinition(document, position, token), undefined);
	});
});

test("service forwards script watcher events to both mirrored source and UID metadata", async () => {
	const workspace = vscode.workspace as unknown as {
		findFiles: () => Promise<vscode.Uri[]>;
		createFileSystemWatcher: (glob: string) => unknown;
		textDocuments: vscode.TextDocument[];
	};
	const previousFindFiles = workspace.findFiles;
	const previousWatcher = workspace.createFileSystemWatcher;
	const previousDocuments = workspace.textDocuments;
	workspace.findFiles = async () => [];
	workspace.textDocuments = [];
	type Listener = (uri: vscode.Uri) => void;
	const listeners = new Map<string, { create?: Listener; change?: Listener; delete?: Listener }>();
	workspace.createFileSystemWatcher = (glob: string) => {
		const entry: { create?: Listener; change?: Listener; delete?: Listener } = {};
		listeners.set(glob, entry);
		const register = (key: "create" | "change" | "delete") => (listener: Listener) => {
			entry[key] = listener;
			return { dispose() {} };
		};
		return {
			onDidCreate: register("create"),
			onDidChange: register("change"),
			onDidDelete: register("delete"),
			dispose() {},
		};
	};
	const service = new LanguageService(
		{ provide: async () => undefined } as unknown as DefinitionFallback,
		{ provide: async () => undefined } as unknown as ReferencesFallback,
		new RenameFallback(),
	);
	try {
		await service.ensureDocumentIndexed(document);
		const changes: Array<{ uri: string; type: number }> = [];
		service.attachWorkspaceBridge({
			notify: async (entries) => { changes.push(...entries); },
			sync: async () => 2,
			definition: async () => result,
			references: async () => result,
		});
		const watcher = listeners.get("**/*.gd");
		assert.ok(watcher);
		const scheduler = (service as unknown as { updateScheduler: { waitForIdle(): Promise<void> } }).updateScheduler;

		workspace.textDocuments = [{ ...document, version: 2, getText: () => `${source}# edited\n` }];
		watcher.create?.(uri);
		watcher.change?.(uri);
		await scheduler.waitForIdle();
		assert.equal(service.files.get(uri.toString())?.source, `${source}# edited\n`);

		watcher.delete?.(uri);
		await scheduler.waitForIdle();
		assert.equal(service.files.get(uri.toString()), undefined);
		assert.deepEqual(changes.map((change) => [change.uri, change.type]), [
			[uri.toString(), 1],
			[uri.toString(), 2],
			[uri.toString(), 3],
		]);
	} finally {
		service.dispose();
		workspace.findFiles = previousFindFiles;
		workspace.createFileSystemWatcher = previousWatcher;
		workspace.textDocuments = previousDocuments;
	}
});

test("service aborts workspace queries and suppresses results on cancellation", async () => {
	await withService(async (service) => {
		let cancel: (() => void) | undefined;
		const mutable = {
			isCancellationRequested: false,
			onCancellationRequested: (listener: () => void) => { cancel = listener; return { dispose() {} }; },
		};
		service.attachWorkspaceBridge({
			sync: async () => 2,
			definition: async (_revision, _target, options) => {
				mutable.isCancellationRequested = true;
				cancel?.();
				assert.equal(options?.signal?.aborted, true);
				return result;
			},
			references: async () => result,
		});
		assert.equal(await service.getNativeDefinition(document, position, mutable as vscode.CancellationToken), undefined);
	});
});

test("service renames every cross-file occurrence when the Zig index resolves the token", async () => {
	await withService(async (service) => {
		let includeDeclaration: boolean | undefined;
		let requestedName: string | undefined;
		service.attachWorkspaceBridge({
			sync: async () => 3,
			definition: async () => undefined,
			references: async (_revision, _target, include, options) => {
				includeDeclaration = include;
				requestedName = options?.newName;
				const caller = { uri: uri.toString(), offset, endOffset: offset + 5 };
				return { resolved: true, locations: [caller, location] };
			},
		});
		const edit = await service.getRenameEdits(document, position, "velocity", token) as vscode.WorkspaceEdit;
		const edits = (edit as unknown as { edits: Array<{ uri: vscode.Uri; range: vscode.Range; newText: string }> }).edits;
		assert.equal(includeDeclaration, true);
		assert.equal(requestedName, "velocity");
		assert.deepEqual(edits.map((entry) => [entry.uri.toString(), entry.range.start.line, entry.range.start.character, entry.newText]), [
			[uri.toString(), position.line, position.character, "velocity"],
			[baseUri, 2, 4, "velocity"],
		]);
	});
});

test("service ignores an unresolved or unrelated Zig rename", async () => {
	await withService(async (service) => {
		let query = 0;
		service.attachWorkspaceBridge({
			sync: async () => 3,
			definition: async () => undefined,
			references: async () => ++query === 1
				? { resolved: false, locations: [location] }
				: { resolved: true, locations: [{ ...location, uri: "file:///project/other.gd" }] },
		});
		assert.equal(await service.getRenameEdits(document, position, "velocity", token), undefined);
		assert.equal(await service.getRenameEdits(document, position, "velocity", token), undefined);
		assert.equal(query, 2);
	});
});
