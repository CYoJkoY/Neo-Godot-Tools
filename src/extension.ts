import type { ChildProcess } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import { GodotDebugger } from "./debugger";
import { DebugServer } from "./dev/debug_server";
import { CompletionFallback } from "./fallback/completion";
import { DefinitionFallback } from "./fallback/definition";
import { HoverFallback } from "./fallback/hover";
import { ReferencesFallback } from "./fallback/references";
import { RenameFallback } from "./fallback/rename";
import { SignatureHelpFallback } from "./fallback/signature_help";
import { FormattingProvider } from "./formatter";
import { createGodotIntegration, registerLocalLanguageCommands } from "./language/mode";
import { LanguageService } from "./language/service";
import { languageProfiler } from "./performance/profiler";
import { createZigSymbolMirror, indexedSymbolFiles } from "./index/zig_symbol_mirror";
import { createZigWorkspaceBridge } from "./language/zig_workspace_bridge";
import { registerEmbeddedScripts } from "./language/embedded_scripts";
import { ClientConnectionManager } from "./lsp";
import { type BackendStatusPanel, createBackendStatusPanel } from "./dashboard/status_panel";
import { type ZigBackend, createZigBackend } from "./backend/zig_backend";
import type {
	GDCompletionItemProvider,
	GDDefinitionProvider,
	GDDocumentDropEditProvider,
	GDDocumentHighlightProvider,
	GDDocumentLinkProvider,
	GDDocumentSymbolProvider,
	GDFoldingRangeProvider,
	GDDocumentationProvider,
	GDHoverProvider,
	GDInlayHintsProvider,
	GDReferenceProvider,
	GDRenameProvider,
	GDSemanticTokensProvider,
	GDSignatureHelpProvider,
	GDTaskProvider,
	GDWorkspaceSymbolProvider,
} from "./providers";
import {
	createCompletionItemProvider,
	createDefinitionProvider,
	createDocumentDropEditProvider,
	createDocumentHighlightProvider,
	createDocumentLinkProvider,
	createDocumentSymbolProvider,
	createFoldingRangeProvider,
	createDocumentationProvider,
	createHoverProvider,
	createInlayHintsProvider,
	createReferenceProvider,
	createRenameProvider,
	createSemanticTokensProvider,
	createSignatureHelpProvider,
	createWorkspaceSymbolProvider,
} from "./providers";
import { ResourceInspectorProvider } from "./resource_inspector/provider";
import { createLocalDiagnostics } from "./providers/diagnostics";
import { createStaticPreviewProvider } from "./previews/static_preview.js";
import { ScenePreviewProvider } from "./scene_tools";
import { attemptSettingsUpdate, clean_godot_path, editor_environment } from "./utils";
import {
	convert_uri_to_resource_path,
	find_file,
	get_configuration,
	get_editor_data_dir,
	get_project_dir,
	get_project_version,
	is_debug_mode,
	register_command,
	set_context,
	verify_godot_version,
} from "./utils";
import { prompt_for_godot_executable } from "./utils/prompts";
import { detachedProcess, killSubProcesses, subProcess } from "./utils/subspawn";

interface Extension {
	context?: vscode.ExtensionContext;
	lsp?: ClientConnectionManager;
	languageService?: LanguageService;
	debug?: GodotDebugger;
	scenePreviewProvider?: ScenePreviewProvider;
	resourceInspector?: ResourceInspectorProvider;
	staticPreviewProvider?: vscode.CustomTextEditorProvider;
	linkProvider?: GDDocumentLinkProvider;
	dropsProvider?: GDDocumentDropEditProvider;
	documentHighlightProvider?: GDDocumentHighlightProvider;
	hoverProvider?: GDHoverProvider;
	inlayProvider?: GDInlayHintsProvider;
	formattingProvider?: FormattingProvider;
	docsProvider?: GDDocumentationProvider;
	definitionProvider?: GDDefinitionProvider;
	documentSymbolProvider?: GDDocumentSymbolProvider;
	foldingRangeProvider?: GDFoldingRangeProvider;
	referenceProvider?: GDReferenceProvider;
	renameProvider?: GDRenameProvider;
	workspaceSymbolProvider?: GDWorkspaceSymbolProvider;
	signatureHelpProvider?: GDSignatureHelpProvider;
	semanticTokensProvider?: GDSemanticTokensProvider;
	completionProvider?: GDCompletionItemProvider;
	tasksProvider?: GDTaskProvider;
	devServer?: DebugServer;
	backendStatusPanel?: BackendStatusPanel;
	zigBackend?: ZigBackend;
}

