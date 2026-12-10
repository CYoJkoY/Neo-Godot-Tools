import type { SourceRange } from "../analyzer/ast.js";
import type { IndexedSymbolKind } from "../index/symbol.js";

export interface NativeDocumentSymbol {
	readonly name: string;
	readonly detail: string;
	readonly kind: IndexedSymbolKind;
	readonly range: SourceRange;
	readonly nameOffset: number;
	readonly parent: number | null;
}

export interface NativeDocumentResult {
	readonly version: number;
	readonly symbols: readonly NativeDocumentSymbol[];
}

export interface NativeDocumentChanges {
	readonly version: number;
	readonly baseVersion: number;
	readonly changes: readonly { readonly index: number; readonly symbol: NativeDocumentSymbol }[];
}

export interface NativeDocumentDeclarations {
	readonly version: number;
	readonly indices: readonly number[];
}

export interface NativeDocumentReference {
	readonly name: string;
	readonly range: SourceRange;
}

export interface NativeDocumentReferences {
	readonly version: number;
	readonly resolved: boolean;
	readonly references: readonly NativeDocumentReference[];
}

export interface NativeDocumentRenameEdit {
	readonly newName: string;
	readonly range: SourceRange;
}

export interface NativeDocumentRenames {
	readonly version: number;
	readonly resolved: boolean;
	readonly edits: readonly NativeDocumentRenameEdit[];
}

export interface NativeDocumentHighlight {
	readonly range: SourceRange;
}

export interface NativeDocumentHighlights {
	readonly version: number;
	readonly resolved: boolean;
	readonly highlights: readonly NativeDocumentHighlight[];
}

export interface NativeFoldingRange {
	readonly startLine: number;
	readonly endLine: number;
}

export interface NativeFoldingRanges {
	readonly version: number;
	readonly ranges: readonly NativeFoldingRange[];
}

export interface NativeDocumentDefinition {
	readonly name: string;
	readonly range: SourceRange;
}

export interface NativeDocumentDefinitions {
	readonly version: number;
	readonly resolved: boolean;
	readonly definition: NativeDocumentDefinition | null;
}

export interface NativeDocumentHover {
	readonly name: string;
	readonly detail: string;
	readonly documentation?: string;
	readonly kind: string;
	readonly range: SourceRange;
}

export interface NativeDocumentHovers {
	readonly version: number;
	readonly resolved: boolean;
	readonly hover: NativeDocumentHover | null;
}

export interface NativeDocumentSignature {
	readonly label: string;
	readonly parameters: readonly string[];
	readonly activeParameter: number;
	readonly returnType?: string;
}

export interface NativeDocumentSignatures {
	readonly version: number;
	readonly resolved: boolean;
	readonly signature: NativeDocumentSignature | null;
}

export interface NativeDocumentCompletion {
	readonly name: string;
	readonly detail: string;
	readonly kind: string;
}

export interface NativeDocumentCompletions {
	readonly version: number;
	readonly resolved: boolean;
	readonly completions: readonly NativeDocumentCompletion[];
}

export type NativeDocumentResponse =
	| NativeDocumentResult
	| NativeDocumentChanges
	| NativeDocumentDeclarations
	| NativeDocumentReferences
	| NativeDocumentRenames
	| NativeDocumentHighlights
	| NativeFoldingRanges
	| NativeDocumentDefinitions
	| NativeDocumentHovers
	| NativeDocumentSignatures
	| NativeDocumentCompletions;
export type NativeOutcome<T> =
	| { readonly kind: "ok"; readonly value: T }
	| { readonly kind: "error"; readonly message: string };

interface Snapshot extends NativeDocumentResult {
	readonly source: string;
}

