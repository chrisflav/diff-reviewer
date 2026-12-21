/*
 * The tokenizer itself: Shiki's core, its JavaScript regex engine, the two themes and the grammars.
 * It runs in the highlighting worker (`highlight.worker.ts`), never on the page's thread: a
 * regular expression can take seconds on a crafted line, and only a worker can be stopped then.
 */

import type { HighlighterCore } from "shiki/core";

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

/** A run of a line's text with its colours, light and dark, and its style. */
export interface Token {
  content: string;
  light?: string;
  dark?: string;
  italic: boolean;
  bold: boolean;
}

/**
 * Lines this long or longer are not tokenized (Shiki skips a line whose length is at least its
 * `tokenizeMaxLineLength`): a grammar's time grows fast with a line's length.
 */
export const MAX_LINE_LENGTH = 300;

export const LIGHT_THEME = "github-light-default";
export const DARK_THEME = "github-dark-default";

type Grammar = Parameters<HighlighterCore["loadLanguage"]>[0];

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

/**
 * What the Lean grammar includes for the Markdown in its comments and docstrings. Without a
 * grammar of that scope, the rules that include it (a `--` comment's) match nothing; an empty one
 * leaves the comment a comment, its text unhighlighted.
 */
const leanMarkdown = {
  name: "lean4-markdown",
  scopeName: "source.lean4.markdown",
  patterns: [],
  repository: {},
} as unknown as Grammar;

let core: Promise<HighlighterCore> | null = null;
const loaded = new Map<Lang, Promise<void>>();

/** The highlighter, no grammar loaded. A load that failed is tried again on the next call. */
export function highlighterCore(): Promise<HighlighterCore> {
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
  })().catch((e: unknown) => {
    core = null;
    throw e;
  });
  return core;
}

/** The highlighter with `lang` loaded. A load that failed is tried again on the next call. */
export async function highlighter(lang: Lang): Promise<HighlighterCore> {
  const h = await highlighterCore();
  let load = loaded.get(lang);
  if (load === undefined) {
    load = (async () => {
      if (lang === "lean") await h.loadLanguage(leanMarkdown);
      await h.loadLanguage((await grammars[lang]()).default as Grammar);
    })().catch((e: unknown) => {
      loaded.delete(lang);
      throw e;
    });
    loaded.set(lang, load);
  }
  await load;
  return h;
}

/** Block comments that may be open where a hunk starts, and the quotes of its strings. */
const blockComments: Partial<Record<Lang, { open: string; close: string; quotes: string }>> = {
  lean: { open: "/-", close: "-/", quotes: '"' },
  typescript: { open: "/*", close: "*/", quotes: "\"'`" },
  tsx: { open: "/*", close: "*/", quotes: "\"'`" },
  javascript: { open: "/*", close: "*/", quotes: "\"'`" },
  jsx: { open: "/*", close: "*/", quotes: "\"'`" },
  nix: { open: "/*", close: "*/", quotes: '"' },
};

/**
 * What to read before a side of a hunk so that it starts in the right state: the opening of a
 * block comment when the side closes one before it opens one, else nothing. One pass over each
 * line, in or out of a string by its quotes (a backslash escaping the next character), so that an
 * opening or closing inside a string on its line is not one; a string over several lines is not
 * seen. A line the tokenizer skips (`MAX_LINE_LENGTH` or longer) is skipped here too. It runs in
 * the worker, under the file's time budget.
 *
 * It is a guess, and knows no more of the language than that: a line comment (`-- -/`, `// *\/`)
 * is read as code, and a character literal holding a quote (Lean's `'"'`) as the start of a
 * string. Either may open a block comment that is not there, or miss one that is, for the side of
 * one hunk; the tokens still read as the line does.
 */
export function prelude(lang: Lang, lines: string[]): string | null {
  const c = blockComments[lang];
  if (c === undefined) return null;
  for (const line of lines) {
    if (line.length >= MAX_LINE_LENGTH) continue;
    let quote: string | null = null;
    for (let i = 0; i < line.length; i++) {
      const ch = line.charAt(i);
      if (quote !== null) {
        if (ch === "\\") i++;
        else if (ch === quote) quote = null;
      } else if (c.quotes.includes(ch)) quote = ch;
      else if (line.startsWith(c.close, i)) return c.open;
      else if (line.startsWith(c.open, i)) return null;
    }
  }
  return null;
}

