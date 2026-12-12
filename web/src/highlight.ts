/*
 * Syntax highlighting of a diff's lines, by Shiki's TextMate grammars.
 *
 * Nothing of Shiki is in the first bundle: the highlighter, its JavaScript regex engine (no
 * WebAssembly), the two themes and each language's grammar are loaded on first use, a grammar only
 * when a file in it is opened. A token is its text and its colours, which the view draws as React
 * elements: text is never markup.
 *
 * Each side of a hunk is tokenized as one text, its old lines (context and deleted) and its new
 * lines (context and added), so that a comment or a string over several lines is read as one
 * within a hunk. A hunk starts from the grammar's initial state: what is between two hunks is not
 * in the diff. A hunk that starts inside a block comment (`/- … -/` in Lean, `/* … *\/` in the
 * C-like languages) is caught where it is cheap to: a side that closes a block comment before it
 * opens one is read as if one were opened just before it. A string or a Markdown fence open
 * across the start of a hunk is not caught.
 */

import type { DiffFile, Hunk } from "./diff";

export type Lang =
  | "lean"
  | "markdown"
  | "yaml"
  | "toml"
  | "json"
  | "python"
  | "shellscript"
  | "typescript"
  | "tsx"
  | "javascript"
  | "jsx"
  | "nix";

const byExtension: Record<string, Lang> = {
  lean: "lean",
  md: "markdown",
  markdown: "markdown",
  yml: "yaml",
  yaml: "yaml",
  toml: "toml",
  json: "json",
  py: "python",
  sh: "shellscript",
  bash: "shellscript",
  ts: "typescript",
  mts: "typescript",
  cts: "typescript",
  tsx: "tsx",
  js: "javascript",
  mjs: "javascript",
  cjs: "javascript",
  jsx: "jsx",
  nix: "nix",
};

/** The language of a file by its name, or null for plain text. */
export function languageOf(path: string | null): Lang | null {
  if (path === null) return null;
  const base = path.slice(path.lastIndexOf("/") + 1);
  // Lean's lakefiles are `lakefile.lean` and `lakefile.toml`, which the extension covers.
  const dot = base.lastIndexOf(".");
  if (dot <= 0) return null;
  return byExtension[base.slice(dot + 1).toLowerCase()] ?? null;
}

/** Block comments that may be open where a hunk starts. */
const blockComments: Partial<Record<Lang, [string, string]>> = {
  lean: ["/-", "-/"],
  typescript: ["/*", "*/"],
  tsx: ["/*", "*/"],
  javascript: ["/*", "*/"],
  jsx: ["/*", "*/"],
  nix: ["/*", "*/"],
};

/**
 * What to read before a side of a hunk so that it starts in the right state: the opening of a
 * block comment when the side closes one before it opens one, else nothing.
 */
export function prelude(lang: Lang, lines: string[]): string | null {
  const pair = blockComments[lang];
  if (pair === undefined) return null;
  const text = lines.join("\n");
  const close = text.indexOf(pair[1]);
  if (close < 0) return null;
  const open = text.indexOf(pair[0]);
  return open < 0 || close < open ? pair[0] : null;
}

/** One side of a hunk: its lines, and where each is among the hunk's lines. */
export interface Side {
  lines: string[];
  at: number[];
}

/** The old side (context and deleted lines) and the new side (context and added) of `h`. */
export function hunkSides(h: Hunk): { old: Side; new: Side } {
  const old: Side = { lines: [], at: [] };
  const neu: Side = { lines: [], at: [] };
  h.lines.forEach((l, i) => {
    if (l.kind !== "add") {
      old.lines.push(l.text);
      old.at.push(i);
    }
    if (l.kind !== "del") {
      neu.lines.push(l.text);
      neu.at.push(i);
    }
  });
  return { old, new: neu };
}

/** A run of a line's text with its colours, light and dark, and its style. */
export interface Token {
  content: string;
  light?: string;
  dark?: string;
  italic: boolean;
  bold: boolean;
}

/** Highlighting gives up on a file past this many lines, and on a line past this length. */
export const MAX_FILE_LINES = 5000;
export const MAX_LINE_LENGTH = 1000;