export interface NativeDocumentClient {
	symbols(uri: string, source: string, version: number): Promise<readonly NativeDocumentSymbol[]>;
	declarations(
		uri: string,
		source: string,
		version: number,
		parent: number | null,
		name?: string,
	): Promise<NativeOutcome<readonly NativeDocumentSymbol[]>>;
	references(
		uri: string,
		source: string,
		version: number,
		offset: number,
		includeDeclaration: boolean,
	): Promise<NativeOutcome<readonly NativeDocumentReference[]>>;
	rename(
		uri: string,
		source: string,
		version: number,
		offset: number,
		newName: string,
	): Promise<NativeOutcome<readonly NativeDocumentRenameEdit[]>>;
	highlights(
		uri: string,
		source: string,
		version: number,
		offset: number,
	): Promise<NativeOutcome<readonly NativeDocumentHighlight[]>>;
	folding(
		uri: string,
		source: string,
		version: number,
	): Promise<NativeOutcome<readonly NativeFoldingRange[]>>;
	definition(
		uri: string,
		source: string,
		version: number,
		offset: number,
	): Promise<NativeOutcome<NativeDocumentDefinition | undefined>>;
	hover(
		uri: string,
		source: string,
		version: number,
		offset: number,
	): Promise<NativeOutcome<NativeDocumentHover | undefined>>;
	signature(
		uri: string,
		source: string,
		version: number,
		offset: number,
	): Promise<NativeOutcome<NativeDocumentSignature | undefined>>;
	completion(
		uri: string,
		source: string,
		version: number,
		offset: number,
	): Promise<NativeOutcome<readonly NativeDocumentCompletion[]>>;
	close(uri: string): Promise<void>;
}

const matchingLength = (matches: (length: number) => boolean, minimum: number, maximum: number): number => {
	if (minimum >= maximum) return minimum;
	const middle = Math.ceil((minimum + maximum) / 2);
	if (matches(middle)) return matchingLength(matches, middle, maximum);
	return matchingLength(matches, minimum, middle - 1);
};

export const nativeDocumentUpdate = (source: string, previous?: Snapshot): Readonly<Record<string, unknown>> => {
	if (previous === undefined) return { sourceBase64: Buffer.from(source, "utf16le").toString("base64") };
	const shared = Math.min(source.length, previous.source.length);
	const prefix = matchingLength((length) => source.slice(0, length) === previous.source.slice(0, length), 0, shared);
	const suffix = matchingLength(
		(length) => source.slice(source.length - length) === previous.source.slice(previous.source.length - length),
		0,
		shared - prefix,
	);
	return {
		baseVersion: previous.version,
		edit: {
			start: prefix,
			end: previous.source.length - suffix,
			textBase64: Buffer.from(source.slice(prefix, source.length - suffix), "utf16le").toString("base64"),
		},
	};
};

const assembleSnapshot = (
	result: NativeDocumentResponse | null,
	source: string,
	version: number,
	previous: Snapshot | undefined,
): NativeOutcome<Snapshot> => {
	if (result === null || result.version !== version) {
		return { kind: "error", message: "Native document version mismatch." };
	}
	if ("symbols" in result) return { kind: "ok", value: { ...result, source } };
	if (!("changes" in result)) {
		return { kind: "error", message: "Native document result used the declaration query shape." };
	}
	if (
		previous === undefined ||
		result.baseVersion !== previous.version ||
		result.changes.some((change) => change.index >= previous.symbols.length)
	) {
		return { kind: "error", message: "Native outline changes require a matching snapshot." };
	}
	const changed = new Map(result.changes.map((change) => [change.index, change.symbol]));
	const symbols =
		changed.size === 0 ? previous.symbols : previous.symbols.map((symbol, index) => changed.get(index) ?? symbol);
	return { kind: "ok", value: { version, source, symbols } };
};

