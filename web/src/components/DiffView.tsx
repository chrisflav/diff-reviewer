import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
} from "react";
import type { Side } from "../api";
import {
  displayPath,
  lineCount,
  lineKey,
  numberDigits,
  placeOfLine,
  type DiffFile,
  type DiffLine,
} from "../diff";
import { contextLine, headerOf, partsOf, type Run } from "../expand";
import { cachedHighlight, highlightFile, languageOf, type Token } from "../highlight";
import { commentsIn, KEY, lineHunks, type LocalComment, type Placement } from "../review";
import type { Selection } from "../selection";
import { CommentCard, CommentForm, type CommentActions } from "./Comments";
import {
  ExpandedRow,
  GapRow,
  useExpansion,
  useWholeHighlight,
  WholeFile,
  type Expansion,
  type FileSource,
} from "./Expand";
import { Highlighted } from "./Highlighted";

/** Lines over which a file starts folded, so that a large diff opens on its outline. */
export const FOLD_LINES = 400;
/** Lines of the whole diff over which only the files carrying comments start open. */
export const FOLD_TOTAL = 3000;

const noneFolded: ReadonlySet<number> = new Set();

/**
 * `folded` without the keys of comments gone (deleted, reset, reloaded away), so that a comment
 * given such a key later does not start folded; `folded` itself when none is gone.
 */
export function keptFolds(folded: ReadonlySet<number>, placement: Placement): ReadonlySet<number> {
  const known = new Set<number>();
  for (const byLine of placement.anchored.values())
    for (const cs of byLine.values()) for (const c of cs) known.add(c[KEY]);
  for (const c of placement.outside) known.add(c[KEY]);
  return [...folded].every((k) => known.has(k))
    ? folded
    : new Set([...folded].filter((k) => known.has(k)));
}

/** Whether focus went with an element that is no longer drawn. */
function focusLost(): boolean {
  const a = document.activeElement;
  return a === null || a === document.body || !a.isConnected;
}

/**
 * Of `folded`, the keys of each file's comments, by path: the set `prev` had for a file where it
 * still holds, so that folding a comment in one file leaves every other file's set, and with it
 * that file's drawing, as it was.
 */
export function foldedPerFile(
  prev: ReadonlyMap<string, ReadonlySet<number>>,
  folded: ReadonlySet<number>,
  placement: Placement,
): Map<string, ReadonlySet<number>> {
  const out = new Map<string, ReadonlySet<number>>();
  for (const [path, byLine] of placement.anchored) {
    const keys = [...byLine.values()].flat().flatMap((c) => (folded.has(c[KEY]) ? [c[KEY]] : []));
    const old = prev.get(path);
    if (old !== undefined && old.size === keys.length && keys.every((k) => old.has(k)))
      out.set(path, old);
    else if (keys.length > 0) out.set(path, new Set(keys));
  }
  return out;
}

/** A comment to show: its file, the line it ends on (its `lineKey`), and its key. */
export interface Reveal {
  file: string;
  line?: number;
  key?: number;
}

