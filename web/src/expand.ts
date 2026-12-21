/*
 * Showing more of a file than its diff does: the lines between its hunks, above the first and
 * below the last. A gap's lines are the head's; they are the base's too, at a number that differs
 * by the lines the hunks above it added and removed.
 */

import type { DiffFile, DiffLine, Hunk } from "./diff";
import { withoutCr } from "./highlight";

/** How many lines one step shows. */
export const STEP = 20;
/** Past this many lines a file is not shown whole at once, only step by step. */
export const MAX_WHOLE_LINES = 5000;

/** The lines the diff leaves out before a hunk, or after the last. */
export interface Gap {
  /** The new side's first and last line of it; `to` is null after the last hunk until the file is read. */
  from: number;
  to: number | null;
  /** What to add to a new line's number for its old one. */
  offset: number;
}

/** How many of a gap's lines are shown: from its start (below a hunk) and up to its end. */
export interface Shown {
  top: number;
  bottom: number;
}

/** Which way a gap is expanded: on from the hunk above it, up from the one below, or all of it. */
export type Way = "down" | "up" | "all";

/** A file's text at the head, in lines. */
export interface Source {
  lines: string[];
  /** Whether the file ends without a line break. */
  noNewline: boolean;
}

export function sourceOf(text: string): Source {
  const lines = text.split("\n");
  const noNewline = lines[lines.length - 1] !== "";
  if (!noNewline) lines.pop();
  return { lines, noNewline };
}

/** The first line of `h` on each side: a side without lines names the line before it. */
function starts(h: Hunk): { old: number; new: number } {
  return {
    old: h.oldCount === 0 ? h.oldStart + 1 : h.oldStart,
    new: h.newCount === 0 ? h.newStart + 1 : h.newStart,
  };
}

/** The lines after `h` on each side. */
function nexts(h: Hunk): { old: number; new: number } {
  const s = starts(h);
  return { old: s.old + h.oldCount, new: s.new + h.newCount };
}

/**
 * Whether `h`, the last hunk, reaches the end of the file: GitHub's diffs keep three lines around
 * a change, so a hunk that ends on fewer has no more to end on.
 */
function atEnd(h: Hunk): boolean {
  let context = 0;
  for (let i = h.lines.length - 1; i >= 0 && h.lines[i]?.kind === "context"; i--) context++;
  return context < 3 || h.lines[h.lines.length - 1]?.noNewline === true;
}

/**
 * The gap before each hunk of `f` and, last, the one after them; null where there is none. Null
 * altogether for a file with nothing to expand: added, deleted, binary, without hunks (a pure
 * rename), or not fully read. `total` is the head's number of lines, once known.
 */
export function gapsOf(f: DiffFile, total: number | null): (Gap | null)[] | null {
  const last = f.hunks[f.hunks.length - 1];
  if (f.oldPath === null || f.newPath === null || f.binary) return null;
  if (f.problems.length > 0 || last === undefined) return null;
  const gaps: (Gap | null)[] = [];
  let at = { old: 1, new: 1 };
  for (const h of f.hunks) {
    const s = starts(h);
    // Hunks out of order, or numbers that do not add up: nothing may be said of what is between.
    if (s.new < at.new || s.old - at.old !== s.new - at.new) return null;
    gaps.push(s.new > at.new ? { from: at.new, to: s.new - 1, offset: at.old - at.new } : null);
    at = nexts(h);
  }
  const more = total === null ? !atEnd(last) : total >= at.new;
  gaps.push(more ? { from: at.new, to: total, offset: at.old - at.new } : null);
  return gaps;
}

/** The first and last lines of a run; `to` below `from` for none. */
export interface Run {
  from: number;
  to: number;
}

const length = (r: Run) => r.to - r.from + 1;

/** What of `gap` is shown below the hunk above it and above the one below it, and what is hidden. */
export function partsOf(
  gap: Gap,
  shown: Shown,
): { top: Run; hidden: { from: number; to: number | null }; bottom: Run } {
  const { from, to } = gap;
  if (to === null)
    return { top: { from, to: from - 1 }, hidden: { from, to }, bottom: { from, to: from - 1 } };
  const top = Math.min(shown.top, to - from + 1);
  const bottom = Math.min(shown.bottom, to - from + 1 - top);
  return {
    top: { from, to: from + top - 1 },
    hidden: { from: from + top, to: to - bottom },
    bottom: { from: to - bottom + 1, to },
  };
}

