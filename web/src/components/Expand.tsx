import { memo, useCallback, useLayoutEffect, useEffect, useMemo, useRef, useState } from "react";
import { displayPath, type DiffFile } from "../diff";
import {
  expand,
  gapsOf,
  MAX_WHOLE_LINES,
  oldLines,
  reads,
  sourceOf,
  stepsOf,
  type Gap,
  type Run,
  type Shown,
  type Source,
  type Way,
} from "../expand";
import {
  cachedWhole,
  highlightWhole,
  languageOf,
  type Token,
  type WholeTokens,
} from "../highlight";
import { Highlighted } from "./Highlighted";

/** Where the lines a diff leaves out are had: the file at the head the diff is of. */
export interface FileSource {
  /** The text of the file the diff names `path` on its new side; rejects with why it is not to be had. */
  load: (path: string) => Promise<string>;
  /** The file on GitHub, at that commit. */
  url: (path: string) => string | null;
}

/** What an expanded line's number says on hover, where the diff's own lines take comments. */
export const NOT_IN_DIFF =
  "Not a line of the diff: GitHub takes comments only on the lines of the diff's hunks.";

/** The gap a control is on, or the whole file. */
type Place = number | "file";

interface State {
  of: DiffFile;
  source: Source | null;
  shown: Shown[];
  busy: Place | null;
  error: { at: Place; why: string } | null;
  /** What was last shown, for a screen reader. */
  said: string;
}

const none: Shown = { top: 0, bottom: 0 };

function fresh(of: DiffFile): State {
  return {
    of,
    source: null,
    shown: Array.from({ length: of.hunks.length + 1 }, () => none),
    busy: null,
    error: null,
    said: "",
  };
}

/** What one expansion must leave as it was, measured just before it is drawn. */
interface Before {
  /** The row to keep where it is on the screen, and where that was. */
  keep: { row: Element; top: number } | null;
  at: Place;
  /** The line to put focus on when its button is gone. */
  line: number | null;
}

export interface Expansion {
  gaps: (Gap | null)[];
  shown: Shown[];
  source: Source | null;
  busy: Place | null;
  error: State["error"];
  said: string;
  /** Whether all of the file is shown. */
  whole: boolean;
  /** Whether the file turned out to have no lines but the diff's. */
  nothing: boolean;
  step: (at: number, way: Way) => void;
  /** Show all of the file, or its diff alone again. */
  toggleWhole: () => void;
  body: React.RefObject<HTMLTableSectionElement>;
  url: string | null;
}

/**
 * How much more of `file` is shown than its diff, and the steps to show more. The file is asked for
 * at the first step, once. Null when there is nothing to expand, or nowhere to have it from.
 */
