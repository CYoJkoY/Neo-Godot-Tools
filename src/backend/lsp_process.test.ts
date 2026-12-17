import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

import { resolveZigBackendExecutable, zigBackendRequiresBuiltBinary } from "./zig_backend.js";

const availability = resolveZigBackendExecutable(__dirname, process.env, process.platform, (candidate) =>
	fs.existsSync(candidate),
);
const skip =
	availability.kind === "resolved" || zigBackendRequiresBuiltBinary(process.env)
		? false
		: "Build the Zig backend to exercise standard LSP over stdio.";

interface Message<Result = unknown> {
	readonly id?: number | string;
	readonly method?: string;
	readonly params?: unknown;
	readonly result: Result;
	readonly error?: unknown;
}

interface SymbolResult {
	readonly name: string;
	readonly containerName?: string;
	readonly location?: { readonly uri: string };
	readonly selectionRange?: {
		readonly start: { readonly line: number; readonly character: number };
		readonly end: { readonly line: number; readonly character: number };
	};
	readonly children?: readonly SymbolResult[];
}
interface LocationResult {
	readonly uri: string;
}
interface SignatureResult {
	readonly signatures: readonly { readonly label: string }[];
	readonly activeParameter: number;
}
interface CompletionItemResult {
	readonly label: string;
	readonly kind?: number;
	readonly insertText?: string;
	readonly documentation?: string;
	readonly data?: { readonly declaration?: { readonly uri?: string; readonly source_hash?: string } | null };
    readonly textEdit?: {
        readonly range: {
            readonly start: { readonly line: number; readonly character: number };
            readonly end: { readonly line: number; readonly character: number };
        };
        readonly newText: string;
    };
}
interface CompletionResult {
	readonly items: readonly CompletionItemResult[];
}
interface NativeSymbolResult {
	readonly name: string;
	readonly native_class: string;
	readonly detail: string;
	readonly children?: readonly NativeSymbolResult[];
}
interface RenameResult {
	readonly changes: Readonly<Record<string, readonly { readonly newText: string }[]>>;
}
interface DiagnosticResult {
	readonly uri: string;
	readonly version?: number;
	readonly diagnostics: readonly {
		readonly message: string;
		readonly source: string;
		readonly severity: number;
		readonly code?: string;
	}[];
}

const startClient = (executable: string) => {
	const child = spawn(executable, [], { stdio: "pipe", windowsHide: true });
	const pending = new Map<number, { resolve: (message: Message) => void; reject: (error: Error) => void }>();
	const notifications: Message[] = [];
	const serverRequests: Message[] = [];
	let nextId = 0;
	let buffer = Buffer.alloc(0);
	let stderr = "";
	child.stderr.on("data", (chunk: Buffer) => {
		stderr += chunk.toString();
	});
	child.stdout.on("data", (chunk: Buffer) => {
		buffer = Buffer.concat([buffer, chunk]);
		while (true) {
			const boundary = buffer.indexOf("\r\n\r\n");
			if (boundary < 0) return;
			const length = Number(/Content-Length: (\d+)/i.exec(buffer.subarray(0, boundary).toString("ascii"))?.[1]);
			assert.ok(Number.isSafeInteger(length));
			if (buffer.length < boundary + 4 + length) return;
			const message = JSON.parse(buffer.subarray(boundary + 4, boundary + 4 + length).toString()) as Message;
			buffer = buffer.subarray(boundary + 4 + length);
			if (message.method !== undefined && message.id !== undefined) {
				serverRequests.push(message as Message);
				send({ id: message.id, result: null });
				continue;
			}
			if (message.id === undefined) {
				notifications.push(message);
				continue;
			}
			if (typeof message.id !== "number") {
				assert.fail(`unexpected response ${JSON.stringify(message)}`);
			}
			const waiter = pending.get(message.id);
			pending.delete(message.id);
			assert.ok(waiter, `unexpected response ${JSON.stringify(message)}`);
			waiter.resolve(message);
		}
	});
	const fail = (error: Error) => {
		for (const waiter of pending.values()) waiter.reject(error);
		pending.clear();
	};
	child.on("error", fail);
	const exited = new Promise<number | null>((resolve) =>
		child.on("exit", (code) => {
			fail(new Error(`LSP exited with ${code}: ${stderr}`));
			resolve(code);
		}),
	);
	const send = (message: object) => {
		const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", ...message }));
		child.stdin.write(Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`), body]));
	};
	const request = <Result = null>(method: string, params: object | null = null): Promise<Message<Result>> => {
		const id = ++nextId;
		return new Promise<Message<Result>>((resolve, reject) => {
			const timer = setTimeout(() => {
				pending.delete(id);
				reject(new Error(`LSP request timed out: ${method}; ${stderr}`));
			}, 10_000);
			pending.set(id, {
				resolve: (message) => {
					clearTimeout(timer);
					resolve(message as Message<Result>);
				},
				reject: (error) => {
					clearTimeout(timer);
					reject(error);
				},
			});
			send({ id, method, params });
		});
	};
	return {
		child,
		exited,
		request,
		notifications,
		serverRequests,
		notify: (method: string, params: object = {}) => send({ method, params }),
	};
};

for (const version of ["3.6.2", "4.5.1"]) {
	test(`standalone Zig LSP ${version} negotiates rooted watched-file registration`, { skip, timeout: 20_000 }, async () => {
		assert.equal(availability.kind, "resolved");
		if (availability.kind !== "resolved") return;
		const client = startClient(availability.executable);
		try {
			const root = path.resolve(process.cwd(), "test_fixtures", "uid");
			const rootUri = pathToFileURL(root).href;
			const initialized = await client.request<{ readonly capabilities: { readonly workspace?: unknown } }>("initialize", {
				rootUri,
				capabilities: { workspace: { didChangeWatchedFiles: { dynamicRegistration: true } } },
				initializationOptions: { godotVersion: version },
			});
			assert.equal(initialized.result.capabilities.workspace, undefined);
			client.notify("initialized");
			await client.request("workspace/symbol", { query: "" });
			const registration = client.serverRequests.find((message) => message.method === "client/registerCapability");
			assert.ok(registration);
			const watchers = ((registration.params as { readonly registrations: readonly { readonly registerOptions: { readonly watchers: readonly { readonly globPattern: string }[] } }[] }).registrations[0].registerOptions.watchers);
			assert.deepEqual(watchers.map((watcher) => watcher.globPattern), version.startsWith("3.")
				? ["**/project.godot", "**/*.gd", "**/*.tscn", "**/*.escn", "**/*.scn", "**/*.tres", "**/*.res"]
				: ["**/project.godot", "**/*.gd", "**/*.tscn", "**/*.escn", "**/*.scn", "**/*.tres", "**/*.res", "**/*.gd.uid"]);
			client.notify("initialized");
			await client.request("workspace/symbol", { query: "" });
			assert.equal(client.serverRequests.filter((message) => message.method === "client/registerCapability").length, 1);
			await client.request("shutdown");
			client.notify("exit");
			assert.equal(await client.exited, 0);
		} finally {
			if (client.child.exitCode === null) client.child.kill();
			await client.exited;
		}
	});
}

const annotationCompleter = (client: ReturnType<typeof startClient>, uri: string) => {
    let revision = 1;
    client.notify("textDocument/didOpen", {
        textDocument: { uri, languageId: "gdscript", version: revision, text: "" },
    });
    return async (marked: string) => {
        const cursor = marked.indexOf("|");
        assert.ok(cursor >= 0);
        const source = marked.slice(0, cursor) + marked.slice(cursor + 1);
        const prefix = marked.slice(0, cursor).split("\n");
        client.notify("textDocument/didChange", {
            textDocument: { uri, version: ++revision }, contentChanges: [{ text: source }],
        });
        const response = await client.request<CompletionResult>("textDocument/completion", {
            textDocument: { uri }, position: { line: prefix.length - 1, character: prefix.at(-1)!.length },
        });
        assert.equal(response.error, undefined);
        return response.result.items;
    };
};

const verifyAnnotationValues = async (complete: ReturnType<typeof annotationCompleter>, godot3: boolean) => {
    const cases: readonly [string, readonly string[]][] = [
        ["@rpc(|)", ["call_local", "call_remote", "any_peer", "authority", "reliable", "unreliable", "unreliable_ordered"]],
        ["@rpc(0, 1, |)", ["call_local", "call_remote", "any_peer", "authority", "reliable", "unreliable", "unreliable_ordered"]],
        ["@rpc(0, 1, 2, |)", []],
        ["@rpc(\"au|thority\")", ["authority"]],
        ["@rpc(\r\n# comma, comment\r\n  au|)", ["authority"]],
        ["@rpc(\"#,])\", |)", ["call_local", "call_remote", "any_peer", "authority", "reliable", "unreliable", "unreliable_ordered"]],
        ["@rpc( # comment, |\r\n)", []],
        ["@export_range(0, 1, 1, |)", ["or_greater", "or_less", "hide_slider"]],
        ["@export_range(0, 1, 1, 2, 3, |)", ["or_greater", "or_less", "hide_slider"]],
        ["@export_range(0, 1, |)", []],
        ["@export_range(0, 1, 1, 2, 3, 4, |)", []],
        ["@export_exp_easing(|)", ["attenuation", "inout"]],
        ["@export_exp_easing(0, 1, |)", []],
        ["@export_tool_button(\"Run\", |)", []],
        ["@unknown(|)", []],
    ];
    for (const [source, expected] of cases) {
        const items = await complete(source);
        assert.deepEqual(items.map((item) => item.label), godot3 ? [] : expected, source);
        for (const item of items) assert.equal(item.insertText, `"${item.label}"`);
    }
};

const verifyAnnotationEdits = async (complete: ReturnType<typeof annotationCompleter>) => {
    const closed = await complete("@rpc('au|thority')");
    assert.deepEqual(closed[0].textEdit, {
        range: { start: { line: 0, character: 5 }, end: { line: 0, character: 16 } }, newText: '"authority"',
    });
    const opened = await complete('@rpc("au|');
    assert.deepEqual(opened[0].textEdit, {
        range: { start: { line: 0, character: 5 }, end: { line: 0, character: 8 } }, newText: '"authority"',
    });
    const middle = await complete("@rpc(au|thority)");
    assert.equal(middle[0].textEdit?.range.end.character, 14);
    const empty = await complete('@rpc(|"authority")');
    assert.equal(empty[0].textEdit?.range.end.character, 16);
    const unicode = await complete('# 😀\r\n@rpc("au|thority")');
    assert.equal(unicode[0].textEdit?.range.start.line, 1);
    assert.equal(unicode[0].textEdit?.range.start.character, 5);
};

const verifyAnnotationCatalogs = async (complete: ReturnType<typeof annotationCompleter>, godot3: boolean) => {
    const warnings = await complete("@warning_ignore(|)");
    assert.equal(warnings.length, godot3 ? 0 : 44);
    assert.equal(warnings.some((item) => item.label === "unused_signal"), !godot3);
    assert.ok(!warnings.some((item) => item.label === "property_used_as_function"));
    for (const name of ["warning_ignore_start", "warning_ignore_restore"]) {
        assert.deepEqual((await complete(`@${name}("unused_sig|")`)).map((item) => item.label), godot3 ? [] : ["unused_signal"]);
    }
    const hints = await complete("@export_custom(PROPERTY_HINT_RAN|)");
    assert.deepEqual(hints.map((item) => item.insertText), godot3 ? [] : ["PROPERTY_HINT_RANGE"]);
    if (!godot3) assert.equal(hints[0].kind, 21);
    const usage = await complete('@export_custom(0, "", PROPERTY_USAGE_STORA|)');
    assert.deepEqual(usage.map((item) => item.insertText), godot3 ? [] : ["PROPERTY_USAGE_STORAGE"]);
    const nodes = await complete('@export_node_path("Node3|")');
    assert.equal(nodes.some((item) => item.label === "Node3D"), !godot3);
    assert.ok(nodes.every((item) => item.kind === 7));
    assert.deepEqual(await complete('@export_node_path("RefCounted|")'), []);
};

const verifyAnnotationScriptTypes = async (client: ReturnType<typeof startClient>, complete: ReturnType<typeof annotationCompleter>, godot3: boolean) => {
    const scripts = [
        ["base", "class_name ZigAnnotationBase\nextends Node\n"],
        ["child", "class_name ZigAnnotationChild\nextends ZigAnnotationBase\n"],
        ["resource", `class_name ZigAnnotationResource\nextends ${godot3 ? "Reference" : "RefCounted"}\n`],
        ["duplicate-a", "class_name ZigAnnotationDuplicate\nextends Node\n"],
        ["duplicate-b", "class_name ZigAnnotationDuplicate\nextends Node\n"],
        ["cycle-a", "class_name ZigAnnotationCycleA\nextends ZigAnnotationCycleB\n"],
        ["cycle-b", "class_name ZigAnnotationCycleB\nextends ZigAnnotationCycleA\n"],
    ];
    for (const [name, text] of scripts) {
        client.notify("textDocument/didOpen", {
            textDocument: { uri: `file:///annotation-${name}.gd`, languageId: "gdscript", version: 1, text },
        });
    }
    const labels = async () => (await complete('@export_node_path("ZigAnnotation|")')).map((item) => item.label).sort();
    assert.deepEqual(await labels(), godot3 ? [] : ["ZigAnnotationBase", "ZigAnnotationChild"]);
    client.notify("textDocument/didChange", {
        textDocument: { uri: "file:///annotation-base.gd", version: 2 },
        contentChanges: [{ text: `class_name ZigAnnotationBase\nextends ${godot3 ? "Reference" : "RefCounted"}\n` }],
    });
    assert.deepEqual(await labels(), []);
    client.notify("textDocument/didChange", {
        textDocument: { uri: "file:///annotation-base.gd", version: 3 },
        contentChanges: [{ text: "class_name ZigAnnotationBase\nextends Node\n" }],
    });
    assert.deepEqual(await labels(), godot3 ? [] : ["ZigAnnotationBase", "ZigAnnotationChild"]);
    client.notify("textDocument/didClose", { textDocument: { uri: "file:///annotation-base.gd" } });
    assert.deepEqual(await labels(), []);
};

