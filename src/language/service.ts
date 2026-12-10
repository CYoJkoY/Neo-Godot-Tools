import * as vscode from "vscode";
import { DefinitionFallback } from "../fallback/definition";
import { ReferencesFallback } from "../fallback/references";
import { RenameFallback } from "../fallback/rename";
import {
	Binding,
	IndexedParameter,
	IndexedSymbol,
	classifySemanticChange,
	createBindingIndex,
	createDependencyGraph,
	createFileIndex,
	createReferenceIndex,
	createSymbolIndex,
	createTypeResolutionIndex,
} from "../index";
import { functionSignature, parameterLabel } from "../index/symbol_label";
import { languageProfiler } from "../performance/profiler";
import { forEachWithTimeBudget } from "../utils/scheduling";
import type { ZigSymbolMirror } from "../index/zig_symbol_mirror";
import type { ZigWorkspaceBridge } from "./zig_workspace_bridge";
import { embeddedScriptSource, embeddedScriptUri } from "./embedded_scripts";
import type {
	NativeDocumentCompletion,
	NativeDocumentDefinition,
	NativeDocumentHighlight,
	NativeDocumentHover,
	NativeDocumentReference,
	NativeDocumentRenameEdit,
	NativeDocumentSignature,
} from "../backend/native_documents";
import { bbcodeToMarkdown } from "./bbcode_markdown";
import { isBuiltinSymbol, resolveBuiltinSymbol, resolveBuiltinSymbols } from "./semantic/builtin_symbols";
import { getGDScriptBuiltin } from "./semantic/gdscript_builtins";
import { SemanticQueryEngine } from "./semantic/query_engine";
import { isSafeLocalConfidence } from "./semantic/resolution_policy";
import { ScheduledUpdate, UpdateScheduler } from "./update_scheduler";
import { engineSymbolTarget, getEngineApi } from "./engine_api/catalog.js";
import type { EngineApi } from "./engine_api/catalog.js";
import { make_docs_uri } from "../utils/index.js";
import { doc_symbol_anchor } from "../utils/doc_anchor.js";

/**
 * Godot 3 identifiers are ASCII only; Godot 4 follows Unicode XID. The
 * JavaScript property escapes use the runtime's Unicode version, which can
 * trail the Unicode release embedded in Godot, so the Zig backend remains the
 * authority for the final rename validation.
 */
const godot3_identifier = /^[A-Za-z_][A-Za-z0-9_]*$/;
const godot4_identifier = /^\p{XID_Start}\p{XID_Continue}*$/u;

function identifierPattern(major: number): RegExp {
	return major === 3 ? /[A-Za-z_][A-Za-z0-9_]*/ : /[\p{XID_Start}][\p{XID_Continue}]*/u;
}

function isIdentifier(major: number, text: string): boolean {
	return (major === 3 ? godot3_identifier : godot4_identifier).test(text);
}

function wordRange(document: vscode.TextDocument, position: vscode.Position, major: number): vscode.Range | undefined {
	return document.getWordRangeAtPosition(position, identifierPattern(major));
}

/**
 * Native references are single-document, so they complement the engine
 * fallback instead of replacing it: the engine still supplies cross-file
 * locations, while the Zig engine fills in the same-file ones it cannot.
 */
export interface NativeReferencesSource {
	readonly capabilities: {
		readonly references?: boolean;
		readonly rename?: boolean;
		readonly highlights?: boolean;
		readonly definition?: boolean;
		readonly hover?: boolean;
		readonly signatureHelp?: boolean;
		readonly completion?: boolean;
	};
	queryReferences?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		includeDeclaration: boolean,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<readonly NativeDocumentReference[]>;
	renameDocument?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		newName: string,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<readonly NativeDocumentRenameEdit[]>;
	queryHighlights?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<readonly NativeDocumentHighlight[]>;
	queryDefinition?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<NativeDocumentDefinition | undefined>;
	queryHover?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<NativeDocumentHover | undefined>;
	querySignatureHelp?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<NativeDocumentSignature | undefined>;
	queryCompletion?(
		uri: string,
		source: string,
		version: number,
		offset: number,
		tokenOptions?: { readonly signal?: AbortSignal },
	): Promise<readonly NativeDocumentCompletion[]>;
}

function locationKey(location: vscode.Location): string {
	const { start, end } = location.range;
	return `${location.uri.toString()}:${start.line}:${start.character}:${end.line}:${end.character}`;
}

function mergeLocations(
	first: readonly vscode.Location[],
	second: readonly vscode.Location[],
): vscode.Location[] {
	const seen = new Set<string>();
	return [...first, ...second].filter((location) => {
		const key = locationKey(location);
		if (seen.has(key)) return false;
		seen.add(key);
		return true;
	});
}

function bindingKind(kind: Binding["kind"]): vscode.CompletionItemKind {
	switch (kind) {
		case "parameter":
		case "local":
			return vscode.CompletionItemKind.Variable;
		case "member":
			return vscode.CompletionItemKind.Field;
		case "function":
			return vscode.CompletionItemKind.Function;
		case "class":
		case "class_name":
			return vscode.CompletionItemKind.Class;
		case "constant":
			return vscode.CompletionItemKind.Constant;
		case "signal":
			return vscode.CompletionItemKind.Event;
		case "enum":
			return vscode.CompletionItemKind.Enum;
		case "enum_member":
			return vscode.CompletionItemKind.EnumMember;
	}
}

function nativeCompletionKind(kind: string): vscode.CompletionItemKind {
	switch (kind) {
		case "function":
			return vscode.CompletionItemKind.Function;
		case "class":
		case "class_name":
			return vscode.CompletionItemKind.Class;
		case "constant":
			return vscode.CompletionItemKind.Constant;
		case "signal":
			return vscode.CompletionItemKind.Event;
		case "enum":
			return vscode.CompletionItemKind.Enum;
		case "enum_member":
			return vscode.CompletionItemKind.EnumMember;
		case "member":
			return vscode.CompletionItemKind.Field;
		default:
			return vscode.CompletionItemKind.Variable;
	}
}

function isGlobalCompletionContext(document: vscode.TextDocument, position: vscode.Position): boolean {
	const before = document.getText(new vscode.Range(new vscode.Position(0, 0), position));
	return !/(?:^|[^A-Za-z0-9_])([A-Za-z_]\w*)\.\w*$/.test(before);
}

/**
 * Appends the `##` documentation of a symbol, matching the layout produced by the
 * Godot language server that the LSP fallback delegates to. The comments are
 * written in Godot's BBCode, so they are rendered as Markdown first: the raw
 * tags (`[br]`, `[code]`, `[param x]`) mean nothing in a hover.
 */
function appendDocumentation(markdown: vscode.MarkdownString, symbol: IndexedSymbol): void {
	if (!symbol.documentation) return;
	markdown.appendMarkdown(`\n\n${bbcodeToMarkdown(symbol.documentation)}`);
}

