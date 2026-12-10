import * as vscode from "vscode";
import type {
	CancellationToken,
	Disposable,
	Event,
	InlayHint,
	InlayHintsProvider,
	Position,
	TextDocument,
} from "vscode";
import { inferredInitializers } from "../index/inferred_initializers";
import { tokensFor } from "../index/token_cache";
import type { LanguageService } from "../language/service";
import { SceneParser } from "../scene_tools";
import { get_configuration } from "../utils";
import { RESOURCE_SELECTOR } from "./selectors";

export type InlayHintSource = Pick<LanguageService, "ensureDocumentIndexed" | "files" | "types" | "onDidChangeIndex">;

function buildHint(start: Position, type: string): InlayHint {
	const hint = new vscode.InlayHint(start, type, vscode.InlayHintKind.Type);
	hint.paddingLeft = true;
	hint.paddingRight = true;
	hint.textEdits = [vscode.TextEdit.insert(start, ` ${type} `)];
	return hint;
}

export async function gdscriptHints(
	document: TextDocument,
	range: vscode.Range,
	token: CancellationToken,
	service: InlayHintSource | undefined,
): Promise<InlayHint[]> {
	if (token.isCancellationRequested || !service || !get_configuration("inlayHints.gdscript", true)) return [];
	const version = document.version;
	await service.ensureDocumentIndexed(document);
	if (token.isCancellationRequested || document.version !== version) return [];
	const uri = document.uri.toString();
	const file = service.files.get(uri);
	if (!file || file.source !== document.getText()) return [];
	const start = document.offsetAt(range.start);
	const end = document.offsetAt(range.end);
	return inferredInitializers(tokensFor(uri, file.source, file.sourceFingerprint))
		.filter((inferred) => inferred.hintOffset >= start && inferred.hintOffset < end)
		.flatMap((inferred) => {
			if (token.isCancellationRequested) return [];
			const type = service.types.resolveInitializer(uri, inferred.expression);
			return type && /^[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*(?:\[.*\])?$/.test(type.name)
				? [buildHint(document.positionAt(inferred.hintOffset), type.name)] : [];
		});
}

const EXTERNAL_RESOURCE_PATTERN = /ExtResource\(\s?"?(\w+)\s?"?\)/g;
const SUB_RESOURCE_PATTERN = /SubResource\(\s?"?(\w+)\s?"?\)/g;

/** Hints the resolved type of every `ExtResource`/`SubResource` id in a scene. */
export function sceneHints(
	document: TextDocument,
	text: string,
	textStartOffset: number,
	parser: SceneParser,
): InlayHint[] {
	const scene = parser.parse_scene(document);
	const resourceIds = (pattern: RegExp): Array<[string, Position]> =>
		Array.from(text.matchAll(pattern), (match) => [
			match[1],
			document.positionAt(textStartOffset + match.index + match[0].length),
		]);
	const makeHint = (label: string, position: Position): InlayHint => {
		const hint = new vscode.InlayHint(position, label, vscode.InlayHintKind.Type);
		hint.paddingLeft = true;
		return hint;
	};
	return [
		...resourceIds(EXTERNAL_RESOURCE_PATTERN).map(([id, end]) => {
			const resource = scene.externalResources.get(id);
			return makeHint(`${resource?.type}: "${resource?.path}"`, end);
		}),
		...resourceIds(SUB_RESOURCE_PATTERN).map(([id, end]) => makeHint(`${scene.subResources.get(id)?.type}`, end)),
	];
}

const REFRESH_DELAY_MS = 250;

export interface GDInlayHintsProvider extends InlayHintsProvider, Disposable {
	readonly onDidChangeInlayHints: Event<void>;
}

export interface InlayHintOptions {
	readonly languageService?: InlayHintSource;
	readonly refreshDelayMs?: number;
}

export function createInlayHintsProvider(
	context: vscode.ExtensionContext,
	options: InlayHintOptions = {},
): GDInlayHintsProvider {
	const parser = new SceneParser();
	const onDidChangeInlayHints = new vscode.EventEmitter<void>();
	const refresh: { timer?: ReturnType<typeof setTimeout> } = {};

	const scheduleRefresh = (): void => {
		if (refresh.timer) clearTimeout(refresh.timer);
		refresh.timer = setTimeout(() => {
			refresh.timer = undefined;
			onDidChangeInlayHints.fire();
		}, options.refreshDelayMs ?? REFRESH_DELAY_MS);
	};
	const changes = [
		options.languageService?.onDidChangeIndex(scheduleRefresh),
		vscode.workspace.onDidChangeTextDocument((event) => {
			if (event.document.languageId === "gdscene" || event.document.languageId === "gdresource") scheduleRefresh();
		}),
		vscode.workspace.onDidChangeConfiguration((event) => {
			if (event.affectsConfiguration("neoGodotTools.inlayHints")) scheduleRefresh();
		}),
	];
	const provider: GDInlayHintsProvider = {
		onDidChangeInlayHints: onDidChangeInlayHints.event,
		provideInlayHints(document, range, token): Promise<InlayHint[]> | InlayHint[] {
			if (document.languageId === "gdscript") return gdscriptHints(document, range, token, options.languageService);
			if (!get_configuration("inlayHints.gdresource", true)) return [];
			return sceneHints(document, document.getText(range), document.offsetAt(range.start), parser);
		},
		dispose(): void {
			if (refresh.timer) clearTimeout(refresh.timer);
			refresh.timer = undefined;
			changes.map((change) => change?.dispose());
			onDidChangeInlayHints.dispose();
		},
	};

	context.subscriptions.push(vscode.languages.registerInlayHintsProvider(RESOURCE_SELECTOR, provider), provider);
	return provider;
}
