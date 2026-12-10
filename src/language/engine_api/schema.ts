import type { IndexedParameter, IndexedSymbol } from "../../index/symbol.js";

export interface EngineMemberData {
	readonly name: string;
	readonly kind: IndexedSymbol["kind"];
	readonly type?: string;
	readonly returnType?: string;
	readonly parameters?: IndexedParameter[];
	readonly static?: boolean;
	readonly documentation?: string;
	readonly enum?: string;
}

export interface EngineClassData {
	readonly name: string;
	readonly inherits: string;
	readonly documentation: string;
	readonly members: readonly EngineMemberData[];
	readonly constructors?: readonly EngineMemberData[];
}

export interface EngineApiData {
	readonly schemaVersion: 1;
	readonly version: string;
	readonly revision: string;
	readonly classes: readonly EngineClassData[];
}