/**
 * VS Code alphabetizes completion items without a `sortText`. The semantic layer
 * assigns each item an explicit priority, which is encoded here so the proposed
 * order (locals, class members, workspace, builtins) survives.
 */
function completionSortText(priority: number): string {
	return String(Math.max(0, priority)).padStart(6, "0");
}

/**
 * Number of argument separators before the cursor. Commas inside containers
 * and string literals belong to the argument, not to the call.
 */
interface ArgumentScan {
	depth: number;
	separators: number;
	/** The opening delimiter: `"`, `'`, `"""`, or `'''`. */
	quote: string | undefined;
	escaped: boolean;
	comment: boolean;
	/** Remaining characters of a multi-character quote delimiter. */
	skip: number;
}

interface CallFrame {
	name: string;
	/** Offset of the identifier, not the opening parenthesis. */
	nameOffset: number;
	openOffset: number;
}

interface IdentifierScan {
	start: number;
	end: number;
}

interface FrameLink {
	frame: CallFrame | undefined;
	parent: FrameLink | undefined;
}

interface CallScan {
	lexical: ArgumentScan;
	identifier: IdentifierScan | undefined;
	frames: FrameLink | undefined;
}

function activeParameterIndex(argumentText: string): number {
	const scan = argumentText
		.split("")
		.reduce<ArgumentScan>((previous, _char, index) => nextArgumentScan(argumentText, index, previous), {
			depth: 0,
			separators: 0,
			quote: undefined,
			escaped: false,
			comment: false,
			skip: 0,
		});
	return scan.separators;
}

/** A quote character opens a triple-quoted string when repeated three times. */
function quoteDelimiter(source: string, index: number): string | undefined {
	const char = source[index];
	if (char !== '"' && char !== "'") return undefined;
	const triple = source[index + 1] === char && source[index + 2] === char;
	return triple ? char.repeat(3) : char;
}

function matchesDelimiter(source: string, index: number, delimiter: string): boolean {
	const char = source[index];
	if (char !== delimiter[0]) return false;
	return delimiter.length === 1 || (source[index + 1] === char && source[index + 2] === char);
}

function nextArgumentScan(source: string, index: number, scan: ArgumentScan): ArgumentScan {
	if (scan.skip > 0) return { ...scan, skip: scan.skip - 1 };
	const char = source[index] ?? "";
	if (scan.comment) {
		if (char === "\n") return { ...scan, comment: false };
		return scan;
	}
	if (scan.quote) {
		if (scan.escaped) return { ...scan, escaped: false };
		if (char === "\\") return { ...scan, escaped: true };
		if (matchesDelimiter(source, index, scan.quote))
			return { ...scan, quote: undefined, skip: scan.quote.length - 1 };
		return scan;
	}
	if (char === "#") return { ...scan, comment: true };
	const delimiter = quoteDelimiter(source, index);
	if (delimiter) return { ...scan, quote: delimiter, skip: delimiter.length - 1 };
	if (char === "(" || char === "[" || char === "{") return { ...scan, depth: scan.depth + 1 };
	if (char === ")" || char === "]" || char === "}") return { ...scan, depth: Math.max(0, scan.depth - 1) };
	if (char === "," && scan.depth === 0) return { ...scan, separators: scan.separators + 1 };
	return scan;
}

function nextIdentifier(
	index: number,
	character: string,
	scan: IdentifierScan | undefined,
): IdentifierScan | undefined {
	if (/[A-Za-z0-9_]/.test(character))
		return scan?.end === index ? { ...scan, end: index + 1 } : { start: index, end: index + 1 };
	if (/\s/.test(character)) return scan;
	return undefined;
}

function callFrame(source: string, identifier: IdentifierScan | undefined, openOffset: number): CallFrame | undefined {
	const name = identifier ? source.slice(identifier.start, identifier.end) : "";
	if (!identifier || !/^[A-Za-z_]\w*$/.test(name)) return undefined;
	return { name, nameOffset: identifier.start, openOffset };
}

function nextCallScan(source: string, index: number, scan: CallScan): CallScan {
	const character = source[index] ?? "";
	const opaque =
		scan.lexical.skip > 0 ||
		scan.lexical.comment ||
		scan.lexical.quote !== undefined ||
		character === "#" ||
		quoteDelimiter(source, index) !== undefined;
	const lexical = nextArgumentScan(source, index, scan.lexical);
	if (opaque) return { ...scan, lexical, identifier: undefined };
	if (character === "(")
		return {
			lexical,
			identifier: undefined,
			frames: { frame: callFrame(source, scan.identifier, index), parent: scan.frames },
		};
	const identifier = nextIdentifier(index, character, scan.identifier);
	if (character === ")") return { lexical, identifier, frames: scan.frames?.parent };
	return { lexical, identifier, frames: scan.frames };
}

function callInFrames(frames: FrameLink | undefined): CallFrame | undefined {
	if (!frames) return undefined;
	if (frames.frame) return frames.frame;
	return callInFrames(frames.parent);
}

/**
 * Innermost call whose argument list is open at the end of `source`.
 *
 * Parentheses inside strings and comments are opaque. Keeping a frame for
 * every parenthesis (including grouping ones) lets a closing `)` unwind the
 * correct call instead of the nearest one with a name.
 */
function openCall(source: string): CallFrame | undefined {
	return callInFrames(scanCalls(source).frames);
}

function scanCalls(source: string): CallScan {
	return source.split("").reduce<CallScan>((previous, _char, index) => nextCallScan(source, index, previous), {
		lexical: { depth: 0, separators: 0, quote: undefined, escaped: false, comment: false, skip: 0 },
		identifier: undefined,
		frames: undefined,
	});
}

export class LanguageService implements vscode.Disposable {
	private engineApiMajor = 4;
	get engineApi(): EngineApi { return getEngineApi(this.engineApiMajor); }
	readonly files = createFileIndex();
	readonly symbols = createSymbolIndex(this.files);
	readonly references = createReferenceIndex(this.files);
	readonly bindings = createBindingIndex(this.files);
	readonly types = createTypeResolutionIndex(
		this.files,
		this.symbols,
		this.bindings,
		(name) => getGDScriptBuiltin(name)?.returnType,
		() => this.engineApi,
	);
	readonly dependencies = createDependencyGraph(this.files);
	readonly semantic = new SemanticQueryEngine(this.files, this.symbols, this.bindings, this.types);
	private readonly indexChanged = new vscode.EventEmitter<string>();
	readonly onDidChangeIndex = this.indexChanged.event;
	private readonly disposables: vscode.Disposable[] = [];
	private readonly updateScheduler: UpdateScheduler;
	private symbolMirror: ZigSymbolMirror | undefined;
	private nativeReferences: NativeReferencesSource | undefined;
	private workspaceBridge: ZigWorkspaceBridge | undefined;
	private workspaceSync: Promise<number | undefined> | undefined;
	private workspaceGeneration = 0;
	private scanGeneration = 0;
	private disposed = false;