export function DiffView({
  files,
  placement,
  editable,
  canAdd,
  selection,
  onSelect,
  onRangeChange,
  actions,
  suggestionSeed,
  reveal = null,
  notes,
  composeNote,
  source,
}: {
  files: DiffFile[];
  placement: Placement;
  editable: boolean;
  /** Line numbers pick lines for a new comment: false past the review's cap of comments. */
  canAdd: boolean;
  selection: Selection | null;
  onSelect: (file: string, side: Side, line: number, extend: boolean) => void;
  onRangeChange: (start: number, end: number) => void;
  actions: CommentActions;
  suggestionSeed: (file: string, start: number, end: number) => string | null;
  /**
   * A file to unfold, to show a comment on it, and the comment's key, to unfold it too; a new
   * object each time it is asked for.
   */
  reveal?: Reveal | null;
  /** What to draw under a line besides its comments (notes to the agent), by file and `lineKey`. */
  notes?: ReadonlyMap<string, ReadonlyMap<number, ReactNode>>;
  /** Drawn under the comment form of a selection: another use of the lines picked. */
  composeNote?: (selection: Selection) => ReactNode;
  /**
   * Where the lines the diff leaves out are had, to expand it. Only for a diff whose new side is a
   * commit's files and whose old side is its base's: without it, nothing can be expanded.
   */
  source?: FileSource | undefined;
}) {
  const total = files.reduce((n, f) => n + lineCount(f), 0);
  // By file, not by position, so that a fold stays with its file when the diff is reloaded.
  const [open, setOpen] = useState<Map<string, boolean>>(() => new Map());
  const [wrap, setWrap] = useState(true);
  // By comment key, so that a folded comment stays folded when the diff is reloaded.
  const [folded, setFolded] = useState<ReadonlySet<number>>(() => new Set());
  const fold = useCallback(
    (key: number, to: boolean) =>
      setFolded((s) => {
        if (s.has(key) === to) return s;
        const next = new Set(s);
        if (to) next.add(key);
        else next.delete(key);
        return next;
      }),
    [],
  );
  const anchored = [...placement.anchored.values()].flatMap((m) => [...m.values()]).flat();
  const kept = keptFolds(folded, placement);
  if (kept !== folded) setFolded(kept);
  const last = useRef<ReadonlyMap<string, ReadonlySet<number>>>(new Map());
  const perFile = useMemo(() => {
    const m = foldedPerFile(last.current, folded, placement);
    last.current = m;
    return m;
  }, [folded, placement]);
  const section = useRef<HTMLElement>(null);

  // Folding every comment must not leave focus on a button it hides: focus goes to the chevron of
  // the comment it was in.
  const collapseAll = () => {
    const at = document.activeElement?.closest<HTMLElement>("article.comment");
    setFolded(new Set(anchored.map((c) => c[KEY])));
    if (at === null || at === undefined || !section.current?.contains(at)) return;
    requestAnimationFrame(() => {
      if (focusLost()) at.querySelector<HTMLElement>("button.fold")?.focus();
    });
  };

  const isOpen = (f: DiffFile): boolean => {
    const set = open.get(fileId(f));
    if (set !== undefined) return set;
    if (f.problems.length > 0) return true;
    if (f.binary || f.hunks.length === 0) return false;
    if (lineCount(f) > FOLD_LINES) return false;
    return total <= FOLD_TOTAL || commentsIn(placement, f) > 0;
  };

  useEffect(() => {
    if (reveal === null) return;
    // Two entries have the path of a file whose type changed: the one that shows the line.
    const named = files.filter((x) => displayPath(x) === reveal.file);
    const { line } = reveal;
    const f = named.find((x) => line !== undefined && lineHunks(x).has(line)) ?? named[0];
    if (f !== undefined) setOpen((m) => new Map(m).set(fileId(f), true));
    if (reveal.key !== undefined) fold(reveal.key, false);
  }, [reveal, files, fold]);

  const setAll = (to: boolean) => setOpen(new Map(files.map((f) => [fileId(f), to])));
  const toggle = useCallback(
    (id: string, to: boolean) => setOpen((m) => new Map(m).set(id, to)),
    [],
  );

  if (files.length === 0) return <p className="mute">The diff is empty.</p>;

  return (
    <section ref={section} className="diff" aria-label="Diff">
      <div className="diff-tools">
        <span className="mute">
          {files.length} {files.length === 1 ? "file" : "files"}
        </span>
        <label className="check">
          <input type="checkbox" checked={wrap} onChange={(e) => setWrap(e.target.checked)} />
          Wrap long lines
        </label>
        <button type="button" className="ghost small" onClick={() => setAll(true)}>
          Expand all
        </button>
        <button type="button" className="ghost small" onClick={() => setAll(false)}>
          Collapse all
        </button>
        {anchored.length > 0 && (
          <>
            <button type="button" className="ghost small" onClick={() => setFolded(new Set())}>
              Expand all comments
            </button>
            <button type="button" className="ghost small" onClick={collapseAll}>
              Collapse all comments
            </button>
          </>
        )}
      </div>
      {canAdd && (
        <p className="mute small-text">
          Pick a line's number to comment on it (a removed line has its old one); shift-click
          another of the same hunk, both removed or neither, to cover a range. With the keyboard:
          Tab to a file's line numbers, the arrow keys move between them, Enter picks one.
          {source !== undefined &&
            " Lines shown by expanding a file take no comments: GitHub refuses them off the diff's hunks."}
        </p>
      )}
      {files.map((f) => {
        const path = displayPath(f);
        const sel =
          selection !== null &&
          selection.file === path &&
          lineHunks(f).has(lineKey(selection.side, selection.end))
            ? selection
            : null;
        return (
          <FileView
            key={fileId(f)}
            id={fileId(f)}
            file={f}
            open={isOpen(f)}
            onToggle={toggle}
            wrap={wrap}
            byLine={placement.anchored.get(path)}
            covered={placement.covered.get(path)}
            split={placement.split}
            commentCount={commentsIn(placement, f)}
            editable={editable}
            canAdd={canAdd}
            selection={sel}
            onSelect={onSelect}
            onRangeChange={onRangeChange}
            actions={actions}
            suggestionSeed={suggestionSeed}
            folded={perFile.get(path) ?? noneFolded}
            onFold={fold}
            notes={notes?.get(path)}
            composeNote={sel === null ? undefined : composeNote}
            source={source}
          />
        );
      })}
    </section>
  );
}