export const globals: Extension = {};

export function activate(context: vscode.ExtensionContext) {
	attemptSettingsUpdate(context);
	(globalThis as { globals?: Extension }).globals = globals;
	globals.context = context;
	globals.lsp = createGodotIntegration(() => new ClientConnectionManager(context));
	globals.languageService = new LanguageService(
		new DefinitionFallback(),
		new ReferencesFallback(),
		new RenameFallback(),
	);
	const languageService = globals.languageService;
	void get_project_version().then((version) => languageService.setEngineApiMajor(Number(version?.[0] ?? "4")));
	if (!globals.lsp) createLocalDiagnostics(context, languageService);
	if (!globals.lsp) registerLocalLanguageCommands(context);
	// One sidecar serves the symbol mirror and the dashboard, so the counters
	// report the work the extension actually does instead of a second process.
	const zigBackend = createZigBackend({
		onDiagnostic: (message) => console.warn(`[Neo Godot Tools] ${message}`),
		workspace: get_project_dir().then(async (rootUri) => ({
			rootUri: rootUri === undefined ? undefined : vscode.Uri.file(rootUri).toString(),
			godotVersion: await get_project_version(),
		})),
	});
	globals.zigBackend = zigBackend;
	registerEmbeddedScripts(context, zigBackend, languageService);
	// Warm the process during activation so the native backend is loaded even
	// before the first workspace symbol query. A missing binary only logs; the
	// TypeScript index remains the fallback.
	void zigBackend.start().catch((error: unknown) => {
		console.warn("[Neo Godot Tools] Zig backend is unavailable:", error);
	});
	// The sidecar accelerates workspace symbol lookups and fills cross-file
	// definition/reference gaps after the TypeScript answer. Every other
	// feature keeps using the TypeScript indexes and stays available when the
	// native binary is missing.
	languageService.attachSymbolMirror(
		createZigSymbolMirror({
			snapshot: () => indexedSymbolFiles(languageService.symbols),
			backend: zigBackend,
			// The fallback keeps every query correct, so the reason it happened is
			// only worth the extension host log.
			onDiagnostic: (message) => console.warn(`[Neo Godot Tools] ${message}`),
		}),
	);
	languageService.attachNativeReferences(zigBackend);
	languageService.attachWorkspaceBridge(createZigWorkspaceBridge({
		backend: zigBackend,
		onDiagnostic: (message) => console.warn(`[Neo Godot Tools] ${message}`),
	}));
	globals.debug = new GodotDebugger(context);
	globals.scenePreviewProvider = new ScenePreviewProvider(context, { lspClient: () => globals.lsp?.client });
	globals.backendStatusPanel = createBackendStatusPanel(context, zigBackend);
	globals.resourceInspector = new ResourceInspectorProvider(context, {
		lspClient: () => globals.lsp?.client,
	});
	globals.staticPreviewProvider = createStaticPreviewProvider(context);
	globals.lsp?.onStatusChanged(() => {
		void globals.resourceInspector?.refresh();
		globals.scenePreviewProvider?.refresh_property_inspector();
	});
	globals.linkProvider = createDocumentLinkProvider(context);
	globals.dropsProvider = createDocumentDropEditProvider(context);
	globals.documentHighlightProvider = createDocumentHighlightProvider(context, {
		languageService: globals.languageService,
	});
	globals.hoverProvider = createHoverProvider(context, {
		languageService: globals.languageService,
		fallback: new HoverFallback(),
	});
	globals.inlayProvider = createInlayHintsProvider(context, { languageService: globals.languageService });
	globals.formattingProvider = new FormattingProvider(context);
	globals.docsProvider = createDocumentationProvider(context, { lsp: () => globals.lsp?.client, engineApi: () => languageService.engineApi });
	globals.definitionProvider = createDefinitionProvider(context, {
		languageService: globals.languageService,
		docs: () => globals.docsProvider,
		lsp: () => globals.lsp?.client,
	});
	globals.documentSymbolProvider = createDocumentSymbolProvider(context, {
		languageService: globals.languageService,
		nativeDocuments: zigBackend,
		nativeEnabled: () => vscode.workspace.getConfiguration("neoGodotTools").get<boolean>("experimental.nativeDocumentSymbols", false),
	});
	globals.foldingRangeProvider = createFoldingRangeProvider(context, {
		languageService: globals.languageService,
		nativeDocuments: zigBackend,
	});
	globals.referenceProvider = createReferenceProvider(context, { languageService: globals.languageService });
	globals.renameProvider = createRenameProvider(context, { languageService: globals.languageService });
	globals.workspaceSymbolProvider = createWorkspaceSymbolProvider(context, {
		languageService: globals.languageService,
	});
	globals.completionProvider = createCompletionItemProvider(context, {
		languageService: globals.languageService,
		fallback: new CompletionFallback(),
	});
	globals.signatureHelpProvider = createSignatureHelpProvider(context, {
		languageService: globals.languageService,
		fallback: new SignatureHelpFallback(),
	});
	globals.semanticTokensProvider = createSemanticTokensProvider(context, {
		languageService: globals.languageService,
	});
	// globals.tasksProvider = createTaskProvider(context);

	if (is_debug_mode()) {
		const devServer = new DebugServer();
		devServer.start().then((port) => {
			if (port > 0) globals.devServer = devServer;
		});
	}

	context.subscriptions.push(
		register_command("openEditor", open_workspace_with_editor),
		register_command("openResourceInspector", (uri?: vscode.Uri) =>
			globals.resourceInspector?.openResourceInspector(uri),
		),
		register_command("openEditorSettings", open_godot_editor_settings),
		register_command("copyResourcePath", copy_resource_path),
		register_command("listGodotClasses", list_classes),
		register_command("exportPerformanceSnapshot", export_performance_snapshot),
		register_command("switchSceneScript", switch_scene_script),
		register_command("getGodotPath", get_godot_path),
		register_command("showBackendStatus", () => globals.backendStatusPanel?.show()),
	);
	set_context("godotFiles", ["gdscript", "gdscene", "gdresource", "gdshader"]);
	set_context("sceneLikeFiles", ["gdscript", "gdscene"]);
	if (globals.lsp) void initial_setup();
}

