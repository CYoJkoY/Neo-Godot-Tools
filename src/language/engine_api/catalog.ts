import type { IndexedSymbol } from "../../index/symbol.js";
import type { EngineApiData, EngineClassData } from "./schema.js";
import godot3 = require("./data/godot3.json");
import godot4 = require("./data/godot4.json");

const RANGE = { start: { line: 0, character: 0, offset: 0 }, end: { line: 0, character: 0, offset: 0 } };
const PREFIX = "gdscript://engine/";

export interface EngineApi {
	readonly version: string;
	readonly classes: readonly EngineClassData[];
	getClass(name: string): IndexedSymbol | undefined;
	getMembers(name: string): IndexedSymbol[];
	getOwnMembers(name: string): IndexedSymbol[];
	getGlobals(prefix: string): IndexedSymbol[];
}

export function engineSymbolTarget(symbol: IndexedSymbol): { readonly className: string; readonly memberName?: string } | undefined {
	if (!symbol.uri.startsWith(PREFIX)) return undefined;
	const [, className, memberName] = symbol.uri.slice(PREFIX.length).split("/").map(decodeURIComponent);
	return { className, memberName };
}

export function createEngineApi(data: EngineApiData): EngineApi {
	const classes = new Map(data.classes.map((entry) => [entry.name, entry]));
	const ownCache = new Map<string, IndexedSymbol[]>();
	const memberCache = new Map<string, IndexedSymbol[]>();
	const uri = (name: string, member?: string): string => `${PREFIX}${data.version}/${encodeURIComponent(name)}${member ? `/${encodeURIComponent(member)}` : ""}`;
	const getClass = (name: string): IndexedSymbol | undefined => {
		const entry = classes.get(name);
		return entry ? { name, kind: "class", uri: uri(name), range: RANGE, documentation: entry.documentation } : undefined;
	};
	const getOwnMembers = (name: string): IndexedSymbol[] => {
		const cached = ownCache.get(name);
		if (cached) return cached;
		const members = classes.get(name)?.members.map((member): IndexedSymbol => ({
			name: member.name, kind: member.kind, uri: uri(name, member.name), range: RANGE,
			containerName: name, type: member.type, returnType: member.returnType, parameters: member.parameters,
			static: member.static, documentation: member.documentation,
		})) ?? [];
		ownCache.set(name, members);
		return members;
	};
	const collect = (name: string, visited: ReadonlySet<string>): IndexedSymbol[] => {
		if (visited.has(name)) return [];
		const entry = classes.get(name);
		if (!entry) return [];
		const own = getOwnMembers(name);
		const ownNames = new Set(own.map((member) => member.name));
		return [...own, ...collect(entry.inherits, new Set([...visited, name])).filter((member) => !ownNames.has(member.name))];
	};
	const getMembers = (name: string): IndexedSymbol[] => {
		const baseName = name.replace(/\[.*\]$/, "");
		const cached = memberCache.get(baseName);
		if (cached) return cached;
		const [owner, enumeration] = baseName.split(".");
		const members = enumeration
			? getOwnMembers(owner).filter((member) => member.kind === "constant" && member.type === baseName)
			: collect(baseName, new Set());
		memberCache.set(baseName, members);
		return members;
	};
	return {
		version: data.version, classes: data.classes, getClass, getMembers, getOwnMembers,
		getGlobals: (prefix) => [
			...getOwnMembers("@GlobalScope"), ...getOwnMembers("@GDScript"),
			...data.classes.filter((entry) => !entry.name.startsWith("@")).flatMap((entry) => getClass(entry.name) ?? []),
		].filter((symbol) => symbol.name.startsWith(prefix)),
	};
}

const catalogs = new Map<number, EngineApi>();

export function getEngineApi(major = 4): EngineApi {
	const target = major === 3 ? 3 : 4;
	const cached = catalogs.get(target);
	if (cached) return cached;
	const raw = target === 3 ? godot3 : godot4;
	const data = raw as EngineApiData;
	const catalog = createEngineApi(data);
	catalogs.set(target, catalog);
	return catalog;
}
