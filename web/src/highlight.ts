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
 * opens one, neither inside a string on its line, is read as if one were opened just before it (the
 * worker sees to it, under the budget: this thread does no work per line but splitting). A
 * string or a Markdown fence open across the start of a hunk is not caught.
 *
 * Once more of a file is shown than its hunks (`expand.ts`), the whole file is there, before and
 * after the change, and is tokenized whole (`highlightWhole`): then nothing is guessed.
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
 * is never drawn other than it reads. The worker sends null for a line it has nothing to colour.
 */
export function checked(tokens: Token[] | null | undefined, text: string): Token[] | null {
  if (tokens == null) return null;
  return tokens.map((t) => t.content).join("") === withoutCr(text) ? tokens : null;
}

/** Highlighting gives up on a file past this many lines. */
export const MAX_FILE_LINES = 5000;
/** How long a file's tokenizing may take once its grammar is loaded. */
export const BUDGET_MS = 2000;
/** How long loading the highlighter and a grammar may take. */
export const LOAD_MS = 30000;
/**
 * A file this long that ran past its budget may have been honest: it is tried once more when it is
 * opened again, not given up on at once.
 */
export const RETRY_LINES = 2000;

/** What the page needs of a worker: a `Worker`, or a test's stand-in for one. */
export interface WorkerLike {
  postMessage(req: Request): void;
  terminate(): void;
  onmessage: ((e: { data: Reply }) => void) | null;
  onerror: ((e: unknown) => void) | null;
}

export type Outcome =
  | { kind: "tokens"; tokens: (Token[] | null)[][] }
  /** Past the budget: the file is plain. */
  | { kind: "timeout" }
  /** The worker or a grammar did not load, or the grammar threw: tried again later. */
  | { kind: "failed" }
  /** No view wants the file any more: dropped from the queue, or its worker ended. */
  | { kind: "cancelled" };

interface Backoff {
  count: number;
  until: number;
}

/**
 * The worker files are tokenized in, one file at a time. A file past its budget ends the worker,
 * and the next file starts another, as does a file no view wants any more. A wait that doubles
 * with each failure, from 2 seconds to 5 minutes, follows a failure: of the worker itself (it
 * could not be made, or failed before it loaded anything) for every language, of a language's
 * grammar for that language.
 */
export class WorkerPool {
  private worker: WorkerLike | null = null;
  private queue: Promise<unknown> = Promise.resolve();
  private next = 0;
  private down: Backoff | null = null;
  private failures = new Map<Lang, Backoff>();

  constructor(
    private readonly make: () => WorkerLike,
    private readonly budgetMs = BUDGET_MS,
    private readonly loadMs = LOAD_MS,
    private readonly now: () => number = () => Date.now(),
  ) {}

  /** The tokens of `texts`; when `signal` aborts, the job is dropped, or its worker ended. */
  run(lang: Lang, texts: string[], signal?: AbortSignal, whole = false): Promise<Outcome> {
    const job = this.queue.then(() =>
      signal?.aborted === true
        ? { kind: "cancelled" as const }
        : this.runOne(lang, texts, signal, whole),
    );
    this.queue = job.catch(() => {});
    return job;
  }

  private end(): void {
    this.worker?.terminate();
    this.worker = null;
  }

  private wait(b: Backoff | null | undefined): Backoff {
    const count = (b?.count ?? 0) + 1;
    return { count, until: this.now() + Math.min(300000, 2000 * 2 ** (count - 1)) };
  }

  private failed(lang: Lang): Outcome {
    this.failures.set(lang, this.wait(this.failures.get(lang)));
    return { kind: "failed" };
  }

  private workerFailed(): Outcome {
    this.down = this.wait(this.down);
    return { kind: "failed" };
  }