/** The tokens of each line of `text`. */
export function tokenize(h: HighlighterCore, lang: Lang, text: string): Token[][] {
  const out = h.codeToTokensWithThemes(text, {
    lang,
    themes: { light: LIGHT_THEME, dark: DARK_THEME },
    tokenizeMaxLineLength: MAX_LINE_LENGTH,
  });
  return out.map((line) =>
    line.map((t) => {
      const light = t.variants["light"];
      const dark = t.variants["dark"];
      const style = light?.fontStyle ?? 0;
      // Shiki's FontStyle: 1 italic, 2 bold.
      const token: Token = {
        content: t.content,
        italic: (style & 1) !== 0,
        bold: (style & 2) !== 0,
      };
      if (light?.color !== undefined) token.light = light.color;
      if (dark?.color !== undefined) token.dark = dark.color;
      return token;
    }),
  );
}

/**
 * The tokens of each line of `text`: one side of a hunk, read after its prelude when it starts
 * inside a block comment, or a `whole` file, which needs none; null for a line with nothing to colour (one the tokenizer skips, at
 * `MAX_LINE_LENGTH` or longer, or whose tokens have no colour), which the page draws as plain
 * text rather than as spans that would only cost it a layout.
 */
export function tokenizeSide(
  h: HighlighterCore,
  lang: Lang,
  text: string,
  whole = false,
): (Token[] | null)[] {
  const lines = text.split("\n");
  const p = whole ? null : prelude(lang, lines);
  const tokens =
    p === null ? tokenize(h, lang, text) : tokenize(h, lang, `${p}\n${text}`).slice(1);
  // The themes' text colours: a token of them, or of none, is coloured as plain text is.
  const light = h.getTheme(LIGHT_THEME).fg.toLowerCase();
  const dark = h.getTheme(DARK_THEME).fg.toLowerCase();
  const plain = (k: Token) =>
    (k.light === undefined || k.light.toLowerCase() === light) &&
    (k.dark === undefined || k.dark.toLowerCase() === dark) &&
    !k.italic &&
    !k.bold;
  return tokens.map((t, i) =>
    (lines[i] ?? "").length >= MAX_LINE_LENGTH || t.every(plain) ? null : t,
  );
}

/**
 * What the page asks the worker: the texts of a file's hunk sides, each its lines joined, in
 * `lang`.
 */
export interface Request {
  id: number;
  lang: Lang;
  texts: string[];
  /** The texts are whole files: each is read from its start as it is. */
  whole?: boolean;
}

/**
 * What the worker answers: `loaded` once the grammar is (the time budget starts then), then the
 * tokens of each text, or why there are none: `core` when the highlighter itself did not load,
 * which no language can do without.
 */
export type Reply =
  | { id: number; kind: "loaded" }
  | { id: number; kind: "tokens"; tokens: (Token[] | null)[][] }
  | { id: number; kind: "failed"; error: string; core?: boolean };

/** The worker's answer to `req`, through `post`. */
export async function handle(req: Request, post: (r: Reply) => void): Promise<void> {
  try {
    await highlighterCore();
  } catch (e) {
    post({ id: req.id, kind: "failed", error: String(e), core: true });
    return;
  }
  let h: HighlighterCore;
  try {
    h = await highlighter(req.lang);
  } catch (e) {
    post({ id: req.id, kind: "failed", error: String(e) });
    return;
  }
  post({ id: req.id, kind: "loaded" });
  // A grammar that throws on a text is the file's failure, at once, not a stall to the budget.
  let tokens: (Token[] | null)[][];
  try {
    tokens = req.texts.map((t) => tokenizeSide(h, req.lang, t, req.whole));
  } catch (e) {
    post({ id: req.id, kind: "failed", error: String(e) });
    return;
  }
  post({ id: req.id, kind: "tokens", tokens });
}
