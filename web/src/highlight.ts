/*
 * Syntax highlighting of a diff's lines, by Shiki's TextMate grammars.
 *
 * Nothing of Shiki is in the first bundle, nor on the page's thread: a worker
 * (`highlight.worker.ts`) loads the highlighter, its JavaScript regex engine (no WebAssembly), the
 * two themes and each language's grammar on first use, and tokenizes. A grammar's regular
 * expression can take seconds on a crafted line, so each file has a time budget: past it the worker
 * is ended, the file stays plain text, and the next file gets a new worker. A token is its text and
 * its colours, which the view draws as React elements: text is never markup.
 *
 * Each side of a hunk is tokenized as one text, its old lines (context and deleted) and its new
 * lines (context and added), so that a comment or a string over several lines is read as one
 * within a hunk. A hunk starts from the grammar's initial state: what is between two hunks is not
 * in the diff. A hunk that starts inside a block comment (`/- … -/` in Lean, `/* … *\/` in the
 * C-like languages) is caught where it is cheap to: a side that closes a block comment before it
 * opens one, neither inside a string on its line, is read as if one were opened just before it. A
 * string or a Markdown fence open across the start of a hunk is not caught.
 */

import type { DiffFile, Hunk } from "./diff";
import type { Lang, Reply, Request, Token } from "./highlightCore";

export type { Lang, Token } from "./highlightCore";

const byExtension = new Map<string, Lang>([
  ["lean", "lean"],
  ["md", "markdown"],
  ["markdown", "markdown"],
  ["yml", "yaml"],
  ["yaml", "yaml"],
  ["toml", "toml"],
  ["json", "json"],
  ["py", "python"],
  ["sh", "shellscript"],
  ["bash", "shellscript"],
  ["ts", "typescript"],
  ["mts", "typescript"],
  ["cts", "typescript"],
  ["tsx", "tsx"],
  ["js", "javascript"],
  ["mjs", "javascript"],
  ["cjs", "javascript"],
  ["jsx", "jsx"],
  ["nix", "nix"],
]);

