import type { Side } from "./api";
import { displayPath, type DiffFile } from "./diff";

/**
 * The lines picked for a new comment, all of one side of the diff; `anchor` is where a shift-click
 * extends from.
 */
export interface Selection {
  file: string;
  side: Side;
  start: number;
  end: number;
  anchor: number;
}

/**
 * Whether one hunk of `file` shows lines `a` and `b` of `side`: GitHub takes a comment on no other
 * range, however much of the file between two hunks the page shows.
 */
export function inOneHunk(
  files: DiffFile[],
  file: string,
  side: Side,
  a: number,
  b: number,
): boolean {
  const at = side === "LEFT" ? "oldLine" : "newLine";
  return files.some(
    (f) =>
      displayPath(f) === file &&
      f.hunks.some((h) => h.lines.some((l) => l[at] === a) && h.lines.some((l) => l[at] === b)),
  );
}

/**
 * The selection after line `line` of `side` of `file` is picked. `extend` (a shift-click) covers
 * the range from the line picked first, within its hunk and its side: in another hunk, or on the
 * other side, it starts anew there. The one line selected, picked again, is let go.
 */
export function pickLine(
  files: DiffFile[],
  s: Selection | null,
  file: string,
  side: Side,
  line: number,
  extend: boolean,
): Selection | null {
  const here = s !== null && s.file === file && s.side === side;
  if (extend && here && inOneHunk(files, file, side, s.anchor, line))
    return {
      file,
      side,
      anchor: s.anchor,
      start: Math.min(s.anchor, line),
      end: Math.max(s.anchor, line),
    };
  if (here && s.start === line && s.end === line) return null;
  return { file, side, start: line, end: line, anchor: line };
}