import * as vscode from 'vscode';

// Odin emits package-level globals as `pkg::name` symbols in DWARF, which
// debuggers cannot resolve from the bare identifier used in Odin source.
// Rewrite the debug hover expression to the debugger symbol name instead.

const IDENTIFIER = /[A-Za-z_]\w*/;
const HOVER_EXPRESSION = /[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*/g;
const PACKAGE_DECL = /^package\s+([A-Za-z_]\w*)/m;
// `name: Type`, `a, b: Type`, `name := value` (but not `name :: ...`).
const GLOBAL_VARIABLE_DECL = /^[A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*\s*:(?!:)/;

export class DebugSymbolProvider implements vscode.EvaluatableExpressionProvider {
	async provideEvaluatableExpression(
		document: vscode.TextDocument,
		position: vscode.Position,
	): Promise<vscode.EvaluatableExpression | undefined> {
		const session = vscode.debug.activeDebugSession;
		const range = document.getWordRangeAtPosition(position, IDENTIFIER);
		if (session?.type === 'cppdbg' && range) {
			const name = document.getText(range);
			const packageName = await packageScopedVariablePackage(document, position);
			if (packageName) {
				// gdb only resolves Odin's literal `pkg::name` symbol when quoted.
				return new vscode.EvaluatableExpression(range, `'${packageName}::${name}'`);
			}
		}

		// VS Code's built-in word-under-cursor fallback only runs when no
		// EvaluatableExpressionProvider is registered, so mirror it here.
		return defaultHoverExpression(document, position);
	}
}

async function packageScopedVariablePackage(
	document: vscode.TextDocument,
	position: vscode.Position,
): Promise<string | undefined> {
	const locations = await vscode.commands.executeCommand<any[]>(
		'vscode.executeDefinitionProvider',
		document.uri,
		position,
	);
	const location = locations?.[0];
	const uri: vscode.Uri | undefined = location?.targetUri ?? location?.uri;
	const range: vscode.Range | undefined = location?.targetSelectionRange ?? location?.range;
	if (!uri || !range || range.start.character !== 0) {
		return undefined;
	}

	const definition = await vscode.workspace.openTextDocument(uri);
	if (!GLOBAL_VARIABLE_DECL.test(definition.lineAt(range.start.line).text)) {
		return undefined;
	}
	return PACKAGE_DECL.exec(definition.getText())?.[1];
}

function defaultHoverExpression(
	document: vscode.TextDocument,
	position: vscode.Position,
): vscode.EvaluatableExpression | undefined {
	const line = document.lineAt(position.line).text;
	for (const match of line.matchAll(HOVER_EXPRESSION)) {
		const start = match.index!;
		const end = start + match[0].length;
		if (position.character < start || position.character > end) {
			continue;
		}

		const text = match[0];
		let length = position.character - start;
		while (length < text.length && text[length] !== '.') {
			length++;
		}
		return new vscode.EvaluatableExpression(new vscode.Range(position.line, start, position.line, start + length));
	}
	return undefined;
}