	constructor(
		private readonly definitionFallback: DefinitionFallback,
		private readonly referencesFallback: ReferencesFallback,
		private readonly renameFallback: RenameFallback,
	) {
		this.updateScheduler = new UpdateScheduler(30, (update) => this.applyScheduledUpdate(update));
		this.disposables.push(
			this.indexChanged,
			vscode.workspace.onDidOpenTextDocument((document) => this.scheduleDocument(document)),
			vscode.workspace.onDidChangeTextDocument((event) => this.scheduleDocument(event.document)),
			vscode.workspace.onDidSaveTextDocument((document) => this.scheduleDocument(document)),
		);
		const watcher = vscode.workspace.createFileSystemWatcher("**/*.gd");
		// A `.gd` change moves both halves of the index: the mirrored source and
		// the native metadata keyed by the script's UID sidecar. One watcher
		// forwards both so the two cannot drift when the file is created,
		// edited, deleted or restored.
		watcher.onDidCreate((uri) => {
			this.scheduleUri(uri);
			this.refreshWorkspaceMetadata(uri, 1);
		});
		watcher.onDidChange((uri) => {
			this.scheduleUri(uri);
			this.refreshWorkspaceMetadata(uri, 2);
		});
		watcher.onDidDelete((uri) => {
			this.remove(uri);
			this.refreshWorkspaceMetadata(uri, 3);
		});
		this.disposables.push(watcher);
		const metadataWatcher = vscode.workspace.createFileSystemWatcher("**/*.{tscn,scn,tres,res}");
		metadataWatcher.onDidCreate((uri) => this.refreshWorkspaceMetadata(uri, 1));
		metadataWatcher.onDidChange((uri) => this.refreshWorkspaceMetadata(uri, 2));
		metadataWatcher.onDidDelete((uri) => this.refreshWorkspaceMetadata(uri, 3));
		this.disposables.push(metadataWatcher);
		const projectWatcher = vscode.workspace.createFileSystemWatcher("**/{project.godot,*.gd.uid}");
		projectWatcher.onDidCreate((uri) => this.refreshWorkspaceMetadata(uri, 1));
		projectWatcher.onDidChange((uri) => this.refreshWorkspaceMetadata(uri, 2));
		projectWatcher.onDidDelete((uri) => this.refreshWorkspaceMetadata(uri, 3));
		this.disposables.push(projectWatcher);
		void this.rebuildWorkspaceIndex();
	}

	dispose(): void {
		this.disposed = true;
		this.scanGeneration++;
		this.updateScheduler.dispose();
		this.symbolMirror?.dispose();
		this.symbolMirror = undefined;
		this.workspaceBridge = undefined;
		this.workspaceSync = undefined;
		for (const disposable of this.disposables) disposable.dispose();
		this.files.clear();
		this.symbols.clear();
		this.references.clear();
		this.bindings.clear();
		this.dependencies.clear();
		this.types.clear();
		this.semantic.clear();
	}

	getDocumentSymbols(uri: string): readonly IndexedSymbol[] {
		return this.files.get(uri)?.symbols ?? [];
	}
	setEngineApiMajor(major: number): void {
		if (major === this.engineApiMajor) return;
		this.engineApiMajor = major === 3 ? 3 : 4;
		this.types.clear();
		this.semantic.clear();
		this.indexChanged.fire("");
	}
	getWorkspaceSymbols(query: string): IndexedSymbol[] {
		return this.symbols.workspaceSymbols(query);
	}

	/**
	 * Brings the index up to date with the document a provider is answering for.
	 *
	 * Editor events arrive after the request that already reflects the latest
	 * keystroke, so a provider must not render ranges from an older source. The
	 * refresh joins the debounced update queue instead of parsing inline: a
	 * request that arrives mid-typing waits for the update the debounce was
	 * already going to run, so a burst of keystrokes is parsed once instead of
	 * once per request, and the work stays off the request's synchronous path.
	 */
	async ensureDocumentIndexed(document: vscode.TextDocument): Promise<void> {
		if (document.languageId !== "gdscript" || document.uri.scheme !== "file") return;
		const uri = document.uri.toString();
		const source = document.getText();
		if (this.files.get(uri)?.source === source) return;
		if (this.disposed) return;
		const sequence = this.updateScheduler.enqueue({ uri, source, version: document.version });
		if (sequence !== undefined) await this.updateScheduler.whenApplied(uri, sequence);
	}

	/**
	 * Attaches the native mirror once the extension host owns the indexes. The
	 * mirror rebuilds itself from `files` on its first flush, so an attach that
	 * happens after the workspace scan started still mirrors every file.
	 */
	attachSymbolMirror(mirror: ZigSymbolMirror): void {
		this.symbolMirror = mirror;
	}

	attachNativeReferences(source: NativeReferencesSource): void {
		this.nativeReferences = source;
	}

	/**
	 * Attaches the Zig workspace index. The first definition or reference
	 * request mirrors the current files; later index changes mark the mirror
	 * stale and the next request re-syncs before querying.
	 */
	attachWorkspaceBridge(bridge: ZigWorkspaceBridge): void {
		this.workspaceBridge = bridge;
		this.invalidateWorkspaceBridge();
	}

	private invalidateWorkspaceBridge(): void {
		this.workspaceGeneration++;
		this.workspaceSync = undefined;
	}

	private refreshWorkspaceMetadata(uri: vscode.Uri, type: 1 | 2 | 3): void {
		this.invalidateWorkspaceBridge();
		void Promise.resolve(this.workspaceBridge?.notify?.([{ uri: uri.toString(), type }]))
			.catch(() => undefined).then(() => {
				if (!this.disposed) this.indexChanged.fire(uri.toString());
			});
	}

	/** Re-syncs the native index once for every batch of index changes. */
	private refreshWorkspaceBridge(): Promise<number | undefined> {
		const bridge = this.workspaceBridge;
		if (bridge === undefined) return Promise.resolve(undefined);
		if (this.workspaceSync !== undefined) return this.workspaceSync;
		const files = [...this.files.values()].map((file) => ({ uri: file.uri, source: file.source }));
		const pending = bridge.sync(files).catch(() => undefined).then((revision) => {
			if (revision === undefined && this.workspaceSync === pending) this.workspaceSync = undefined;
			return revision;
		});
		this.workspaceSync = pending;
		return pending;
	}