async function initial_setup() {
	const projectVersion = await get_project_version();
	if (projectVersion === undefined) return;
	const settingName = `editorPath.godot${projectVersion[0]}`;
	const result = verify_godot_version(get_configuration(settingName, "godot"), projectVersion[0]);
	const godotPath = result.godotPath;
	switch (result.status) {
		case "SUCCESS":
			break;
		case "WRONG_VERSION":
			prompt_for_godot_executable(
				`The specified Godot executable, '${godotPath}' is the wrong version. \n\t\t\t\tThe current project uses Godot v${projectVersion}, but the specified executable is Godot v${result.version}.\n\t\t\t\tExtension features will not work correctly unless this is fixed.`,
				settingName,
			);
			break;
		case "INVALID_EXE":
			prompt_for_godot_executable(
				`The specified Godot executable, '${godotPath}' is invalid. \n\t\t\t\tExtension features will not work correctly unless this is fixed.`,
				settingName,
			);
			break;
	}
}

export function deactivate(): Thenable<void> {
	return new Promise<void>((resolve) => {
		globals.languageService?.dispose();
		globals.lsp?.client.stop();
		const backend = globals.zigBackend;
		globals.zigBackend = undefined;
		if (backend === undefined) {
			resolve();
			return;
		}
		void backend.shutdown().then(
			() => resolve(),
			(error: unknown) => {
				console.warn("[Neo Godot Tools] Zig backend shutdown failed:", error);
				resolve();
			},
		);
	});
}

