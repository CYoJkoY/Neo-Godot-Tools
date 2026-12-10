import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as vscode from "vscode";
import { LanguageService } from "./service.js";
import type { NativeReferencesSource } from "./service.js";
import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";

interface MutableWorkspace {
	textDocuments: unknown[];
	workspaceFolders: Array<{ uri: vscode.Uri; name: string; index: number }>;
	findFiles: (include: string, exclude?: string) => Promise<vscode.Uri[]>;
	fs: { readFile: (uri: vscode.Uri) => Promise<Uint8Array> };
}

function sourceFor(index: number): string {
	return `class_name Script${index}\nextends Node\n\nvar value_${index} := ${index}\n\nfunc compute_${index}(amount_${index}: int) -> int:\n\tvar result_${index} := value_${index} + amount_${index}\n\treturn result_${index}\n`;
}

describe("workspace indexing responsiveness", () => {
	it("indexes a large project while yielding to the event loop", async () => {
		const workspace = vscode.workspace as unknown as MutableWorkspace;
		const previousDocuments = workspace.textDocuments;
		const previousFindFiles = workspace.findFiles;
		const previousFsReadFile = workspace.fs.readFile;

		const root = fs.mkdtempSync(path.join(os.tmpdir(), "ngdt-index-"));
		const count = 300;
		const uris: vscode.Uri[] = [];
		for (let index = 0; index < count; index++) {
			const file = path.join(root, `script_${index}.gd`);
			fs.writeFileSync(file, sourceFor(index));
			uris.push(vscode.Uri.file(file));
		}

		const service = new LanguageService(new DefinitionFallback(), new ReferencesFallback(), new RenameFallback());
		let ticks = 0;
		const timer = setInterval(() => ticks++, 1);
		try {
			workspace.textDocuments = [];
			workspace.findFiles = async () => uris;
			workspace.fs.readFile = async (uri: vscode.Uri) => fs.promises.readFile(uri.fsPath);
			// The constructor starts the scan; a second rebuild exercises the same
			// path deterministically and reports when it finished.
			await (service as unknown as { rebuildWorkspaceIndex(): Promise<void> }).rebuildWorkspaceIndex();
			clearInterval(timer);
			assert.equal(service.files.size, count);
			// A synchronous scan of 300 files cannot be interleaved at all; the
			// interval callback proves the loop kept running during the scan.
			assert.ok(ticks > 0, "the index scan blocked the event loop for its whole duration");
		} finally {
			clearInterval(timer);
			service.dispose();
			workspace.textDocuments = previousDocuments;
			workspace.findFiles = previousFindFiles;
			workspace.fs.readFile = previousFsReadFile;
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	it("stops scanning once disposed", async () => {
		const workspace = vscode.workspace as unknown as MutableWorkspace;
		const previousDocuments = workspace.textDocuments;
		const previousFindFiles = workspace.findFiles;
		const previousFsReadFile = workspace.fs.readFile;

		const root = fs.mkdtempSync(path.join(os.tmpdir(), "ngdt-dispose-"));
		const uris: vscode.Uri[] = [];
		for (let index = 0; index < 50; index++) {
			const file = path.join(root, `script_${index}.gd`);
			fs.writeFileSync(file, sourceFor(index));
			uris.push(vscode.Uri.file(file));
		}
		const service = new LanguageService(new DefinitionFallback(), new ReferencesFallback(), new RenameFallback());
		try {
			workspace.textDocuments = [];
			workspace.findFiles = async () => uris;
			workspace.fs.readFile = async (uri: vscode.Uri) => fs.promises.readFile(uri.fsPath);
			// Start a scan and dispose while it runs: it must stop instead of
			// finishing the project on a disposed service.
			const pending = (service as unknown as { rebuildWorkspaceIndex(): Promise<void> }).rebuildWorkspaceIndex();
			service.dispose();
			await pending;
			assert.equal(service.files.size, 0, "a disposed service must not keep indexing");
		} finally {
			workspace.textDocuments = previousDocuments;
			workspace.findFiles = previousFindFiles;
			workspace.fs.readFile = previousFsReadFile;
			fs.rmSync(root, { recursive: true, force: true });
		}
	});
});

describe("native references", () => {
	const source = "class Base:\n\tvar speed = 1\nclass Player extends Base:\n\tfunc run():\n\t\tsuper.speed = 2\n";
	const uri = vscode.Uri.file(path.join(os.tmpdir(), "native-references.gd"));
	const speedOffset = source.indexOf("speed = 2");
	const positionAtOffset = (offset: number): vscode.Position => {
		const lines = source.split("\n");
		let line = 0;
		let remaining = offset;
		while (line < lines.length && remaining > lines[line].length) {
			remaining -= lines[line].length + 1;
			line++;
		}
		return new vscode.Position(line, remaining);
	};
	const token = {
		isCancellationRequested: false,
		onCancellationRequested: () => ({ dispose() {} }),
	} as unknown as vscode.CancellationToken;

	const documentFor = (text: string, version: number): vscode.TextDocument => {
		const lines = text.split("\n");
		const positionAt = (offset: number): vscode.Position => {
			let line = 0;
			let remaining = offset;
			while (line < lines.length && remaining > lines[line].length) {
				remaining -= lines[line].length + 1;
				line++;
			}
			return new vscode.Position(line, remaining);
		};
		const offsetAt = (position: vscode.Position): number =>
			lines.slice(0, position.line).reduce((total, line) => total + line.length + 1, 0) + position.character;
		return {
			uri,
			version,
			languageId: "gdscript",
			getText: (range?: vscode.Range) =>
				range === undefined ? text : text.slice(offsetAt(range.start), offsetAt(range.end)),
			positionAt,
			offsetAt,
			getWordRangeAtPosition: (position: vscode.Position, pattern = /[A-Za-z_][A-Za-z0-9_]*/) => {
				const offset = offsetAt(position);
				const flags = pattern.flags.includes("g") ? pattern.flags : `${pattern.flags}g`;
				const match = [...text.matchAll(new RegExp(pattern.source, flags))].find(
					(candidate) => candidate.index <= offset && offset <= candidate.index + candidate[0].length,
				);
				return match
					? new vscode.Range(positionAt(match.index), positionAt(match.index + match[0].length))
					: undefined;
			},
		} as unknown as vscode.TextDocument;
	};

	const referenceAt = (offset: number, name = "speed") => {
		const start = positionAtOffset(offset);
		return {
			name,
			range: {
				start: { offset, line: start.line, character: start.character },
				end: { offset: offset + name.length, line: start.line, character: start.character + name.length },
			},
		};
	};

	const withService = async (
		native: NativeReferencesSource | undefined,
		fallback: ReferencesFallback,
		run: (service: LanguageService) => Promise<void>,
		renameFallback: RenameFallback = new RenameFallback(),
	): Promise<void> => {
		const workspace = vscode.workspace as unknown as MutableWorkspace;
		const previousFindFiles = workspace.findFiles;
		workspace.findFiles = async () => [];
		const service = new LanguageService(new DefinitionFallback(), fallback, renameFallback);
		if (native !== undefined) service.attachNativeReferences(native);
		try {
			await run(service);
		} finally {
			service.dispose();
			workspace.findFiles = previousFindFiles;
		}
	};

	it("adds same-document native references when the semantic answer is not exact", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { references: true },
			queryReferences: async (calledUri, calledSource, version, offset, includeDeclaration) => {
				calls.push([calledUri, calledSource, version, offset, includeDeclaration]);
				return [referenceAt(speedOffset)];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 7);
			const locations = await service.getReferences(document, document.positionAt(speedOffset), true, token);
			assert.equal(locations?.length, 1);
			assert.equal(locations?.[0]?.uri.toString(), uri.toString());
			assert.deepEqual(calls, [[uri.toString(), source, 7, speedOffset, true]]);
		});
	});

	it("merges native and engine locations without duplicates", async () => {
		const document = documentFor(source, 1);
		const start = document.positionAt(speedOffset);
		const shared = new vscode.Location(
			uri,
			new vscode.Range(start, new vscode.Position(start.line, start.character + 5)),
		);
		const engineOnly = new vscode.Location(
			uri,
			new vscode.Range(new vscode.Position(1, 5), new vscode.Position(1, 10)),
		);
		const native: NativeReferencesSource = {
			capabilities: { references: true },
			queryReferences: async () => [referenceAt(speedOffset)],
		};
		const fallback = { provide: async () => [shared, engineOnly] } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const locations = await service.getReferences(document, document.positionAt(speedOffset), true, token);
			assert.equal(locations?.length, 2);
			assert.deepEqual(
				locations?.map((location) => [location.range.start.line, location.range.start.character]),
				[
					[start.line, start.character],
					[1, 5],
				],
			);
		});
	});

	it("does not query the backend when it lacks the references capability", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: {},
			queryReferences: async () => {
				queried = true;
				return [];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 1);
			const locations = await service.getReferences(document, document.positionAt(speedOffset), true, token);
			assert.equal(locations, undefined);
			assert.equal(queried, false);
		});
	});

	it("builds rename edits from native references when the engine fallback is empty", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { rename: true },
			renameDocument: async (calledUri, calledSource, version, offset, newName) => {
				calls.push([calledUri, calledSource, version, offset, newName]);
				return [
					{ newName, range: referenceAt(source.indexOf("speed = 1")).range },
					{ newName, range: referenceAt(speedOffset).range },
				];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		const renameFallback = { provide: async () => undefined } as unknown as RenameFallback;
		await withService(
			native,
			fallback,
			async (service) => {
				const document = documentFor(source, 9);
				const edit = await service.getRenameEdits(
					document,
					document.positionAt(speedOffset),
					"velocity",
					token,
				);
				const edits = (
					edit as unknown as {
						edits?: Array<{ range?: vscode.Range; newText?: string; edits?: Array<{ newText?: string }> }>;
					}
				).edits?.flatMap((entry) => entry.edits ?? [entry]);
				assert.equal(edits?.length, 2);
				assert.ok(edits?.every((entry) => entry.newText === "velocity"));
				assert.deepEqual(calls, [[uri.toString(), source, 9, speedOffset, "velocity"]]);
			},
			renameFallback,
		);
	});

	it("keeps the engine rename authoritative when the fallback answers", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: { rename: true },
			renameDocument: async () => {
				queried = true;
				return [{ newName: "velocity", range: referenceAt(speedOffset).range }];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		const engineEdit = new vscode.WorkspaceEdit();
		const renameFallback = {
			provide: async () => engineEdit,
		} as unknown as RenameFallback;
		await withService(
			native,
			fallback,
			async (service) => {
				const document = documentFor(source, 3);
				const edit = await service.getRenameEdits(
					document,
					document.positionAt(speedOffset),
					"velocity",
					token,
				);
				assert.equal(edit, engineEdit);
				assert.equal(queried, false);
			},
			renameFallback,
		);
	});

	it("does not query native rename without the capability", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: {},
			renameDocument: async () => {
				queried = true;
				return [];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		const renameFallback = { provide: async () => undefined } as unknown as RenameFallback;
		await withService(
			native,
			fallback,
			async (service) => {
				const document = documentFor(source, 1);
				assert.equal(
					await service.getRenameEdits(document, document.positionAt(speedOffset), "velocity", token),
					undefined,
				);
				assert.equal(queried, false);
			},
			renameFallback,
		);
	});
	it("prepares rename only for an identifier under the cursor", async () => {
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(undefined, fallback, async (service) => {
			const document = documentFor(source, 1);
			const prepared = service.prepareRename(document, document.positionAt(speedOffset));
			assert.equal(prepared?.placeholder, "speed");
			assert.equal(prepared?.range.start.character, document.positionAt(speedOffset).character);
			assert.equal(service.prepareRename(document, document.positionAt(source.indexOf(":") + 1)), undefined);
		});
	});

	it("returns a native definition location when the adapter advertises the capability", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { definition: true },
			queryDefinition: async (calledUri, calledSource, version, offset) => {
				calls.push([calledUri, calledSource, version, offset]);
				return referenceAt(speedOffset);
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 4);
			const position = document.positionAt(speedOffset);
			const location = await service.getNativeDefinition(document, position, token);
			assert.equal(location?.uri.toString(), uri.toString());
			assert.equal(location?.range.start.line, position.line);
			assert.equal(location?.range.start.character, position.character);
			assert.deepEqual(calls, [[uri.toString(), source, 4, speedOffset]]);
		});
	});

	it("does not query the backend for definitions without the capability", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: {},
			queryDefinition: async () => {
				queried = true;
				return undefined;
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 1);
			const location = await service.getNativeDefinition(document, document.positionAt(speedOffset), token);
			assert.equal(location, undefined);
			assert.equal(queried, false);
		});
	});

	it("returns a native hover when the adapter advertises the capability", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { hover: true },
			queryHover: async (calledUri, calledSource, version, offset) => {
				calls.push([calledUri, calledSource, version, offset]);
				return {
					name: "speed",
					detail: "var speed: int",
					documentation: "Movement speed in pixels per second.",
					kind: "variable",
					range: referenceAt(speedOffset).range,
				};
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 6);
			const position = document.positionAt(speedOffset);
			const hover = await service.getNativeHover(document, position, token);
			assert.ok(hover);
			assert.equal(hover.range?.start.line, position.line);
			assert.equal(hover.range?.start.character, position.character);
			assert.match((hover.contents[0] as vscode.MarkdownString).value, /var speed: int/);
			assert.match((hover.contents[0] as vscode.MarkdownString).value, /Movement speed in pixels per second\./);
			assert.deepEqual(calls, [[uri.toString(), source, 6, speedOffset]]);
		});
	});

	it("does not query the backend for hovers without the capability", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: {},
			queryHover: async () => {
				queried = true;
				return undefined;
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 1);
			const hover = await service.getNativeHover(document, document.positionAt(speedOffset), token);
			assert.equal(hover, undefined);
			assert.equal(queried, false);
		});
	});

	it("returns a native signature when the adapter advertises the capability", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { signatureHelp: true },
			querySignatureHelp: async (calledUri, calledSource, version, offset) => {
				calls.push([calledUri, calledSource, version, offset]);
				return {
					label: "run(speed: int) -> void",
					parameters: ["speed: int"],
					activeParameter: 0,
				};
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 5);
			const position = document.positionAt(speedOffset);
			const help = await service.getNativeSignatureHelp(document, position, token);
			assert.ok(help);
			assert.equal(help.signatures[0]?.label, "run(speed: int) -> void");
			assert.equal(help.signatures[0]?.parameters[0]?.label, "speed: int");
			assert.equal(help.activeParameter, 0);
			assert.deepEqual(calls, [[uri.toString(), source, 5, speedOffset]]);
		});
	});

	it("does not query the backend for signatures without the capability", async () => {
		let queried = false;
		const native: NativeReferencesSource = {
			capabilities: {},
			querySignatureHelp: async () => {
				queried = true;
				return undefined;
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 1);
			const help = await service.getNativeSignatureHelp(document, document.positionAt(speedOffset), token);
			assert.equal(help, undefined);
			assert.equal(queried, false);
		});
	});

	it("renders native completion candidates in backend order", async () => {
		const calls: unknown[][] = [];
		const native: NativeReferencesSource = {
			capabilities: { completion: true },
			queryCompletion: async (calledUri, calledSource, version, offset) => {
				calls.push([calledUri, calledSource, version, offset]);
				return [
					{ name: "speed", detail: "int", kind: "variable" },
					{ name: "run", detail: "() -> void", kind: "function" },
				];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 7);
			const result = await service.getNativeCompletions(document, document.positionAt(speedOffset), token);
			assert.ok(result);
			assert.deepEqual(result.items.map((item) => item.label), ["speed", "run"]);
			assert.equal(result.items[0].detail, "int");
			assert.equal(result.items[1].kind, vscode.CompletionItemKind.Function);
			assert.ok((result.items[0].sortText ?? "") < (result.items[1].sortText ?? ""));
			assert.deepEqual(calls, [[uri.toString(), source, 7, speedOffset]]);
		});
	});

	it("omits native completions without a capability or after cancellation", async () => {
		let calls = 0;
		const capabilities: { completion?: boolean } = {};
		const native: NativeReferencesSource = {
			capabilities,
			queryCompletion: async () => {
				calls++;
				return [{ name: "speed", detail: "int", kind: "variable" }];
			},
		};
		const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
		await withService(native, fallback, async (service) => {
			const document = documentFor(source, 1);
			const position = document.positionAt(speedOffset);
			assert.equal(await service.getNativeCompletions(document, position, token), undefined);
			capabilities.completion = true;
			const cancelled = { ...token, isCancellationRequested: true };
			assert.equal(await service.getNativeCompletions(document, position, cancelled), undefined);
			assert.equal(calls, 0);
		});
	});

	it("omits empty or failed native completions", async () => {
		for (const fails of [false, true]) {
			const native: NativeReferencesSource = {
				capabilities: { completion: true },
				queryCompletion: async () => {
					if (fails) throw new Error("sidecar unavailable");
					return [];
				},
			};
			const fallback = { provide: async () => undefined } as unknown as ReferencesFallback;
			await withService(native, fallback, async (service) => {
				const document = documentFor(source, 1);
				assert.equal(
					await service.getNativeCompletions(document, document.positionAt(speedOffset), token),
					undefined,
				);
			});
		}
	});
});
