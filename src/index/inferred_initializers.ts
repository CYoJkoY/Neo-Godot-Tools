import type { GDScriptToken } from "../analyzer/index.js";

export interface InferredInitializer {
	readonly hintOffset: number;
	readonly expression: readonly GDScriptToken[];
}

interface Statements {
	readonly tokens: GDScriptToken[];
	readonly initializers: InferredInitializer[];
	readonly depth: number;
}

function initializer(tokens: readonly GDScriptToken[]): InferredInitializer | undefined {
	const declaration = tokens.findIndex(
		(token) => token.kind === "identifier" && (token.value === "var" || token.value === "const"),
	);
	if (declaration < 0) return undefined;
	const name = tokens[declaration + 1];
	const operator = tokens[declaration + 2];
	if (name?.kind !== "identifier" || operator?.value !== ":=") return undefined;
	const expression = tokens.slice(declaration + 3);
	return expression.length ? { hintOffset: operator.end - 1, expression } : undefined;
}

function nextStatement(state: Statements, token: GDScriptToken): Statements {
	if (token.kind === "eof" || (state.depth === 0 && (token.kind === "newline" || token.value === ";"))) {
		const inferred = initializer(state.tokens);
		if (inferred) state.initializers.push(inferred);
		return { tokens: [], initializers: state.initializers, depth: 0 };
	}
	if (token.kind === "newline") return state;
	state.tokens.push(token);
	const opening = token.kind === "punctuation" && "([{".includes(token.value);
	const closing = token.kind === "punctuation" && ")]}".includes(token.value);
	return { ...state, depth: Math.max(0, state.depth + Number(opening) - Number(closing)) };
}

export function inferredInitializers(tokens: readonly GDScriptToken[]): readonly InferredInitializer[] {
	return tokens.reduce<Statements>(nextStatement, { tokens: [], initializers: [], depth: 0 }).initializers;
}
