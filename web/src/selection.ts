import type { DiffFile } from "./diff";

/** The new-side lines picked for a new comment; `anchor` is where a shift-click extends from. */
export interface Selection {
  file: string;
  start: number;
  end: number;
  anchor: number;
}

/**
 * Whether one hunk of `file` shows lines `a` and `b` of the new side: GitHub takes a comment on no
 * other range, however much of the file between two hunks the page shows.
 */
export function inOneHunk(files: DiffFile[], file: string, a: number, b: number): boolean {
  const f = files.find((x) => x.newPath === file);
  return (
    f !== undefined &&
    f.hunks.some(
      (h) => h.lines.some((l) => l.newLine === a) && h.lines.some((l) => l.newLine === b),
    )
  );
}

/**
 * The selection after line `line` of `file` is picked. `extend` (a shift-click) covers the range
 * from the line picked first, within its hunk: in another hunk it starts anew there. The one line
 * selected, picked again, is let go.
 */
export function pickLine(
  files: DiffFile[],
  s: Selection | null,
  file: string,
  line: number,
  extend: boolean,
): Selection | null {
  if (extend && s !== null && s.file === file && inOneHunk(files, file, s.anchor, line))
    return {
      file,
      anchor: s.anchor,
      start: Math.min(s.anchor, line),
      end: Math.max(s.anchor, line),
    };
  if (s !== null && s.file === file && s.start === line && s.end === line) return null;
  return { file, start: line, end: line, anchor: line };
}