const changeLabel = {
  modified: "",
  added: "added",
  deleted: "deleted",
  renamed: "renamed",
  copied: "copied",
} as const;

/** A file's identity in the view: both paths, since a diff may delete one and add another. */
function fileId(f: DiffFile): string {
  return `${f.oldPath ?? ""}\u0000${f.newPath ?? ""}`;
}

interface FileProps {
  id: string;
  file: DiffFile;
  open: boolean;
  onToggle: (id: string, open: boolean) => void;
  wrap: boolean;
  byLine: Map<number, LocalComment[]> | undefined;
  covered: Set<number> | undefined;
  split: Set<number>;
  commentCount: number;
  editable: boolean;
  canAdd: boolean;
  selection: Selection | null;
  onSelect: (file: string, side: Side, line: number, extend: boolean) => void;
  onRangeChange: (start: number, end: number) => void;
  actions: CommentActions;
  suggestionSeed: (file: string, start: number, end: number) => string | null;
  folded: ReadonlySet<number>;
  onFold: (key: number, folded: boolean) => void;
  notes: ReadonlyMap<number, ReactNode> | undefined;
  composeNote: ((selection: Selection) => ReactNode) | undefined;
  source: FileSource | undefined;
}

// Memoised: a keystroke or a pick in one file must not redraw every other file of a long diff.
const FileView = memo(function FileView(props: FileProps) {
  const { id, file, open, onToggle, wrap, commentCount } = props;
  const path = displayPath(file);
  // Kept here, so that a file folded and opened again is as expanded as it was.
  const expansion = useExpansion(file, props.source);
  const adds = file.hunks.reduce((n, h) => n + h.lines.filter((l) => l.kind === "add").length, 0);
  const dels = file.hunks.reduce((n, h) => n + h.lines.filter((l) => l.kind === "del").length, 0);
  const renamedFrom =
    (file.change === "renamed" || file.change === "copied") && file.oldPath !== null
      ? file.oldPath
      : null;

  return (
    <details
      className="file"
      open={open}
      onToggle={(e) => {
        // `toggle` also fires when React sets `open`; only a change is news.
        if (e.currentTarget.open !== open) onToggle(id, e.currentTarget.open);
      }}
    >
      <summary>
        <span className="path data">{path}</span>
        {renamedFrom !== null && <span className="mute data small-text">from {renamedFrom}</span>}
        {changeLabel[file.change] !== "" && <span className="tag">{changeLabel[file.change]}</span>}
        <span className="counts data">
          <span className="plus">+{adds}</span> <span className="minus">−{dels}</span>
        </span>
        {commentCount > 0 && (
          <span className="tag">
            {commentCount} {commentCount === 1 ? "comment" : "comments"}
          </span>
        )}
        {file.problems.length > 0 && <span className="tag warn">not fully read</span>}
      </summary>
      {open && file.problems.length > 0 && (
        <ul className="file-note warn" role="alert">
          {file.problems.map((p, i) => (
            <li key={i}>{p}</li>
          ))}
        </ul>
      )}
      {open &&
        (file.binary ? (
          <p className="mute file-note">Binary file; not shown.</p>
        ) : file.hunks.length === 0 ? (
          <p className="mute file-note">No changed lines (a mode change or a pure rename).</p>
        ) : (
          <>
            {expansion !== null && <WholeFile expansion={expansion} path={path} />}
            <div className={wrap ? "code wrap" : "code scroll"}>
              <FileTable {...props} expansion={expansion} />
            </div>
          </>
        ))}
    </details>
  );
});

