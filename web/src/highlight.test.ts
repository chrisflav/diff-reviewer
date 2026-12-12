import { describe, expect, it } from "vitest";
import { parseDiff } from "./diff";
import {
  checked,
  highlightFile,
  hunkSides,
  languageOf,
  MAX_FILE_LINES,
  prelude,
  type Token,
} from "./highlight";

describe("languageOf", () => {
  it("takes the language from the extension", () => {
    expect(languageOf("Mathlib/Algebra/Group/Defs.lean")).toBe("lean");
    expect(languageOf("lakefile.lean")).toBe("lean");
    expect(languageOf("lakefile.toml")).toBe("toml");
    expect(languageOf("README.md")).toBe("markdown");
    expect(languageOf(".github/workflows/ci.yml")).toBe("yaml");
    expect(languageOf("docs/openapi.json")).toBe("json");
    expect(languageOf("scripts/x.py")).toBe("python");
    expect(languageOf("scripts/x.sh")).toBe("shellscript");
    expect(languageOf("web/src/a.ts")).toBe("typescript");
    expect(languageOf("web/src/A.tsx")).toBe("tsx");
    expect(languageOf("dev/fake.mjs")).toBe("javascript");
    expect(languageOf("castor/diff-reviewer.nix")).toBe("nix");
  });

  it("is plain text otherwise", () => {
    expect(languageOf("LICENSE")).toBeNull();
    expect(languageOf(".gitignore")).toBeNull();
    expect(languageOf("lean-toolchain")).toBeNull();
    expect(languageOf("a.c")).toBeNull();
    expect(languageOf(null)).toBeNull();
  });
});

const leanDiff = `diff --git a/A.lean b/A.lean
--- a/A.lean
+++ b/A.lean
@@ -1,5 +1,5 @@
 /-- A docstring
-   that was.
+   that is.
 -/
 def x : Nat := 1
-theorem old : x = 1 := rfl
+theorem new : x = 1 := rfl
@@ -20,3 +20,3 @@
   inside a comment the hunk starts in
--/
+  still the comment -/
 def y := 2
`;

describe("hunkSides", () => {
  it("reads the old side as context and deleted lines, the new as context and added", () => {
    const [f] = parseDiff(leanDiff);
    const h = f?.hunks[0];
    if (h === undefined) throw new Error("no hunk");
    const { old, new: neu } = hunkSides(h);
    expect(old.lines).toEqual([
      "/-- A docstring",
      "   that was.",
      "-/",
      "def x : Nat := 1",
      "theorem old : x = 1 := rfl",
    ]);
    expect(neu.lines).toEqual([
      "/-- A docstring",
      "   that is.",
      "-/",
      "def x : Nat := 1",
      "theorem new : x = 1 := rfl",
    ]);
    expect(old.at).toEqual([0, 1, 3, 4, 5]);
    expect(neu.at).toEqual([0, 2, 3, 4, 6]);
  });
});

describe("prelude", () => {
  it("opens a block comment for a side that closes one first", () => {
    expect(prelude("lean", ["  inside", "-/", "def y := 2"])).toBe("/-");
    expect(prelude("lean", ["/- a -/", "def y := 2"])).toBeNull();
    expect(prelude("lean", ["def y := 2"])).toBeNull();
    expect(prelude("typescript", [" * more", " */", "const a = 1;"])).toBe("/*");
    expect(prelude("yaml", ["a: 1 */"])).toBeNull();
  });
});

describe("checked", () => {
  it("keeps tokens only when they are the line's text", () => {
    const t: Token[] = [
      { content: "def", italic: false, bold: false },
      { content: " x", italic: false, bold: false },
    ];
    expect(checked(t, "def x")).toBe(t);
    expect(checked(t, "def y")).toBeNull();
    expect(checked(undefined, "def x")).toBeNull();
  });
});

describe("highlightFile", () => {
  const colourOf = (tokens: Token[] | null | undefined): string | undefined =>
    tokens?.find((t) => t.content.trim() !== "")?.light;

  it("highlights Lean, a comment over several lines as one", async () => {
    const [f] = parseDiff(leanDiff);
    if (f === undefined) throw new Error("no file");
    const lines = await highlightFile(f, "lean");
    const first = lines[0] ?? [];
    // Every line of a hunk is drawn exactly as it reads.
    f.hunks.forEach((h, hi) =>
      h.lines.forEach((l, li) => {
        const t = lines[hi]?.[li];
        expect(t).not.toBeNull();
        expect(t?.map((x) => x.content).join("")).toBe(l.text);
      }),
    );
    const comment = colourOf(first[0]);
    expect(comment).toBeDefined();
    // The lines inside the docstring, on either side, are the docstring's colour.
    expect(colourOf(first[1])).toBe(comment);
    expect(colourOf(first[2])).toBe(comment);
    // `def` is a keyword, not a comment; both themes give it a colour.
    const def = first[4]?.find((t) => t.content === "def");
    expect(def?.light).toBeDefined();
    expect(def?.dark).toBeDefined();
    expect(def?.light).not.toBe(comment);
  });

  it("reads a hunk that starts inside a block comment as a comment", async () => {
    const [f] = parseDiff(leanDiff);
    if (f === undefined) throw new Error("no file");
    const lines = await highlightFile(f, "lean");
    const second = lines[1] ?? [];
    const comment = colourOf((lines[0] ?? [])[0]);
    expect(colourOf(second[0])).toBe(comment);
    expect(colourOf(second[2])).toBe(comment);
    expect(colourOf(second[3])).not.toBe(comment);
  });

  it("highlights the other languages it knows", async () => {
    const one = (path: string, line: string) =>
      parseDiff(
        `diff --git a/${path} b/${path}\n--- a/${path}\n+++ b/${path}\n@@ -0,0 +1 @@\n+${line}\n`,
      )[0];
    for (const [path, line] of [
      ["a.ts", "const a: number = 1; // one"],
      ["a.py", "def f(x): return x  # one"],
      ["a.nix", "{ pkgs, ... }: pkgs.hello"],
      ["a.toml", 'name = "diff-reviewer"'],
      ["a.yml", "on: [push]"],
      ["a.json", '{"a": 1}'],
      ["a.md", "# A *title*"],
      ["a.sh", 'echo "$HOME"'],
    ] as const) {
      const f = one(path, line);
      const lang = languageOf(path);
      if (f === undefined || lang === null) throw new Error(path);
      const tokens = (await highlightFile(f, lang))[0]?.[0];
      expect(tokens?.map((t) => t.content).join("")).toBe(line);
      expect(new Set(tokens?.map((t) => t.light)).size).toBeGreaterThan(1);
    }
  });

  it("leaves a file past the limit plain", async () => {
    const body = Array.from({ length: MAX_FILE_LINES + 1 }, (_, i) => `+def x${i} := ${i}`);
    const header = `diff --git a/A.lean b/A.lean\n--- /dev/null\n+++ b/A.lean\n`;
    const [f] = parseDiff(`${header}@@ -0,0 +1,${body.length} @@\n${body.join("\n")}\n`);
    if (f === undefined) throw new Error("no file");
    const lines = await highlightFile(f, "lean");
    expect(lines[0]?.every((t) => t === null)).toBe(true);
  });
});