/** The language of a file by its name, or null for plain text. */
export function languageOf(path: string | null): Lang | null {
  if (path === null) return null;
  const base = path.slice(path.lastIndexOf("/") + 1);
  // Lean's lakefiles are `lakefile.lean` and `lakefile.toml`, which the extension covers.
  const dot = base.lastIndexOf(".");
  if (dot <= 0) return null;
  return byExtension.get(base.slice(dot + 1).toLowerCase()) ?? null;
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

/** Whether column `at` of `line` is inside a string: after an odd number of one of `quotes`. */
function inString(line: string, at: number, quotes: string): boolean {
  for (const q of quotes) {
    let n = 0;
    for (let i = line.indexOf(q); i >= 0 && i < at; i = line.indexOf(q, i + 1)) n++;
    if (n % 2 === 1) return true;
  }
  return false;
}

/** Where `token` is first found in `lines` outside a string, as line and column; null if never. */
function firstOutsideString(
  lines: string[],
  token: string,
  quotes: string,
): [number, number] | null {
  for (let l = 0; l < lines.length; l++) {
    const line = lines[l] ?? "";
    for (let i = line.indexOf(token); i >= 0; i = line.indexOf(token, i + 1))
      if (!inString(line, i, quotes)) return [l, i];
  }
  return null;
}

/**
 * What to read before a side of a hunk so that it starts in the right state: the opening of a
 * block comment when the side closes one before it opens one, else nothing. An opening or closing
 * inside a string on its line is not one; a string over several lines is not seen.
 */
export function prelude(lang: Lang, lines: string[]): string | null {
  const c = blockComments[lang];
  if (c === undefined) return null;
  const close = firstOutsideString(lines, c.close, c.quotes);
  if (close === null) return null;
  const open = firstOutsideString(lines, c.open, c.quotes);
  const before =
    open === null || close[0] < open[0] || (close[0] === open[0] && close[1] < open[1]);
  return before ? c.open : null;
}

/** One side of a hunk: its lines, and where each is among the hunk's lines. */
export interface Side {
  lines: string[];
  at: number[];
}

/** `text` without the carriage return a CRLF file's line ends in. */
export function withoutCr(text: string): string {
  return text.endsWith("\r") ? text.slice(0, -1) : text;
}

/**
 * The old side (context and deleted lines) and the new side (context and added) of `h`, each line
 * without a CRLF file's carriage return.
 */
export function hunkSides(h: Hunk): { old: Side; new: Side } {
  const old: Side = { lines: [], at: [] };
  const neu: Side = { lines: [], at: [] };
  h.lines.forEach((l, i) => {
    if (l.kind !== "add") {
      old.lines.push(withoutCr(l.text));
      old.at.push(i);
    }
    if (l.kind !== "del") {
      neu.lines.push(withoutCr(l.text));
      neu.at.push(i);
    }
  });
  return { old, new: neu };
}

/**
 * `tokens` if they are exactly `text` (without a CRLF file's carriage return), else null: a line
 * is never drawn other than it reads.
 */
export function checked(tokens: Token[] | undefined, text: string): Token[] | null {
  if (tokens === undefined) return null;
  return tokens.map((t) => t.content).join("") === withoutCr(text) ? tokens : null;
}

/** Highlighting gives up on a file past this many lines. */
export const MAX_FILE_LINES = 5000;
/** How long a file's tokenizing may take once its grammar is loaded. */
export const BUDGET_MS = 2000;
/** How long loading the highlighter and a grammar may take. */
export const LOAD_MS = 30000;

/** What the page needs of a worker: a `Worker`, or a test's stand-in for one. */
export interface WorkerLike {
  postMessage(req: Request): void;
  terminate(): void;
  onmessage: ((e: { data: Reply }) => void) | null;
  onerror: ((e: unknown) => void) | null;
}

export type Outcome =
  | { kind: "tokens"; tokens: Token[][][] }
  /** Past the budget: the file is plain, and is not tried again. */
  | { kind: "timeout" }
  /** The worker or a grammar did not load: tried again later. */
  | { kind: "failed" };

/**
 * The worker files are tokenized in, one file at a time. A file past its budget ends the worker,
 * and the next file starts another. A language whose loading failed is not tried again before a
 * wait that doubles with each failure, from 2 seconds to 5 minutes.
 */
export class WorkerPool {
  private worker: WorkerLike | null = null;
  private queue: Promise<unknown> = Promise.resolve();
  private next = 0;
  private failures = new Map<Lang, { count: number; until: number }>();

  constructor(
    private readonly make: () => WorkerLike,
    private readonly budgetMs = BUDGET_MS,
    private readonly loadMs = LOAD_MS,
    private readonly now: () => number = () => Date.now(),
  ) {}

  run(lang: Lang, texts: string[]): Promise<Outcome> {
    const job = this.queue.then(() => this.runOne(lang, texts));
    this.queue = job.catch(() => {});
    return job;
  }

  private end(): void {
    this.worker?.terminate();
    this.worker = null;
  }

  private failed(lang: Lang): Outcome {
    const count = (this.failures.get(lang)?.count ?? 0) + 1;
    this.failures.set(lang, {
      count,
      until: this.now() + Math.min(300000, 2000 * 2 ** (count - 1)),
    });
    return { kind: "failed" };
  }

  private runOne(lang: Lang, texts: string[]): Promise<Outcome> {
    const f = this.failures.get(lang);
    if (f !== undefined && this.now() < f.until) return Promise.resolve({ kind: "failed" });
    let w: WorkerLike;
    try {
      w = this.worker ??= this.make();
    } catch {
      this.worker = null;
      return Promise.resolve(this.failed(lang));
    }
    const id = ++this.next;
    return new Promise<Outcome>((resolve) => {
      let timer = setTimeout(() => {
        this.end();
        resolve(this.failed(lang));
      }, this.loadMs);
      const settle = (o: Outcome) => {
        clearTimeout(timer);
        w.onmessage = null;
        w.onerror = null;
        resolve(o);
      };
      w.onerror = () => {
        this.end();
        settle(this.failed(lang));
      };
      w.onmessage = (e) => {
        const r = e.data;
        if (r.id !== id) return;
        if (r.kind === "loaded") {
          clearTimeout(timer);
          timer = setTimeout(() => {
            this.end();
            settle({ kind: "timeout" });
          }, this.budgetMs);
        } else if (r.kind === "tokens") {
          this.failures.delete(lang);
          settle({ kind: "tokens", tokens: r.tokens });
        } else settle(this.failed(lang));
      };
      w.postMessage({ id, lang, texts });
    });
  }
}

let pool: WorkerPool | null = null;

/** The page's pool, its workers made from `highlight.worker.ts`. */
function defaultPool(): WorkerPool {
  pool ??= new WorkerPool(
    () =>
      new Worker(new URL("./highlight.worker.ts", import.meta.url), {
        type: "module",
      }) as unknown as WorkerLike,
  );
  return pool;
}

export type FileTokens = (Token[] | null)[][];

/** Each file's tokens once read, or that it stays plain: opening it again reads nothing. */
const cache = new WeakMap<DiffFile, FileTokens | "plain">();

function plain(f: DiffFile): FileTokens {
  return f.hunks.map((h) => h.lines.map(() => null));
}

/** The tokens of `f` already read, if they were; plain if it was given up on. */
export function cachedHighlight(f: DiffFile): FileTokens | null {
  const c = cache.get(f);
  return c === undefined ? null : c === "plain" ? plain(f) : c;
}

/** The tokens of each line of each hunk of `f` (null where there are none), in `lang`. */
export async function highlightFile(
  f: DiffFile,
  lang: Lang,
  through: WorkerPool = defaultPool(),
): Promise<FileTokens> {
  const known = cachedHighlight(f);
  if (known !== null) return known;
  const total = f.hunks.reduce((n, h) => n + h.lines.length, 0);
  if (total > MAX_FILE_LINES) {
    cache.set(f, "plain");
    return plain(f);
  }
  const sides = f.hunks.map(hunkSides);
  const texts: string[] = [];
  const preludes: (string | null)[] = [];
  for (const s of sides)
    for (const side of [s.old, s.new]) {
      const p = prelude(lang, side.lines);
      preludes.push(p);
      texts.push((p === null ? "" : `${p}\n`) + side.lines.join("\n"));
    }
  const outcome = await through.run(lang, texts);
  if (outcome.kind === "timeout") cache.set(f, "plain");
  if (outcome.kind !== "tokens") return plain(f);
  const out = f.hunks.map((hunk, hi) => {
    const lines: (Token[] | null)[] = hunk.lines.map(() => null);
    const s = sides[hi];
    if (s === undefined) return lines;
    [s.old, s.new].forEach((side, k) => {
      const at = 2 * hi + k;
      const tokens = (outcome.tokens[at] ?? []).slice(preludes[at] === null ? 0 : 1);
      side.at.forEach((i, j) => {
        const line = hunk.lines[i];
        // A context line is on both sides: the new side's reading is kept.
        if (line !== undefined) lines[i] = checked(tokens[j], line.text) ?? lines[i] ?? null;
      });
    });
    return lines;
  });
  cache.set(f, out);
  return out;
}