async function copy_resource_path(uri?: vscode.Uri) {
	// The command is also reachable from the explorer context menu, where the
	// selected resource arrives as an argument; a key binding falls back to the
	// active editor.
	const target = uri ?? vscode.window.activeTextEditor?.document.uri;
	if (!target) return;
	const relative_path = await convert_uri_to_resource_path(target);
	if (relative_path) void vscode.env.clipboard.writeText(relative_path);
}

async function list_classes() {
	await globals.docsProvider?.list_native_classes();
}

async function export_performance_snapshot(): Promise<void> {
	const metrics = languageProfiler.getSnapshot();
	const metricEntries = Object.entries(metrics).filter((entry) => entry[1] !== undefined);
	const sampleCount = metricEntries.reduce((count, entry) => count + (entry[1]?.count ?? 0), 0);
	if (sampleCount === 0) {
		vscode.window.showInformationMessage(
			"Neo Godot Tools has no runtime performance samples yet. Continue editing or using language features, then export again.",
		);
		return;
	}

	const capturedAt = new Date().toISOString();
	const snapshot = {
		schemaVersion: 1,
		capturedAt,
		runtime: {
			vscodeVersion: vscode.version,
			nodeVersion: process.version,
			platform: process.platform,
			architecture: process.arch,
		},
		metrics,
	};
	const json = `${JSON.stringify(snapshot, null, 2)}\n`;
	const choice = await vscode.window.showInformationMessage(
		`Captured ${metricEntries.length} metric types across ${sampleCount} samples.`,
		"Copy JSON",
		"Save JSON",
	);
	if (choice === "Copy JSON") {
		await vscode.env.clipboard.writeText(json);
		vscode.window.showInformationMessage("Runtime performance snapshot copied to the clipboard.");
		return;
	}
	if (choice !== "Save JSON") return;

	const fileTimestamp = capturedAt.replace(/[:.]/g, "-");
	const homeDirectory = process.env["HOME"] ?? process.env["USERPROFILE"] ?? process.cwd();
	const defaultFileName = `neo-godot-performance-${fileTimestamp}.json`;
	const target = await vscode.window.showSaveDialog({
		defaultUri: vscode.Uri.file(path.join(homeDirectory, defaultFileName)),
		saveLabel: "Save Performance Snapshot",
		filters: { JSON: ["json"] },
	});
	if (!target) return;
	try {
		await vscode.workspace.fs.writeFile(target, Buffer.from(json, "utf8"));
		vscode.window.showInformationMessage("Runtime performance snapshot saved.");
	} catch (error) {
		const message = error instanceof Error ? error.message : String(error);
		vscode.window.showErrorMessage(`Failed to save runtime performance snapshot: ${message}`);
	}
}

async function switch_scene_script() {
	if (!vscode.window.activeTextEditor) return;
	let path = vscode.window.activeTextEditor.document.uri.fsPath;
	if (path.endsWith(".tscn")) path = path.replace(".tscn", ".gd");
	else if (path.endsWith(".gd")) path = path.replace(".gd", ".tscn");
	const file = await find_file(path);
	if (file) vscode.window.showTextDocument(file);
}

let editorProcess: ChildProcess | undefined;

function is_editor_alive(): boolean {
	// On Windows the tracked pid belongs to the short-lived launcher, not Godot.
	if (process.platform === "win32") return false;
	const pid = editorProcess?.pid;
	if (!pid) return false;
	try {
		process.kill(pid, 0);
		return true;
	} catch {
		return false;
	}
}