function FileTable({
  file,
  byLine,
  covered,
  split,
  editable,
  canAdd,
  selection,
  onSelect,
  onRangeChange,
  actions,
  suggestionSeed,
  wrap,
  folded,
  onFold,
  notes,
  composeNote,
  expansion,
}: FileProps & { expansion: Expansion | null }) {
  const path = displayPath(file);
  const commentable = canAdd;
  const keyOf = (l: DiffLine) => {
    const p = placeOfLine(l);
    return lineKey(p.side, p.line);
  };
  const firstLine = file.hunks[0]?.lines[0];
  const first = firstLine === undefined ? null : keyOf(firstLine);
  const picked =
    selection === null
      ? null
      : {
          end: lineKey(selection.side, selection.end),
          has: (l: DiffLine) => {
            const n = selection.side === "LEFT" ? l.oldLine : l.newLine;
            return n !== null && n >= selection.start && n <= selection.end;
          },
        };
  // One line number per file is a tab stop (a roving tab index); the arrows move it. By `lineKey`.
  const [focusLine, setFocusLine] = useState<number | null>(null);
  const tabLine = focusLine ?? picked?.end ?? first;
  const own = useRef<HTMLTableSectionElement>(null);
  const body = expansion?.body ?? own;
  // Highlighted once the file is open (this table is drawn only then), its lines plain until then.
  const tokens = useHighlight(file);
  // The whole file's, once more of it is shown: read in its context, better than a hunk's alone.
  const whole = useWholeHighlight(file, expansion?.source ?? null);
  // Closing the comment form puts focus back on the line it was opened from, not on the page.
  const refocus = (line: number) =>
    requestAnimationFrame(() =>
      body.current?.querySelector<HTMLButtonElement>(`button.lnum[data-line="${line}"]`)?.focus(),
    );

  const onKeyDown = (e: KeyboardEvent<HTMLTableSectionElement>) => {
    if (e.key !== "ArrowDown" && e.key !== "ArrowUp" && e.key !== "Home" && e.key !== "End") return;
    const target = e.target as HTMLElement;
    if (!target.matches("button.lnum")) return;
    const all = Array.from(e.currentTarget.querySelectorAll<HTMLButtonElement>("button.lnum"));
    const at = all.indexOf(target as HTMLButtonElement);
    const to =
      e.key === "Home"
        ? 0
        : e.key === "End"
          ? all.length - 1
          : at + (e.key === "ArrowDown" ? 1 : -1);
    const next = all[Math.max(0, Math.min(all.length - 1, to))];
    if (next === undefined) return;
    e.preventDefault();
    setFocusLine(Number(next.dataset.line));
    next.focus();
  };

  const rows: ReactNode[] = [];
  /** The lines of a run of gap `i`, shown by expanding it. */
  const pushRun = (i: number, run: Run) => {
    const gap = expansion?.gaps[i] ?? null;
    const source = expansion?.source ?? null;
    if (gap === null || source === null) return;
    for (let n = run.from; n <= run.to; n++) {
      const l = contextLine(source, gap, n);
      rows.push(
        <ExpandedRow
          key={`x${n}`}
          oldLine={n + gap.offset}
          newLine={n}
          text={l.text}
          noNewline={l.noNewline}
          tokens={whole?.new[n - 1] ?? null}
          commentable={commentable}
        />,
      );
    }
  };
  /** What is between hunk `i - 1` and hunk `i`: the lines shown of the gap, and the row between. */
  const pushGap = (i: number) => {
    const h = file.hunks[i];
    const gap = expansion?.gaps[i] ?? null;
    if (expansion === null || gap === null) {
      if (h === undefined) return;
      rows.push(
        <tr key={`h${i}`} className="hunk">
          <td colSpan={3} className="data">
            {expansion === null ? h.header : headerOf(file, expansion.gaps, expansion.shown, i)}
          </td>
        </tr>,
      );
      return;
    }
    const parts = partsOf(gap, expansion.shown[i] ?? { top: 0, bottom: 0 });
    pushRun(i, parts.top);
    // A gap shown whole joins its hunks: no header between them.
    if (parts.hidden.to === null || parts.hidden.to >= parts.hidden.from)
      rows.push(
        <GapRow
          key={`h${i}`}
          expansion={expansion}
          at={i}
          path={path}
          header={headerOf(file, expansion.gaps, expansion.shown, i)}
        />,
      );
    pushRun(i, parts.bottom);
  };
  file.hunks.forEach((h, hi) => {
    pushGap(hi);
    h.lines.forEach((l, li) => {
      const n = l.newLine;
      const place = placeOfLine(l);
      const key = keyOf(l);
      // A line both versions have may carry comments on either; a removed one, on the old.
      const keys = l.kind === "context" ? [key, lineKey("LEFT", l.oldLine ?? 0)] : [key];
      rows.push(
        <Row
          key={`l${hi}.${li}`}
          line={l}
          tokens={
            // Read whole, a line without tokens has nothing to colour: the hunk's guess is wrong.
            (whole === null
              ? tokens?.[hi]?.[li]
              : n !== null
                ? whole.new[n - 1]
                : whole.old[(l.oldLine ?? 0) - 1]) ?? null
          }
          path={path}
          commentable={commentable}
          tabbable={tabLine !== null && keys.includes(tabLine)}
          covered={keys.some((k) => covered?.has(k) === true)}
          selected={picked?.has(l) === true}
          onPick={(e) => {
            setFocusLine(key);
            onSelect(path, place.side, place.line, e.shiftKey);
          }}
        />,
      );
      const here = keys.flatMap((k) => byLine?.get(k) ?? []);
      for (const k of keys) {
        const noted = notes?.get(k);
        if (noted !== undefined)
          rows.push(
            <tr key={`n${k}`} className="anchor notes">
              <td colSpan={2} className="gutter" />
              <td className="thread">{noted}</td>
            </tr>,
          );
      }
      if (here.length > 0)
        rows.push(
          <tr key={`c${key}`} className="anchor">
            <td colSpan={2} className="gutter" />
            <td className="thread">
              {here.map((c) => (
                <CommentCard
                  key={c[KEY]}
                  comment={c}
                  editable={editable}
                  actions={actions}
                  split={split.has(c[KEY])}
                  suggestionSeed={suggestionSeed}
                  folded={folded.has(c[KEY])}
                  onFold={onFold}
                  wrap={wrap}
                />
              ))}
            </td>
          </tr>,
        );
      if (selection !== null && picked !== null && keys.includes(picked.end))
        // Keyed by itself, so it keeps what was typed while a shift-click moves it.
        rows.push(
          <tr key="composer" className="anchor composer">
            <td colSpan={2} className="gutter" />
            <td className="thread">
              <div className="comment">
                <CommentForm
                  initial={{
                    file: selection.file,
                    start_line: selection.start,
                    end_line: selection.end,
                    body: "",
                    ...(selection.side === "LEFT" ? { side: "LEFT" as const } : {}),
                  }}
                  showFile={false}
                  submitLabel="Add comment"
                  onSubmit={(c) => {
                    actions.add(c);
                    refocus(key);
                  }}
                  onCancel={() => {
                    actions.cancelSelection();
                    refocus(key);
                  }}
                  onRangeChange={onRangeChange}
                  suggestionSeed={suggestionSeed}
                />
              </div>
              {composeNote?.(selection)}
            </td>
          </tr>,
        );
    });
  });
  pushGap(file.hunks.length);

  return (
    <table className={`lines digits-${digits(file, expansion?.source?.lines.length ?? 0)}`}>
      <colgroup>
        <col className="num" />
        <col className="num" />
        <col />
      </colgroup>
      <tbody ref={body} onKeyDown={onKeyDown}>
        {rows}
      </tbody>
    </table>
  );
}

