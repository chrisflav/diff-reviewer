import { describe, expect, it } from "vitest";
import { parseDiff, type DiffFile } from "./diff";
import {
  contextLine,
  expand,
  gapsOf,
  headerOf,
  hiddenCount,
  oldLines,
  partsOf,
  reads,
  sourceOf,
  stepsOf,
  type Gap,
  type Shown,
} from "./expand";

const head = "diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n";

function fileOf(text: string): DiffFile {
  const [f] = parseDiff(text);
  if (f === undefined) throw new Error("no file");
  return f;
}

/** Lines 1 to `n`, each `old N`; the diff changes line 30 into two, and drops line 60. */
const before = Array.from({ length: 100 }, (_, i) => `old ${i + 1}`);
const after = [...before.slice(0, 29), "new 30", "new 30b", ...before.slice(30, 59), ...before.slice(60)];
const two = fileOf(`${head}@@ -27,7 +27,8 @@ function f() {
 old 27
 old 28
 old 29
-old 30
+new 30
+new 30b
 old 31
 old 32
 old 33
@@ -57,7 +58,6 @@ function g() {
 old 57
 old 58
 old 59
-old 60
 old 61
 old 62
 old 63
`);
const source = sourceOf(`${after.join("\n")}\n`);
const none: Shown = { top: 0, bottom: 0 };

function gapAt(f: DiffFile, total: number | null, i: number): Gap {
  const g = gapsOf(f, total)?.[i];
  if (g === null || g === undefined) throw new Error(`no gap ${i}`);
  return g;
}

describe("gapsOf", () => {
  it("is what the diff leaves out above, between and below, with the old numbers' offset", () => {
    expect(gapsOf(two, null)).toEqual([
      { from: 1, to: 26, offset: 0 },
      { from: 35, to: 57, offset: -1 },
      { from: 64, to: null, offset: 0 },
    ]);
    expect(gapsOf(two, source.lines.length)?.[2]).toEqual({ from: 64, to: 100, offset: 0 });
  });

  it("has none above a hunk at the first line, between adjacent hunks, or past the end", () => {
    const f = fileOf(`${head}@@ -1,4 +1,4 @@
-a
+b
 c
 d
 e
@@ -5,4 +5,4 @@
-f
+g
 h
 i
 j
`);
    expect(gapsOf(f, 8)).toEqual([null, null, null]);
    expect(gapsOf(f, null)).toEqual([null, null, { from: 9, to: null, offset: 0 }]);
  });

  it("knows a hunk that ends on fewer than three lines of context ends the file", () => {
    const f = fileOf(`${head}@@ -9,3 +9,4 @@\n a\n b\n+c\n d\n`);
    expect(gapsOf(f, null)).toEqual([{ from: 1, to: 8, offset: 0 }, null]);
    const eof = fileOf(`${head}@@ -1,4 +1,4 @@
-a
+b
 c
 d
 e
\\ No newline at end of file
`);
    expect(gapsOf(eof, null)).toEqual([null, null]);
  });

  it("counts from the line before for a side a hunk shows none of", () => {
    // Lines 11 and 12 added after line 10, and later line 20 removed, without context.
    const f = fileOf(`${head}@@ -10,0 +11,2 @@\n+a\n+b\n@@ -20 +21,0 @@\n-c\n`);
    expect(gapsOf(f, 30)).toEqual([
      { from: 1, to: 10, offset: 0 },
      { from: 13, to: 21, offset: -2 },
      { from: 22, to: 30, offset: -1 },
    ]);
  });

  it("has nothing for a file added, deleted, binary, purely renamed or not fully read", () => {
    const git = "diff --git a/a b/b\n";
    for (const text of [
      `${git}new file mode 100644\n--- /dev/null\n+++ b/b\n@@ -0,0 +1 @@\n+a\n`,
      `${git}deleted file mode 100644\n--- a/a\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n`,
      `${git}Binary files a/a and b/b differ\n`,
      `${git}similarity index 100%\nrename from a\nrename to b\n`,
      `${head}@@ -5,3 +5,3 @@\n a\n`,
    ])
      expect(gapsOf(fileOf(text), 50)).toBeNull();
  });

  it("has nothing for hunks whose numbers do not add up", () => {
    expect(gapsOf(fileOf(`${head}@@ -5 +9 @@\n-a\n+b\n`), 50)).toBeNull();
    expect(gapsOf(fileOf(`${head}@@ -9 +9 @@\n-a\n+b\n@@ -5 +5 @@\n-a\n+b\n`), 50)).toBeNull();
  });

  it("follows a renamed file, whose hunks are of both names", () => {
    const f = fileOf(`diff --git a/old.ts b/new.ts
similarity index 90%
rename from old.ts
rename to new.ts
--- a/old.ts
+++ b/new.ts
@@ -10,2 +10,3 @@
 a
+b
 c
`);
    expect(gapsOf(f, 20)).toEqual([
      { from: 1, to: 9, offset: 0 },
      { from: 13, to: 20, offset: -1 },
    ]);
  });
});

