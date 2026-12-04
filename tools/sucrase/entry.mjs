// Entry point of the Sucrase bundle that tsjs embeds (src/tsjs/sucrase/bundle.js).
// Errors are returned, not thrown, so the Crystal side gets their location.
import { transform } from "sucrase";
import { parse } from "sucrase/dist/esm/parser/index.js";
import { TokenType as tt } from "sucrase/dist/esm/parser/tokenizer/types.js";
import { ContextualKeyword as ck } from "sucrase/dist/esm/parser/tokenizer/keywords.js";

export function transformTypeScript(source, filePath) {
  try {
    const result = transform(source, {
      transforms: ["typescript"],
      // QuickJS-ng supports modern syntax: nothing needs lowering.
      disableESTransforms: true,
      filePath,
    });
    const namespace = findValueNamespace(source);
    if (namespace) return { error: namespace };
    return { code: result.code };
  } catch (error) {
    const loc = error && error.loc;
    return {
      error: {
        message: String((error && error.message) || error),
        line: loc ? loc.line : null,
        column: loc ? loc.column : null,
      },
    };
  }
}

// Sucrase treats every `namespace`/`module` block as types and removes it, so
// a namespace that exports values would vanish and fail at runtime. Find the
// first non-ambient namespace with a value export.
function findValueNamespace(source) {
  if (!/\b(namespace|module)\b/.test(source)) return null;
  const { tokens } = parse(source, false, true, false);
  const isName = (token, keyword) =>
    token && token.type === tt.name && (keyword === undefined || token.contextualKeyword === keyword);
  // Some contextual keywords (declare, enum, abstract) have their own token type.
  const isKeyword = (token, keyword) => token && token.contextualKeyword === keyword;
  const blockEnd = (start) => {
    let depth = 0;
    for (let j = start; j < tokens.length; j++) {
      const type = tokens[j].type;
      if (type === tt.braceL || type === tt.dollarBraceL) depth++;
      else if (type === tt.braceR && --depth === 0) return j;
    }
    return tokens.length;
  };

  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i];
    // Ambient declarations (`declare ...`) have no values: skip their body.
    if (isKeyword(token, ck._declare)) {
      let j = i + 1;
      while (j < tokens.length && tokens[j].type !== tt.semi && tokens[j].type !== tt.braceL) j++;
      if (j < tokens.length && tokens[j].type === tt.braceL) i = blockEnd(j);
      continue;
    }
    const isNamespace = isName(token, ck._namespace) || isName(token, ck._module);
    if (!isNamespace || !isName(tokens[i + 1])) continue;

    let j = i + 1;
    while (j < tokens.length && tokens[j].type !== tt.braceL) j++;
    const end = blockEnd(j);
    let depth = 0;
    for (; j < end; j++) {
      const type = tokens[j].type;
      if (type === tt.braceL || type === tt.dollarBraceL) depth++;
      else if (type === tt.braceR) depth--;
      else if (depth === 1 && type === tt._export) {
        const next = tokens[j + 1];
        const typeOnly = [ck._type, ck._interface, ck._declare, ck._namespace, ck._module]
          .some((keyword) => isKeyword(next, keyword));
        if (!typeOnly) return located(source, token.start,
          "namespaces with values aren't supported (Sucrase removes them); use a module or an object");
      }
    }
  }
  return null;
}

function located(source, offset, message) {
  const before = source.slice(0, offset);
  const line = before.split("\n").length;
  const column = offset - before.lastIndexOf("\n");
  return { message, line, column };
}