/** How many lines of `gap` are hidden; null when not known yet. */
export function hiddenCount(gap: Gap, shown: Shown): number | null {
  const { from, to } = partsOf(gap, shown).hidden;
  return to === null ? null : to - from + 1;
}

/**
 * The steps offered on gap `i` of `n` (the last after the hunks), and the lines each would show:
 * one for all of a small gap, and otherwise one from each hunk beside it.
 */
export function stepsOf(
  gap: Gap,
  shown: Shown,
  i: number,
  n: number,
): { way: Way; from: number; to: number | null }[] {
  const { from, to } = partsOf(gap, shown).hidden;
  if (to === null) return [{ way: "down", from, to }];
  if (to < from) return [];
  if (to - from + 1 <= STEP) return [{ way: "all", from, to }];
  const down = { way: "down" as const, from, to: from + STEP - 1 };
  const up = { way: "up" as const, from: to - STEP + 1, to };
  return i === 0 ? [up] : i === n - 1 ? [down] : [down, up];
}

/** `shown` after `way` on `gap`, whose end is known, and the lines that adds. */
export function expand(gap: Gap, shown: Shown, way: Way): { shown: Shown; added: Run } {
  const p = partsOf(gap, shown);
  const hidden = { from: p.hidden.from, to: p.hidden.to ?? p.hidden.from - 1 };
  const step = way === "all" ? length(hidden) : Math.min(STEP, length(hidden));
  const top = length(p.top);
  const bottom = length(p.bottom);
  return way === "up"
    ? {
        shown: { top, bottom: bottom + step },
        added: { from: hidden.to - step + 1, to: hidden.to },
      }
    : { shown: { top: top + step, bottom }, added: { from: hidden.from, to: hidden.from + step - 1 } };
}

/** Line `n` of the head, in `gap`, as a line of the diff. */
export function contextLine(source: Source, gap: Gap, n: number): DiffLine {
  return {
    kind: "context",
    oldLine: n + gap.offset,
    newLine: n,
    text: source.lines[n - 1] ?? "",
    noNewline: source.noNewline && n === source.lines.length,
  };
}

const headerText = /^@@ [^@]*@@(.*)$/s;

/**
 * The header over hunk `i`: as the diff has it, or with the ranges of all that is shown in one
 * piece from there on (the lines expanded, and the hunks they join) once anything is. The text
 * after it, the function GitHub names, stays.
 */
export function headerOf(f: DiffFile, gaps: (Gap | null)[], shown: Shown[], i: number): string {
  const h = f.hunks[i];
  if (h === undefined) return "";
  const none = { top: 0, bottom: 0 };
  const start = starts(h);
  const above = gaps[i] ?? null;
  const up = above === null ? 0 : length(partsOf(above, shown[i] ?? none).bottom);
  let changed = up > 0;
  let end = nexts(h);
  for (let j = i + 1; j < gaps.length; j++) {
    const gap = gaps[j] ?? null;
    if (gap === null) break;
    const s = shown[j] ?? none;
    const p = partsOf(gap, s);
    if (length(p.top) === 0) break;
    changed = true;
    end = { old: end.old + length(p.top), new: end.new + length(p.top) };
    const next = f.hunks[j];
    if (hiddenCount(gap, s) !== 0 || next === undefined) break;
    // Joined: what is left of the gap is shown from its other end.
    end = nexts(next);
  }
  if (!changed) return h.header;
  const side = (from: number, to: number) => (to === from ? `${from - 1},0` : `${from},${to - from}`);
  const text = headerText.exec(h.header)?.[1] ?? "";
  return `@@ -${side(start.old - up, end.old)} +${side(start.new - up, end.new)} @@${text}`;
}

/** Whether `source` is the file `f` is the diff of: every line its hunks show of the head is there. */
export function reads(f: DiffFile, source: Source): boolean {
  return f.hunks.every((h) =>
    h.lines.every((l) => {
      const there = l.newLine === null ? null : source.lines[l.newLine - 1];
      return there === null || (there !== undefined && withoutCr(there) === withoutCr(l.text));
    }),
  );
}

/** The file before the change, from the one after it and the diff. */
export function oldLines(f: DiffFile, source: Source): string[] {
  const out: string[] = [];
  let at = 1;
  for (const h of f.hunks) {
    for (const l of source.lines.slice(at - 1, starts(h).new - 1)) out.push(l);
    for (const l of h.lines) if (l.kind !== "add") out.push(l.text);
    at = nexts(h).new;
  }
  for (const l of source.lines.slice(at - 1)) out.push(l);
  return out;
}