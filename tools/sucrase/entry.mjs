// Entry point of the Sucrase bundle that tsjs embeds (src/radbas-tsjs/sucrase/bundle.js).
// Errors are returned, not thrown, so the Crystal side gets their location.
//
// tsjs accepts erasable TypeScript only (like `erasableSyntaxOnly` with
// `verbatimModuleSyntax`): types are removed, nothing is generated, and
// imports are kept as written.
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
      // Imports not marked `type` are kept, even when unused (verbatimModuleSyntax).
      keepUnusedImports: true,
      filePath,
    });
    const error = findNonErasable(source);
    if (error) return { error };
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

const unsupported = (construct, fix) => `${construct} aren't erasable TypeScript and aren't supported; ${fix}`;
const ENUM = unsupported("enums", "use an object with `as const`");
const PARAMETER_PROPERTY = unsupported("parameter properties", "declare the field and assign it in the constructor");
const IMPORT_ALIAS = unsupported("`import x = …` aliases", "use an ES import");
const EXPORT_ASSIGNMENT = unsupported("`export =` assignments", "use `export default`");
const NAMESPACE = unsupported("namespaces with runtime code", "use a module or an object");

// Words that may start a non-erasable construct; most sources have none and
// skip the second parse.
const CANDIDATE = /\benum\b|\bnamespace\b|\bmodule\b|\bconstructor\b|\bimport\s+[^\s='"{*(.]+\s*=|\bexport\s*=/;

const PARAMETER_MODIFIERS = new Set([tt._public, tt._private, tt._protected, tt._readonly, tt._override]);

// Sucrase lowers enums, parameter properties, `import x =` and `export =`,
// and removes every `namespace`/`module` block as if it held only types.
// Returns the first such construct as `{message, line, column}`, or null.
// Ambient declarations (`declare …`) are types and stay allowed.
function findNonErasable(source, offset = 0, whole = source) {
  if (!CANDIDATE.test(source)) return null;
  const { tokens } = parse(source, false, true, false);
  const at = (token, message) => located(whole, offset + token.start, message);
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
    if (token.isType) {
      // Sucrase marks a whole namespace as type tokens: look inside it.
      const isNamespace = isName(token, ck._namespace) || isName(token, ck._module);
      if (!isNamespace || !isName(tokens[i + 1])) continue;
      let j = i + 1;
      while (j < tokens.length && tokens[j].type !== tt.braceL) j++;
      const end = blockEnd(j);
      if (j < end && end < tokens.length) {
        const bodyStart = tokens[j].end;
        const body = source.slice(bodyStart, tokens[end].start);
        const inner = findNonErasable(body, offset + bodyStart, whole);
        if (inner) return inner;
        if (hasRuntimeCode(body)) return at(token, NAMESPACE);
      }
      i = end;
      continue;
    }
    if (token.type === tt._enum) return at(token, ENUM);
    // `import x = …` and `export import x = …`; `import type x = …` is erased.
    if (token.type === tt._import && isName(tokens[i + 1]) && tokens[i + 2] && tokens[i + 2].type === tt.eq) {
      return at(token, IMPORT_ALIAS);
    }
    if (token.type === tt._export && tokens[i + 1] && tokens[i + 1].type === tt.eq) {
      return at(token, EXPORT_ASSIGNMENT);
    }
    // A modifier on a constructor parameter, followed by the name or another
    // modifier: `constructor(private readonly x)`.
    if (isKeyword(token, ck._constructor) && tokens[i + 1] && tokens[i + 1].type === tt.parenL) {
      let depth = 0;
      for (let j = i + 1; j < tokens.length; j++) {
        const type = tokens[j].type;
        if (type === tt.parenL || type === tt.braceL || type === tt.bracketL || type === tt.dollarBraceL) depth++;
        else if (type === tt.parenR || type === tt.braceR || type === tt.bracketR) {
          if (--depth === 0) break;
        } else if (depth === 1 && !tokens[j].isType && PARAMETER_MODIFIERS.has(type)) {
          const next = tokens[j + 1];
          if (next && (next.type === tt.name || PARAMETER_MODIFIERS.has(next.type))) return at(tokens[j], PARAMETER_PROPERTY);
        }
      }
    }
  }
  return null;
}

// Whether a namespace body, parsed on its own, has tokens that aren't types.
function hasRuntimeCode(body) {
  const { tokens } = parse(body, false, true, false);
  return tokens.some((token) => !token.isType && token.type !== tt.semi && token.type !== tt.eof);
}

function located(source, offset, message) {
  const before = source.slice(0, offset);
  const line = before.split("\n").length;
  const column = offset - before.lastIndexOf("\n");
  return { message, line, column };
}