export function useExpansion(file: DiffFile, from: FileSource | undefined): Expansion | null {
  const [state, setState] = useState<State>(() => fresh(file));
  // Another version of the file starts from its diff again.
  if (state.of !== file) setState(fresh(file));
  const now = state.of === file ? state : fresh(file);
  const total = now.source?.lines.length ?? null;
  const gaps = useMemo(
    () => (from === undefined ? null : gapsOf(file, total)),
    [file, from, total],
  );
  const body = useRef<HTMLTableSectionElement>(null);
  const before = useRef<Before | null>(null);
  const latest = useRef(now);
  latest.current = now;
  const busy = useRef<DiffFile | null>(null);
  const live = useRef(true);
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);

  const gapRow = (at: number) =>
    body.current?.querySelector(`:scope > tr[data-gap="${at}"]`) ?? null;

  const path = displayPath(file);
  const run = useCallback(
    async (at: Place, apply: (source: Source) => void) => {
      if (from === undefined || busy.current === file) return;
      let source = latest.current.source;
      const patch = (p: Partial<State>) => {
        if (live.current) setState((s) => (s.of === file ? { ...s, ...p } : s));
      };
      if (source === null) {
        busy.current = file;
        patch({ busy: at, error: null });
        try {
          source = sourceOf(await from.load(path));
          if (!reads(file, source) || gapsOf(file, source.lines.length) === null)
            throw new Error("the file GitHub gave is not the one this diff is of.");
        } catch (e) {
          patch({ busy: null, error: { at, why: e instanceof Error ? e.message : String(e) } });
          return;
        } finally {
          if (busy.current === file) busy.current = null;
        }
      }
      if (live.current && latest.current.of === file) apply(source);
    },
    [file, from, path],
  );

  const step = useCallback(
    (at: number, way: Way) =>
      void run(at, (source) => {
        const gap = gapsOf(file, source.lines.length)?.[at] ?? null;
        const done = { source, busy: null, error: null };
        if (gap === null) {
          // The diff ended where the file does: the row of the button goes, and focus with it.
          before.current = { keep: null, at, line: null };
          setState((s) => ({ ...s, ...done, said: `${path} has no more lines.` }));
          return;
        }
        const was = latest.current.shown[at] ?? none;
        const { shown, added } = expand(gap, was, way);
        // The last lines of a gap are read from the hunk below, which the button is over, unless
        // the gap was opened from the one above alone; past the last hunk there is none below.
        const upwards =
          way === "up" ||
          (way === "all" && at < file.hunks.length && (was.bottom > 0 || was.top === 0));
        const row = upwards ? (gapRow(at)?.nextElementSibling ?? null) : null;
        before.current = {
          keep: row === null ? null : { row, top: row.getBoundingClientRect().top },
          at,
          line: upwards ? added.to : added.from,
        };
        setState((s) => ({
          ...s,
          ...done,
          shown: s.shown.map((x, i) => (i === at ? shown : x)),
          said: `${linesText(added)} of ${path} shown.`,
        }));
      }),
    [file, path, run],
  );

  const whole =
    now.source !== null &&
    gaps !== null &&
    gaps.every((g, i) => g === null || stepsOf(g, now.shown[i] ?? none, i, gaps.length).length === 0);

  const toggleWhole = useCallback(() => {
    if (whole) {
      setState((s) => ({ ...s, shown: fresh(file).shown, said: `Only the diff of ${path} shown.` }));
      return;
    }
    void run("file", (source) => {
      const n = source.lines.length;
      if (gapsOf(file, n)?.every((g) => g === null) === true) {
        before.current = { keep: null, at: "file", line: null };
        const said = `${path} has no more lines than its diff shows.`;
        setState((s) => ({ ...s, source, busy: null, error: null, said }));
        return;
      }
      if (n > MAX_WHOLE_LINES) {
        const why = `the file has ${n} lines, too many to show at once; expand it step by step.`;
        setState((s) => ({ ...s, source, busy: null, error: { at: "file", why } }));
        return;
      }
      setState((s) => ({
        ...s,
        source,
        busy: null,
        error: null,
        shown: s.shown.map(() => ({ top: n, bottom: 0 })),
        said: `All ${n} lines of ${path} shown.`,
      }));
    });
  }, [file, path, run, whole]);

  // Before the page is painted: the hunk read stays where it is when lines go in above it, and
  // focus stays by the button pressed when the step took that away.
  useLayoutEffect(() => {
    const b = before.current;
    before.current = null;
    if (b === null || body.current === null) return;
    if (b.keep !== null && b.keep.row.isConnected) {
      const by = b.keep.row.getBoundingClientRect().top - b.keep.top;
      if (by !== 0) window.scrollBy(0, by);
    }
    const a = document.activeElement;
    if (a !== null && a !== document.body && a.isConnected) return;
    const next =
      b.at === "file"
        ? body.current.closest("details")?.querySelector(".file-lines .all-shown")
        : (gapRow(b.at)?.querySelector("button") ??
          (b.line === null
            ? body.current.lastElementChild
            : body.current.querySelector(`:scope > tr[data-expanded="${b.line}"]`)));
    if (!(next instanceof HTMLElement)) return;
    // A row takes focus only when it says so.
    if (!next.hasAttribute("tabindex") && next.tagName === "TR") next.tabIndex = -1;
    next.focus({ preventScroll: true });
  }, [now.shown, now.source]);

  if (gaps === null || from === undefined) return null;
  // Nothing left out, as the diff alone tells. When only the file did, that is said (`nothing`).
  const nothing = gaps.every((g) => g === null);
  if (nothing && now.source === null) return null;
  return {
    gaps,
    shown: now.shown,
    source: now.source,
    busy: now.busy,
    error: now.error,
    said: now.said,
    whole,
    nothing,
    step,
    toggleWhole,
    body,
    url: from.url(path),
  };
}

function linesText(r: Run | { from: number; to: number | null }): string {
  if (r.to === null) return `lines from ${r.from} on`;
  return r.from === r.to ? `line ${r.from}` : `lines ${r.from}–${r.to}`;
}

const arrows = {
  down: "M6 2v8M3 7l3 3 3-3",
  up: "M6 10V2M3 5l3-3 3 3",
  all: "M6 1v10M3.5 3.5 6 1l2.5 2.5M3.5 8.5 6 11l2.5-2.5",
} as const;