export const createNativeDocumentClient = (
	request: (method: string, params: Readonly<Record<string, unknown>>) => Promise<NativeDocumentResponse | null>,
): NativeDocumentClient => {
	const snapshots = new Map<string, Snapshot>();
	const pending = new Map<string, Promise<unknown>>();
	const enqueue = <T>(uri: string, run: () => Promise<T>): Promise<T> => {
		const operation = (pending.get(uri) ?? Promise.resolve()).catch(() => undefined).then(run);
		pending.set(uri, operation);
		const cleanup = (): void => {
			if (pending.get(uri) === operation) pending.delete(uri);
		};
		void operation.then(cleanup, cleanup);
		return operation;
	};
	const synchronize = async (
		uri: string,
		source: string,
		version: number,
	): Promise<readonly NativeDocumentSymbol[]> => {
		const previous = snapshots.get(uri);
		if (previous?.source === source && previous.version === version) return previous.symbols;
		const update = nativeDocumentUpdate(
			source,
			previous !== undefined && version > previous.version ? previous : undefined,
		);
		return request("documents/symbols", { uri, version, encoding: "utf16le", ...update })
			.then((result) => {
				const assembled = assembleSnapshot(result, source, version, previous);
				if (assembled.kind === "error") return Promise.reject(new Error(assembled.message));
				snapshots.set(uri, assembled.value);
				return assembled.value.symbols;
			})
			.catch(async (error: unknown) => {
				snapshots.delete(uri);
				await request("documents/close", { uri }).catch(() => undefined);
				return Promise.reject(error);
			});
	};
	return {
		symbols: (uri, source, version) => enqueue(uri, () => synchronize(uri, source, version)),
		declarations: (uri, source, version, parent, name) =>
			enqueue(uri, async () => {
				const symbols = await synchronize(uri, source, version);
				const params = {
					uri,
					version,
					parent,
					...(name === undefined ? {} : { nameBase64: Buffer.from(name, "utf16le").toString("base64") }),
				};
				const result = await request("documents/declarations", params);
				if (result === null || !("indices" in result) || result.version !== version) {
					return { kind: "error", message: "Native declaration query returned a malformed result." };
				}
				if (
					result.indices.some(
						(index, position) =>
							!Number.isSafeInteger(index) ||
							index < 0 ||
							index >= symbols.length ||
							(position > 0 && index <= result.indices[position - 1]) ||
							symbols[index].parent !== parent ||
							(name !== undefined && symbols[index].name !== name),
					)
				) {
					return { kind: "error", message: "Native declaration query returned an invalid symbol index." };
				}
				return { kind: "ok", value: result.indices.map((index) => symbols[index]) };
			}),
		references: (uri, source, version, offset, includeDeclaration) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/references", {
					uri,
					version,
					offset,
					includeDeclaration,
				});
				if (result === null || !("references" in result) || result.version !== version) {
					return { kind: "error", message: "Native reference query returned malformed result." };
				}
				return { kind: "ok", value: result.references };
			}),
		rename: (uri, source, version, offset, newName) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/rename", { uri, version, offset, newName });
				if (result === null || !("edits" in result) || result.version !== version) {
					return { kind: "error", message: "Native rename query returned malformed result." };
				}
				return { kind: "ok", value: result.edits };
			}),
		highlights: (uri, source, version, offset) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/highlights", { uri, version, offset });
				if (result === null || !("highlights" in result) || result.version !== version) {
					return { kind: "error", message: "Native highlight query returned malformed result." };
				}
				return { kind: "ok", value: result.highlights };
			}),
		folding: (uri, source, version) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/foldingRange", { uri, version });
				if (result === null || !("ranges" in result) || result.version !== version) {
					return { kind: "error", message: "Native folding query returned malformed result." };
				}
				return { kind: "ok", value: result.ranges };
			}),
		definition: (uri, source, version, offset) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/definition", { uri, version, offset });
				if (
					result === null ||
					!("definition" in result) ||
					result.version !== version ||
					typeof result.resolved !== "boolean"
				) {
					return { kind: "error", message: "Native definition query returned malformed result." };
				}
				return { kind: "ok", value: result.definition ?? undefined };
			}),
		hover: (uri, source, version, offset) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/hover", { uri, version, offset });
				if (
					result === null ||
					!("hover" in result) ||
					result.version !== version ||
					typeof result.resolved !== "boolean"
				) {
					return { kind: "error", message: "Native hover query returned malformed result." };
				}
				return { kind: "ok", value: result.hover ?? undefined };
			}),
		signature: (uri, source, version, offset) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/signatureHelp", { uri, version, offset });
				if (
					result === null ||
					!("signature" in result) ||
					result.version !== version ||
					typeof result.resolved !== "boolean"
				) {
					return { kind: "error", message: "Native signature query returned malformed result." };
				}
				return { kind: "ok", value: result.signature ?? undefined };
			}),
		completion: (uri, source, version, offset) =>
			enqueue(uri, async () => {
				await synchronize(uri, source, version);
				const result = await request("documents/completion", { uri, version, offset });
				if (
					result === null ||
					!("completions" in result) ||
					result.version !== version ||
					typeof result.resolved !== "boolean"
				) {
					return { kind: "error", message: "Native completion query returned malformed result." };
				}
				return { kind: "ok", value: result.completions };
			}),
		close: (uri) =>
			enqueue(uri, async () => {
				snapshots.delete(uri);
				await request("documents/close", { uri });
			}),
	};
};
