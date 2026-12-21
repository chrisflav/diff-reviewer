import { describe, expect, it } from "vitest";
import { parseDiff } from "./diff";
import { inOneHunk, pickLine } from "./selection";

const files = parseDiff(`diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -1,2 +1,3 @@
 a
+b
 c
@@ -30,2 +31,2 @@
 d
-e
+f
`);

describe("pickLine", () => {
  const one = pickLine(files, null, "a.ts", "RIGHT", 1, false);

  it("picks a line, and lets it go when it is picked again", () => {
    expect(one).toEqual({ file: "a.ts", side: "RIGHT", start: 1, end: 1, anchor: 1 });
    expect(pickLine(files, one, "a.ts", "RIGHT", 1, false)).toBeNull();
  });

  it("covers a range within a hunk, either way from the line picked first", () => {
    const down = pickLine(files, one, "a.ts", "RIGHT", 3, true);
    expect(down).toEqual({ file: "a.ts", side: "RIGHT", start: 1, end: 3, anchor: 1 });
    const third = pickLine(files, null, "a.ts", "RIGHT", 3, false);
    expect(pickLine(files, third, "a.ts", "RIGHT", 1, true)).toEqual({
      file: "a.ts",
      side: "RIGHT",
      start: 1,
      end: 3,
      anchor: 3,
    });
  });

  it("starts anew in another hunk rather than reach over the lines between", () => {
    expect(pickLine(files, one, "a.ts", "RIGHT", 32, true)).toEqual({
      file: "a.ts",
      side: "RIGHT",
      start: 32,
      end: 32,
      anchor: 32,
    });
  });

  it("keeps to one side: a range of removed lines, and none from them to the head's", () => {
    const removed = pickLine(files, null, "a.ts", "LEFT", 31, false);
    expect(removed).toEqual({ file: "a.ts", side: "LEFT", start: 31, end: 31, anchor: 31 });
    // Old line 30 is shown too, and is of the old side as much as the new.
    expect(pickLine(files, removed, "a.ts", "LEFT", 30, true)).toMatchObject({ start: 30, end: 31 });
    expect(pickLine(files, removed, "a.ts", "RIGHT", 32, true)).toEqual({
      file: "a.ts",
      side: "RIGHT",
      start: 32,
      end: 32,
      anchor: 32,
    });
    // The same number on the other side is another line, not the one selected.
    expect(pickLine(files, removed, "a.ts", "RIGHT", 31, false)).not.toBeNull();
  });
});

describe("inOneHunk", () => {
  it("is of lines the diff shows, not of any between its hunks", () => {
    expect(inOneHunk(files, "a.ts", "RIGHT", 1, 3)).toBe(true);
    expect(inOneHunk(files, "a.ts", "RIGHT", 3, 31)).toBe(false);
    expect(inOneHunk(files, "a.ts", "RIGHT", 10, 12)).toBe(false);
    expect(inOneHunk(files, "b.ts", "RIGHT", 1, 1)).toBe(false);
  });
});