describe("steps", () => {
  const first = gapAt(two, 100, 0);
  const middle = gapAt(two, 100, 1);
  const last = gapAt(two, 100, 2);

  it("go up above the first hunk, down below the last, and both ways between", () => {
    expect(stepsOf(first, none, 0, 3)).toEqual([{ way: "up", from: 7, to: 26 }]);
    expect(stepsOf(last, none, 2, 3)).toEqual([{ way: "down", from: 64, to: 83 }]);
    expect(stepsOf(middle, none, 1, 3)).toEqual([
      { way: "down", from: 35, to: 54 },
      { way: "up", from: 38, to: 57 },
    ]);
    expect(stepsOf(gapAt(two, null, 2), none, 2, 3)).toEqual([{ way: "down", from: 64, to: null }]);
  });

  it("are one for what is left of a small gap, and none for a gap shown whole", () => {
    const down = expand(middle, none, "down");
    expect(down).toEqual({ shown: { top: 20, bottom: 0 }, added: { from: 35, to: 54 } });
    expect(stepsOf(middle, down.shown, 1, 3)).toEqual([{ way: "all", from: 55, to: 57 }]);
    const all = expand(middle, down.shown, "all");
    expect(all.added).toEqual({ from: 55, to: 57 });
    expect(hiddenCount(middle, all.shown)).toBe(0);
    expect(stepsOf(middle, all.shown, 1, 3)).toEqual([]);
  });

  it("show the lines next to the hunk they go up from, and never one twice", () => {
    const up = expand(middle, none, "up");
    expect(up).toEqual({ shown: { top: 0, bottom: 20 }, added: { from: 38, to: 57 } });
    const p = partsOf(middle, expand(middle, up.shown, "down").shown);
    expect(p.top).toEqual({ from: 35, to: 37 });
    expect(p.bottom).toEqual({ from: 38, to: 57 });
    // More asked for than there is.
    const over = partsOf(middle, { top: 1000, bottom: 20 });
    expect(over.top).toEqual({ from: 35, to: 57 });
    expect(over.bottom.to - over.bottom.from).toBe(-1);
  });
});

describe("contextLine", () => {
  it("is the same line on both sides, under each side's number", () => {
    const gap = gapAt(two, 100, 1);
    const l = contextLine(source, gap, 40);
    expect(l).toMatchObject({ kind: "context", newLine: 40, oldLine: 39, noNewline: false });
    expect(l.text).toBe(before[(l.oldLine ?? 0) - 1]);
  });

  it("says so of a last line without a line break, and only of it", () => {
    const s = sourceOf(after.join("\n"));
    const gap = gapAt(two, s.lines.length, 2);
    expect(s.lines).toHaveLength(100);
    expect(contextLine(s, gap, 100).noNewline).toBe(true);
    expect(contextLine(s, gap, 99).noNewline).toBe(false);
    expect(contextLine(source, gap, 100).noNewline).toBe(false);
  });
});

describe("headerOf", () => {
  const gaps = gapsOf(two, 100) ?? [];
  const at = (shown: Shown[], i: number) => headerOf(two, gaps, shown, i);

  it("is the diff's own until something is shown", () => {
    expect(at([none, none, none], 0)).toBe("@@ -27,7 +27,8 @@ function f() {");
  });

  it("covers what is shown in one piece, and keeps the function's name", () => {
    expect(at([{ top: 0, bottom: 5 }, none, none], 0)).toBe("@@ -22,12 +22,13 @@ function f() {");
    expect(at([none, { top: 3, bottom: 2 }, none], 0)).toBe("@@ -27,10 +27,11 @@ function f() {");
    expect(at([none, { top: 3, bottom: 2 }, none], 1)).toBe("@@ -55,9 +56,8 @@ function g() {");
  });

  it("covers the hunks a gap shown whole joins", () => {
    expect(at([none, { top: 23, bottom: 0 }, { top: 37, bottom: 0 }], 0)).toBe(
      "@@ -27,74 +27,74 @@ function f() {",
    );
  });
});

describe("the file", () => {
  it("is checked to be the one the diff is of", () => {
    expect(reads(two, source)).toBe(true);
    expect(reads(two, sourceOf(before.join("\n")))).toBe(false);
    expect(reads(two, sourceOf(""))).toBe(false);
    // Whichever of the two dropped a CRLF file's carriage returns.
    expect(reads(two, sourceOf(after.map((l) => `${l}\r\n`).join("")))).toBe(true);
  });

  it("gives the one before the change, with the diff undone", () => {
    expect(oldLines(two, source)).toEqual(before);
  });

  it("is empty when its text is", () => {
    expect(sourceOf("")).toEqual({ lines: [], noNewline: false });
    expect(sourceOf("\n").lines).toEqual([""]);
  });
});