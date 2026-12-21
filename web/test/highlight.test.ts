import { Worker } from "node:worker_threads";
import { describe, expect, it } from "vitest";
import { parseDiff, type DiffFile } from "../src/diff";
import {
  cachedHighlight,
  checked,
  highlightFile,
  highlightWhole,
  hunkSides,
  languageOf,
  MAX_FILE_LINES,
  RETRY_LINES,
  WorkerPool,
  type Token,
  type WorkerLike,
} from "../src/highlight";
import {
  handle,
  highlighter,
  MAX_LINE_LENGTH,
  prelude,
  tokenizeSide,
  type Reply,
  type Request,
} from "../src/highlightCore";

/** A worker in this thread, answering as `highlight.worker.ts` does; counts what it is asked. */
function inProcess(asked: Request[] = []): WorkerLike {
  const w: WorkerLike = {
    onmessage: null,
    onerror: null,
    postMessage(req: Request) {
      asked.push(req);
      void handle(req, (r) => setTimeout(() => w.onmessage?.({ data: r })));
    },
    terminate() {},
  };
  return w;
}

const pool = new WorkerPool(() => inProcess());

function fileOf(text: string): DiffFile {
  const [f] = parseDiff(text);
  if (f === undefined) throw new Error("no file");
  return f;
}

/** A diff adding `lines` to `path`. */
function added(path: string, lines: string[]): DiffFile {
  const body = lines.map((l) => `+${l}`).join("\n");
  const header = `diff --git a/${path} b/${path}\n--- /dev/null\n+++ b/${path}\n`;
  return fileOf(`${header}@@ -0,0 +1,${lines.length} @@\n${body}\n`);
}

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

  it("is plain text otherwise, an object's own names included", () => {
    expect(languageOf("LICENSE")).toBeNull();
    expect(languageOf(".gitignore")).toBeNull();
    expect(languageOf("lean-toolchain")).toBeNull();
    expect(languageOf("a.c")).toBeNull();
    expect(languageOf("foo.constructor")).toBeNull();
    expect(languageOf("foo.__proto__")).toBeNull();
    expect(languageOf("foo.toString")).toBeNull();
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
    const h = fileOf(leanDiff).hunks[0];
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

  it("does not take a closing inside a string on its line for one", () => {
    expect(prelude("typescript", ['const glob = "**/*.ts";'])).toBeNull();
    expect(prelude("typescript", ["const end = '*/';", "/* a */"])).toBeNull();
    expect(prelude("lean", ['def s := "-/"'])).toBeNull();
    expect(prelude("typescript", ['const s = "x"; */'])).toBe("/*");
    expect(prelude("typescript", ['const s = "a\\" */";'])).toBeNull();
  });

  it("takes one pass, and skips a line the tokenizer skips", () => {
    // A line of `"` and then `-/` again and again: each `-/` is in the string.
    const evil = `"${"-/".repeat(500000)}`;
    let started = performance.now();
    expect(prelude("lean", [evil])).toBeNull();
    expect(performance.now() - started).toBeLessThan(50);
    const lines = Array.from({ length: 10000 }, () =>
      `"${"-/".repeat((MAX_LINE_LENGTH - 2) / 2)}`.slice(0, MAX_LINE_LENGTH - 1),
    );
    started = performance.now();
    expect(prelude("lean", lines)).toBeNull();
    expect(performance.now() - started).toBeLessThan(1000);
    expect(prelude("lean", [`${" ".repeat(MAX_LINE_LENGTH)}-/`, "x"])).toBeNull();
  });
});

describe("checked", () => {
  it("keeps tokens only when they are the line's text, a CRLF line's carriage return aside", () => {
    const t: Token[] = [
      { content: "def", italic: false, bold: false },
      { content: " x", italic: false, bold: false },
    ];
    expect(checked(t, "def x")).toBe(t);
    expect(checked(t, "def x\r")).toBe(t);
    expect(checked(t, "def y")).toBeNull();
    expect(checked(undefined, "def x")).toBeNull();
    expect(checked(null, "def x")).toBeNull();
  });
});

describe("tokenizeSide", () => {
  it("has no tokens for a line it skips, nor for one with nothing to colour", async () => {
    const long = `const a = "${"x".repeat(MAX_LINE_LENGTH)}";`;
    const ts = tokenizeSide(await highlighter("typescript"), "typescript", `const a = 1;\n${long}`);
    expect(ts[0]).not.toBeNull();
    expect(ts[1]).toBeNull();
    const md = tokenizeSide(await highlighter("markdown"), "markdown", "# A title\nplain words");
    expect(md[0]).not.toBeNull();
    expect(md[1]).toBeNull();
  });
});