  private runOne(
    lang: Lang,
    texts: string[],
    signal: AbortSignal | undefined,
    whole: boolean,
  ): Promise<Outcome> {
    const blocked = (b: Backoff | null | undefined) => b != null && this.now() < b.until;
    if (blocked(this.down) || blocked(this.failures.get(lang)))
      return Promise.resolve({ kind: "failed" });
    let w: WorkerLike;
    try {
      w = this.worker ??= this.make();
    } catch {
      this.worker = null;
      return Promise.resolve(this.workerFailed());
    }
    const id = ++this.next;
    return new Promise<Outcome>((resolve) => {
      let loaded = false;
      let timer = setTimeout(() => {
        this.end();
        settle(this.failed(lang));
      }, this.loadMs);
      const cancel = () => {
        this.end();
        settle({ kind: "cancelled" });
      };
      const settle = (o: Outcome) => {
        clearTimeout(timer);
        signal?.removeEventListener("abort", cancel);
        w.onmessage = null;
        w.onerror = null;
        resolve(o);
      };
      signal?.addEventListener("abort", cancel, { once: true });
      w.onerror = () => {
        this.end();
        settle(loaded ? this.failed(lang) : this.workerFailed());
      };
      w.onmessage = (e) => {
        const r = e.data;
        if (r.id !== id) return;
        if (r.kind === "loaded") {
          loaded = true;
          this.down = null;
          clearTimeout(timer);
          timer = setTimeout(() => {
            this.end();
            settle({ kind: "timeout" });
          }, this.budgetMs);
        } else if (r.kind === "tokens") {
          this.failures.delete(lang);
          settle({ kind: "tokens", tokens: r.tokens });
        } else settle(r.core === true ? this.workerFailed() : this.failed(lang));
      };
      w.postMessage(whole ? { id, lang, texts, whole } : { id, lang, texts });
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

/**
 * Each file's tokens once read, or that it stays plain, for as long as the page is open: opening it
 * again reads nothing.
 */
const cache = new WeakMap<DiffFile, FileTokens | "plain">();
/** Files past `RETRY_LINES` that ran past their budget once. */
const retried = new WeakSet<DiffFile>();
/** Files being read, with how many views want them. */
const reading = new WeakMap<
  DiffFile,
  { tokens: Promise<FileTokens>; wanted: number; stop: AbortController }
>();

function plain(f: DiffFile): FileTokens {
  return f.hunks.map((h) => h.lines.map(() => null));
}

/** The tokens of `f` already read, if they were; plain if it was given up on. */
export function cachedHighlight(f: DiffFile): FileTokens | null {
  const c = cache.get(f);
  return c === undefined ? null : c === "plain" ? plain(f) : c;
}

/**
 * The tokens of each line of each hunk of `f` (null where there are none), in `lang`. Views
 * opening the same file share one reading; once every view that gave a `signal` has aborted it,
 * and none gave none, the reading is dropped, or its worker ended. On this thread a file is only
 * split into its sides and joined back: the work per line, a prelude's included, is the worker's.
 */
export function highlightFile(
  f: DiffFile,
  lang: Lang,
  through: WorkerPool = defaultPool(),
  signal?: AbortSignal,
): Promise<FileTokens> {
  const known = cachedHighlight(f);
  if (known !== null) return Promise.resolve(known);
  let r = reading.get(f);
  if (r === undefined || r.stop.signal.aborted) {
    const stop = new AbortController();
    const tokens = read(f, lang, through, stop.signal);
    const mine = { tokens, wanted: 0, stop };
    reading.set(f, mine);
    void tokens.finally(() => {
      if (reading.get(f) === mine) reading.delete(f);
    });
    r = mine;
  }
  const it = r;
  it.wanted++;
  if (signal !== undefined) {
    const drop = () => {
      if (--it.wanted === 0) it.stop.abort();
    };
    if (signal.aborted) drop();
    else signal.addEventListener("abort", drop, { once: true });
  }
  return it.tokens;
}

async function read(
  f: DiffFile,
  lang: Lang,
  through: WorkerPool,
  signal: AbortSignal,
): Promise<FileTokens> {
  const total = f.hunks.reduce((n, h) => n + h.lines.length, 0);
  if (total > MAX_FILE_LINES) {
    cache.set(f, "plain");
    return plain(f);
  }
  const sides = f.hunks.map(hunkSides);
  const texts: string[] = [];
  for (const s of sides) texts.push(s.old.lines.join("\n"), s.new.lines.join("\n"));
  const outcome = await through.run(lang, texts, signal);
  if (outcome.kind === "timeout") {
    if (total > RETRY_LINES && !retried.has(f)) retried.add(f);
    else cache.set(f, "plain");
  }
  if (outcome.kind !== "tokens") return plain(f);
  const out = f.hunks.map((hunk, hi) => {
    const lines: (Token[] | null)[] = hunk.lines.map(() => null);
    const s = sides[hi];
    if (s === undefined) return lines;
    [s.old, s.new].forEach((side, k) => {
      const tokens = outcome.tokens[2 * hi + k] ?? [];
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

/** The tokens of each line of a whole file, after the change and before it. */
export interface WholeTokens {
  new: (Token[] | null)[];
  old: (Token[] | null)[];
}

/** By the lines after the change, which are one object for as long as they are shown. */
const wholes = new WeakMap<readonly string[], WholeTokens | "plain">();

/** The whole file's tokens already read; null when they were not, or it was given up on. */
export function cachedWhole(after: readonly string[]): WholeTokens | null {
  const c = wholes.get(after);
  return c === undefined || c === "plain" ? null : c;
}

/**
 * The tokens of a whole file in `lang`, `after` the change and `before` it; null when it is past
 * `MAX_FILE_LINES` or its budget, which is remembered, and when `signal` aborted or a load failed,
 * which is not.
 */
export async function highlightWhole(
  after: readonly string[],
  before: readonly string[],
  lang: Lang,
  through: WorkerPool = defaultPool(),
  signal?: AbortSignal,
): Promise<WholeTokens | null> {
  if (wholes.has(after)) return cachedWhole(after);
  if (after.length > MAX_FILE_LINES || before.length > MAX_FILE_LINES) {
    wholes.set(after, "plain");
    return null;
  }
  const texts = [after, before].map((ls) => ls.map(withoutCr).join("\n"));
  const outcome = await through.run(lang, texts, signal, true);
  if (outcome.kind === "timeout") wholes.set(after, "plain");
  if (outcome.kind !== "tokens") return null;
  const side = (ls: readonly string[], k: number) =>
    ls.map((l, i) => checked(outcome.tokens[k]?.[i], l));
  const out = { new: side(after, 0), old: side(before, 1) };
  wholes.set(after, out);
  return out;
}

/** A code block in a review comment, a summary or a note: each line's tokens, null where none. */
export type BlockTokens = (Token[] | null)[];

/** Highlighting gives up on a code block past this many characters, as on a file past its lines. */
export const MAX_BLOCK_CHARS = 100000;
/** How many blocks' tokens are kept: the oldest read is dropped first. */
const MAX_BLOCKS = 500;

const blocks = new Map<string, BlockTokens | "plain">();
const readingBlocks = new Map<string, Promise<BlockTokens | null>>();
const blockKey = (text: string, lang: Lang) => `${lang}\u0000${text}`;

const fenceNames = new Map<string, Lang>([
  ["lean", "lean"],
  ["lean4", "lean"],
  ["md", "markdown"],
  ["markdown", "markdown"],
  ["yaml", "yaml"],
  ["yml", "yaml"],
  ["toml", "toml"],
  ["json", "json"],
  ["python", "python"],
  ["py", "python"],
  ["sh", "shellscript"],
  ["bash", "shellscript"],
  ["shell", "shellscript"],
  ["shellscript", "shellscript"],
  ["zsh", "shellscript"],
  ["typescript", "typescript"],
  ["ts", "typescript"],
  ["tsx", "tsx"],
  ["javascript", "javascript"],
  ["js", "javascript"],
  ["jsx", "jsx"],
  ["nix", "nix"],
]);

/**
 * The language of a fenced code block: the fence's (` ```lean `), or, when it names none or is a
 * suggestion, the language of the file the comment is on (`path`); null for plain text, as for a
 * language this build has no grammar of.
 */
export function fenceLanguage(info: string, path: string | null): Lang | null {
  const name = info.trim().split(/\s+/)[0]?.toLowerCase() ?? "";
  if (name === "" || name === "suggestion") return languageOf(path);
  return fenceNames.get(name) ?? null;
}

/** The tokens of a block already read; null when they were not, or it stays plain. */
export function cachedBlock(text: string, lang: Lang): BlockTokens | null {
  const c = blocks.get(blockKey(text, lang));
  return c === undefined || c === "plain" ? null : c;
}

function keep(key: string, v: BlockTokens | "plain") {
  blocks.set(key, v);
  if (blocks.size > MAX_BLOCKS) {
    const oldest = blocks.keys().next().value;
    if (oldest !== undefined) blocks.delete(oldest);
  }
}

/**
 * The tokens of each line of `text`, a code block, in `lang`, read whole in the worker as a file
 * is; null when it stays plain — past `MAX_FILE_LINES` or `MAX_BLOCK_CHARS`, or its budget, which
 * is remembered, or when a load failed, which is not. The same block shown twice is read once.
 */
export function highlightBlock(
  text: string,
  lang: Lang,
  through: WorkerPool = defaultPool(),
): Promise<BlockTokens | null> {
  const key = blockKey(text, lang);
  const known = blocks.get(key);
  if (known !== undefined) return Promise.resolve(known === "plain" ? null : known);
  const lines = text.split("\n");
  if (text.length > MAX_BLOCK_CHARS || lines.length > MAX_FILE_LINES) {
    keep(key, "plain");
    return Promise.resolve(null);
  }
  let r = readingBlocks.get(key);
  if (r === undefined) {
    r = (async () => {
      const outcome = await through.run(lang, [lines.map(withoutCr).join("\n")], undefined, true);
      if (outcome.kind === "timeout") keep(key, "plain");
      if (outcome.kind !== "tokens") return null;
      const out = lines.map((l, i) => checked(outcome.tokens[0]?.[i], l));
      keep(key, out);
      return out;
    })().finally(() => readingBlocks.delete(key));
    readingBlocks.set(key, r);
  }
  return r;
}