/**
 * How wide the line numbers of `f`, of `total` lines where known, are, for the width of their
 * columns (a class: no inline styles).
 */
function digits(f: DiffFile, total: number): number {
  let max = Math.max(1, total);
  for (const h of f.hunks) max = Math.max(max, h.oldStart + h.oldCount, h.newStart + h.newCount);
  return numberDigits(max);
}

const sign = { context: " ", add: "+", del: "-" } as const;

/**
 * The tokens of each line of each hunk of `file`, once its language's grammar is loaded and it is
 * read; null before, for plain text, and if highlighting fails.
 */
function useHighlight(file: DiffFile): (Token[] | null)[][] | null {
  const lang = languageOf(file.newPath ?? file.oldPath);
  const [tokens, setTokens] = useState<{ of: DiffFile; lines: (Token[] | null)[][] } | null>(
    () => {
      // A file read before (opened, closed and opened again) is drawn at once, and not read again.
      const known = cachedHighlight(file);
      return known === null ? null : { of: file, lines: known };
    },
  );
  useEffect(() => {
    if (lang === null || cachedHighlight(file) !== null) return;
    let live = true;
    // Closed or gone: the file is dropped from the queue, or its worker ended, unless another
    // view still wants it.
    const closed = new AbortController();
    highlightFile(file, lang, undefined, closed.signal)
      .then((lines) => {
        if (live) setTokens({ of: file, lines });
      })
      .catch(() => {});
    return () => {
      live = false;
      closed.abort();
    };
  }, [file, lang]);
  // Tokens of an earlier version of the file are not this one's; this one's, read before, are
  // drawn at once.
  if (tokens !== null && tokens.of === file) return tokens.lines;
  return lang === null ? null : cachedHighlight(file);
}