const colourOf = (tokens: Token[] | null | undefined): string | undefined =>
  tokens?.find((t) => t.content.trim() !== "")?.light;

describe("highlightFile", () => {
  it("highlights Lean, a comment over several lines as one", async () => {
    const f = fileOf(leanDiff);
    const lines = await highlightFile(f, "lean", pool);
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

  it("colours Lean's line comments, after code and on a line of their own", async () => {
    const f = added("A.lean", ["/-- doc -/", "def x := 1 -- c", "-- top"]);
    const lines = (await highlightFile(f, "lean", pool))[0] ?? [];
    const comment = colourOf(lines[0]);
    expect(lines[1]?.find((t) => t.content.includes("c"))?.light).toBe(comment);
    expect(lines[1]?.find((t) => t.content === "def")?.light).not.toBe(comment);
    expect(colourOf(lines[2])).toBe(comment);
  });

  it("reads a hunk that starts inside a block comment as a comment", async () => {
    const lines = await highlightFile(fileOf(leanDiff), "lean", pool);
    const second = lines[1] ?? [];
    const comment = colourOf((lines[0] ?? [])[0]);
    expect(colourOf(second[0])).toBe(comment);
    expect(colourOf(second[2])).toBe(comment);
    expect(colourOf(second[3])).not.toBe(comment);
  });

  it("highlights a CRLF file's lines", async () => {
    const f = added("a.ts", ["const a = 1;\r", "// one\r"]);
    const lines = (await highlightFile(f, "typescript", pool))[0] ?? [];
    expect(lines[0]?.map((t) => t.content).join("")).toBe("const a = 1;");
    expect(new Set(lines[0]?.map((t) => t.light)).size).toBeGreaterThan(1);
    expect(lines[1]).not.toBeNull();
  });

  it("highlights the other languages it knows", async () => {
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
      const lang = languageOf(path);
      if (lang === null) throw new Error(path);
      const tokens = (await highlightFile(added(path, [line]), lang, pool))[0]?.[0];
      expect(tokens?.map((t) => t.content).join("")).toBe(line);
      expect(new Set(tokens?.map((t) => t.light)).size).toBeGreaterThan(1);
    }
  });

  it("reads a file once: opened again, it is drawn from what was read", async () => {
    const asked: Request[] = [];
    const counting = new WorkerPool(() => inProcess(asked));
    const f = added("a.ts", ["const a = 1;"]);
    expect(cachedHighlight(f)).toBeNull();
    const first = await highlightFile(f, "typescript", counting);
    const again = await highlightFile(f, "typescript", counting);
    expect(asked).toHaveLength(1);
    expect(again).toBe(first);
    expect(cachedHighlight(f)).toBe(first);
  });

  it("does no work per line on this thread: a crafted 1 MB line is the worker's", async () => {
    const evil = `"${"-/".repeat(500000)}`;
    const asked: Request[] = [];
    const w: WorkerLike = {
      onmessage: null,
      onerror: null,
      postMessage(req: Request) {
        asked.push(req);
        setTimeout(() => w.onmessage?.({ data: { id: req.id, kind: "failed", error: "" } }));
      },
      terminate() {},
    };
    const f = added("Evil.lean", [evil]);
    const started = performance.now();
    const done = highlightFile(f, "lean", new WorkerPool(() => w));
    await Promise.resolve();
    await Promise.resolve();
    expect(performance.now() - started).toBeLessThan(100);
    await done;
    // The side is sent as it is: its prelude is read in the worker.
    expect(asked[0]?.texts).toEqual(["", evil]);
  });

  it("drops a file no view wants any more, and keeps one another view still wants", async () => {
    const asked: Request[] = [];
    const ended = { n: 0 };
    const make = () => {
      const w: WorkerLike = {
        onmessage: null,
        onerror: null,
        postMessage(req: Request) {
          asked.push(req);
          // Loaded, then stuck: it ends only when it is ended.
          setTimeout(() => w.onmessage?.({ data: { id: req.id, kind: "loaded" } }));
        },
        terminate() {
          ended.n++;
        },
      };
      return w;
    };
    const p = new WorkerPool(make, 60000, 60000);
    const a = added("a.ts", ["const a = 1;"]);
    const b = added("b.ts", ["const b = 1;"]);
    const one = new AbortController();
    const two = new AbortController();
    const forA = highlightFile(a, "typescript", p, one.signal);
    void highlightFile(a, "typescript", p, two.signal);
    const third = new AbortController();
    const forB = highlightFile(b, "typescript", p, third.signal);
    await new Promise((r) => setTimeout(r, 10));
    // Closed in one view of two: still read.
    one.abort();
    await new Promise((r) => setTimeout(r, 10));
    expect(ended.n).toBe(0);
    // Closed queued: never sent.
    third.abort();
    // Closed in the other view too: the worker is ended.
    two.abort();
    expect((await forA)[0]?.[0]).toBeNull();
    expect((await forB)[0]?.[0]).toBeNull();
    expect(ended.n).toBe(1);
    expect(asked.map((r) => r.texts[1])).toEqual(["const a = 1;"]);
    // Neither is given up on.
    expect(cachedHighlight(a)).toBeNull();
    expect(cachedHighlight(b)).toBeNull();
  });

  it("leaves a file past the limit plain", async () => {
    const f = added(
      "A.lean",
      Array.from({ length: MAX_FILE_LINES + 1 }, (_, i) => `def x${i} := ${i}`),
    );
    const lines = await highlightFile(f, "lean", pool);
    expect(lines[0]?.every((t) => t === null)).toBe(true);
  });
});

describe("WorkerPool", () => {
  /** A worker that loads and then never answers, as one stuck in a slow regular expression. */
  function stuck(made: { n: number; ended: number }): () => WorkerLike {
    return () => {
      made.n++;
      const w: WorkerLike = {
        onmessage: null,
        onerror: null,
        postMessage(req: Request) {
          setTimeout(() => w.onmessage?.({ data: { id: req.id, kind: "loaded" } }));
        },
        terminate() {
          made.ended++;
        },
      };
      return w;
    };
  }

  it("ends a worker past the budget, leaves its file plain, and starts another", async () => {
    const made = { n: 0, ended: 0 };
    const p = new WorkerPool(stuck(made), 30);
    const f = added("a.md", ["# a"]);
    const lines = await highlightFile(f, "markdown", p);
    expect(lines[0]?.[0]).toBeNull();
    expect(made).toEqual({ n: 1, ended: 1 });
    // Given up on: opened again, it is not tried again.
    await highlightFile(f, "markdown", p);
    expect(made.n).toBe(1);
    // The next file gets a new worker.
    await highlightFile(added("b.md", ["# b"]), "markdown", p);
    expect(made).toEqual({ n: 2, ended: 2 });
  });

  it("tries a long file past the budget once more when it is opened again", async () => {
    const made = { n: 0, ended: 0 };
    const p = new WorkerPool(stuck(made), 30);
    const f = added(
      "a.md",
      Array.from({ length: RETRY_LINES + 1 }, (_, i) => `line ${i}`),
    );
    await highlightFile(f, "markdown", p);
    expect(cachedHighlight(f)).toBeNull();
    await highlightFile(f, "markdown", p);
    expect(made.n).toBe(2);
    expect(cachedHighlight(f)?.[0]?.[0]).toBeNull();
    await highlightFile(f, "markdown", p);
    expect(made.n).toBe(2);
  });

  it("waits for every language when the highlighter's core did not load", async () => {
    let now = 0;
    const asked: string[] = [];
    const p = new WorkerPool(
      () => {
        const w: WorkerLike = {
          onmessage: null,
          onerror: null,
          postMessage(req: Request) {
            asked.push(req.lang);
            const r: Reply = { id: req.id, kind: "failed", error: "offline", core: true };
            setTimeout(() => w.onmessage?.({ data: r }));
          },
          terminate() {},
        };
        return w;
      },
      2000,
      30000,
      () => now,
    );
    expect((await p.run("lean", ["x"])).kind).toBe("failed");
    expect((await p.run("typescript", ["x"])).kind).toBe("failed");
    expect(asked).toEqual(["lean"]);
    now = 2001;
    await p.run("typescript", ["x"]);
    expect(asked).toEqual(["lean", "typescript"]);
  });

  it("waits for every language when the worker itself failed before it loaded", async () => {
    let now = 0;
    let made = 0;
    const p = new WorkerPool(
      () => {
        made++;
        const w: WorkerLike = {
          onmessage: null,
          onerror: null,
          postMessage() {
            setTimeout(() => w.onerror?.(new Error("the worker script did not load")));
          },
          terminate() {},
        };
        return w;
      },
      2000,
      30000,
      () => now,
    );
    expect((await p.run("lean", ["x"])).kind).toBe("failed");
    expect((await p.run("typescript", ["x"])).kind).toBe("failed");
    expect(made).toBe(1);
    now = 2001;
    await p.run("typescript", ["x"]);
    expect(made).toBe(2);
  });

  it("tries a language that failed to load again, after a wait that doubles", async () => {
    let now = 0;
    let made = 0;
    const p = new WorkerPool(
      () => {
        made++;
        throw new Error("the chunk did not load");
      },
      2000,
      30000,
      () => now,
    );
    expect((await p.run("lean", ["x"])).kind).toBe("failed");
    expect((await p.run("lean", ["x"])).kind).toBe("failed");
    expect(made).toBe(1);
    now = 2001;
    await p.run("lean", ["x"]);
    expect(made).toBe(2);
    now = 4002;
    await p.run("lean", ["x"]);
    expect(made).toBe(2);
    now = 6002;
    await p.run("lean", ["x"]);
    expect(made).toBe(3);
  });

  it("is not cached when it failed: the file is read on a later opening", async () => {
    let broken = true;
    const p = new WorkerPool(() => {
      if (broken) throw new Error("offline");
      return inProcess();
    }, 2000, 30000, () => 0);
    const f = added("a.ts", ["const a = 1;"]);
    expect((await highlightFile(f, "typescript", p))[0]?.[0]).toBeNull();
    expect(cachedHighlight(f)).toBeNull();
    broken = false;
    const q = new WorkerPool(() => inProcess());
    expect((await highlightFile(f, "typescript", q))[0]?.[0]).not.toBeNull();
  });

  it(
    "keeps the page responsive while a crafted Markdown file is slow, and shows it plain",
    async () => {
      // A line of backticks takes the Markdown grammar's regular expression about half a second;
      // 40 of them would hold a thread for twenty.
      const line = `x${"`".repeat(998)}`;
      const made: Worker[] = [];
      const p = new WorkerPool(() => {
        const t = new Worker(new URL("./markdownWorker.mjs", import.meta.url));
        made.push(t);
        const w: WorkerLike = {
          onmessage: null,
          onerror: null,
          postMessage: (req) => t.postMessage(req),
          terminate: () => void t.terminate(),
        };
        t.on("message", (data: Reply) => w.onmessage?.({ data }));
        t.on("error", (e) => w.onerror?.(e));
        return w;
      }, 500, 20000);
      let ticks = 0;
      const tick = setInterval(() => ticks++, 10);
      const started = Date.now();
      const f = added("README.md", Array.from({ length: 40 }, () => line));
      const lines = await highlightFile(f, "markdown", p);
      const took = Date.now() - started;
      clearInterval(tick);
      expect(lines[0]?.every((t) => t === null)).toBe(true);
      expect(cachedHighlight(f)).not.toBeNull();
      // Ended at the budget, not after the twenty seconds the grammar would take.
      expect(took).toBeLessThan(8000);
      // The page's thread ran its timers all the while: about one every 10 ms.
      expect(ticks).toBeGreaterThan(took / 10 / 4);
      expect(made).toHaveLength(1);
    },
    20000,
  );
});

describe("highlightWhole", () => {
  const colours = (t: Token[] | null | undefined) => (t ?? []).map((k) => k.light);

  it("reads a line in the context of the whole file, on both sides", async () => {
    const before = ["/- opened", ...Array.from({ length: 50 }, () => "theorem no : def"), "-/"];
    const after = [...before, "theorem yes : True := trivial"];
    const t = await highlightWhole(after, before, "lean", pool);
    const comment = colours(t?.new[0]);
    expect(colours(t?.new[30])).toEqual(comment);
    expect(colours(t?.old[30])).toEqual(comment);
    expect(colours(t?.new[52])).not.toEqual(comment);
    expect(t?.old).toHaveLength(52);
  });

  it("guesses no comment open before the first line, as a hunk's reading does", async () => {
    const after = ["// see src/**/", "const a = 1;"];
    const t = await highlightWhole(["const g = 1; // x */", ...after], [], "typescript", pool);
    expect(t?.new[0]?.length).toBeGreaterThan(1);
  });

  it("asks once for a file, and never for one that is too long", async () => {
    const asked: Request[] = [];
    const counted = new WorkerPool(() => inProcess(asked));
    const after = ["def a := 1"];
    await highlightWhole(after, [], "lean", counted);
    await highlightWhole(after, [], "lean", counted);
    expect(asked).toHaveLength(1);
    expect(asked[0]?.whole).toBe(true);
    const long = Array.from({ length: MAX_FILE_LINES + 1 }, () => "x");
    expect(await highlightWhole(long, [], "lean", counted)).toBeNull();
    expect(asked).toHaveLength(1);
  });
});