async function launch_detached_editor(godotPath: string, projectDir: string, args: string[]) {
	if (is_editor_alive()) {
		const pick = await vscode.window.showInformationMessage(
			"The Godot editor launched from this window is already running.",
			"Launch another instance",
			"Cancel",
		);
		if (pick !== "Launch another instance") return;
	}

	const child = detachedProcess(godotPath, args, {
		cwd: projectDir,
		env: editor_environment(process.env),
		windowsHide: false,
	});

	child.once("error", (error) => {
		vscode.window.showErrorMessage(`Failed to start Godot Editor: ${error.message}`);
	});
	child.once("exit", () => {
		if (editorProcess === child) editorProcess = undefined;
	});

	editorProcess = child;
}

async function open_workspace_with_editor() {
	const projectDir = await get_project_dir();
	const projectVersion = await get_project_version();
	if (!projectDir) {
		vscode.window.showErrorMessage(
			"Neo Godot Tools: No Godot project found. Open the folder containing 'project.godot' in VS Code.",
		);
		return;
	}
	if (!projectVersion) {
		vscode.window.showErrorMessage("Neo Godot Tools: Cannot determine Godot version from 'project.godot'.");
		return;
	}
	const settingName = `editorPath.godot${projectVersion[0]}`;
	const result = verify_godot_version(get_configuration(settingName, "godot"), projectVersion[0]);
	const godotPath = result.godotPath;
	switch (result.status) {
		case "SUCCESS": {
			const args = ["--path", projectDir, "-e"];
			if (get_configuration("editor.verbose")) args.push("-v");

			if (get_configuration("editor.detached", true)) {
				await launch_detached_editor(godotPath, projectDir, args);
				break;
			}

			killSubProcesses("GodotEditor");
			const godotProcess = subProcess(
				"GodotEditor",
				godotPath,
				{
					cwd: projectDir,
					detached: false,
					env: editor_environment(process.env),
					windowsHide: false,
				},
				args,
			);
			godotProcess.stdout?.on("data", (data) => {
				console.log(`[GodotEditor] ${data.toString().trimEnd()}`);
			});
			godotProcess.stderr?.on("data", (data) => {
				console.error(`[GodotEditor] ${data.toString().trimEnd()}`);
			});
			godotProcess.once("error", (error) => {
				vscode.window.showErrorMessage(`Failed to start Godot Editor: ${error.message}`);
			});
			break;
		}
		case "WRONG_VERSION":
			prompt_for_godot_executable(
				`Cannot launch Godot editor: The current project uses Godot v${projectVersion}, but the specified Godot executable is version ${result.version}`,
				settingName,
			);
			break;
		case "INVALID_EXE":
			prompt_for_godot_executable(
				`Cannot launch Godot editor: '${settingName}' value of '${godotPath}' is not a valid Godot executable`,
				settingName,
			);
			break;
	}
}

async function open_godot_editor_settings() {
	const dir = get_editor_data_dir();
	if (!fs.existsSync(dir)) {
		vscode.window.showErrorMessage(`Neo Godot Tools: Godot editor settings directory not found: ${dir}`);
		return;
	}
	const files = fs.readdirSync(dir).filter((v) => v.endsWith(".tres"));
	if (!files.length) {
		vscode.window.showErrorMessage(`Neo Godot Tools: No Godot editor settings found in ${dir}`);
		return;
	}
	const ver = (await get_project_version()) ?? "";
	for (const file of files)
		if (file.includes(ver)) {
			files.unshift(files.splice(files.indexOf(file), 1)[0]);
			break;
		}
	const choices: vscode.QuickPickItem[] = [];
	for (const file of files) choices.push({ label: file, description: path.join(dir, file) });
	vscode.window.showQuickPick(choices).then(async (item) => {
		if (item === undefined) return;
		const _path = path.join(dir, item.label);
		const doc = await vscode.workspace.openTextDocument(_path);
		vscode.window.showTextDocument(doc);
	});
}

async function get_godot_path(): Promise<string | undefined> {
	const projectVersion = await get_project_version();
	if (projectVersion === undefined) return undefined;
	const settingName = `editorPath.godot${projectVersion[0]}`;
	return clean_godot_path(get_configuration(settingName, "godot"));
}
