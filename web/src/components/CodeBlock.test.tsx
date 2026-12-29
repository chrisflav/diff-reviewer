import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { InlineComment } from "../api";
import { splitFences } from "../fences";
import {
  cachedBlock,
  fenceLanguage,
  highlightBlock,
  MAX_BLOCK_CHARS,
  WorkerPool,
  type WorkerLike,
} from "../highlight";
import type { Reply, Request } from "../highlightCore";
import { toLocal } from "../review";
import { Body } from "./CodeBlock";
import { CommentCard } from "./Comments";

/** A worker that colours each word of a line by its language, and says what it was asked. */
function fakePool(asked: Request[] = [], answer: "tokens" | "silent" = "tokens") {
  const w: WorkerLike = {
    onmessage: null,
    onerror: null,
    terminate: () => {},
    postMessage(req: Request) {
      asked.push(req);
      const reply = (r: Reply) => queueMicrotask(() => w.onmessage?.({ data: r }));
      reply({ id: req.id, kind: "loaded" });
      if (answer === "silent") return;
      reply({
        id: req.id,
        kind: "tokens",
        tokens: req.texts.map((t) =>
          t.split("\n").map((line) =>
            line === ""
              ? null
              : line
                  .split(/(\s+)/)
                  .filter((s) => s !== "")
                  .map((content) => ({ content, light: `#${req.lang}`, italic: false, bold: false })),
          ),
        ),
      });
    },
  };
  return new WorkerPool(() => w, 50, 1000);
}

const actions = { add: () => {}, update: () => {}, remove: () => {}, cancelSelection: () => {} };
function card(c: InlineComment, seed: string | null = null) {
  const [comment] = toLocal({ decision: "comment", body: "", comments: [c] }).comments;
  return renderToStaticMarkup(
    <CommentCard
      comment={comment!}
      editable
      actions={actions}
      suggestionSeed={() => seed}
    />,
  );
}

describe("fenced code blocks", () => {
  it("are read as GitHub reads them, the rest of the body left as written", () => {
    expect(
      splitFences("Look:\n\n```lean\ndef x := 1\n```\n\nand `inline` stays.\n~~~\nplain\n"),
    ).toEqual([
      { kind: "text", text: "Look:" },
      { kind: "code", info: "lean", text: "def x := 1" },
      { kind: "text", text: "and `inline` stays." },
      { kind: "code", info: "", text: "plain\n" },
    ]);
    // A shorter run does not close a longer fence; inline triple backticks are no fence.
    expect(splitFences("````\na\n```\n````")).toEqual([
      { kind: "code", info: "", text: "a\n```" },
    ]);
    expect(splitFences("```a``` b")).toEqual([{ kind: "text", text: "```a``` b" }]);
    // Unclosed: to the end.
    expect(splitFences("x\n```py\nprint(1)")).toEqual([
      { kind: "text", text: "x" },
      { kind: "code", info: "py", text: "print(1)" },
    ]);
  });

  it("take the fence's language, else the comment's file's, else none", () => {
    expect(fenceLanguage("lean", "a.py")).toBe("lean");
    expect(fenceLanguage("Python title=x", null)).toBe("python");
    expect(fenceLanguage("", "Mathlib/A.lean")).toBe("lean");
    expect(fenceLanguage("suggestion", "a.ts")).toBe("typescript");
    expect(fenceLanguage("", null)).toBeNull();
    expect(fenceLanguage("", "README")).toBeNull();
    expect(fenceLanguage("cobol", "a.lean")).toBeNull();
  });

  it("are highlighted as tokens, each one text: the comment is never markup", async () => {
    const asked: Request[] = [];
    const pool = fakePool(asked);
    const body = "Do this:\n```\n<b>not bold</b> := x\n```\n<i>nor this</i>";
    await highlightBlock("<b>not bold</b> := x", "lean", pool);
    const html = renderToStaticMarkup(<Body text={body} path="A.lean" />);
    expect(asked.map((r) => [r.lang, r.whole])).toEqual([["lean", true]]);
    expect(html).toContain('<pre class="code-block data" data-lang="lean">');
    expect(html).toContain('style="--tl:#lean">&lt;b&gt;not</span>');
    expect(html).not.toContain("<b>");
    expect(html).toContain('<p class="prose">&lt;i&gt;nor this&lt;/i&gt;</p>');
    // Read once: the same block again is the cache's.
    await highlightBlock("<b>not bold</b> := x", "lean", pool);
    expect(asked).toHaveLength(1);
  });

  it("leave a body without one as it was", () => {
    expect(renderToStaticMarkup(<Body text={"`a` <b>not bold</b>\n\nb"} path="A.lean" />)).toBe(
      "<p class=\"body\">`a` &lt;b&gt;not bold&lt;/b&gt;\n\nb</p>",
    );
  });

  it("stay plain past the size limit, or the budget, and in no language", async () => {
    const asked: Request[] = [];
    const big = "x".repeat(MAX_BLOCK_CHARS + 1);
    expect(await highlightBlock(big, "lean", fakePool(asked))).toBeNull();
    expect(asked).toHaveLength(0);
    expect(await highlightBlock("slow := 1", "lean", fakePool([], "silent"))).toBeNull();
    expect(cachedBlock("slow := 1", "lean")).toBeNull();
    const html = renderToStaticMarkup(<Body text={"```\nslow := 1\n```"} path="README" />);
    expect(html).toContain('<pre class="code-block data"><code>slow := 1</code></pre>');
  });

  it("highlight a comment's block in its file's language, and its suggestion, as it was shown", async () => {
    const pool = fakePool();
    await highlightBlock("theorem t := rfl", "lean", pool);
    await highlightBlock("  ok := 1", "lean", pool);
    await highlightBlock("  ok := 2", "lean", pool);
    const html = card(
      {
        file: "A.lean",
        start_line: 3,
        end_line: 3,
        body: "Like:\n```\ntheorem t := rfl\n```",
        suggestion: "  ok := 2",
      },
      "  ok := 1",
    );
    expect(html).toContain('style="--tl:#lean">theorem</span>');
    // The suggestion: still the lines it replaces and the new ones, numbered, the change marked.
    expect(html).toContain('aria-label="Suggested change"');
    expect(html).toMatch(/<tr class="ln del">.*>-<\/span>.*--tl:#lean">ok<\/span>/);
    expect(html).toMatch(/<tr class="ln add">.*>\+<\/span>.*--tl:#lean">ok<\/span>/);
    expect(html).toContain('<mark><span class="tok" style="--tl:#lean">2</span></mark>');
    expect(html).toContain('<mark><span class="tok" style="--tl:#lean">1</span></mark>');
  });
});