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
  const one = pickLine(files, null, "a.ts", 1, false);

  it("picks a line, and lets it go when it is picked again", () => {
    expect(one).toEqual({ file: "a.ts", start: 1, end: 1, anchor: 1 });
    expect(pickLine(files, one, "a.ts", 1, false)).toBeNull();
  });

  it("covers a range within a hunk, either way from the line picked first", () => {
    const down = pickLine(files, one, "a.ts", 3, true);
    expect(down).toEqual({ file: "a.ts", start: 1, end: 3, anchor: 1 });
    const third = pickLine(files, null, "a.ts", 3, false);
    expect(pickLine(files, third, "a.ts", 1, true)).toEqual({
      file: "a.ts",
      start: 1,
      end: 3,
      anchor: 3,
    });
  });

  it("starts anew in another hunk rather than reach over the lines between", () => {
    expect(pickLine(files, one, "a.ts", 32, true)).toEqual({
      file: "a.ts",
      start: 32,
      end: 32,
      anchor: 32,
    });
  });
});

describe("inOneHunk", () => {
  it("is of lines the diff shows, not of any between its hunks", () => {
    expect(inOneHunk(files, "a.ts", 1, 3)).toBe(true);
    expect(inOneHunk(files, "a.ts", 3, 31)).toBe(false);
    expect(inOneHunk(files, "a.ts", 10, 12)).toBe(false);
    expect(inOneHunk(files, "b.ts", 1, 1)).toBe(false);
  });
});