/** The row between two hunks, above the first or below the last: its steps, and a hunk's header. */
export function GapRow({
  expansion,
  at,
  path,
  header,
}: {
  expansion: Expansion;
  at: number;
  path: string;
  header: string;
}) {
  const { gaps, shown, busy, error, step, url } = expansion;
  const gap = gaps[at] ?? null;
  const steps = gap === null ? [] : stepsOf(gap, shown[at] ?? none, at, gaps.length);
  const last = gaps.length - 1;
  return (
    <tr className="hunk" data-gap={at}>
      <td colSpan={2} className="steps">
        <div>
          {steps.map(({ way, from, to }) => (
            <button
              key={way}
              type="button"
              className="step"
              aria-label={`Show ${linesText({ from, to })} of ${path}`}
              title={`Show ${linesText({ from, to })}`}
              aria-disabled={busy !== null}
              onClick={() => step(at, way)}
            >
              <svg viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
                <path d={arrows[way !== "all" ? way : at === 0 ? "up" : at === last ? "down" : way]} />
              </svg>
            </button>
          ))}
        </div>
      </td>
      <td className="data">
        {header}
        {busy === at && <span className="mute"> Loading the file…</span>}
        {error !== null && error.at === at && <StepError why={error.why} url={url} />}
      </td>
    </tr>
  );
}

function StepError({ why, url }: { why: string; url: string | null }) {
  return (
    <span className="step-error" role="alert">
      No more could be shown: {why.replace(/\.$/, "")}.{" "}
      {url !== null && (
        <a href={url} target="_blank" rel="noopener noreferrer">
          Open the file on GitHub
        </a>
      )}
    </span>
  );
}

/** Over a file's lines: all of it at once, or the diff alone again. */
export function WholeFile({ expansion, path }: { expansion: Expansion; path: string }) {
  const { whole, nothing, busy, error, said, toggleWhole, url } = expansion;
  return (
    <div className="file-lines">
      {error !== null && error.at === "file" && <StepError why={error.why} url={url} />}
      {busy === "file" && <span className="mute">Loading the file…</span>}
      {nothing ? (
        <span className="mute all-shown" tabIndex={-1}>
          The diff shows all of the file.
        </span>
      ) : (
        <button
          type="button"
          className="ghost small"
          aria-label={whole ? `Show only the diff of ${path}` : `Expand all lines of ${path}`}
          aria-disabled={busy !== null}
          onClick={toggleWhole}
        >
          {whole ? "Show only the diff" : "Expand all lines"}
        </button>
      )}
      <span className="sr-only" role="status">
        {said}
      </span>
    </div>
  );
}

/** A line of the file that is not of the diff. Memoised: a file expanded whole has many. */
export const ExpandedRow = memo(function ExpandedRow({
  oldLine,
  newLine,
  text,
  noNewline,
  tokens,
  commentable,
}: {
  oldLine: number;
  newLine: number;
  text: string;
  noNewline: boolean;
  tokens: Token[] | null;
  /** Whether the lines of the diff take comments, so that this one has to say why it does not. */
  commentable: boolean;
}) {
  const title = commentable ? NOT_IN_DIFF : undefined;
  return (
    <tr className="ln context expanded" data-expanded={newLine} tabIndex={-1}>
      <td className="num data" title={title}>
        {oldLine}
      </td>
      <td className="num data" title={title}>
        {newLine}
      </td>
      <td className="text data">
        <span className="sign"> </span>
        {tokens === null ? text : <Highlighted tokens={tokens} />}
        {noNewline && <span className="mute small-text"> (no newline at end of file)</span>}
      </td>
    </tr>
  );
});

/** The tokens of the whole file, once more of it than its diff is shown; null until then. */
export function useWholeHighlight(file: DiffFile, source: Source | null): WholeTokens | null {
  const lang = languageOf(file.newPath);
  const [, drawn] = useState(0);
  useEffect(() => {
    if (lang === null || source === null || cachedWhole(source.lines) !== null) return;
    const closed = new AbortController();
    highlightWhole(source.lines, oldLines(file, source), lang, undefined, closed.signal)
      .then((t) => {
        if (t !== null && !closed.signal.aborted) drawn((n) => n + 1);
      })
      .catch(() => {});
    return () => closed.abort();
  }, [file, source, lang]);
  return source === null ? null : cachedWhole(source.lines);
}