function Row({
  line,
  tokens,
  path,
  commentable,
  tabbable,
  covered,
  selected,
  onPick,
}: {
  line: DiffLine;
  tokens: Token[] | null;
  path: string;
  commentable: boolean;
  tabbable: boolean;
  covered: boolean;
  selected: boolean;
  onPick: (e: MouseEvent) => void;
}) {
  const n = line.newLine;
  const place = placeOfLine(line);
  // The number a comment is made by: the new one, or a removed line's old one.
  const pick = (
    <button
      type="button"
      className="lnum"
      data-line={lineKey(place.side, place.line)}
      tabIndex={tabbable ? 0 : -1}
      aria-pressed={selected}
      aria-label={
        line.kind === "del"
          ? `Comment on removed line ${place.line} of the old version of ${path}`
          : `Comment on line ${place.line} of ${path}${line.kind === "add" ? " (added)" : ""}`
      }
      onClick={onPick}
    >
      {place.line}
    </button>
  );
  const cls = ["ln", line.kind, covered ? "covered" : "", selected ? "selected" : ""]
    .filter((c) => c !== "")
    .join(" ");
  return (
    <tr className={cls}>
      <td className="num data">{commentable && n === null ? pick : (line.oldLine ?? "")}</td>
      <td className="num data">{n === null ? "" : commentable ? pick : n}</td>
      <td className="text data">
        <span className="sign">{sign[line.kind]}</span>
        {tokens === null ? line.text : <Highlighted tokens={tokens} />}
        {line.noNewline && <span className="mute small-text"> (no newline at end of file)</span>}
      </td>
    </tr>
  );
}