for (const version of ["3.6.2", "4.5.1"]) {
	test(`standalone Zig LSP ${version} infers indexed resource types and responds to file changes`, { skip, timeout: 20_000 }, async () => {
		assert.equal(availability.kind, "resolved");
		if (availability.kind !== "resolved") return;
		const client = startClient(availability.executable);
		try {
			const root = path.resolve(process.cwd(), "test_fixtures", "scene_semantics");
			const uri = (name: string) => pathToFileURL(path.join(root, name)).href;
			const modern = version.startsWith("4.");
			const generation = modern ? "4" : "3";
			const resourceName = `style${generation}.tres`;
			const textDocument = { uri: uri("resources/probe.gd") };
			const lines = [
				"extends Node",
				`const STYLE = preload("${resourceName}")`,
				"func probe():",
				"\tSTYLE.",
				`\tload("resources/${resourceName}").`,
				`\tload("${resourceName}").`,
				'\tpreload("uid://cstyle").',
				`\tpreload("../godot${generation}_compressed.scn").`,
				"func shadow(load):",
				`\tload("resources/${resourceName}").`,
				"func scripted():",
				`\tpreload("scripted_style${generation}.tres").style_marker`,
				`\tload("resources/scripted_style${generation}.res").style_marker`,
				`\tpreload("embedded_style${generation}.tres").embedded_marker`,
				`\tload("resources/embedded_style${generation}.tres").`,
				`\tload("resources/embedded_style${generation}.res").embedded_marker`,
				`\tpreload("embedded_style${generation}.res").`,
			];
			await client.request("initialize", { rootUri: pathToFileURL(root).href, capabilities: {}, initializationOptions: { godotVersion: version } });
			client.notify("initialized");
			client.notify("textDocument/didOpen", {
				textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
			});
			const hasMember = async (line: number, name: string) => {
				const result = await client.request<CompletionResult>("textDocument/completion", {
					textDocument,
					position: { line, character: lines[line].length },
				});
				assert.equal(result.error, undefined);
				return result.result.items.some((item) => item.label === name);
			};
			assert.equal(await hasMember(3, "bg_color"), true);
			assert.equal(await hasMember(4, "bg_color"), true);
			assert.equal(await hasMember(5, "bg_color"), false);
			assert.equal(await hasMember(6, "bg_color"), modern);
			assert.equal(await hasMember(7, modern ? "instantiate" : "instance"), true);
			assert.equal(await hasMember(9, "bg_color"), false);
			const resourceUri = uri(`resources/${resourceName}`);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: resourceUri, type: 3 }] });
			assert.equal(await hasMember(3, "bg_color"), false);
			assert.equal(await hasMember(6, "bg_color"), false);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: resourceUri, type: 1 }] });
			assert.equal(await hasMember(3, "bg_color"), true);
			assert.equal(await hasMember(6, "bg_color"), modern);
			const scriptUri = uri("resources/indexed_style.gd");
			const binaryUri = uri(`resources/scripted_style${generation}.res`);
			const scriptDefinition = async (line: number, marker = "style_marker") => {
				const result = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: { line, character: lines[line].lastIndexOf(marker) + 1 },
				});
				assert.equal(result.error, undefined);
				return result.result.map((location) => location.uri);
			};
			for (const line of [11, 12]) assert.deepEqual(await scriptDefinition(line), [scriptUri]);
			client.notify("textDocument/didOpen", {
				textDocument: { uri: scriptUri, languageId: "gdscript", version: 1, text: "extends Node\nvar style_marker = 42\n" },
			});
			for (const line of [11, 12]) assert.deepEqual(await scriptDefinition(line), []);
			client.notify("textDocument/didClose", { textDocument: { uri: scriptUri } });
			for (const line of [11, 12]) assert.deepEqual(await scriptDefinition(line), [scriptUri]);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: binaryUri, type: 3 }] });
			assert.deepEqual(await scriptDefinition(11), [scriptUri]);
			assert.deepEqual(await scriptDefinition(12), []);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: binaryUri, type: 1 }] });
			assert.deepEqual(await scriptDefinition(12), [scriptUri]);
			const embeddedOwner = uri(`resources/embedded_style${generation}.tres`);
			const embeddedScript = `${embeddedOwner}#${modern ? "GDScript_style" : "1"}`;
			const embeddedSource = async (uri: string) => {
				const response = await client.request<{ readonly text: string } | null>("gdscript/embeddedScript", {
					textDocument: { uri },
				});
				assert.equal(response.error, undefined);
				return response.result?.text.replaceAll("\r\n", "\n");
			};
			const sourceText = "extends StyleBoxFlat\nvar embedded_marker = 42\n";
			assert.deepEqual(await scriptDefinition(13, "embedded_marker"), [embeddedScript]);
			assert.equal(await embeddedSource(embeddedScript), sourceText);
			assert.equal(await embeddedSource(scriptUri), undefined);
			assert.equal(await embeddedSource(`${embeddedOwner}#missing`), undefined);
			const renameParams = {
				textDocument,
				position: { line: 13, character: lines[13].indexOf("embedded_marker") + 1 },
			};
			for (const [method, params] of [
				["textDocument/prepareRename", renameParams],
				["textDocument/rename", { ...renameParams, newName: "updated_marker" }],
			] as const) {
				const response = await client.request(method, params);
				assert.equal(response.error, undefined);
				assert.equal(response.result, null);
			}
			client.notify("textDocument/didOpen", {
				textDocument: { uri: embeddedScript, languageId: "gdscript", version: 1, text: "extends Node\n" },
			});
			assert.deepEqual(await scriptDefinition(13, "embedded_marker"), [embeddedScript]);
			client.notify("textDocument/didClose", { textDocument: { uri: embeddedScript } });
			assert.equal(await embeddedSource(embeddedScript), sourceText);
			assert.equal(await hasMember(14, "embedded_marker"), true);
			assert.equal(await hasMember(14, "bg_color"), true);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: embeddedOwner, type: 3 }] });
			assert.deepEqual(await scriptDefinition(13, "embedded_marker"), []);
			assert.equal(await embeddedSource(embeddedScript), undefined);
			assert.equal(await hasMember(14, "embedded_marker"), false);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: embeddedOwner, type: 1 }] });
			assert.deepEqual(await scriptDefinition(13, "embedded_marker"), [embeddedScript]);
			assert.equal(await hasMember(14, "embedded_marker"), true);
			const embeddedBinary = uri(`resources/embedded_style${generation}.res`);
			const binaryDefinition = await scriptDefinition(15, "embedded_marker");
			assert.equal(binaryDefinition.length, 1);
			assert.equal(new URL(binaryDefinition[0]).hash.length > 1, true);
			assert.equal(binaryDefinition[0].split("#")[0], embeddedBinary);
			assert.equal(await embeddedSource(binaryDefinition[0]), sourceText);
			assert.equal(await hasMember(16, "embedded_marker"), true);
			assert.equal(await hasMember(16, "bg_color"), true);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: embeddedBinary, type: 3 }] });
			assert.deepEqual(await scriptDefinition(15, "embedded_marker"), []);
			assert.equal(await embeddedSource(binaryDefinition[0]), undefined);
			assert.equal(await hasMember(16, "embedded_marker"), false);
			client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: embeddedBinary, type: 1 }] });
			assert.deepEqual(await scriptDefinition(15, "embedded_marker"), binaryDefinition);
			assert.equal(await embeddedSource(binaryDefinition[0]), sourceText);
			await client.request("shutdown");
			client.notify("exit");
			assert.equal(await client.exited, 0);
		} finally {
			if (client.child.exitCode === null) client.child.kill();
			await client.exited;
		}
	});

	test(
		`standalone Zig LSP ${version} resolves versioned resource UIDs and invalidates watched metadata`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "uid");
				const uri = (name: string) => pathToFileURL(path.join(root, name)).href;
				const textDocument = { uri: uri("caller.gd") };
				const modern = version.startsWith("4.");
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const ignored = await client.request<readonly { readonly name: string }[]>("workspace/symbol", { query: "IgnoredScript" });
				assert.deepEqual(ignored.result, []);
				const definition = async (line: number, character: number) => {
					const result = await client.request<readonly LocationResult[]>("textDocument/definition", {
						textDocument, position: { line, character },
					});
					assert.equal(result.error, undefined);
					return result.result.map((location) => location.uri);
				};
				assert.deepEqual(await definition(4, 12), modern ? [uri("service.gd")] : []);
				assert.deepEqual(await definition(5, 8), modern ? [uri("service.gd")] : []);
				assert.deepEqual(await definition(6, 9), modern ? [uri("service.gd")] : []);
				const links = await client.request<readonly { readonly target: string }[]>("textDocument/documentLink", { textDocument });
				assert.deepEqual(links.result.map((link) => link.target), modern
					? [uri("service.gd"), uri("service.gd"), uri("inherited.tscn")]
					: []);
				const completions = await client.request<CompletionResult>("textDocument/completion", {
					textDocument, position: { line: 4, character: 10 },
				});
				assert.equal(completions.result.items.some((item) => item.label === "health"), modern);
				client.notify("textDocument/didOpen", {
					textDocument: { uri: uri("service.gd"), languageId: "gdscript", version: 1, text: fs.readFileSync(path.join(root, "service.gd"), "utf8") },
				});
				client.notify("workspace/didDeleteFiles", { files: [{ uri: uri("service.gd.uid") }] });
				assert.deepEqual(await definition(4, 12), []);
				assert.deepEqual(await definition(6, 9), modern ? [uri("fallback.gd")] : []);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("service.gd.uid"), type: 1 }] });
				assert.deepEqual(await definition(4, 12), modern ? [uri("service.gd")] : []);
				assert.deepEqual(await definition(6, 9), modern ? [uri("service.gd")] : []);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("base.tscn"), type: 3 }] });
				assert.deepEqual(await definition(6, 9), []);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("base.tscn"), type: 1 }] });
				assert.deepEqual(await definition(6, 9), modern ? [uri("service.gd")] : []);
				client.notify("textDocument/didClose", { textDocument: { uri: uri("service.gd") } });
				assert.deepEqual(await definition(4, 12), modern ? [uri("service.gd")] : []);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);
    test(`standalone Zig LSP ${version} resolves literal container elements across file edits`, { skip, timeout: 30_000 }, async () => {
        assert.equal(availability.kind, "resolved");
        if (availability.kind !== "resolved") return;
        const client = startClient(availability.executable);
        try {
            await client.request("initialize", { capabilities: {}, initializationOptions: { godotVersion: version } });
            client.notify("initialized");
            await verifyLiteralContainerQueries(client, version.startsWith("3."));
            await client.request("shutdown");
            client.notify("exit");
            assert.equal(await client.exited, 0);
        } finally {
            if (client.child.exitCode === null) client.child.kill();
            await client.exited;
        }
    });

    test(`standalone Zig LSP ${version} completes annotation argument values and safe string edits`, { skip, timeout: 30_000 }, async () => {
        assert.equal(availability.kind, "resolved");
        if (availability.kind !== "resolved") return;
        const client = startClient(availability.executable);
        try {
            await client.request("initialize", { capabilities: {}, initializationOptions: { godotVersion: version } });
            client.notify("initialized");
            const complete = annotationCompleter(client, "file:///annotation-arguments.gd");
            const godot3 = version.startsWith("3.");
            await verifyAnnotationValues(complete, godot3);
            await verifyAnnotationCatalogs(complete, godot3);
            if (!godot3) await verifyAnnotationEdits(complete);
            await verifyAnnotationScriptTypes(client, complete, godot3);
            await client.request("shutdown");
            client.notify("exit");
            assert.equal(await client.exited, 0);
        } finally {
            if (client.child.exitCode === null) client.child.kill();
            await client.exited;
        }
    });

	test(
		`standalone Zig LSP ${version} completes versioned keywords and annotation names`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {}, initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const textDocument = { uri: "file:///language-completion.gd" };
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: "" },
				});
				let revision = 1;
				const complete = async (source: string, position?: { line: number; character: number }) => {
					client.notify("textDocument/didChange", {
						textDocument: { ...textDocument, version: ++revision }, contentChanges: [{ text: source }],
					});
					const lines = source.split("\n");
					const response = await client.request<CompletionResult>("textDocument/completion", {
						textDocument, position: position ?? { line: lines.length - 1, character: lines.at(-1)!.length },
					});
					assert.equal(response.error, undefined);
					return response.result.items;
				};
				const godot3 = version.startsWith("3.");
				const keywords = await complete("");
				const labels = keywords.map((item) => item.label);
				assert.equal(new Set(labels).size, labels.length);
				for (const label of ["class_name", "extends", "return", "preload", "PI"]) {
					assert.ok(labels.includes(label), label);
				}
				for (const label of ["export", "onready", "remote", "setget", "yield"]) {
					assert.equal(labels.includes(label), godot3, label);
				}
				for (const label of ["await", "super", "when"]) {
					assert.equal(labels.includes(label), !godot3, label);
				}
				const classes = await complete("cla");
				assert.deepEqual(classes.filter((item) => item.kind === 14).map((item) => item.label).sort(), ["class", "class_name"]);
				assert.equal(classes.find((item) => item.label === "clamp")?.kind, 2);
				assert.equal(classes.find((item) => item.label === "class_name")?.insertText, godot3 ? "class_name" : "class_name ");
				const middle = await complete("class_name", { line: 0, character: 3 });
				assert.ok(middle.some((item) => item.label === "class_name"));
				assert.ok(!(await complete("extends Node\nfunc run():\n\tself.")).some((item) => item.label === "return"));
				const annotations = await complete("@");
				assert.equal(annotations.length, godot3 ? 0 : 36);
				assert.equal(annotations.find((item) => item.label === "export_range")?.insertText, godot3 ? undefined : "export_range(");
				assert.equal(annotations.find((item) => item.label === "export")?.insertText, godot3 ? undefined : "export");
				assert.equal(annotations.find((item) => item.label === "abstract")?.insertText, godot3 ? undefined : "abstract");
				assert.equal(annotations.find((item) => item.label === "rpc")?.insertText, godot3 ? undefined : "rpc(");
				const prefixed = await complete("@export_r");
				assert.deepEqual(prefixed.map((item) => item.label), godot3 ? [] : ["export_range"]);
				const commented = await complete("# @export_r");
				assert.ok(!commented.some((item) => item.insertText === "export_range("));
				const literal = await complete('var text = """\n@export_r');
				assert.ok(!literal.some((item) => item.insertText === "export_range("));
				const afterComment = await complete("# @fake\r\n@rpc");
				assert.deepEqual(afterComment.map((item) => item.label), godot3 ? [] : ["rpc"]);
				if (!godot3) {
					const range = prefixed[0];
					assert.deepEqual((await client.request("completionItem/resolve", range)).result, range);
				}
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} publishes native capabilities once after initialization`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				client.notify("initialized");
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				assert.equal(client.notifications.length, 0);
				client.notify("initialized");
				await client.request("workspace/symbol", { query: "" });
				assert.equal(client.notifications.length, 1);
				const notification = client.notifications[0];
				assert.equal(notification.method, "gdscript/capabilities");
				assert.equal(notification.id, undefined);
				assert.equal(notification.result, undefined);
				const params = notification.params as {
					readonly native_classes: readonly { readonly name: string; readonly inherits: string }[];
				};
				const classes = params.native_classes;
				assert.ok(classes.length > 500);
				for (const entry of classes) {
					assert.deepEqual(Object.keys(entry).sort(), ["inherits", "name"]);
					assert.equal(typeof entry.inherits, "string");
				}
				const godot3 = version.startsWith("3.");
				assert.equal(classes.find((entry) => entry.name === (godot3 ? "Spatial" : "Node3D"))?.inherits, "Node");
				assert.equal(
					classes.find((entry) => entry.name === (godot3 ? "Node3D" : "Spatial")),
					undefined,
				);
				client.notify("initialized");
				await client.request("shutdown");
				assert.equal(client.notifications.length, 1);
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} publishes and clears generation-specific syntax diagnostics`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const textDocument = { uri: "file:///generation-validation.gd" };
				const legacy = "tool\nexport(int) var value = 1\nfunc run():\n\tyield(self, 'ready')\n";
				const modern = "@tool\n@export var value = r'raw'\nfunc run():\n\tawait ready\n";
				const godot3 = version.startsWith("3.");
				const latest = () =>
					client.notifications
						.filter((message) => message.method === "textDocument/publishDiagnostics")
						.at(-1)?.params as DiagnosticResult;
				client.notify("textDocument/didOpen", {
					textDocument: {
						...textDocument,
						languageId: "gdscript",
						version: 1,
						text: godot3 ? modern : legacy,
					},
				});
				await client.request("textDocument/documentSymbol", { textDocument });
				assert.equal(latest().version, 1);
				assert.deepEqual(
					latest().diagnostics.map((diagnostic) => diagnostic.code),
					godot3
						? ["godot3/annotation", "godot3/annotation", "godot3/raw-string", "godot3/await"]
						: ["godot4/legacy-declaration", "godot4/legacy-declaration", "godot4/removed-yield"],
				);
				assert.ok(
					latest().diagnostics.every(
						(diagnostic) => diagnostic.source === "neo-godot-zig" && diagnostic.severity === 1,
					),
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 2 },
					contentChanges: [{ text: godot3 ? legacy : modern }],
				});
				await client.request("textDocument/documentSymbol", { textDocument });
				assert.equal(latest().version, 2);
				assert.deepEqual(latest().diagnostics, []);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 3 },
					contentChanges: [{ text: "func make(flag) -> Node:\n    if flag:\n        return Node.new()\n" }],
				});
				await client.request("textDocument/documentSymbol", { textDocument });
				assert.equal(latest().version, 3);
				assert.deepEqual(
					latest().diagnostics.map((diagnostic) => diagnostic.code),
					[`${godot3 ? "godot3" : "godot4"}/missing-return`],
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 4 },
					contentChanges: [
						{
							text: "func make(flag) -> Node:\n    if flag:\n        return Node.new()\n    else:\n        return Node.new()\n",
						},
					],
				});
				await client.request("textDocument/documentSymbol", { textDocument });
				assert.equal(latest().version, 4);
				assert.deepEqual(latest().diagnostics, []);
				client.notify("textDocument/didClose", { textDocument });
				await client.request("workspace/symbol", { query: "" });
				assert.equal(latest().uri, textDocument.uri);
				assert.equal(latest().version, undefined);
				assert.deepEqual(latest().diagnostics, []);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} formats without changing literal payloads or UTF-16 edit boundaries`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const textDocument = { uri: "file:///format-literals.gd" };
				const prefix = version.startsWith("3.") ? '@"a/b"' : '^"a/b"';
				const [hex, binary] = version.startsWith("3.") ? ["0xff", "0b10"] : ["0XFF", "0B10"];
				const source = [
					'var text="""😀',
					"  a+b # literal  ",
					"",
					"<<<<<<< literal",
					'"""',
					`var path=${prefix}`,
					`var radix=${hex}+${binary}`,
					"var grouped=(1+2)*3",
					"var index=values[(size - 1)]",
					'var end=1e-3+2; var emoji="😀"   ',
				].join("\r\n");
				const expected = [
					'var text = """😀',
					"  a+b # literal  ",
					"",
					"<<<<<<< literal",
					'"""',
					`var path = ${prefix}`,
					`var radix = ${hex} + ${binary}`,
					"var grouped = (1 + 2) * 3",
					"var index = values[(size - 1)]",
					'var end = 1e-3 + 2; var emoji = "😀"',
				].join("\r\n");
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: source },
				});
				const params = { textDocument, options: { tabSize: 4, insertSpaces: false, trimTrailingWhitespace: true } };
				const formatted = await client.request<readonly { readonly newText: string }[]>(
					"textDocument/formatting",
					params,
				);
				assert.equal(formatted.error, undefined);
				assert.deepEqual(formatted.result, [
					{
						range: {
							start: { line: 0, character: 0 },
							end: { line: 9, character: source.split("\r\n")[9].length },
						},
						newText: expected,
					},
				]);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 2 },
					contentChanges: [{ text: formatted.result[0].newText }],
				});
				assert.deepEqual((await client.request("textDocument/formatting", params)).result, []);
				const newline = await client.request<readonly { readonly newText: string }[]>(
					"textDocument/formatting",
					{ ...params, options: { ...params.options, insertFinalNewline: true } },
				);
				assert.equal(newline.result[0].newText, `${expected}\r\n`);
				const invalid = await client.request("textDocument/formatting", {
					...params,
					options: { tabSize: 0, insertSpaces: false },
				});
				assert.equal((invalid.error as { readonly code: number }).code, -32602);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 3 },
					contentChanges: [{ text: "func f():\r\n\tvar result = combine(first_argument, second_argument)" }],
				});
				const wrapping = {
					textDocument,
					options: { tabSize: 2, insertSpaces: true, maxLineLength: 40, continuationIndentLevel: 2 },
				};
				const wrapped = await client.request<readonly { readonly newText: string }[]>("textDocument/formatting", wrapping);
				assert.equal(wrapped.error, undefined);
				assert.equal(wrapped.result[0].newText, "func f():\r\n  var result = combine(\r\n      first_argument,\r\n      second_argument\r\n  )");
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 4 },
					contentChanges: [{ text: wrapped.result[0].newText }],
				});
				assert.deepEqual((await client.request("textDocument/formatting", wrapping)).result, []);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} scans disk, overlays UTF-16 edits and answers cross-file queries`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "semantic");
				const legacy = pathToFileURL(path.join(root, "godot3_legacy.gd")).href;
				const modern = pathToFileURL(path.join(root, "godot4_modern.gd")).href;
				assert.equal(
					((await client.request("textDocument/documentSymbol", {})).error as { readonly code: number }).code,
					-32002,
				);
				const initialized = await client.request<{
					readonly capabilities: {
						readonly positionEncoding: string;
						readonly textDocumentSync: { readonly willSaveWaitUntil?: boolean };
					};
				}>("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				assert.equal(initialized.error, undefined);
				assert.equal(initialized.result.capabilities.positionEncoding, "utf-16");
				assert.equal(
					initialized.result.capabilities.textDocumentSync.willSaveWaitUntil,
					version.startsWith("4."),
				);
				client.notify("initialized");
				const textDocument = { uri: pathToFileURL(path.join(root, "unindexed.gd")).href };
				assert.deepEqual((await client.request("textDocument/codeLens", { textDocument })).result, []);
				assert.deepEqual(
					(await client.request("textDocument/colorPresentation", {
						textDocument,
						color: { red: 0, green: 0, blue: 0, alpha: 1 },
						range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } },
					})).result,
					[],
				);
				const preparedSave = await client.request("textDocument/willSaveWaitUntil", {
					textDocument: { uri: legacy },
					reason: 1,
				});
				if (version.startsWith("3.")) {
					assert.equal((preparedSave.error as { readonly code: number }).code, -32601);
				} else {
					assert.deepEqual(preparedSave.result, []);
				}
				assert.equal(
					((await client.request("textDocument/unsupported", {})).error as { readonly code: number }).code,
					-32601,
				);
				const diskSymbols = await client.request<readonly SymbolResult[]>("workspace/symbol", {
					query: "Actor",
				});
				assert.deepEqual(diskSymbols.result.map((symbol) => symbol.name).sort(), [
					"LegacyActor",
					"ModernActor",
				]);
				const closedSymbols = await client.request<readonly SymbolResult[]>("textDocument/documentSymbol", {
					textDocument: { uri: legacy },
				});
				assert.ok(closedSymbols.result.some((symbol) => symbol.name === "health"));
				const source =
					'extends Node\nclass_name ModernActor\nvar label = "😀"; var target = LegacyActor.new()\nfunc check():\n\tself.get_node("Child")\n\tvar value = lerp(1, 2, 0.5)\nconst Script = preload("res://godot3_legacy.gd")\nconst Relative = preload("godot4_modern.gd")\nconst Missing = preload("missing.gd")\n# "godot4_modern.gd"\nclass Nested:\n\tvar nested_value = 1\n';
				client.notify("textDocument/didOpen", {
					textDocument: { uri: modern, languageId: "gdscript", version: -2, text: source },
				});
				const documentSymbols = await client.request<readonly SymbolResult[]>("textDocument/documentSymbol", {
					textDocument: { uri: modern },
				});
				const nestedClass = documentSymbols.result.find((symbol) => symbol.name === "Nested");
				assert.ok(nestedClass);
				if (version.startsWith("3.")) {
					assert.equal(nestedClass.location?.uri, modern);
					assert.equal(
						documentSymbols.result.find((symbol) => symbol.name === "nested_value")?.containerName,
						"Nested",
					);
					assert.equal(nestedClass.children, undefined);
				} else {
					assert.ok(nestedClass.selectionRange);
					assert.deepEqual(nestedClass.selectionRange, {
						start: { line: 10, character: 6 },
						end: { line: 10, character: 12 },
					});
					assert.equal(nestedClass.children?.[0]?.name, "nested_value");
				}
				const position = { line: 2, character: source.split("\n")[2].indexOf("LegacyActor") + 2 };
				const definition = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument: { uri: modern },
					position,
				});
				assert.equal(definition.result[0].uri, legacy);
				const openedDiagnostics = client.notifications
					.filter((message) => message.method === "textDocument/publishDiagnostics")
					.at(-1)?.params as DiagnosticResult;
				assert.equal(openedDiagnostics.uri, modern);
				assert.equal(openedDiagnostics.version, -2);
				const references = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument: { uri: modern },
					position,
					context: { includeDeclaration: true },
				});
				assert.ok(references.result.some((location) => location.uri === legacy));
				assert.ok(references.result.some((location) => location.uri === modern));
				const renamed = await client.request<RenameResult>("textDocument/rename", {
					textDocument: { uri: modern },
					position,
					newName: "RenamedActor",
				});
				assert.ok(renamed.result.changes[legacy].length > 0);
				assert.equal(renamed.result.changes[modern][0].newText, "RenamedActor");
				const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument: { uri: modern },
					position: { line: 4, character: 20 },
				});
				assert.match(signature.result.signatures[0].label, /^get_node\(/);
				const globalSignature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument: { uri: modern },
					position: { line: 5, character: 26 },
				});
				assert.match(globalSignature.result.signatures[0].label, /^lerp\(/);
				assert.equal(globalSignature.result.activeParameter, 2);
				const nativeClass = version.startsWith("3") ? "Spatial" : "Node3D";
				const native = await client.request<NativeSymbolResult>("textDocument/nativeSymbol", {
					native_class: nativeClass,
					symbol_name: "queue_free",
				});
				assert.equal(native.result.name, "queue_free");
				assert.equal(native.result.native_class, nativeClass);
				assert.match(native.result.detail, new RegExp(`^func ${nativeClass}\\.queue_free\\(`));
				assert.ok(Array.isArray(native.result.children), "method parameters are symbol children");
				assert.equal(
					(
						await client.request("textDocument/nativeSymbol", {
							native_class: version.startsWith("3") ? "Node3D" : "Spatial",
							symbol_name: "",
						})
					).result,
					null,
				);
				const links = await client.request<
					readonly {
						readonly target: string;
						readonly range: {
							readonly start: { readonly line: number; readonly character: number };
							readonly end: { readonly line: number; readonly character: number };
						};
					}[]
				>(
					"textDocument/documentLink",
					{ textDocument: { uri: modern } },
				);
				assert.deepEqual(links.result.map((link) => link.target).sort(), [legacy, modern].sort());
				const sourceLines = source.split("\n");
				const linkLineIndex = sourceLines.findIndex((line) => line.includes("res://godot3_legacy.gd"));
				const linkLine = sourceLines[linkLineIndex];
				const quote = linkLine.indexOf('"');
				const literalLength = linkLine.lastIndexOf('"') - quote + 1;
				assert.deepEqual(links.result.find((link) => link.target === legacy)?.range, {
					start: { line: linkLineIndex, character: quote + (version.startsWith("3.") ? 1 : 0) },
					end: {
						line: linkLineIndex,
						character: quote + literalLength - (version.startsWith("3.") ? 1 : 0),
					},
				});
				const godot3 = version.startsWith("3.");
				const resourceLiterals = [
					String.raw`"res://godot3_\u006cegacy.gd"`,
					'"""godot4_modern.gd"""',
					'r"godot4_modern.gd"',
					`${godot3 ? "@" : "^"}"godot4_modern.gd"`,
				];
				const linkSource = resourceLiterals.map((literal, index) => `const Resource${index} = ${literal}`);
				const linkDocument = { uri: new URL("resource_links.gd", modern).href };
				client.notify("textDocument/didOpen", {
					textDocument: { ...linkDocument, languageId: "gdscript", version: 1, text: linkSource.join("\n") },
				});
				const resourceLinks = await client.request<typeof links.result>("textDocument/documentLink", { textDocument: linkDocument });
				assert.deepEqual(resourceLinks.result, (godot3 ? [legacy, modern] : [legacy, modern, modern]).map((target, line) => {
					const end = linkSource[line].length - (godot3 ? 1 : 0);
					const decodedLength = line === 0 ? "res://godot3_legacy.gd".length : "godot4_modern.gd".length;
					return {
						target,
						range: {
							start: { line, character: godot3 ? end - decodedLength : end - resourceLiterals[line].length },
							end: { line, character: end },
						},
					};
				}));
				const multiLineSource = ['const Multi = """res://godot3_\\', 'legacy.gd"""', 'const Broken = """res://godot3_legacy', '.gd"""', "var after = 1"].join("\n");
				client.notify("textDocument/didChange", {
					textDocument: { uri: linkDocument.uri, version: 2 },
					contentChanges: [{ text: multiLineSource }],
				});
				const multiLineLinks = await client.request<typeof links.result>("textDocument/documentLink", { textDocument: linkDocument });
				assert.deepEqual(
					multiLineLinks.result,
					godot3
						? []
						: [
								{
									target: legacy,
									range: { start: { line: 0, character: 14 }, end: { line: 1, character: 12 } },
								},
							],
				);
				if (!godot3) {
					const continuedSymbols = await client.request<readonly SymbolResult[]>("textDocument/documentSymbol", {
						textDocument: linkDocument,
					});
					const after = continuedSymbols.result.find((symbol) => symbol.name === "after");
					assert.ok(after);
					assert.equal(after.selectionRange?.start.line, 4);
				}
				client.notify("textDocument/didChange", {
					textDocument: { uri: modern, version: -1 },
					contentChanges: [
						{
							range: { start: { line: 1, character: 11 }, end: { line: 1, character: 22 } },
							text: "OverlayActor",
						},
					],
				});
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "OverlayActor" }))
						.result.length,
					1,
				);
				const targetCharacter = source.split("\n")[2].indexOf("LegacyActor");
				client.notify("textDocument/didChange", {
					textDocument: { uri: modern, version: 0 },
					contentChanges: [
						{
							range: {
								start: { line: 2, character: targetCharacter },
								end: { line: 2, character: targetCharacter + 11 },
							},
							text: "OverlayActor",
						},
					],
				});
				const editedDefinition = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument: { uri: modern },
					position,
				});
				assert.equal(editedDefinition.result[0].uri, modern);
				const imported =
					'extends "res://godot3_legacy.gd"\nconst Actor = preload("godot3_legacy.gd")\nfunc check():\n\tvar instance := Actor.new()\n\tinstance.health = health\n\tinstance.get_health()\n';
				client.notify("textDocument/didChange", {
					textDocument: { uri: modern, version: 1 },
					contentChanges: [{ text: imported }],
				});
				for (const position of [
					{ line: 4, character: 11 },
					{ line: 4, character: 21 },
				]) {
					const memberDefinition = await client.request<readonly LocationResult[]>(
						"textDocument/definition",
						{ textDocument: { uri: modern }, position },
					);
					assert.equal(memberDefinition.result[0].uri, legacy);
				}
				const resourceDefinition = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument: { uri: modern },
					position: { line: 0, character: 20 },
				});
				assert.equal(resourceDefinition.result[0].uri, legacy);
				const inheritedSignature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument: { uri: modern },
					position: { line: 5, character: 21 },
				});
				assert.equal(inheritedSignature.result.signatures[0].label, "get_health()");
				const memberHover = await client.request<{
					readonly contents: { readonly value: string };
					readonly range: { readonly start: { readonly line: number; readonly character: number } };
				}>("textDocument/hover", { textDocument: { uri: modern }, position: { line: 5, character: 14 } });
				assert.equal(memberHover.result.contents.value, "get_health()");
				assert.deepEqual(memberHover.result.range.start, { line: 5, character: 10 });
				const members = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument: { uri: modern }, position: { line: 4, character: 10 } },
				);
				assert.ok(members.result.items.some((item) => item.label === "get_health"));
				assert.equal(members.result.items.filter((item) => item.label === "health").length, 1);
				client.notify("textDocument/didChange", {
					textDocument: { uri: modern, version: 2 },
					contentChanges: [{ text: source.replace("ModernActor", "OverlayActor") }],
				});
				client.notify("textDocument/didChange", {
					textDocument: { uri: modern, version: -2 },
					contentChanges: [{ text: "class_name StaleActor\n" }],
				});
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "StaleActor" })).result
						.length,
					0,
				);
				client.notify("workspace/didDeleteFiles", { files: [{ uri: modern }] });
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "OverlayActor" }))
						.result.length,
					1,
				);
				client.notify("textDocument/didClose", { textDocument: { uri: modern } });
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "ModernActor" })).result
						.length,
					1,
				);
				client.notify("workspace/didDeleteFiles", { files: [{ uri: modern }] });
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "ModernActor" })).result
						.length,
					0,
				);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: modern, type: 1 }] });
				assert.equal(
					(await client.request<readonly SymbolResult[]>("workspace/symbol", { query: "ModernActor" })).result
						.length,
					1,
				);
				client.notify("textDocument/didOpen", {
					textDocument: { uri: modern, languageId: "gdscript", version: 3, text: "var =\n" },
				});
				await client.request("textDocument/documentSymbol", { textDocument: { uri: modern } });
				const invalidDiagnostics = client.notifications
					.filter((message) => message.method === "textDocument/publishDiagnostics")
					.at(-1)?.params as DiagnosticResult;
				assert.equal(invalidDiagnostics.version, 3);
				assert.ok(
					invalidDiagnostics.diagnostics.some(
						(diagnostic) =>
							diagnostic.message.includes("Expected") &&
							diagnostic.source === "neo-godot-zig" &&
							diagnostic.severity === 1,
					),
				);
				client.notify("textDocument/didClose", { textDocument: { uri: modern } });
				assert.equal((await client.request("shutdown")).result, null);
				assert.equal(client.child.exitCode, null);
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} infers native receivers through scripts scenes and type annotations`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "autoload");
				const textDocument = { uri: pathToFileURL(path.join(root, "caller.gd")).href };
				const service = { uri: pathToFileURL(path.join(root, "service.gd")).href };
				const nativeClass = version.startsWith("3") ? "Spatial" : "Node3D";
				const absentClass = version.startsWith("3") ? "Node3D" : "Spatial";
				const text = `extends "res://service.gd"\nconst Service = preload("res://service.gd")\nfunc check(typed: ${nativeClass}, wrong: ${absentClass}):\n\tvar instance := Service.new()\n\tinstance.queue_free()\n\ttyped.get_parent()\n\tUI.show()\n\tUI.visible\n\tself.queue_free()\n\tqueue_free()\n\twrong.get_parent()\nfunc shadow(UI, Node):\n\tUI.show()\n\tNode.get_parent()\n`;
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text },
				});
				for (const position of [
					{ line: 4, character: 21 },
					{ line: 8, character: 17 },
					{ line: 9, character: 12 },
				]) {
					const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position,
					});
					assert.match(signature.result.signatures[0].label, /^queue_free\(/);
				}
				const typed = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument,
					position: { line: 5, character: 18 },
				});
				assert.match(typed.result.signatures[0].label, /^get_parent\(/);
				const scene = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument,
					position: { line: 6, character: 9 },
				});
				assert.match(scene.result.signatures[0].label, /^show\(/);
				const hover = await client.request<{ readonly contents: { readonly value: string } }>(
					"textDocument/hover",
					{ textDocument, position: { line: 7, character: 7 } },
				);
				assert.ok(hover.result.contents.value.length > 0);
				const completions = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 6, character: 4 } },
				);
				assert.ok(completions.result.items.some((item) => item.label === "visible"));
				assert.equal(completions.result.items.filter((item) => item.label === "show").length, 1);
				for (const position of [
					{ line: 10, character: 18 },
					{ line: 12, character: 9 },
					{ line: 13, character: 17 },
				]) {
					assert.equal(
						(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
						null,
					);
				}
				const prefixedDocument = { uri: pathToFileURL(path.join(root, "prefixed.gd")).href };
				const prefixedLines = [
					"extends Node",
					"func run():",
					version.startsWith("3") ? '\t(@"Node/Child").get_name_count()' : '\t(^"Node/Child").get_name_count()',
					version.startsWith("3") ? '\t@"Child".get_name_count()' : '\t&"name".length()',
					'\tr"raw".length()',
					version.startsWith("3") ? '\t^"Node".get_name_count()' : '\t@"Node".get_name_count()',
				];
				client.notify("textDocument/didOpen", {
					textDocument: {
						...prefixedDocument,
						languageId: "gdscript",
						version: 1,
						text: prefixedLines.join("\n"),
					},
				});
				for (const [line, expected] of [
					[2, /^get_name_count\(/],
					[3, version.startsWith("3") ? /^get_name_count\(/ : /^length\(/],
					[4, version.startsWith("3") ? null : /^length\(/],
					[5, null],
				] as const) {
					const signature = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
						textDocument: prefixedDocument,
						position: { line, character: prefixedLines[line].lastIndexOf("(") + 1 },
					});
					if (expected === null) assert.equal(signature.result, null);
					else assert.match(signature.result?.signatures[0].label ?? "", expected);
				}
				client.notify("textDocument/didClose", { textDocument: prefixedDocument });
				client.notify("workspace/didDeleteFiles", {
					files: [{ uri: pathToFileURL(path.join(root, "ui.tscn")).href }],
				});
				assert.equal(
					(await client.request("textDocument/hover", { textDocument, position: { line: 7, character: 7 } }))
						.result,
					null,
				);
				client.notify("workspace/didChangeWatchedFiles", {
					changes: [{ uri: pathToFileURL(path.join(root, "ui.tscn")).href, type: 1 }],
				});
				assert.notEqual(
					(await client.request("textDocument/hover", { textDocument, position: { line: 7, character: 7 } }))
						.result,
					null,
				);
				client.notify("textDocument/didOpen", {
					textDocument: { ...service, languageId: "gdscript", version: 1, text: "extends Resource\n" },
				});
				assert.equal(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 4, character: 21 },
						})
					).result,
					null,
				);
				client.notify("textDocument/didClose", { textDocument: service });
				assert.notEqual(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 4, character: 21 },
						})
					).result,
					null,
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 2 },
					contentChanges: [{ text: "func check():\n\tget_reference_count()\n" }],
				});
				const implicitBase = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
					textDocument,
					position: { line: 1, character: 21 },
				});
				if (version.startsWith("3")) assert.equal(implicitBase.result, null);
				if (version.startsWith("4"))
					assert.match(implicitBase.result?.signatures[0].label ?? "", /^get_reference_count\(/);
				const innerText =
					"extends Node\nclass Inner extends Node:\n\tfunc run():\n\t\tself.queue_free()\n\t\tqueue_free()\nclass Plain:\n\tfunc run():\n\t\tself.queue_free()\n";
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 3 },
					contentChanges: [{ text: innerText }],
				});
				const innerCompletions = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 3, character: 7 } },
				);
				assert.ok(innerCompletions.result.items.some((item) => item.label === "queue_free"));
				const innerHover = await client.request<{ readonly contents: { readonly value: string } }>("textDocument/hover", {
					textDocument,
					position: { line: 3, character: 10 },
				});
				assert.ok(innerHover.result.contents.value.length > 0);
				for (const position of [
					{ line: 3, character: 18 },
					{ line: 4, character: 13 },
				]) {
					const innerSignature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position,
					});
					assert.match(innerSignature.result.signatures[0].label, /^queue_free\(/);
				}
				assert.equal(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 7, character: 18 },
						})
					).result,
					null,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	for (const scene of ["main.tscn", `godot${version[0]}.scn`, `godot${version[0]}_compressed.scn`, `godot${version[0]}_bundled.scn`, `godot${version[0]}_bundled_compressed.scn`]) {
		test(
			`standalone Zig LSP ${version} scene semantics in ${scene}`,
			{ skip, timeout: 30_000 },
			async () => {
				assert.equal(availability.kind, "resolved");
				if (availability.kind !== "resolved") return;
				const client = startClient(availability.executable);
				try {
					const root = path.resolve(process.cwd(), "test_fixtures", "scene_semantics");
					const uri = (name: string) => pathToFileURL(path.join(root, name)).href;
					const textDocument = { uri: uri("caller.gd") };
					const lines = [
						"extends Control",
						"func inspect():",
						"\t$Child.scene_marker(1)",
						'\tget_node("../Inherited").scene_marker(2)',
						"\t$Branch/Inherited.scene_marker(3)",
						"\t$Embedded.embedded_marker(4)",
						"\t%Unique.scene_marker(5)",
						"\t$OnlyA.scene_marker(6)",
						"\t$ChZZ",
						'\tget_node("../")',
						'\t$"Named Widget".scene_marker(7)',
						"\t$",
						"func dynamic_node():",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "Runtime"',
						"\tadd_child(child)",
						"\t$Runtime.scene_marker(8)",
						"func dynamic_nested():",
						"\tvar parent = Control.new()",
						'\tparent.name = "RuntimeParent"',
						"\tadd_child(parent)",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "Nested"',
						"\tparent.add_child(child)",
						"\t$RuntimeParent/Nested.scene_marker(9)",
						"func uncertain(flag):",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "Maybe"',
						"\tif flag:",
						"\t\tadd_child(child)",
						"\t$Maybe.scene_marker(10)",
						"func unique_strings():",
						'\tget_node("%Unique").scene_marker(11)',
						'\t$"%Unique".scene_marker(12)',
						'\tget_node("%")',
						'\t$"../Inherited".scene_marker(13)',
						'\tget_node("Maybe").',
						"func dynamic_helper():",
						"\tattach_runtime()",
						"\t$FromHelper.scene_marker(14)",
						"func attach_runtime():",
						"\tattach_child()",
						"func attach_child():",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "FromHelper"',
						"\tself.add_child(child)",
						"func recursive_caller():",
						"\trecursive_helper()",
						"\t$FromHelper.scene_marker(15)",
						"func recursive_helper():",
						"\tattach_child()",
						"\trecursive_helper()",
						"func from_factory():",
						"\tvar child",
						"\tchild = self.make_child()",
						'\tchild.name = "FactoryChild"',
						"\tadd_child(child)",
						"\t$FactoryChild.scene_marker(16)",
						"func make_child() -> Label:",
						"\treturn make_leaf()",
						"func make_leaf():",
						'\treturn preload("res://widget.gd").new()',
						"func from_uncertain_factory():",
						"\tvar child = make_uncertain()",
						'\tchild.name = "FactoryChild"',
						"\tadd_child(child)",
						"\t$FactoryChild.scene_marker(17)",
						"func from_passthrough_factory():",
						'\tvar child = wrap(preload("res://widget.gd").new())',
						'\tchild.name = "PassedChild"',
						"\tadd_child(child)",
						"\t$PassedChild.scene_marker(33)",
						"func from_typed_factory():",
						'\tvar child = typed_wrap(preload("res://widget.gd").new())',
						'\tchild.name = "TypedChild"',
						"\tadd_child(child)",
						"\t$TypedChild.scene_marker(34)",
						"func wrap(node):",
						"\treturn forward(node)",
						"func forward(node: Node) -> Node:",
						"\treturn node",
						"func typed_wrap(node: Node) -> Node:",
						"\treturn node",
						"func from_default_factory():",
						'\tvar child = defaulted(preload("res://widget.gd").new())',
						'\tchild.name = "DefaultChild"',
						"\tadd_child(child)",
						"\t$DefaultChild.scene_marker(35)",
						"func defaulted(node: Node = null) -> Node:",
						"\treturn node",
						"func from_non_null_default_factory():",
						'\tvar child = non_null_default(preload("res://widget.gd").new())',
						'\tchild.name = "NonNullDefaultChild"',
						"\tadd_child(child)",
						"\t$NonNullDefaultChild.scene_marker(37)",
						"func non_null_default(node: Node = preload(\"res://widget.gd\").new()) -> Node:",
						"\treturn node",
						"func from_side_effect_factory():",
						'\tvar child = touched(preload("res://widget.gd").new())',
						'\tchild.name = "TouchedChild"',
						"\tadd_child(child)",
						"\t$TouchedChild.scene_marker(36)",
						"func touched(node):",
						"\tnode.queue_free()",
						"\treturn node",
						"func make_uncertain():",
						"\tcall_deferred(\"attach_child\")",
						'\treturn preload("res://widget.gd").new()',
						"func branch_local(flag: bool):",
						"\tif flag:",
						"\t\tif true:",
						'\t\t\tvar child: Label = preload("res://widget.gd").new()',
						'\t\t\tchild.set_name("BranchChild")',
						"\t\t\tadd_child(child)",
						"\t\t\t$BranchChild.scene_marker(18)",
						"\t\t$BranchChild.scene_marker(19)",
						"\t$BranchChild.scene_marker(20)",
						"func incompatible_annotation():",
						'\tvar child: Button = preload("res://widget.gd").new()',
						'\tchild.set_name("InvalidChild")',
						"\tadd_child(child)",
						"\t$InvalidChild.scene_marker(21)",
						"func local_aliases():",
						"\tvar parent = Control.new()",
						"\tvar parent_alias := parent",
						'\tparent_alias.name = "AliasParent"',
						"\tadd_child(parent)",
						'\tvar child = preload("res://widget.gd").new()',
						"\tvar child_alias = child",
						"\tvar second_alias := child_alias",
						'\tsecond_alias.set_name("AliasLeaf")',
						"\tparent_alias.add_child(child_alias)",
						"\t$AliasParent/AliasLeaf.scene_marker(22)",
						"func stale_alias():",
						'\tvar child = preload("res://widget.gd").new()',
						"\tvar alias := child",
						'\talias.name = "Stale"',
						"\tadd_child(child)",
						"\talias.queue_free()",
						"\t$Stale.scene_marker(23)",
						"@onready var ready_parent = $Child",
						"@onready var unique_parent = %Unique",
						'@onready var inherited_parent = $"../Inherited"',
						"@onready var shadow = $Child",
						"@onready var rebound = $OnlyA",
						"func member_path_alias():",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "ReadyChild"',
						"\tready_parent.add_child(child)",
						"\t$Child/ReadyChild.scene_marker(24)",
						"func member_unique_alias():",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "UniqueChild"',
						"\tunique_parent.add_child(child)",
						"\t%Unique/UniqueChild.scene_marker(25)",
						"func member_relative_alias():",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "InheritedChild"',
						"\tinherited_parent.add_child(child)",
						'\t$"../Inherited/InheritedChild".scene_marker(26)',
						"func member_shadowed():",
                    '\tvar shadow = preload("res://widget.gd").new()',
						'\tshadow.name = "LocalShadow"',
						"\tadd_child(shadow)",
						"\t$LocalShadow.scene_marker(27)",
						"func member_rebound():",
						"\trebound = $Child",
						'\tvar child = preload("res://widget.gd").new()',
						'\tchild.name = "ReboundChild"',
						"\trebound.add_child(child)",
						"\t$Child/ReboundChild.scene_marker(28)",
						"\t$OnlyA/ReboundChild.scene_marker(29)",
						"func instantiated_scene():",
						`\tvar child = preload("res://runtime_scene.tscn").${version.startsWith("4") ? "instantiate" : "instance"}()`,
						'\tchild.name = "FromScene"',
						"\tadd_child(child)",
						"\t$FromScene.scene_marker(30)",
						"func loaded_scene():",
						`\tvar child = load("res://runtime_scene.tscn").${version.startsWith("4") ? "instantiate" : "instance"}()`,
						'\tchild.name = "FromLoad"',
						"\tadd_child(child)",
						"\t$FromLoad.scene_marker(31)",
						"func instantiated_expression():",
						`\tvar node = preload("res://runtime_scene.tscn").${version.startsWith("4") ? "instantiate" : "instance"}()`,
						"\tnode.scene_marker(32)",
					];
					await client.request("initialize", {
						rootUri: pathToFileURL(root).href, capabilities: {},
						initializationOptions: { godotVersion: version },
					});
					client.notify("initialized");
					for (const other of [
						"main.tscn",
						"godot3.scn",
						"godot3_compressed.scn",
						"godot3_bundled.scn",
						"godot3_bundled_compressed.scn",
						"godot4.scn",
						"godot4_compressed.scn",
						"godot4_bundled.scn",
						"godot4_bundled_compressed.scn",
					]) {
						if (other !== scene) client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri(other), type: 3 }] });
					}
					client.notify("textDocument/didOpen", {
						textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
					});
					const definition = async (line: number, member = "scene_marker") => {
						const response = await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument, position: { line, character: lines[line].indexOf(member) + 2 },
						});
						assert.equal(response.error, undefined);
						return response.result.map((location) => location.uri);
					};
					for (const line of [2, 3, 4, 10, 16, 24, 32, 33, 35, 39, 57]) assert.deepEqual(await definition(line), [uri("widget.gd")], `${scene}:${line}`);
					for (const marker of ["\t$PassedChild.scene_marker(33)", "\t$TypedChild.scene_marker(34)", "\t$DefaultChild.scene_marker(35)"]) {
						assert.deepEqual(await definition(lines.indexOf(marker)), [uri("widget.gd")], marker);
					}
					assert.deepEqual(await definition(lines.indexOf("\t$TouchedChild.scene_marker(36)")), []);
					assert.deepEqual(await definition(lines.indexOf("\t$NonNullDefaultChild.scene_marker(37)")), [uri("widget.gd")]);
					assert.deepEqual(await definition(6), version.startsWith("4") ? [uri("widget.gd")] : []);
					for (const line of [7, 30, 48, 66]) assert.deepEqual(await definition(line), []);
					const branchLookup = lines.indexOf("\t\t\t$BranchChild.scene_marker(18)");
					assert.deepEqual(await definition(branchLookup), [uri("widget.gd")]);
					const aliasLookup = lines.indexOf("\t$AliasParent/AliasLeaf.scene_marker(22)");
					assert.deepEqual(await definition(aliasLookup), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t$Stale.scene_marker(23)")), []);
					assert.deepEqual(await definition(lines.indexOf("\t$Child/ReadyChild.scene_marker(24)")), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t%Unique/UniqueChild.scene_marker(25)")), version.startsWith("4") ? [uri("widget.gd")] : []);
					assert.deepEqual(await definition(lines.indexOf('\t$"../Inherited/InheritedChild".scene_marker(26)')), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t$LocalShadow.scene_marker(27)")), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t$Child/ReboundChild.scene_marker(28)")), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t$OnlyA/ReboundChild.scene_marker(29)")), []);
					const instantiated = lines.indexOf("\t$FromScene.scene_marker(30)");
					assert.deepEqual(await definition(instantiated), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\t$FromLoad.scene_marker(31)")), [uri("widget.gd")]);
					assert.deepEqual(await definition(lines.indexOf("\tnode.scene_marker(32)")), [uri("widget.gd")]);
					for (const statement of ["\t\t$BranchChild.scene_marker(19)", "\t$BranchChild.scene_marker(20)", "\t$InvalidChild.scene_marker(21)"]) {
						assert.deepEqual(await definition(lines.indexOf(statement)), [], statement);
					}
					const embedded = await definition(5, "embedded_marker");
					assert.equal(embedded.length, 1);
					assert.ok(embedded[0].startsWith(`${uri(scene)}#`), embedded[0]);
					const complete = async (line: number, character: number) => {
						const response = await client.request<CompletionResult>("textDocument/completion", { textDocument, position: { line, character } });
						assert.equal(response.error, undefined);
						return response.result.items;
					};
					assert.ok((await complete(instantiated, lines[instantiated].indexOf(".") + 1)).some((item) => item.label === "scene_marker"));
					const middle = await complete(8, 4);
					assert.deepEqual(middle.map((item) => item.label), ["Child"]);
					assert.deepEqual(middle[0].textEdit, { range: { start: { line: 8, character: 2 }, end: { line: 8, character: 6 } }, newText: "Child" });
					const parentPaths = await complete(9, lines[9].indexOf('../') + 3);
					assert.ok(parentPaths.some((item) => item.label === "../Inherited"));
					const empty = await complete(11, 2);
					assert.ok(empty.some((item) => item.label === "Named Widget" && item.textEdit?.newText === '"Named Widget"'));
					assert.equal(empty.some((item) => item.label === "OnlyA"), false);
					assert.ok(empty.some((item) => item.label === "%Unique" && item.textEdit?.newText === '"%Unique"'));
					const dynamic = await complete(16, lines[16].indexOf(".") + 1);
					assert.ok(dynamic.some((item) => item.label === "scene_marker"));
					assert.ok(dynamic.some((item) => item.label === "text"));
					assert.ok((await complete(16, 5)).some((item) => item.label === "Runtime"));
					assert.ok((await complete(57, 5)).some((item) => item.label === "FactoryChild"));
					assert.ok((await complete(aliasLookup, lines[aliasLookup].indexOf(".") + 1)).some((item) => item.label === "scene_marker"));
					assert.ok((await complete(aliasLookup, lines[aliasLookup].indexOf("/AliasLeaf") + 4)).some((item) => item.label === "AliasParent/AliasLeaf"));
					assert.ok((await complete(branchLookup, 8)).some((item) => item.label === "BranchChild"));
					assert.ok((await complete(branchLookup, lines[branchLookup].indexOf(".") + 1)).some((item) => item.label === "scene_marker"));
					const uncertainDynamic = await complete(36, lines[36].length);
					assert.ok(uncertainDynamic.some((item) => item.label === "get_tree"));
					assert.ok(uncertainDynamic.some((item) => item.label === "queue_free"));
					assert.equal(uncertainDynamic.some((item) => item.label === "scene_marker" || item.label === "text"), false);
					const conditionalDynamic = await complete(30, lines[30].indexOf(".") + 1);
					assert.ok(conditionalDynamic.some((item) => item.label === "queue_free"));
					assert.equal(conditionalDynamic.some((item) => item.label === "scene_marker" || item.label === "text"), false);
					assert.deepEqual((await complete(34, lines[34].indexOf("%") + 1)).map((item) => item.label), ["%Unique"]);
					client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri(scene), type: 3 }] });
					assert.deepEqual(await definition(2), []);
					assert.deepEqual(await definition(5, "embedded_marker"), []);
					client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri(scene), type: 1 }] });
					assert.deepEqual(await definition(2), [uri("widget.gd")]);
					assert.equal((await definition(5, "embedded_marker")).length, 1);
					await client.request("shutdown");
					client.notify("exit");
					assert.equal(await client.exited, 0);
				} finally {
					if (client.child.exitCode === null) client.child.kill();
					await client.exited;
				}
			},
		);
	}

	test(
		`standalone Zig LSP ${version} resolves members on scene node paths and refreshes watched scenes`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "scene_paths");
				const uri = (name: string) => pathToFileURL(path.join(root, name)).href;
				const textDocument = { uri: uri("caller.gd") };
				const prefix = version.startsWith("3.") ? "@" : "^";
				const lines = [
					"extends Control",
					"func check():",
					"\t$Panel/Widget.scene_marker(1)",
					'\t$"Named Widget".scene_marker(2)',
					`\tself.get_node_or_null(${prefix}"Panel/Widget").scene_marker(3)`,
					"\t$Panel/Widget.text",
					"\t$Missing.scene_marker(4)",
					"var Panel: int",
					"var Widget: int",
					"func from_autoload(WidgetService):",
					'\tget_node("/root/WidgetService").scene_marker(5)',
					'\t$"/root/WidgetService".scene_marker(6)',
				];
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				const definition = async (line: number) => {
					const response = await client.request<readonly LocationResult[]>("textDocument/definition", {
						textDocument, position: { line, character: lines[line].indexOf("scene_marker") + 2 },
					});
					assert.equal(response.error, undefined);
					return response.result.map((location) => location.uri);
				};
				for (const line of [2, 3, 4, 10, 11]) assert.deepEqual(await definition(line), [uri("widget.gd")]);
				assert.deepEqual(await definition(6), []);
				for (const segment of ["Panel", "Widget"]) {
					const position = { line: 2, character: lines[2].indexOf(segment) + 1 };
					const target = await client.request<readonly LocationResult[]>("textDocument/definition", {
						textDocument, position,
					});
					assert.deepEqual(target.result, []);
					assert.equal((await client.request("textDocument/prepareRename", { textDocument, position })).result, null);
				}
				const completion = await client.request<CompletionResult>("textDocument/completion", {
					textDocument, position: { line: 2, character: lines[2].indexOf(".") + 1 },
				});
				const labels = completion.result.items.map((item) => item.label);
				assert.ok(labels.includes("scene_marker") && labels.includes("text"));
				const hover = await client.request<{ readonly contents: { readonly value: string } }>("textDocument/hover", {
					textDocument, position: { line: 5, character: lines[5].indexOf("text") + 2 },
				});
				assert.match(hover.result.contents.value, /\btext\b/);
				const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument, position: { line: 4, character: lines[4].lastIndexOf("(") + 1 },
				});
				assert.match(signature.result.signatures[0].label, /scene_marker\(amount: int\)/);
				const references = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument, position: { line: 2, character: lines[2].indexOf("scene_marker") + 2 },
					context: { includeDeclaration: true },
				});
				assert.equal(references.result.filter((entry) => entry.uri === textDocument.uri).length, 5);
				assert.equal(references.result.filter((entry) => entry.uri === uri("widget.gd")).length, 1);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("main.tscn"), type: 3 }] });
				assert.deepEqual(await definition(2), []);
				assert.deepEqual(await definition(10), [uri("widget.gd")]);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("main.tscn"), type: 1 }] });
				assert.deepEqual(await definition(2), [uri("widget.gd")]);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uri("project.godot"), type: 3 }] });
				assert.deepEqual(await definition(10), []);
				assert.deepEqual(await definition(2), [uri("widget.gd")]);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves native method returns and property chains`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const textDocument = {
					uri: pathToFileURL(path.resolve(process.cwd(), "test_fixtures", "autoload", "caller.gd")).href,
				};
				const property = version.startsWith("3") ? "rect_position" : "position";
				const absent = version.startsWith("3") ? "position" : "rect_position";
				const lines = [
					"extends Node",
					"func check(control: Control):",
					"\tget_tree().root.get_parent()",
					"\tvar root := (get_tree()).root",
					"\troot.get_parent()",
					`\tcontrol.${property}.length()`,
					`\tcontrol.${absent}.length()`,
					'\tget_node(nested([1], {"path": "("})).get_parent().get_tree()',
					"\t(get_tree() if condition else unknown).root.get_parent()",
					"\tget_tree().root().get_parent()",
				];
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const line of [2, 4, 5, 7]) {
					const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.match(
						signature.result.signatures[0].label,
						line === 5 ? /^length\(/ : line === 7 ? /^get_tree\(/ : /^get_parent\(/,
					);
				}
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 2, character: lines[2].lastIndexOf(".") + 1 } },
				);
				assert.ok(completion.result.items.some((item) => item.label === "get_parent"));
				assert.equal(
					completion.result.items.some((item) => item.label === "popup"),
					version.startsWith("4"),
				);
				const hover = await client.request<{ readonly contents: { readonly value: string } }>(
					"textDocument/hover",
					{ textDocument, position: { line: 5, character: lines[5].indexOf("length") + 2 } },
				);
				assert.ok(hover.result.contents.value.length > 0);
				for (const line of [6, 8, 9]) {
					assert.equal(
						(
							await client.request("textDocument/signatureHelp", {
								textDocument,
								position: { line, character: lines[line].lastIndexOf("(") + 1 },
							})
						).result,
						null,
					);
				}
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 2 },
					contentChanges: [{ text: `${lines.join("\n")}\nfunc get_tree():\n\treturn null\n` }],
				});
				assert.equal(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 2, character: lines[2].lastIndexOf("(") + 1 },
						})
					).result,
					null,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves conditional and scalar expression results`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const textDocument = { uri: "file:///expression-results.gd" };
				const lines = [
					"func make(flag):",
					"    return Control.new() if flag else Control.new()",
					"func run(flag):",
					"    (Control.new() if flag else Control.new()).show()",
					"    var choice := Control.new() if flag else Control.new()",
					"    choice.show()",
					"    ('hello' + ' world').length()",
					"    ('value %s' % 1).length()",
					"    make(flag).show()",
					"    (Control.new() if flag else Node.new()).show()",
					"    (1 + 'text').length()",
					"    (Vector2() * 4e-5).length()",
					"    (Vector2() * .5).length()",
					"    (Vector2() * 10.).length()",
					"    (Vector2() * 4E+5).length()",
					version.startsWith("3.")
						? "    var packed := PoolVector2Array() + PoolVector2Array()"
						: "    var packed := PackedVector2Array() + PackedVector2Array()",
					"    packed.size()",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const line of [3, 5, 6, 7, 8, 16]) {
					const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.match(
						signature.result.signatures[0].label,
						line === 6 || line === 7 ? /^length\(/ : line === 16 ? /^size\(/ : /^show\(/,
					);
				}
				for (const line of [9, 10]) {
					assert.equal(
						(
							await client.request("textDocument/signatureHelp", {
								textDocument,
								position: { line, character: lines[line].lastIndexOf("(") + 1 },
							})
						).result,
						null,
					);
				}
				for (const line of [11, 12, 13, 14]) {
					const signature = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					if (line === 13 && version.startsWith("3.")) assert.equal(signature.result, null);
					else assert.match(signature.result?.signatures[0].label ?? "", /^length\(/);
				}
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{
						textDocument,
						position: { line: 3, character: lines[3].lastIndexOf(".") + 1 },
					},
				);
				assert.ok(completion.result.items.some((item) => item.label === "visible"));
				client.notify("textDocument/didChange", {
					textDocument: { ...textDocument, version: 2 },
					contentChanges: [
						{
							text: lines
								.join("\n")
								.replace(
									"return Control.new() if flag else Control.new()",
									"return Control.new() if flag else Node.new()",
								),
						},
					],
				});
				assert.equal(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 8, character: lines[8].lastIndexOf("(") + 1 },
						})
					).result,
					null,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves compound operators across files and invalidates edits`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const godot3 = version.startsWith("3.");
				const factory = { uri: "file:///math-factory.gd" };
				const textDocument = { uri: "file:///math-caller.gd" };
				const cases = [
					{ expression: "factory.make()", method: "length", resolved: true },
					{ expression: "alias", method: "length", resolved: true },
					{ expression: "(Vector2(1, 2) * Transform2D())", method: "length", resolved: !godot3 },
					{ expression: "(Vector2i(1, 2) * 0.5)", method: "length", resolved: !godot3 },
					{ expression: "(+Color())", method: "inverted", resolved: !godot3 },
					{ expression: "(-Color())", method: "inverted", resolved: true },
					{ expression: "(Transform2D() + Transform2D())", method: "inverse", resolved: false },
					{ expression: "(-Transform2D())", method: "inverse", resolved: false },
					{ expression: "(Quat() * 2)", method: "length", resolved: false },
					{ expression: "(Quat() * 2.0)", method: "length", resolved: godot3 },
					{ expression: "(Quaternion() * 2)", method: "length", resolved: !godot3 },
					{ expression: "(Quaternion() / Quaternion())", method: "length", resolved: false },
				];
				const lines = [
					"func run(factory: MathFactory):",
					"    var alias := factory.make()",
					...cases.map(({ expression, method }) => `    ${expression}.${method}()`),
				];
				const factoryText = "class_name MathFactory\nfunc make():\n    return Transform2D() * Vector2(1, 2)\n";
				client.notify("textDocument/didOpen", {
					textDocument: { ...factory, languageId: "gdscript", version: 1, text: factoryText },
				});
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const [index, item] of cases.entries()) {
					const line = index + 2;
					const signature = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					if (item.resolved) {
						assert.ok(signature.result?.signatures[0].label.startsWith(`${item.method}(`), item.expression);
					} else {
						assert.equal(signature.result, null, item.expression);
					}
				}
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 2, character: lines[2].lastIndexOf(".") + 1 } },
				);
				assert.ok(completion.result.items.some((item) => item.label === "normalized"));
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 2 },
					contentChanges: [
						{ text: factoryText.replace("Transform2D() * Vector2(1, 2)", "Transform2D() + Transform2D()") },
					],
				});
				for (const line of [2, 3]) {
					assert.equal(
						(
							await client.request("textDocument/signatureHelp", {
								textDocument,
								position: { line, character: lines[line].lastIndexOf("(") + 1 },
							})
						).result,
						null,
					);
				}
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} infers only covered reachable script returns`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const factory = { uri: "file:///return-factory.gd" };
				const textDocument = { uri: "file:///return-caller.gd" };
				const factoryText = [
					"class_name Factory",
					"func partial(flag):",
					"    if flag:",
					"        return Control.new()",
					"func exhaustive(flag):",
					"    if flag:",
					"        return Control.new()",
					"    else:",
					"        return Control.new()",
					"func dead():",
					"    return Control.new()",
					"    return Resource.new()",
					"func loop_only(items):",
					"    for item in items:",
					"        return Control.new()",
					"func many(flag):",
					...Array.from({ length: 160 }, () => "    if flag:\n        return Control.new()"),
					"    return Control.new()",
					"func late_mixed(flag):",
					...Array.from({ length: 160 }, () => "    if flag:\n        return Control.new()"),
					"    return Resource.new()",
					"func many_partial(flag):",
					...Array.from({ length: 160 }, () => "    if flag:\n        return Control.new()"),
				].join("\n");
				client.notify("textDocument/didOpen", {
					textDocument: { ...factory, languageId: "gdscript", version: 1, text: factoryText },
				});
				const lines = [
					"func run(factory: Factory):",
					"    factory.partial(true).show()",
					"    factory.exhaustive(true).show()",
					"    factory.dead().show()",
					"    factory.loop_only([]).show()",
					"    factory.many(true).show()",
					"    factory.late_mixed(true).show()",
					"    factory.many_partial(true).show()",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const line of [1, 4, 6, 7]) {
					const result = await client.request("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.equal(result.result, null);
				}
				for (const line of [2, 3, 5]) {
					const result = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.match(result.result.signatures[0].label, /^show\(/);
				}
				const position = { line: 2, character: lines[2].lastIndexOf("(") + 1 };
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 2 },
					contentChanges: [
						{
							text: "class_name Factory\nfunc exhaustive(flag):\n    if flag:\n        return Control.new()\n",
						},
					],
				});
				assert.equal(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 3 },
					contentChanges: [{ text: factoryText }],
				});
				assert.notEqual(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} infers match returns and clears coverage diagnostics after edits`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				await client.request("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const factory = { uri: "file:///match-factory.gd" };
				const textDocument = { uri: "file:///match-caller.gd" };
				const factoryText = [
					"class_name MatchFactory",
					"func exhaustive(value):",
					"    match value:",
					"        1, 2:",
					"            return Control.new()",
					"        _:",
					"            return Control.new()",
					"func partial(value):",
					"    match value:",
					"        1:",
					"            return Control.new()",
					"func mixed(value):",
					"    match value:",
					"        1:",
					"            return Control.new()",
					"        _:",
					"            return Node.new()",
					"func binding(value):",
					"    match value:",
					"        var Control:",
					"            return Control.new()",
					"func typed(value) -> Control:",
					"    match value:",
					"        1:",
					"            return Control.new()",
				].join("\n");
				client.notify("textDocument/didOpen", {
					textDocument: { ...factory, languageId: "gdscript", version: 1, text: factoryText },
				});
				const lines = [
					"func run(factory: MatchFactory):",
					"    factory.exhaustive(1).show()",
					"    factory.partial(1).show()",
					"    factory.mixed(1).show()",
					"    factory.binding(1).show()",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				const position = { line: 1, character: lines[1].lastIndexOf("(") + 1 };
				const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument,
					position,
				});
				assert.match(signature.result.signatures[0].label, /^show\(/);
				for (const line of [2, 3, 4]) {
					const query = { textDocument, position: { line, character: lines[line].lastIndexOf("(") + 1 } };
					assert.equal((await client.request("textDocument/signatureHelp", query)).result, null);
				}
				const factoryDiagnostics = () =>
					client.notifications
						.filter((message) => message.method === "textDocument/publishDiagnostics")
						.map((message) => message.params as DiagnosticResult)
						.filter((notification) => notification.uri === factory.uri)
						.at(-1);
				assert.deepEqual(
					factoryDiagnostics()?.diagnostics.map((diagnostic) => diagnostic.code),
					[`${version.startsWith("3.") ? "godot3" : "godot4"}/missing-return`],
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 2 },
					contentChanges: [
						{
							text: factoryText
								.replaceAll("        _:", "        3:")
								.replace("func typed(value) -> Control:", "func typed(value):"),
						},
					],
				});
				assert.equal(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				assert.deepEqual(factoryDiagnostics()?.diagnostics, []);
				assert.equal(factoryDiagnostics()?.version, 2);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves script return annotations across files and buffer edits`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "autoload");
				const textDocument = { uri: pathToFileURL(path.join(root, "caller.gd")).href };
				const factory = { uri: pathToFileURL(path.join(root, "factory.gd")).href };
				const target = { uri: pathToFileURL(path.join(root, "result.gd")).href };
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const targetSource =
					"extends Control\nvar health: int\nfunc get_health(amount: int = 1) -> int:\n\treturn amount\n";
				client.notify("textDocument/didOpen", {
					textDocument: { ...target, languageId: "gdscript", version: 1, text: targetSource },
				});
				client.notify("textDocument/didOpen", {
					textDocument: {
						...factory,
						languageId: "gdscript",
						version: 1,
						text: 'class_name Factory\nextends Node\nconst Result = preload("res://result.gd")\nvar child: Result\nfunc make() -> Result:\n\treturn null\nfunc inferred():\n\treturn Result.new()\nfunc consistent(flag):\n\tif flag:\n\t\treturn Result.new()\n\treturn Result.new()\nfunc mixed(flag):\n\tif flag:\n\t\treturn Result.new()\n\treturn Node.new()\n',
					},
				});
				const lines = [
					"extends Factory",
					"func run(typed: Factory):",
					"\tmake().show()",
					"\tself.make().show()",
					"\ttyped.child.show()",
					"\tvar result := typed.make()",
					"\tresult.show()",
					"\ttyped.make().health",
					"\ttyped.make().get_health(1)",
					"\ttyped.inferred().show()",
					"\ttyped.consistent(true).show()",
					"\ttyped.inferred().health",
					"\ttyped.mixed(true).show()",
					"func shadow(make):",
					"\tmake().show()",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const line of [2, 3, 4, 6, 9, 10]) {
					const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.match(signature.result.signatures[0].label, /^show\(/);
				}
				assert.equal(
					(
						await client.request("textDocument/signatureHelp", {
							textDocument,
							position: { line: 12, character: lines[12].lastIndexOf("(") + 1 },
						})
					).result,
					null,
				);
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 2, character: lines[2].lastIndexOf(".") + 1 } },
				);
				assert.ok(completion.result.items.some((item) => item.label === "visible"));
				assert.ok(completion.result.items.some((item) => item.label === "health"));
				const memberPosition = { line: 7, character: lines[7].indexOf("health") + 2 };
				const definition = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: memberPosition,
				});
				assert.equal(definition.result[0].uri, target.uri);
				const references = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument,
					position: memberPosition,
					context: { includeDeclaration: true },
				});
				assert.deepEqual(
					references.result.map((location) => location.uri).sort(),
					[textDocument.uri, textDocument.uri, target.uri].sort(),
				);
				const rename = await client.request<RenameResult>("textDocument/rename", {
					textDocument,
					position: memberPosition,
					newName: "energy",
				});
				assert.deepEqual(Object.keys(rename.result.changes).sort(), [textDocument.uri, target.uri].sort());
				assert.ok(
					Object.values(rename.result.changes)
						.flat()
						.every((edit) => edit.newText === "energy"),
				);
				const scriptSignature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument,
					position: { line: 8, character: lines[8].lastIndexOf("(") + 1 },
				});
				assert.match(scriptSignature.result.signatures[0].label, /^get_health\(amount: int = 1\)/);
				const inferredMember = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: { line: 11, character: lines[11].indexOf("health") + 2 },
				});
				assert.deepEqual(
					inferredMember.result.map((location) => location.uri),
					[target.uri],
				);
				const shadowPosition = { line: 14, character: lines[14].lastIndexOf("(") + 1 };
				assert.equal(
					(await client.request("textDocument/signatureHelp", { textDocument, position: shadowPosition }))
						.result,
					null,
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...target, version: 2 },
					contentChanges: [{ text: "extends Resource\n" }],
				});
				const position = { line: 2, character: lines[2].lastIndexOf("(") + 1 };
				assert.equal(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...target, version: 3 },
					contentChanges: [{ text: targetSource }],
				});
				assert.notEqual(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				client.notify("textDocument/didClose", { textDocument: target });
				assert.equal(
					(await client.request("textDocument/signatureHelp", { textDocument, position })).result,
					null,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} propagates casts builtin constructors and utility results`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "autoload");
				const textDocument = { uri: pathToFileURL(path.join(root, "caller.gd")).href };
				const target = { uri: pathToFileURL(path.join(root, "result.gd")).href };
				const targetSource =
					"extends Control\nvar health: int\nfunc get_health(amount: int) -> int:\n\treturn amount\n";
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				client.notify("textDocument/didOpen", {
					textDocument: { ...target, languageId: "gdscript", version: 1, text: targetSource },
				});
				const lines = [
					"extends Node",
					'const Alias = preload("res://result.gd")',
					"const TypeAlias = Alias",
					"func run(value):",
					"\t(value as Alias).health",
					"\tvar converted := value as TypeAlias",
					"\tconverted.health",
					"\t(value as Alias).get_health(1)",
					"\t(value as Control).show()",
					"\tVector2(1, 2).length()",
					"\tstr(value).length()",
					'\t"😀".length()',
					"\tvar vector := Vector2(1, 2)",
					"\tvector.length()",
					'\tStringName("name").length()',
					"\tPoolVector2Array().size()",
					"\tPackedVector2Array().size()",
					"func shadow(Alias, Vector2, str):",
					"\t(value as Alias).health",
					"\tVector2(1, 2).length()",
					"\tstr(1).length()",
					"func containers():",
					'\t"a,b".split(",")[0].length()',
					"\tPoolVector2Array()[0].length()",
					"\tPackedVector2Array()[0].length()",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				for (const line of [7, 8, 9, 10, 11, 13, 22]) {
					const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					assert.match(
						signature.result.signatures[0].label,
						line === 7 ? /^get_health\(amount: int\)/ : line === 8 ? /^show\(/ : /^length\(/,
					);
				}
				const modern = version.startsWith("4.");
				for (const [line, supported, label] of [
					[14, modern, "length"],
					[15, !modern, "size"],
					[16, modern, "size"],
					[19, false, "length"],
					[20, false, "length"],
					[23, !modern, "length"],
					[24, modern, "length"],
				] as const) {
					const signature = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					if (supported) assert.ok(signature.result?.signatures[0].label.startsWith(`${label}(`));
					else assert.equal(signature.result, null);
				}
				for (const line of [4, 6]) {
					const position = { line, character: lines[line].indexOf("health") + 2 };
					const definition = await client.request<readonly LocationResult[]>("textDocument/definition", {
						textDocument,
						position,
					});
					assert.deepEqual(
						definition.result.map((location) => location.uri),
						[target.uri],
					);
				}
				const position = { line: 4, character: lines[4].indexOf("health") + 2 };
				const references = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument,
					position,
					context: { includeDeclaration: true },
				});
				assert.deepEqual(
					references.result.map((location) => location.uri).sort(),
					[target.uri, textDocument.uri, textDocument.uri].sort(),
				);
				const renamed = await client.request<RenameResult>("textDocument/rename", {
					textDocument,
					position,
					newName: "energy",
				});
				assert.equal(renamed.result.changes[textDocument.uri].length, 2);
				assert.equal(renamed.result.changes[target.uri].length, 1);
				const hover = await client.request<{ readonly contents: { readonly value: string } }>(
					"textDocument/hover",
					{ textDocument, position },
				);
				assert.equal(hover.result.contents.value, "int");
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 4, character: lines[4].lastIndexOf(".") + 1 } },
				);
				assert.ok(completion.result.items.some((item) => item.label === "health"));
				assert.ok(completion.result.items.some((item) => item.label === "visible"));
				const shadow = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: { line: 18, character: lines[18].indexOf("health") + 2 },
				});
				assert.deepEqual(shadow.result, []);
				client.notify("textDocument/didChange", {
					textDocument: { ...target, version: 2 },
					contentChanges: [{ text: "extends Resource\n" }],
				});
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result,
					[],
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...target, version: 3 },
					contentChanges: [{ text: targetSource }],
				});
				assert.equal(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result.length,
					1,
				);
				client.notify("textDocument/didClose", { textDocument: target });
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result,
					[],
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} distinguishes typed container elements across workspace queries`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "autoload");
				const textDocument = { uri: pathToFileURL(path.join(root, "caller.gd")).href };
				const factory = { uri: pathToFileURL(path.join(root, "factory.gd")).href };
				const target = { uri: pathToFileURL(path.join(root, "result.gd")).href };
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				client.notify("textDocument/didOpen", {
					textDocument: {
						...target,
						languageId: "gdscript",
						version: 1,
						text: "extends Control\nvar health: int\nfunc get_health(amount: int) -> int:\n\treturn amount\n",
					},
				});
				const factorySource =
					'class_name Factory\nextends Node\nconst Result = preload("res://result.gd")\nfunc many() -> Array[Result]:\n\treturn []\nfunc named() -> Dictionary[String, Result]:\n\treturn {}\n';
				client.notify("textDocument/didOpen", {
					textDocument: { ...factory, languageId: "gdscript", version: 1, text: factorySource },
				});
				const lines = [
					"extends Factory",
					'const Single = preload("res://result.gd")',
					"func run(nodes: Array[Node]):",
					"\tnodes[0].get_tree()",
					"\tget_children()[0].get_tree()",
					"\tmany()[0].health",
					'\tnamed()["key"].health',
					"\tvar copied := many()",
					"\tcopied[0].health",
					"\tmany()[0].get_health(1)",
					"\tmany()[0].show()",
					"\tvar scalar := Single.new()",
					"\tscalar[0].health",
				];
				client.notify("textDocument/didOpen", {
					textDocument: { ...textDocument, languageId: "gdscript", version: 1, text: lines.join("\n") },
				});
				const modern = version.startsWith("4.");
				for (const line of [3, 4, 9, 10]) {
					const signature = await client.request<SignatureResult | null>("textDocument/signatureHelp", {
						textDocument,
						position: { line, character: lines[line].lastIndexOf("(") + 1 },
					});
					if (modern)
						assert.match(
							signature.result?.signatures[0].label ?? "",
							line === 9 ? /^get_health\(amount: int\)/ : line === 10 ? /^show\(/ : /^get_tree\(/,
						);
					else assert.equal(signature.result, null);
				}
				for (const line of [5, 6, 8]) {
					const position = { line, character: lines[line].indexOf("health") + 2 };
					const definition = await client.request<readonly LocationResult[]>("textDocument/definition", {
						textDocument,
						position,
					});
					assert.deepEqual(
						definition.result.map((location) => location.uri),
						modern ? [target.uri] : [],
					);
				}
				const position = { line: 5, character: lines[5].indexOf("health") + 2 };
				if (modern) {
					const references = await client.request<readonly LocationResult[]>("textDocument/references", {
						textDocument,
						position,
						context: { includeDeclaration: true },
					});
					assert.deepEqual(
						references.result.map((location) => location.uri).sort(),
						[target.uri, textDocument.uri, textDocument.uri, textDocument.uri].sort(),
					);
					const renamed = await client.request<RenameResult>("textDocument/rename", {
						textDocument,
						position,
						newName: "energy",
					});
					assert.equal(renamed.result.changes[textDocument.uri].length, 3);
					assert.equal(renamed.result.changes[target.uri].length, 1);
					const hover = await client.request<{ readonly contents: { readonly value: string } }>(
						"textDocument/hover",
						{ textDocument, position },
					);
					assert.equal(hover.result.contents.value, "int");
					const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
						"textDocument/completion",
						{ textDocument, position: { line: 5, character: lines[5].lastIndexOf(".") + 1 } },
					);
					assert.ok(completion.result.items.some((item) => item.label === "health"));
					assert.ok(completion.result.items.some((item) => item.label === "visible"));
				}
				const scalar = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: { line: 12, character: lines[12].indexOf("health") + 2 },
				});
				assert.deepEqual(scalar.result, []);
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 2 },
					contentChanges: [{ text: factorySource.replace("Array[Result]", "Array") }],
				});
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result,
					[],
				);
				client.notify("textDocument/didChange", {
					textDocument: { ...factory, version: 3 },
					contentChanges: [{ text: factorySource }],
				});
				assert.equal(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result.length,
					modern ? 1 : 0,
				);
				client.notify("textDocument/didClose", { textDocument: target });
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position,
						})
					).result,
					[],
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves autoloads and renames their project bindings`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "autoload");
				const caller = pathToFileURL(path.join(root, "caller.gd")).href;
				const service = pathToFileURL(path.join(root, "service.gd")).href;
				const project = pathToFileURL(path.join(root, "project.godot")).href;
				const textDocument = { uri: caller };
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const globalPosition = { line: 3, character: 3 };
				const memberPosition = { line: 3, character: 10 };
				const global = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: globalPosition,
				});
				assert.equal(global.result[0].uri, service);
				const member = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: memberPosition,
				});
				assert.equal(member.result[0].uri, service);
				const hover = await client.request<{ readonly contents: { readonly value: string } }>(
					"textDocument/hover",
					{ textDocument, position: globalPosition },
				);
				assert.equal(hover.result.contents.value, "autoload Global: res://service.gd");
				const signature = await client.request<SignatureResult>("textDocument/signatureHelp", {
					textDocument,
					position: { line: 4, character: 20 },
				});
				assert.match(signature.result.signatures[0].label, /^get_health\(amount: int = 1\)/);
				const completion = await client.request<{ readonly items: readonly { readonly label: string }[] }>(
					"textDocument/completion",
					{ textDocument, position: { line: 3, character: 8 } },
				);
				assert.ok(completion.result.items.some((item) => item.label === "health"));
				assert.ok(completion.result.items.some((item) => item.label === "get_health"));
				const globalCompletion = await client.request<{
					readonly items: readonly { readonly label: string }[];
				}>("textDocument/completion", { textDocument, position: globalPosition });
				assert.ok(globalCompletion.result.items.some((item) => item.label === "Global"));
				const unfilteredCompletion = await client.request<{
					readonly items: readonly { readonly label: string }[];
				}>("textDocument/completion", { textDocument, position: { line: 2, character: 0 } });
				assert.ok(unfilteredCompletion.result.items.some((item) => item.label === "Scene"));
				const sceneDefinition = await client.request<readonly LocationResult[]>("textDocument/definition", {
					textDocument,
					position: { line: 11, character: 4 },
				});
				assert.equal(sceneDefinition.result[0].uri, service);
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: { line: 5, character: 3 },
						})
					).result,
					[],
				);
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: { line: 8, character: 10 },
						})
					).result,
					[],
				);
				const references = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument,
					position: globalPosition,
					context: { includeDeclaration: true },
				});
				assert.deepEqual(
					references.result.map((location) => location.uri).sort(),
					[project, caller, caller].sort(),
				);
				const uses = await client.request<readonly LocationResult[]>("textDocument/references", {
					textDocument,
					position: globalPosition,
					context: { includeDeclaration: false },
				});
				assert.deepEqual(
					uses.result.map((location) => location.uri),
					[caller, caller],
				);
				const renamed = await client.request<RenameResult>("textDocument/rename", {
					textDocument,
					position: globalPosition,
					newName: "RenamedGlobal",
				});
				assert.deepEqual(Object.keys(renamed.result.changes).sort(), [project, caller].sort());
				assert.equal(renamed.result.changes[project].length, 1);
				assert.deepEqual(renamed.result.changes[project][0], {
					range: { start: { line: 6, character: 0 }, end: { line: 6, character: 6 } },
					newText: "RenamedGlobal",
				});
				assert.equal(renamed.result.changes[caller].length, 2);
				assert.ok(renamed.result.changes[caller].every((edit) => edit.newText === "RenamedGlobal"));
				const renamedMember = await client.request<RenameResult>("textDocument/rename", {
					textDocument,
					position: memberPosition,
					newName: "hit_points",
				});
				assert.deepEqual(Object.keys(renamedMember.result.changes).sort(), [service, caller].sort());
				assert.equal(renamedMember.result.changes[caller].length, 3);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: project, type: 3 }] });
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: globalPosition,
						})
					).result,
					[],
				);
				client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: project, type: 1 }] });
				assert.equal(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: memberPosition,
						})
					).result[0].uri,
					service,
				);
				const scenePosition = { line: 11, character: 9 };
				client.notify("workspace/didDeleteFiles", {
					files: [{ uri: pathToFileURL(path.join(root, "main.tscn")).href }],
				});
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: scenePosition,
						})
					).result,
					[],
				);
				client.notify("workspace/didChangeWatchedFiles", {
					changes: [{ uri: pathToFileURL(path.join(root, "main.tscn")).href, type: 1 }],
				});
				assert.equal(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: scenePosition,
						})
					).result[0].uri,
					service,
				);
				client.notify("textDocument/didOpen", {
					textDocument: {
						uri: service,
						languageId: "gdscript",
						version: 1,
						text: "extends Node\nvar armor: int\n",
					},
				});
				assert.deepEqual(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: memberPosition,
						})
					).result,
					[],
				);
				client.notify("textDocument/didClose", { textDocument: { uri: service } });
				assert.equal(
					(
						await client.request<readonly LocationResult[]>("textDocument/definition", {
							textDocument,
							position: memberPosition,
						})
					).result[0].uri,
					service,
				);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);
}

const literalContainerLines = [
    "func run(factory: LiteralFactory, index):",
    "\tfactory.nodes[0].health",
    "\tfactory.named().unit.health",
    "\tvar alias := factory.nodes",
    "\talias[0].health",
    "\t[Control.new(), Vector2()][0].show()",
    "\t[Control.new(), Vector2()][1].length()",
    "\tfactory.nodes[index].health",
    "\tfactory.nodes[1].health",
    "\tfactory.named().unit.get_health(1)",
    "\tvar typed: Array[LiteralResult]",
    "\ttyped.front().health",
];

const verifyLiteralContainerQueries = async (client: ReturnType<typeof startClient>, godot3: boolean) => {
    const target = { uri: "file:///literal-target.gd" };
    const factory = { uri: "file:///literal-factory.gd" };
    const textDocument = { uri: "file:///literal-caller.gd" };
    const factorySource = "class_name LiteralFactory\nvar nodes := [LiteralResult.new(), Vector2()]\nfunc named():\n\treturn {unit = LiteralResult.new()}\n";
    const documents = [
        { ...target, text: "class_name LiteralResult\nextends Control\nvar health: int\nfunc get_health(amount: int) -> int:\n\treturn amount\n" },
        { ...factory, text: factorySource },
        { ...textDocument, text: literalContainerLines.join("\n") },
    ];
    for (const document of documents) client.notify("textDocument/didOpen", {
        textDocument: { ...document, languageId: "gdscript", version: 1 },
    });
    await verifyLiteralMembers(client, { textDocument, target, godot3 });
    await verifyLiteralSignatures(client, textDocument);
    await verifyLiteralOriginEdits(client, factory, { textDocument, target, factorySource });
};

const verifyLiteralMembers = async (
    client: ReturnType<typeof startClient>,
    { textDocument, target, godot3 }: { textDocument: { uri: string }; target: { uri: string }; godot3: boolean },
) => {
    for (const line of [1, 2, 4, 7, 8, 11]) {
        const position = { line, character: literalContainerLines[line].indexOf("health") + 2 };
        const response = await client.request<readonly LocationResult[]>("textDocument/definition", { textDocument, position });
        assert.equal(response.error, undefined);
        const resolved = line < 7 || (line === 11 && !godot3);
        assert.deepEqual(response.result.map((location) => location.uri), resolved ? [target.uri] : [], `line ${line}`);
    }
    const position = { line: 1, character: literalContainerLines[1].indexOf("health") + 2 };
    const references = await client.request<readonly LocationResult[]>("textDocument/references", { textDocument, position, context: { includeDeclaration: true } });
    const callerReferences = godot3 ? 3 : 4;
    assert.deepEqual(references.result.map((location) => location.uri).sort(), [target.uri, ...Array(callerReferences).fill(textDocument.uri)].sort());
    const hover = await client.request<{ contents: { value: string } }>("textDocument/hover", { textDocument, position });
    assert.equal(hover.result.contents.value, "int");
    const completion = await client.request<CompletionResult>("textDocument/completion", { textDocument, position });
    assert.ok(completion.result.items.some((item) => item.label === "health"));
    const rename = await client.request<RenameResult>("textDocument/rename", { textDocument, position, newName: "energy" });
    assert.equal(rename.result.changes[textDocument.uri].length, callerReferences);
    assert.equal(rename.result.changes[target.uri].length, 1);
    if (godot3) return;
    const typedPosition = { line: 11, character: literalContainerLines[11].indexOf("health") + 2 };
    const typedHover = await client.request<{ contents: { value: string } }>("textDocument/hover", { textDocument, position: typedPosition });
    assert.equal(typedHover.result.contents.value, "int");
    const typedCompletion = await client.request<CompletionResult>("textDocument/completion", {
        textDocument, position: { line: 11, character: literalContainerLines[11].lastIndexOf(".") + 1 },
    });
    assert.ok(typedCompletion.result.items.some((item) => item.label === "health"));
};

const verifyLiteralSignatures = async (client: ReturnType<typeof startClient>, textDocument: { uri: string }) => {
    for (const line of [5, 6, 9]) {
        const position = { line, character: literalContainerLines[line].lastIndexOf("(") + 1 };
        const signature = await client.request<SignatureResult>("textDocument/signatureHelp", { textDocument, position });
        assert.equal(signature.error, undefined);
        assert.match(signature.result?.signatures[0].label ?? "", line === 5 ? /^show\(/ : line === 6 ? /^length\(/ : /^get_health\(amount: int\)/);
    }
};

const verifyLiteralOriginEdits = async (
    client: ReturnType<typeof startClient>,
    factory: { uri: string },
    context: { textDocument: { uri: string }; target: { uri: string }; factorySource: string },
) => {
    const query = { textDocument: context.textDocument, position: { line: 1, character: literalContainerLines[1].indexOf("health") + 2 } };
    client.notify("textDocument/didChange", {
        textDocument: { ...factory, version: 2 }, contentChanges: [{ text: context.factorySource.replace("[LiteralResult.new()", "[Node.new()") }],
    });
    assert.deepEqual((await client.request("textDocument/definition", query)).result, []);
    client.notify("textDocument/didChange", {
        textDocument: { ...factory, version: 3 }, contentChanges: [{ text: context.factorySource }],
    });
    assert.deepEqual((await client.request<readonly LocationResult[]>("textDocument/definition", query)).result.map((location) => location.uri), [context.target.uri]);
    client.notify("textDocument/didClose", { textDocument: context.target });
    assert.deepEqual((await client.request("textDocument/definition", query)).result, []);
};

test("standalone Zig LSP exits with code 1 when exit precedes shutdown", { skip, timeout: 10_000 }, async () => {
	assert.equal(availability.kind, "resolved");
	if (availability.kind !== "resolved") return;
	const client = startClient(availability.executable);
	try {
		client.notify("exit");
		assert.equal(await client.exited, 1);
	} finally {
		if (client.child.exitCode === null) client.child.kill();
		await client.exited;
	}
});

for (const version of ["3.6.2", "4.5.1"]) {
	test(
		`standalone Zig LSP completion resolve follows Godot ${version} protocol`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const initialized = await client.request<{
					readonly capabilities: {
						readonly completionProvider: {
							readonly resolveProvider: boolean;
							readonly triggerCharacters: readonly string[];
						};
					};
				}>("initialize", {
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				assert.equal(
					initialized.result.capabilities.completionProvider.resolveProvider,
					true,
				);
				assert.deepEqual(
					[...initialized.result.capabilities.completionProvider.triggerCharacters].sort(),
					['"', "$", "'", "."].sort(),
				);
				client.notify("initialized");
				const uri = "file:///completion-resolve.gd";
				client.notify("textDocument/didOpen", {
					textDocument: {
						uri,
						languageId: "gdscript",
						version: 1,
						text: "extends Node\nfunc check():\n\tself.\n",
					},
				});
				const completion = await client.request<{
					readonly items: readonly { readonly label: string; readonly data?: unknown }[];
				}>("textDocument/completion", { textDocument: { uri }, position: { line: 2, character: 7 } });
				const item = completion.result.items.find((candidate) => candidate.label === "queue_free");
				assert.ok(item);
				const resolved = await client.request<{
					readonly documentation?: string;
					readonly label: string;
					readonly customField?: string;
				}>("completionItem/resolve", { ...item, customField: "kept" });
				assert.equal(resolved.result.label, "queue_free");
				assert.ok(resolved.result.documentation);
				assert.equal(resolved.result.customField, "kept");
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);

	test(
		`standalone Zig LSP ${version} resolves completion docs from live origins and keeps stale items`,
		{ skip, timeout: 30_000 },
		async () => {
			assert.equal(availability.kind, "resolved");
			if (availability.kind !== "resolved") return;
			const client = startClient(availability.executable);
			try {
				const root = path.resolve(process.cwd(), "test_fixtures", "semantic");
				await client.request("initialize", {
					rootUri: pathToFileURL(root).href,
					capabilities: {},
					initializationOptions: { godotVersion: version },
				});
				client.notify("initialized");
				const base = { uri: pathToFileURL(path.join(root, "resolve_base.gd")).href };
				const caller = { uri: pathToFileURL(path.join(root, "resolve_caller.gd")).href };
				const native = { uri: pathToFileURL(path.join(root, "resolve_native.gd")).href };
				const baseSource =
					"class_name ResolveBase\n## Health points remaining.\nvar health: int\n## Heals the actor.\nfunc heal(amount: int) -> void:\n\tpass\n## Emitted when healed.\nsignal healed\n";
				client.notify("textDocument/didOpen", {
					textDocument: { ...base, languageId: "gdscript", version: 1, text: baseSource },
				});
				const localCompletion = await client.request<CompletionResult>("textDocument/completion", {
					textDocument: base,
					position: { line: 8, character: 0 },
				});
				const localHeal = localCompletion.result.items.find((item) => item.label === "heal");
				assert.ok(localHeal);
				assert.equal(localHeal.data?.declaration?.uri, base.uri);
				const localResolved = await client.request<CompletionItemResult>("completionItem/resolve", localHeal);
				assert.match(localResolved.result.documentation ?? "", /Heals the actor\./);
				const stringResolved = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "heal",
					data: "res://resolve_base.gd::heal",
				});
				assert.match(stringResolved.result.documentation ?? "", /Heals the actor\./);
				const officialLocal = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "heal",
					kind: 2,
					data: { textDocument: base, position: { line: 8, character: 0 } },
				});
				assert.equal(officialLocal.result.documentation, localResolved.result.documentation);
				client.notify("textDocument/didOpen", {
					textDocument: {
						...caller,
						languageId: "gdscript",
						version: 1,
						text: "extends ResolveBase\nfunc run():\n\tself.\n",
					},
				});
				const completion = await client.request<CompletionResult>("textDocument/completion", {
					textDocument: caller,
					position: { line: 2, character: 6 },
				});
				const health = completion.result.items.find((item) => item.label === "health");
				const heal = completion.result.items.find((item) => item.label === "heal");
				const healed = completion.result.items.find((item) => item.label === "healed");
				assert.ok(health && heal && healed);
				assert.equal(health.kind, 6);
				assert.equal(heal.kind, 2);
				assert.equal(healed.kind, 23);
				assert.equal(health.data?.declaration?.uri, base.uri);
				const resolvedHealth = await client.request<{ readonly documentation?: string }>(
					"completionItem/resolve",
					health,
				);
				assert.match(resolvedHealth.result.documentation ?? "", /Health points remaining\./);
				const officialHealth = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "health",
					data: { textDocument: caller, position: { line: 2, character: 6 } },
				});
				assert.equal(officialHealth.result.documentation, resolvedHealth.result.documentation);
				const resolvedHeal = await client.request<{ readonly documentation?: string }>(
					"completionItem/resolve",
					heal,
				);
				assert.match(resolvedHeal.result.documentation ?? "", /Heals the actor\./);
				const resolvedSignal = await client.request<{ readonly documentation?: string }>(
					"completionItem/resolve",
					healed,
				);
				assert.match(resolvedSignal.result.documentation ?? "", /Emitted when healed\./);
				client.notify("textDocument/didChange", {
					textDocument: { ...base, version: 2 },
					contentChanges: [
						{
							text: "class_name ResolveBase\n## Updated health.\nvar health: int\nfunc heal(amount: int) -> void:\n\tpass\nsignal healed\n",
						},
					],
				});
				const stale = await client.request<{ readonly label: string; readonly documentation?: string }>(
					"completionItem/resolve",
					health,
				);
				assert.equal(stale.result.label, "health");
				assert.equal(stale.result.documentation, undefined);
				const refreshed = await client.request<CompletionResult>("textDocument/completion", {
					textDocument: caller,
					position: { line: 2, character: 6 },
				});
				const freshHealth = refreshed.result.items.find((item) => item.label === "health");
				assert.ok(freshHealth);
				const updated = await client.request<{ readonly documentation?: string }>(
					"completionItem/resolve",
					freshHealth,
				);
				assert.match(updated.result.documentation ?? "", /Updated health\./);
				const liveString = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "health",
					data: `${base.uri}::health`,
				});
				assert.match(liveString.result.documentation ?? "", /Updated health\./);
				client.notify("textDocument/didClose", { textDocument: base });
				const closed = await client.request<{ readonly label: string; readonly documentation?: string }>(
					"completionItem/resolve",
					freshHealth,
				);
				assert.equal(closed.result.label, "health");
				assert.equal(closed.result.documentation, undefined);
				client.notify("textDocument/didOpen", {
					textDocument: {
						...base,
						languageId: "gdscript",
						version: 2,
						text: "class_name ResolveBase\n## Changed health.\nvar health: int\n",
					},
				});
				const reopened = await client.request<{ readonly documentation?: string }>(
					"completionItem/resolve",
					freshHealth,
				);
				assert.equal(reopened.result.documentation, undefined);

				client.notify("textDocument/didOpen", {
					textDocument: {
						...native,
						languageId: "gdscript",
						version: 1,
						text: "extends Node\nfunc run():\n\tself.\n",
					},
				});
				const signalCompletion = await client.request<CompletionResult>("textDocument/completion", {
					textDocument: native,
					position: { line: 2, character: 6 },
					context: { triggerKind: 2, triggerCharacter: "(" },
				});
				const ready = signalCompletion.result.items.find((item) => item.label === "ready");
				assert.ok(ready);
				assert.equal(ready.kind, 23);
				const resolvedReady = await client.request<{ readonly insertText?: string; readonly documentation?: string }>(
					"completionItem/resolve",
					ready,
				);
				assert.equal(resolvedReady.result.insertText, '"ready"');
				assert.ok(resolvedReady.result.documentation);
				const nativeString = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "ready",
					kind: 23,
					data: "Node::ready",
					insertText: "ready",
				});
				assert.equal(nativeString.result.documentation, resolvedReady.result.documentation);
				assert.equal(nativeString.result.insertText, "ready");
				const officialReady = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "ready",
					kind: 23,
					data: {
						textDocument: native,
						position: { line: 2, character: 6 },
						context: { triggerKind: 2, triggerCharacter: "(" },
					},
				});
				assert.equal(officialReady.result.documentation, resolvedReady.result.documentation);
				assert.equal(officialReady.result.insertText, '"ready"');
				const wrongGeneration = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "translate",
					data: `${version.startsWith("3") ? "Node3D" : "Spatial"}::translate`,
					documentation: "client docs",
				});
				assert.equal(wrongGeneration.result.documentation, "client docs");
				const quoteCompletion = await client.request<CompletionResult>("textDocument/completion", {
					textDocument: native,
					position: { line: 2, character: 6 },
					context: { triggerKind: 2, triggerCharacter: '"' },
				});
				const queueFree = quoteCompletion.result.items.find((item) => item.label === "queue_free");
				assert.ok(queueFree);
				const quoted = await client.request<{ readonly insertText?: string }>("completionItem/resolve", {
					...queueFree,
					insertText: '"queue_free()"',
				});
				assert.equal(quoted.result.insertText, version.startsWith("4") ? "queue_free()" : '"queue_free()"');
				const clientItem = { label: "client", data: "unsupported", documentation: "cached", custom: [1, 2] };
				assert.deepEqual((await client.request("completionItem/resolve", clientItem)).result, clientItem);
				const invalid = await client.request("completionItem/resolve", { label: 42 });
				assert.equal((invalid.error as { readonly code: number }).code, -32602);
				client.notify("textDocument/didChange", {
					textDocument: { ...base, version: 3 },
					contentChanges: [{ text: "class Inner:\n\t## Nested health.\n\tvar health: float\n" }],
				});
				const nested = await client.request<CompletionItemResult>("completionItem/resolve", {
					label: "health",
					data: "res://resolve_base.gd::Inner::health",
				});
				assert.match(nested.result.documentation ?? "", /Nested health\./);
				const missing = { label: "health", data: "res://resolve_base.gd::Missing::health", custom: [1, 2] };
				assert.deepEqual((await client.request("completionItem/resolve", missing)).result, missing);
				await client.request("shutdown");
				client.notify("exit");
				assert.equal(await client.exited, 0);
			} finally {
				if (client.child.exitCode === null) client.child.kill();
				await client.exited;
			}
		},
	);
}