	private async workspaceLocations(
		kind: "definition" | "references" | "rename",
		document: vscode.TextDocument,
		position: vscode.Position,
		includeDeclaration: boolean,
		token: vscode.CancellationToken,
		newName?: string,
	): Promise<vscode.Location[] | undefined> {
		const bridge = this.workspaceBridge;
		if (bridge === undefined || this.disposed || token.isCancellationRequested) return undefined;
		await this.ensureDocumentIndexed(document);
		if (token.isCancellationRequested || this.disposed) return undefined;
		const generation = this.workspaceGeneration;
		const revision = await this.refreshWorkspaceBridge();
		if (revision === undefined || token.isCancellationRequested || generation !== this.workspaceGeneration || this.disposed)
			return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const embedded = embeddedScriptSource(document.uri);
			if (embedded !== undefined) {
				const source = await bridge.readSource?.(embedded, { signal: controller.signal });
				// An offset only means something in the text it came from; never
				// send the editor's stale position into a newer decoded source.
				if (source === undefined || source !== document.getText() || token.isCancellationRequested) return undefined;
			}
			const target = { uri: embedded ?? document.uri.toString(), offset: document.offsetAt(position) };
			const result = await languageProfiler.measureAsync(`native.workspace.${kind}`, () => kind === "definition"
				? bridge.definition(revision, target, { signal: controller.signal })
				: bridge.references(revision, target, includeDeclaration, { signal: controller.signal, newName }));
			if (token.isCancellationRequested || generation !== this.workspaceGeneration || this.disposed) return undefined;
			if (result === undefined) {
				this.workspaceSync = undefined;
				return undefined;
			}
			if (kind === "rename" && !result.resolved) return undefined;
			if (kind === "rename" && result.locations.some((entry) => entry.uri.includes("#"))) return undefined;
			const locations = await Promise.all(result.locations.map(async (entry) => {
				const embedded = entry.uri.includes("#");
				const parsed = vscode.Uri.parse(entry.uri);
				const file = this.files.get(entry.uri) ?? this.files.get(parsed.toString());
				const source = file?.source ?? (embedded ? await bridge.readSource?.(entry.uri, { signal: controller.signal }) : undefined);
				if (source === undefined || entry.offset < 0 || entry.endOffset < entry.offset || entry.endOffset > source.length)
					return undefined;
				const destination = embedded ? embeddedScriptUri(entry.uri) : vscode.Uri.parse(file?.uri ?? entry.uri);
				const open = entry.uri === target.uri ? document
					: vscode.workspace.textDocuments.find((candidate) => candidate.uri.toString() === destination.toString());
				if (open !== undefined && open.getText() !== source) return undefined;
				const positionAt = (offset: number): vscode.Position => {
					if (open !== undefined) return open.positionAt(offset);
					const prefix = source.slice(0, offset);
					const lines = prefix.split(/\r\n|\r|\n/);
					return new vscode.Position(lines.length - 1, lines[lines.length - 1].length);
				};
				return new vscode.Location(destination,
					new vscode.Range(positionAt(entry.offset), positionAt(entry.endOffset)));
			}));
			if (token.isCancellationRequested || generation !== this.workspaceGeneration || this.disposed) return undefined;
			return locations.every((location) => location !== undefined) ? mergeLocations(locations, []) : undefined;
		} catch {
			if (generation === this.workspaceGeneration) this.workspaceSync = undefined;
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	hasSymbolMirror(): boolean {
		return this.symbolMirror !== undefined;
	}

	/** Workspace symbols in index order; native ordering when the mirror applies. */
	async getWorkspaceSymbolsAsync(query: string): Promise<readonly IndexedSymbol[]> {
		const mirrored = await this.symbolMirror?.workspaceSymbols(query);
		return mirrored ?? this.symbols.workspaceSymbols(query);
	}

	async getDefinition(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.Definition | undefined> {
		const local = this.getLocalDefinition(document, position);
		if (local) return local;
		if (token.isCancellationRequested) return undefined;
		const native = await this.getNativeDefinition(document, position, token);
		if (native) return native;
		return languageProfiler.measureAsync("lsp.fallback.definition", () =>
			this.definitionFallback.provide(document, position, token),
		);
	}

	/**
	 * Definition from the local semantic index alone.
	 *
	 * Providers call this before consulting engine documentation so that a
	 * project symbol (an inner class method that shares its name with a builtin,
	 * for example) always wins over the engine's own catalog.
	 *
	 * A builtin resolves to a synthetic `gdscript://builtin/...` symbol that is
	 * not a document on disk, so it is reported as "no project definition" and
	 * the caller falls through to the engine documentation instead.
	 */
	getLocalDefinition(document: vscode.TextDocument, position: vscode.Position): vscode.Location | undefined {
		const result = languageProfiler.measure("semantic.definition", () =>
			this.semantic.getDefinition(document.uri.toString(), { offset: document.offsetAt(position) }),
		);
		const target = result.value ? engineSymbolTarget(result.value) : undefined;
		if (target && result.value && isSafeLocalConfidence(result.confidence)) {
			const kind = result.value.kind === "function" ? "method" : result.value.kind === "variable" ? "property" : result.value.kind;
			return new vscode.Location(make_docs_uri(target.className, target.memberName ? doc_symbol_anchor(kind, target.memberName) : undefined), new vscode.Position(0, 0));
		}
		if (!result.value || !isSafeLocalConfidence(result.confidence) || isBuiltinSymbol(result.value))
			return undefined;
		return this.toLocation(result.value);
	}

	/**
	 * Definition from the Zig binding engine.
	 *
	 * It runs after the TypeScript semantic answer and before the engine
	 * documentation fallback, so a same-document declaration the index cannot
	 * resolve still wins over a builtin page with the same name.
	 */
	async getNativeDefinition(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.Location | undefined> {
		const local = await this.getNativeDocumentDefinition(document, position, token);
		if (token.isCancellationRequested) return undefined;
		if (local !== undefined) return local;
		return (await this.workspaceLocations("definition", document, position, true, token))?.[0];
	}

	private async getNativeDocumentDefinition(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.Location | undefined> {
		if (embeddedScriptSource(document.uri) !== undefined) return undefined;
		const source = this.nativeReferences;
		const query = source?.queryDefinition;
		if (source === undefined || query === undefined || source.capabilities.definition !== true) return undefined;
		if (token.isCancellationRequested) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const definition = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested || definition === undefined) return undefined;
			return new vscode.Location(
				document.uri,
				new vscode.Range(
					document.positionAt(definition.range.start.offset),
					document.positionAt(definition.range.end.offset),
				),
			);
		} catch {
			// A missing capability, a stale document or a dead sidecar only
			// removes the native contribution; the engine fallback still answers.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	/**
	 * Hover from the Zig binding engine.
	 *
	 * It runs after the local semantic hover and before the engine fallback, so
	 * a same-document declaration the index cannot resolve still gets outline
	 * metadata instead of an empty answer.
	 */
	async getNativeHover(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.Hover | undefined> {
		const source = this.nativeReferences;
		const query = source?.queryHover;
		if (source === undefined || query === undefined || source.capabilities.hover !== true) return undefined;
		if (token.isCancellationRequested) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const hover = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested || hover === undefined) return undefined;
			const markdown = new vscode.MarkdownString();
			markdown.appendCodeblock(hover.detail.length > 0 ? hover.detail : hover.name, "gdscript");
			if (hover.documentation !== undefined && hover.documentation.length > 0) {
				markdown.appendMarkdown(`\n\n${hover.documentation}`);
			}
			return new vscode.Hover(
				markdown,
				new vscode.Range(
					document.positionAt(hover.range.start.offset),
					document.positionAt(hover.range.end.offset),
				),
			);
		} catch {
			// A missing capability, a stale document or a dead sidecar only
			// removes the native contribution; the engine fallback still answers.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	async getReferences(
		document: vscode.TextDocument,
		position: vscode.Position,
		includeDeclaration: boolean,
		token: vscode.CancellationToken,
	): Promise<vscode.Location[] | undefined> {
		if (token.isCancellationRequested) return undefined;
		const result = languageProfiler.measure("semantic.references", () =>
			this.semantic.getReferences(
				document.uri.toString(),
				{ offset: document.offsetAt(position) },
				includeDeclaration,
			),
		);
		if (result.value && result.confidence === "exact")
			return result.value.map((reference) => this.toReferenceLocation(reference));
		if (token.isCancellationRequested) return undefined;
		const workspace = await this.workspaceLocations("references", document, position, includeDeclaration, token);
		if (token.isCancellationRequested) return undefined;
		const local = await this.nativeReferenceLocations(document, position, includeDeclaration, token);
		if (token.isCancellationRequested) return undefined;
		const native = workspace === undefined ? local : mergeLocations(workspace, local ?? []);
		const fallback = await languageProfiler.measureAsync("lsp.fallback.references", () =>
			this.referencesFallback.provide(document, position, { includeDeclaration }, token),
		);
		if (token.isCancellationRequested) return undefined;
		if (native === undefined) return fallback;
		if (fallback === undefined) return native;
		return mergeLocations(native, fallback);
	}

	/**
	 * Same-document occurrences for editor highlighting.
	 *
	 * The local semantic index answers exactly when it can; otherwise the Zig
	 * binding engine supplies the same-file occurrences. There is no engine
	 * fallback because highlights never cross file boundaries.
	 */
	async getDocumentHighlights(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.DocumentHighlight[] | undefined> {
		if (token.isCancellationRequested) return undefined;
		const result = languageProfiler.measure("semantic.highlights", () =>
			this.semantic.getReferences(document.uri.toString(), { offset: document.offsetAt(position) }, true),
		);
		if (result.value && result.confidence === "exact") {
			return result.value
				.filter((reference) => reference.uri === document.uri.toString())
				.map((reference) => new vscode.DocumentHighlight(this.range(reference.range)));
		}
		return this.nativeHighlights(document, position, token);
	}

	/**
	 * Same-document references from the Zig binding engine. It runs only when
	 * the TypeScript semantic answer is not exact, so an engine-backed or
	 * unresolved result can still gain a precise local answer.
	 */
	private async nativeReferenceLocations(
		document: vscode.TextDocument,
		position: vscode.Position,
		includeDeclaration: boolean,
		token: vscode.CancellationToken,
	): Promise<vscode.Location[] | undefined> {
		const source = this.nativeReferences;
		const query = source?.queryReferences;
		if (source === undefined || query === undefined || source.capabilities.references !== true) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const references = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				includeDeclaration,
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested) return undefined;
			return references.map(
				(reference) =>
					new vscode.Location(
						document.uri,
						new vscode.Range(
							document.positionAt(reference.range.start.offset),
							document.positionAt(reference.range.end.offset),
						),
					),
			);
		} catch {
			// A missing capability, a stale document or a dead sidecar only removes
			// the native contribution; the engine fallback still answers.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	/** Same-document highlights from the Zig binding engine. */
	private async nativeHighlights(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.DocumentHighlight[] | undefined> {
		const source = this.nativeReferences;
		const query = source?.queryHighlights;
		if (source === undefined || query === undefined || source.capabilities.highlights !== true) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const highlights = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested) return undefined;
			return highlights.map(
				(highlight) =>
					new vscode.DocumentHighlight(
						new vscode.Range(
							document.positionAt(highlight.range.start.offset),
							document.positionAt(highlight.range.end.offset),
						),
					),
			);
		} catch {
			// A missing capability, a stale document or a dead sidecar only
			// removes the native contribution; there is no engine fallback.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	/**
	 * Same-document rename edits from the Zig binding engine.
	 *
	 * The sidecar owns the rename plan: it resolves the binding under the
	 * cursor, includes the declaration and every in-document reference, and
	 * validates the replacement identifier before returning edits. It runs only
	 * after the engine fallback has no answer, which keeps cross-file rename
	 * authoritative when Godot is present.
	 */
	private async nativeRenameEdits(
		document: vscode.TextDocument,
		position: vscode.Position,
		newName: string,
		token: vscode.CancellationToken,
	): Promise<vscode.WorkspaceEdit | undefined> {
		const source = this.nativeReferences;
		const rename = source?.renameDocument;
		if (source === undefined || rename === undefined || source.capabilities.rename !== true) return undefined;
		if (token.isCancellationRequested) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const edits = await rename.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				newName,
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested || edits.length === 0) return undefined;
			const edit = new vscode.WorkspaceEdit();
			if (token.isCancellationRequested) return undefined;
			edit.set(
				document.uri,
				edits.map(
					(entry) =>
						new vscode.TextEdit(
							new vscode.Range(
								document.positionAt(entry.range.start.offset),
								document.positionAt(entry.range.end.offset),
							),
							entry.newName,
						),
				),
			);
			return edit;
		} catch {
			// A missing capability, a stale document or a dead sidecar only
			// removes the native contribution; there is no engine fallback left.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	private async workspaceRenameEdits(
		document: vscode.TextDocument,
		range: vscode.Range,
		newName: string,
		token: vscode.CancellationToken,
	): Promise<vscode.WorkspaceEdit | undefined> {
		const locations = await this.workspaceLocations("rename", document, range.start, true, token, newName);
		if (locations === undefined || token.isCancellationRequested) return undefined;
		const targetUri = document.uri.toString();
		const startOffset = document.offsetAt(range.start);
		const endOffset = document.offsetAt(range.end);
		if (!locations.some((location) => location.uri.toString() === targetUri &&
			document.offsetAt(location.range.start) === startOffset && document.offsetAt(location.range.end) === endOffset))
			return undefined;
		const edit = new vscode.WorkspaceEdit();
		for (const location of locations) edit.replace(location.uri, location.range, newName);
		return token.isCancellationRequested ? undefined : edit;
	}

	prepareRename(
		document: vscode.TextDocument,
		position: vscode.Position,
	): { range: vscode.Range; placeholder: string } | undefined {
		const range = wordRange(document, position, this.engineApiMajor);
		if (!range) return undefined;
		const placeholder = document.getText(range);
		if (!isIdentifier(this.engineApiMajor, placeholder)) return undefined;
		return { range, placeholder };
	}

	async getRenameEdits(
		document: vscode.TextDocument,
		position: vscode.Position,
		newName: string,
		token: vscode.CancellationToken,
	): Promise<vscode.WorkspaceEdit | undefined> {
		if (token.isCancellationRequested || !isIdentifier(this.engineApiMajor, newName)) return undefined;
		const range = wordRange(document, position, this.engineApiMajor);
		if (!range)
			return languageProfiler.measureAsync("lsp.fallback.rename", () =>
				this.renameFallback.provide(document, position, newName, token),
			);
		const binding = this.bindings.getBinding(
			document.uri.toString(),
			document.offsetAt(range.start),
			document.getText(range),
		);
		if (binding) {
			const references = this.bindings.findReferences(binding.id);
			if (references.length) {
			return references.reduce<vscode.WorkspaceEdit | undefined>((edit, reference) => {
				if (token.isCancellationRequested) return undefined;
				const next = edit ?? new vscode.WorkspaceEdit();
				next.replace(vscode.Uri.parse(reference.uri), this.range(reference.range), newName);
				return next;
			}, new vscode.WorkspaceEdit());
			}
		}
		const fallback = await languageProfiler.measureAsync("lsp.fallback.rename", () =>
			this.renameFallback.provide(document, position, newName, token),
		);
		if (fallback) return fallback;
		const workspace = await this.workspaceRenameEdits(document, range, newName, token);
		if (workspace) return workspace;
		return this.nativeRenameEdits(document, position, newName, token);
	}

	getHover(document: vscode.TextDocument, position: vscode.Position): vscode.Hover | undefined {
		return languageProfiler.measure("semantic.hover", () => {
			const result = this.semantic.getHover(document.uri.toString(), { offset: document.offsetAt(position) });
			if (result.value && isSafeLocalConfidence(result.confidence))
				return this.hoverForSymbol(this.hydrateHoverSymbol(result.value));
			const range = wordRange(document, position, this.engineApiMajor);
			if (!range) return undefined;
			const binding = this.bindings.getBinding(
				document.uri.toString(),
				document.offsetAt(range.start),
				document.getText(range),
			);
			if (binding && result.confidence === "exact") return this.hoverForBinding(binding);
			return undefined;
		});
	}

	getCompletions(
		document: vscode.TextDocument,
		position: vscode.Position,
		token?: vscode.CancellationToken,
	): vscode.CompletionList | undefined {
		if (token?.isCancellationRequested) return undefined;
		const result = languageProfiler.measure("semantic.completion", () =>
			this.semantic.getCompletions(document.uri.toString(), { offset: document.offsetAt(position) }),
		);
		return this.completionList(document, position, token, result);
	}

	/**
	 * Completion list that keeps the workspace symbol lookup in the sidecar when
	 * the mirror applies. Member completions never touch the workspace table and
	 * stay on the synchronous path, so dot completions keep their latency.
	 */
	async getCompletionsAsync(
		document: vscode.TextDocument,
		position: vscode.Position,
		token?: vscode.CancellationToken,
	): Promise<vscode.CompletionList | undefined> {
		if (token?.isCancellationRequested) return undefined;
		if (!this.symbolMirror || !isGlobalCompletionContext(document, position))
			return this.getCompletions(document, position, token);
		const offset = document.offsetAt(position);
		const word = wordRange(document, position, this.engineApiMajor);
		const prefix = word ? document.getText(word) : "";
		const workspaceSymbols = await this.symbolMirror.workspaceSymbols(prefix);
		if (token?.isCancellationRequested) return undefined;
		// A mirror that cannot answer must not change what the editor shows, so
		// the synchronous index produces the same list it always did.
		if (workspaceSymbols === undefined) return this.getCompletions(document, position, token);
		const result = this.semantic.getCompletionsWithWorkspace(document.uri.toString(), { offset }, workspaceSymbols);
		return this.completionList(document, position, token, result);
	}

	private completionList(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken | undefined,
		result: ReturnType<SemanticQueryEngine["getCompletions"]>,
	): vscode.CompletionList | undefined {
		if (token?.isCancellationRequested) return undefined;
		const items =
			result.value?.map((item, index) => {
				const completion = new vscode.CompletionItem(item.name, bindingKind(item.kind as Binding["kind"]));
				completion.detail =
					item.kind === "function"
						? `${item.name}()${item.returnType ? ` -> ${item.returnType}` : ""}`
						: `${item.kind} ${item.name}${item.type ? `: ${item.type}` : ""}`;
				completion.sortText = completionSortText(item.priority ?? index);
				return completion;
			}) ?? [];
		const completedItems = isGlobalCompletionContext(document, position)
			? (() => {
					const word = wordRange(document, position, this.engineApiMajor);
					const prefix = word ? document.getText(word) : "";
					const existing = new Set(items.map((item) => item.label.toString()));
					const builtins = resolveBuiltinSymbols(prefix).filter(({ builtin }) => !existing.has(builtin.name));
					return items.concat(builtins.map(({ builtin }, index) => {
						const completion = new vscode.CompletionItem(builtin.name, vscode.CompletionItemKind.Function);
						completion.detail = functionSignature(builtin);
						completion.documentation = new vscode.MarkdownString(builtin.description);
						completion.sortText = completionSortText(items.length + index);
						return completion;
					}));
			})()
			: items;
		if (!completedItems.length) return undefined;
		return new vscode.CompletionList(completedItems, false);
	}

	/**
	 * Same-document completion from the Zig binding engine.
	 *
	 * It runs after the local semantic answer and before the Godot fallback, so
	 * a binding the TypeScript index cannot resolve still produces a candidate
	 * list in local mode. Workspace symbols and builtins remain the host's job.
	 */
	async getNativeCompletions(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.CompletionList | undefined> {
		const source = this.nativeReferences;
		const query = source?.queryCompletion;
		if (source === undefined || query === undefined || source.capabilities.completion !== true) return undefined;
		if (token.isCancellationRequested) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const completions = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested || completions.length === 0) return undefined;
			const items = completions.map((completion, index) => {
				const item = new vscode.CompletionItem(completion.name, nativeCompletionKind(completion.kind));
				item.detail = completion.detail;
				item.sortText = completionSortText(index);
				return item;
			});
			return new vscode.CompletionList(items, false);
		} catch {
			// A missing capability, stale document or dead sidecar only removes
			// the native contribution; the Godot fallback still answers.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	getSignatureHelp(
		document: vscode.TextDocument,
		position: vscode.Position,
		token?: vscode.CancellationToken,
	): vscode.SignatureHelp | undefined {
		if (token?.isCancellationRequested) return undefined;
		return languageProfiler.measure("semantic.signatureHelp", () => {
			const before = document.getText(new vscode.Range(new vscode.Position(0, 0), position));
			const call = openCall(before);
			if (!call) return undefined;
			const { name, nameOffset, openOffset } = call;
			const argumentText = before.slice(openOffset + 1);
			const activeParameter = argumentText.trim() ? activeParameterIndex(argumentText) : 0;
			const resolved = this.semantic.getSymbol(document.uri.toString(), { offset: nameOffset });
			if (resolved.value?.kind === "function" && isSafeLocalConfidence(resolved.confidence)) {
				const symbol = this.hydrateHoverSymbol(resolved.value);
				return this.signatureHelpForParameters(symbol.name, symbol.parameters ?? [], symbol.returnType, activeParameter);
			}
			if (this.types.hasMemberAccessAt(document.uri.toString(), nameOffset)) return undefined;
			const builtin = resolveBuiltinSymbol(name);
			if (builtin)
				return this.signatureHelpForParameters(
					builtin.symbol.name,
					builtin.builtin.parameters,
					builtin.builtin.returnType,
					activeParameter,
				);
			const binding = this.bindings.getBinding(document.uri.toString(), nameOffset, name);
			const symbols =
				binding?.kind === "function"
					? [this.symbolForBinding(binding)].filter((symbol): symbol is IndexedSymbol => symbol !== undefined)
					: this.symbols.find(name);
			const functions = symbols.filter((symbol) => symbol.kind === "function");
			if (functions.length !== 1) return undefined;
			const symbol = functions[0];
			return this.signatureHelpForParameters(
				symbol.name,
				symbol.parameters ?? [],
				symbol.returnType,
				activeParameter,
			);
		});
	}

	private signatureHelpForParameters(
		name: string,
		parameters: IndexedParameter[],
		returnType: string | undefined,
		activeParameter: number,
	): vscode.SignatureHelp {
		const signature = new vscode.SignatureInformation(functionSignature({ name, parameters, returnType }));
		signature.parameters = parameters.map(
			(parameter) => new vscode.ParameterInformation(parameterLabel(parameter)),
		);
		const help = new vscode.SignatureHelp();
		help.signatures = [signature];
		help.activeSignature = 0;
		help.activeParameter = Math.min(activeParameter, Math.max(0, signature.parameters.length - 1));
		return help;
	}

	/**
	 * Signature help from the Zig binding engine.
	 *
	 * It runs after the local semantic answer and before the engine fallback,
	 * so a same-document callee the TypeScript index cannot resolve still gets
	 * a parameter list instead of an empty answer.
	 */
	async getNativeSignatureHelp(
		document: vscode.TextDocument,
		position: vscode.Position,
		token: vscode.CancellationToken,
	): Promise<vscode.SignatureHelp | undefined> {
		const source = this.nativeReferences;
		const query = source?.querySignatureHelp;
		if (source === undefined || query === undefined || source.capabilities.signatureHelp !== true) return undefined;
		if (token.isCancellationRequested) return undefined;
		const controller = new AbortController();
		const subscription = token.onCancellationRequested(() => controller.abort());
		try {
			const signature = await query.call(
				source,
				document.uri.toString(),
				document.getText(),
				document.version,
				document.offsetAt(position),
				{ signal: controller.signal },
			);
			if (token.isCancellationRequested || signature === undefined) return undefined;
			const info = new vscode.SignatureInformation(signature.label);
			info.parameters = signature.parameters.map((parameter) => new vscode.ParameterInformation(parameter));
			const help = new vscode.SignatureHelp();
			help.signatures = [info];
			help.activeSignature = 0;
			help.activeParameter = signature.activeParameter;
			return help;
		} catch {
			// A missing capability, a stale document or a dead sidecar only
			// removes the native contribution; the engine fallback still answers.
			return undefined;
		} finally {
			subscription.dispose();
		}
	}

	private hoverForBinding(binding: Binding): vscode.Hover {
		const symbol = this.symbolForBinding(binding);
		if (symbol) return this.hoverForSymbol(symbol);
		const markdown = new vscode.MarkdownString();
		markdown.appendCodeblock(this.bindingLabel(binding), "gdscript");
		return new vscode.Hover(markdown, this.range(binding.declarationRange));
	}

	private hoverForSymbol(symbol: IndexedSymbol): vscode.Hover {
		const builtin = resolveBuiltinSymbol(symbol.name);
		if (builtin && builtin.symbol.uri === symbol.uri) {
			const markdown = new vscode.MarkdownString();
			markdown.appendCodeblock(functionSignature(builtin.builtin), "gdscript");
			markdown.appendMarkdown(`\n\n${builtin.builtin.description}`);
			return new vscode.Hover(markdown);
		}
		const markdown = new vscode.MarkdownString();
		markdown.appendCodeblock(this.symbolLabel(symbol), "gdscript");
		appendDocumentation(markdown, symbol);
		return new vscode.Hover(markdown, this.range(symbol.range));
	}

	/**
	 * Complements a symbol produced by the semantic engine with the metadata only
	 * available on the indexed declaration (parameters and `##` documentation).
	 */
	private hydrateHoverSymbol(symbol: IndexedSymbol): IndexedSymbol {
		const indexed = this.files
			.get(symbol.uri)
			?.symbols.find((candidate) => candidate.range.start.offset === symbol.range.start.offset);
		if (!indexed) return symbol;
		const hydrated: IndexedSymbol = { ...symbol };
		hydrated.parameters = symbol.parameters ?? indexed.parameters;
		hydrated.documentation = symbol.documentation ?? indexed.documentation;
		hydrated.type = symbol.type ?? indexed.type;
		hydrated.returnType = symbol.returnType ?? indexed.returnType;
		hydrated.static = symbol.static ?? indexed.static;
		hydrated.containerName = symbol.containerName ?? indexed.containerName;
		return hydrated;
	}

	private symbolForBinding(binding: Binding): IndexedSymbol | undefined {
		return this.files
			.get(binding.uri)
			?.symbols.find((symbol) => (symbol.nameOffset ?? symbol.range.start.offset) === binding.nameOffset);
	}

	private symbolLabel(symbol: IndexedSymbol): string {
		if (symbol.kind === "function") return functionSignature(symbol);
		if (symbol.kind === "variable" || symbol.kind === "constant")
			return `${symbol.kind} ${symbol.name}${symbol.type ? `: ${symbol.type}` : ""}`;
		if (symbol.containerName) return `${symbol.containerName}.${symbol.name}`;
		return `${symbol.kind} ${symbol.name}`;
	}

	private bindingLabel(binding: Binding): string {
		if (binding.kind === "function")
			return `${binding.name}()${binding.returnType ? ` -> ${binding.returnType}` : ""}`;
		return `${binding.kind} ${binding.name}${binding.type ? `: ${binding.type}` : ""}`;
	}

	private toLocation(symbol: IndexedSymbol): vscode.Location {
		return new vscode.Location(vscode.Uri.parse(symbol.uri), this.range(symbol.range));
	}

	private toReferenceLocation(reference: {
		uri: string;
		range: { start: { line: number; character: number }; end: { line: number; character: number } };
	}): vscode.Location {
		return new vscode.Location(vscode.Uri.parse(reference.uri), this.range(reference.range));
	}

	private range(sourceRange: {
		start: { line: number; character: number };
		end: { line: number; character: number };
	}): vscode.Range {
		return new vscode.Range(
			sourceRange.start.line,
			sourceRange.start.character,
			sourceRange.end.line,
			sourceRange.end.character,
		);
	}

	private scheduleDocument(document: vscode.TextDocument): void {
		if (document.languageId !== "gdscript" || document.uri.scheme !== "file") return;
		this.updateScheduler.enqueue({
			uri: document.uri.toString(),
			source: document.getText(),
			version: document.version,
		});
	}

	private scheduleUri(uri: vscode.Uri): void {
		const key = uri.toString();
		const openDocument = vscode.workspace.textDocuments.find((document) => document.uri.toString() === key);
		if (openDocument) {
			this.scheduleDocument(openDocument);
			return;
		}
		this.updateScheduler.enqueue({ uri: key, version: 0 });
	}

	private async applyScheduledUpdate(update: ScheduledUpdate): Promise<void> {
		if (update.source !== undefined) {
			this.updateText(update.uri, update.source, update.version);
			return;
		}
		const uri = vscode.Uri.parse(update.uri);
		const openDocument = vscode.workspace.textDocuments.find((document) => document.uri.toString() === update.uri);
		if (openDocument) {
			if (openDocument.version >= update.version)
				this.updateText(update.uri, openDocument.getText(), openDocument.version);
			return;
		}
		try {
			const bytes = await vscode.workspace.fs.readFile(uri);
			if (!this.updateScheduler.isCurrent(update)) return;
			this.updateText(update.uri, Buffer.from(bytes).toString("utf8"), update.version);
		} catch {
			if (this.updateScheduler.isCurrent(update)) this.remove(uri);
		}
	}

	private updateText(uri: string, source: string, version = 0): void {
		const previous = this.files.get(uri);
		const previousDependencies = this.dependencies.getDependencies(uri);
		const file = this.files.update(uri, source, version);
		this.dependencies.update(uri);
		const change = classifySemanticChange(
			previous,
			file,
			previousDependencies,
			this.dependencies.getDependencies(uri),
		);
		if (change.kind === "unchanged") return;
		this.invalidateWorkspaceBridge();

		if (change.kind === "api_changed" || change.kind === "file_added") {
			this.symbols.update(uri);
			// The mirror feeds the same answers as the index, so it takes the
			// entries the index just captured. Sending the freshly parsed symbols
			// here would move ranges the index still reports from before a body
			// edit shifted the declarations below it.
			this.symbolMirror?.upsert(uri, this.symbols.fileSymbols(uri));
		}
		if (
			change.kind === "body_changed" ||
			change.kind === "api_changed" ||
			change.kind === "dependency_changed" ||
			change.kind === "file_added"
		) {
			this.references.update(uri);
			this.bindings.update(uri);
		}

		const affected =
			change.kind === "api_changed" || change.kind === "file_added"
				? this.dependencies.getTransitiveDependents(uri)
				: [];
		this.types.invalidate([uri, ...affected]);
		this.semantic.invalidate([uri, ...affected]);
		this.indexChanged.fire(uri);
	}

	private remove(uri: string | vscode.Uri): void {
		const key = typeof uri === "string" ? uri : uri.toString();
		this.invalidateWorkspaceBridge();
		this.updateScheduler.cancel(key);
		const affected = this.dependencies.getTransitiveDependents(key);
		this.dependencies.remove(key);
		this.types.invalidate([key, ...affected]);
		this.semantic.invalidate([key, ...affected]);
		this.bindings.remove(key);
		this.references.remove(key);
		this.symbols.remove(key);
		this.symbolMirror?.remove(key);
		this.files.remove(key);
		this.indexChanged.fire(key);
	}

	/**
	 * Indexes the workspace without monopolizing the extension host thread.
	 *
	 * Every `.gd` file in a project used to be parsed in tight batches; on a
	 * workspace with thousands of scripts that starved the event loop and froze
	 * the language features (and every other extension) for minutes. The scan
	 * now yields whenever the synchronous budget is exhausted, reads files with
	 * bounded concurrency and stops as soon as the service is disposed.
	 */
	private async rebuildWorkspaceIndex(): Promise<void> {
		if (this.disposed) return;
		const generation = ++this.scanGeneration;
		// Ignore Godot's generated import/cache directory as well as dependency and
		// VCS trees; none of these scripts should delay the first project index.
		let files: vscode.Uri[];
		try {
			files = await vscode.workspace.findFiles("**/*.gd", "**/{.git,node_modules,.godot}/**");
		} catch {
			return;
		}
		if (this.disposed || generation !== this.scanGeneration) return;
		const openDocuments = new Map(
			vscode.workspace.textDocuments
				.filter((document) => document.languageId === "gdscript" && document.uri.scheme === "file")
				.map((document) => [document.uri.toString(), document] as const),
		);
		// Open documents are what the user is looking at: index them first so
		// hover/definition/completion work while the rest of the project follows.
		const ordered = [...files].sort((left, right) => {
			const leftOpen = openDocuments.has(left.toString()) ? 0 : 1;
			const rightOpen = openDocuments.has(right.toString()) ? 0 : 1;
			return leftOpen - rightOpen;
		});
		const isCancelled = () => generation !== this.scanGeneration;
		await forEachWithTimeBudget(
			ordered,
			async (uri) => {
				if (isCancelled()) return;
				const openDocument = openDocuments.get(uri.toString());
				if (openDocument) {
					this.updateText(uri.toString(), openDocument.getText(), openDocument.version);
					return;
				}
				try {
					const bytes = await vscode.workspace.fs.readFile(uri);
					if (isCancelled()) return;
					this.updateText(uri.toString(), Buffer.from(bytes).toString("utf8"), 0);
				} catch {
					/* unreadable files are skipped; a later watcher event can retry */
				}
			},
			{ budgetMs: 8, isCancelled },
		);
	}
}