export const LIGHT_THEME = "github-light-default";
export const DARK_THEME = "github-dark-default";

const grammars: Record<Lang, () => Promise<{ default: unknown }>> = {
  lean: () => import("@shikijs/langs/lean"),
  markdown: () => import("@shikijs/langs/markdown"),
  yaml: () => import("@shikijs/langs/yaml"),
  toml: () => import("@shikijs/langs/toml"),
  json: () => import("@shikijs/langs/json"),
  python: () => import("@shikijs/langs/python"),
  shellscript: () => import("@shikijs/langs/shellscript"),
  typescript: () => import("@shikijs/langs/typescript"),
  tsx: () => import("@shikijs/langs/tsx"),
  javascript: () => import("@shikijs/langs/javascript"),
  jsx: () => import("@shikijs/langs/jsx"),
  nix: () => import("@shikijs/langs/nix"),
};

type Highlighter = import("shiki/core").HighlighterCore;
type Grammar = Parameters<Highlighter["loadLanguage"]>[0];

let core: Promise<Highlighter> | null = null;
const loading = new Map<Lang, Promise<void>>();

async function highlighter(lang: Lang): Promise<Highlighter> {
  core ??= (async () => {
    const [{ createHighlighterCore }, { createJavaScriptRegexEngine }, light, dark] =
      await Promise.all([
        import("shiki/core"),
        import("shiki/engine/javascript"),
        import("@shikijs/themes/github-light-default"),
        import("@shikijs/themes/github-dark-default"),
      ]);
    return createHighlighterCore({
      themes: [light.default, dark.default],
      langs: [],
      engine: createJavaScriptRegexEngine(),
    });
  })();
  const h = await core;
  let load = loading.get(lang);
  if (load === undefined) {
    load = grammars[lang]().then((g) => h.loadLanguage(g.default as Grammar));
    loading.set(lang, load);
  }
  await load;
  return h;
}

/** The tokens of `lines`, read as one text after `before` (whose own lines are dropped). */
function tokenize(h: Highlighter, lang: Lang, lines: string[], before: string | null): Token[][] {
  const text = (before === null ? "" : `${before}\n`) + lines.join("\n");
  const out = h.codeToTokensWithThemes(text, {
    lang,
    themes: { light: LIGHT_THEME, dark: DARK_THEME },
    tokenizeMaxLineLength: MAX_LINE_LENGTH,
  });
  return out.slice(before === null ? 0 : 1).map((line) =>
    line.map((t) => {
      const light = t.variants["light"];
      const dark = t.variants["dark"];
      const style = light?.fontStyle ?? 0;
      // Shiki's FontStyle: 1 italic, 2 bold.
      const token: Token = { content: t.content, italic: (style & 1) !== 0, bold: (style & 2) !== 0 };
      if (light?.color !== undefined) token.light = light.color;
      if (dark?.color !== undefined) token.dark = dark.color;
      return token;
    }),
  );
}

/** `tokens` if they are exactly `text`, else null: a line is never drawn other than it reads. */
export function checked(tokens: Token[] | undefined, text: string): Token[] | null {
  if (tokens === undefined) return null;
  return tokens.map((t) => t.content).join("") === text ? tokens : null;
}

/** The tokens of each line of each hunk of `f` (null where there are none), in `lang`. */
export async function highlightFile(f: DiffFile, lang: Lang): Promise<(Token[] | null)[][]> {
  const total = f.hunks.reduce((n, h) => n + h.lines.length, 0);
  if (total > MAX_FILE_LINES) return f.hunks.map((h) => h.lines.map(() => null));
  const h = await highlighter(lang);
  return f.hunks.map((hunk) => {
    const sides = hunkSides(hunk);
    const out: (Token[] | null)[] = hunk.lines.map(() => null);
    for (const side of [sides.old, sides.new]) {
      const tokens = tokenize(h, lang, side.lines, prelude(lang, side.lines));
      side.at.forEach((i, k) => {
        const line = hunk.lines[i];
        // A context line is on both sides: the new side's reading is kept.
        if (line !== undefined) out[i] = checked(tokens[k], line.text) ?? out[i] ?? null;
      });
    }
    return out;
  });
}
