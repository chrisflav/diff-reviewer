import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { parseDiff } from "../diff";
import type { InlineComment, SuggestionWarning } from "../api";
import { KEY, placeComments, toLocal } from "../review";
import type { Selection } from "../selection";
import { SuggestionWarningsContext, type CommentActions } from "./Comments";
import {
  DiffView,
  FOLD_LINES,
  foldedPerFile,
  keptFolds,
} from "./DiffView";
import { Highlighted } from "./Highlighted";

const actions: CommentActions = {
  add: () => {},
  update: () => {},
  remove: () => {},
  cancelSelection: () => {},
};

const diff = `diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -1,2 +1,2 @@
 const x = 1;
-<b>old</b>
+<img src=x onerror=alert(1)>
`;

function render(
  text: string,
  bodies: (string | InlineComment)[],
  editable: boolean,
  selection: Selection | null = null,
  canAdd: boolean = editable,
  warnings: SuggestionWarning[] = [],
  suggestionSeed: (file: string, start: number, end: number) => string | null = () => null,
) {
  const files = parseDiff(text);
  const review = toLocal({
    decision: "comment",
    body: "",
    comments: bodies.map((body) =>
      typeof body === "string" ? { file: "a.ts", start_line: 1, end_line: 2, body } : body,
    ),
  });
  return renderToStaticMarkup(
    <SuggestionWarningsContext.Provider value={warnings}>
      <DiffView
        files={files}
        placement={placeComments(files, review.comments)}
        editable={editable}
        canAdd={canAdd}
        selection={selection}
        onSelect={() => {}}
        onRangeChange={() => {}}
        actions={actions}
        suggestionSeed={suggestionSeed}
      />
    </SuggestionWarningsContext.Provider>,
  );
}

describe("DiffView", () => {
  it("shows the diff's and the review's text as text", () => {
    const html = render(diff, ["<script>alert(1)</script>"], false);
    expect(html).not.toContain("<script>");
    expect(html).not.toContain("<img");
    expect(html).toContain("&lt;script&gt;alert(1)&lt;/script&gt;");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
  });

  it("puts a comment after the line it ends on", () => {
    const html = render(diff, ["the comment"], false);
    expect(html.indexOf("the comment")).toBeGreaterThan(html.indexOf("onerror"));
    expect(html).toContain("lines 1–2");
  });

  it("offers line numbers as buttons only when the review can be edited", () => {
    expect(render(diff, [], false)).not.toContain('class="lnum"');
    const html = render(diff, [], true);
    expect(html).toContain('aria-label="Comment on line 2 of a.ts (added)"');
    // One tab stop per file.
    expect(html.match(/tabindex="0"/g)).toHaveLength(1);
  });

  describe("on removed lines", () => {
    const old = (line: number, extra: Partial<InlineComment> = {}): InlineComment => ({
      file: "a.ts",
      start_line: line,
      end_line: line,
      side: "LEFT",
      body: "on the old line",
      ...extra,
    });

    it("offers their old numbers as buttons that say so", () => {
      const html = render(diff, [], true);
      expect(html).toContain('aria-label="Comment on removed line 2 of the old version of a.ts"');
      expect(html).toContain('data-line="-2"');
    });

    it("puts a comment under the removed line, not under the new one of that number", () => {
      const html = render(diff, [old(2)], false);
      expect(html.indexOf("on the old line")).toBeGreaterThan(html.indexOf("&lt;b&gt;old"));
      expect(html.indexOf("on the old line")).toBeLessThan(html.indexOf("onerror"));
      expect(html).toContain("line 2 of the old version");
    });

    it("shows a comment on the old side of a line both versions have", () => {
      expect(render(diff, [old(1)], false)).toContain("on the old line");
    });

    it("shows and takes comments on a deleted file, by the name it had", () => {
      const gone = `diff --git a/a.ts b/a.ts
deleted file mode 100644
--- a/a.ts
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
`;
      const html = render(gone, [old(2)], true);
      expect(html).toContain("on the old line");
      expect(html).toContain("1 comment");
      expect(html.match(/class="lnum"/g)).toHaveLength(2);
      expect(html.match(/tabindex="0"/g)).toHaveLength(1);
    });

    it("opens a form without a suggestion", () => {
      const html = render(diff, [], true, {
        file: "a.ts",
        side: "LEFT",
        start: 2,
        end: 2,
        anchor: 2,
      });
      expect(html).toContain("From old line");
      expect(html).not.toContain("Suggest a change");
      expect(html).toContain("On the old version of the file");
      expect(html.match(/class="ln del selected"/g)).toHaveLength(1);
      expect(html).not.toContain('class="ln add selected"');
    });
  });

  it("opens the comment form under the last picked line", () => {
    const html = render(diff, [], true, { file: "a.ts", side: "RIGHT", start: 1, end: 2, anchor: 1 });
    expect(html).toContain("Add comment");
    expect(html.indexOf("Add comment")).toBeGreaterThan(html.indexOf("onerror"));
  });

  it("folds a large file", () => {
    const n = FOLD_LINES + 1;
    const big = `diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -0,0 +1,${n} @@
${Array.from({ length: n }, (_, i) => `+line ${i}`).join("\n")}
`;
    const html = render(big, [], false);
    expect(html).toContain("a.ts");
    expect(html).not.toContain("line 7");
    expect(html).not.toMatch(/<details[^>]*open/);
  });

  it("shows what it could not read, open, and sizes the number columns", () => {
    const html = render(
      diff.replace("@@ -1,2 +1,2 @@", "@@ -99999,2 +99999,2 @@") + "@@ -x @@\n",
      [],
      false,
    );
    expect(html).toContain("Unreadable hunk header: @@ -x @@");
    expect(html).toContain("digits-6");
  });

  it("shows the job's suggestion warning beside its comment's suggestion", () => {
    const short: InlineComment = {
      file: "a.ts",
      start_line: 1,
      end_line: 2,
      body: "",
      suggestion: "const x = 2;",
      id: "k",
    };
    const warning: SuggestionWarning = {
      comment: 1,
      id: "k",
      file: "a.ts",
      startLine: 1,
      endLine: 2,
      lines: 1,
      message: "replaces lines 1–2 with 1 line",
    };
    const html = render(diff, [short], true, null, true, [warning]);
    expect(html).toMatch(/Suggested change<span class="warn">: replaces lines 1–2 with 1 line/);
    expect(html.indexOf("replaces lines")).toBeLessThan(html.indexOf("const x = 2;"));
    expect(render(diff, [short], true)).not.toContain("replaces lines");
    // The comment no longer has the range the warning was computed for: an unsaved edit.
    expect(render(diff, [{ ...short, start_line: 2 }], true, null, true, [warning])).not.toContain(
      "replaces lines",
    );
  });

  it("offers no line to comment on past the cap, and keeps the comments editable", () => {
    const html = render(diff, ["kept"], true, null, false);
    expect(html).not.toContain('class="lnum"');
    expect(html).toContain("Edit");
  });

  it("puts a comment under its line's code, past the line numbers", () => {
    const html = render(diff, ["the comment"], false);
    expect(html).toMatch(
      /<tr class="anchor"><td colSpan="2" class="gutter"><\/td><td class="thread">/i,
    );
    const form = render(diff, [], true, { file: "a.ts", side: "RIGHT", start: 1, end: 2, anchor: 1 });
    expect(form).toMatch(/<tr class="anchor composer"><td colSpan="2" class="gutter"><\/td>/i);
  });

  it("shows a suggestion as a diff against the lines it replaces", () => {
    const c: InlineComment = {
      file: "a.ts",
      start_line: 1,
      end_line: 2,
      body: "",
      suggestion: "const x = 2;",
    };
    const seed = (file: string, start: number, end: number) =>
      file === "a.ts" && start === 1 && end === 2
        ? "const x = 1;\n<img src=x onerror=alert(1)>"
        : null;
    const html = render(diff, [c], false, null, false, [], seed);
    const block = html.slice(html.indexOf('<figure class="suggestion">'));
    expect(block).toContain('aria-label="Suggested change"');
    expect(block.match(/<tr class="ln del">/g)).toHaveLength(2);
    expect(block.match(/<tr class="ln add">/g)).toHaveLength(1);
    expect(block.indexOf("&lt;img")).toBeLessThan(block.indexOf('<tr class="ln add">'));
    // Lines are paired only when as many come as go.
    expect(block).not.toContain("<mark>");
    // Without the replaced lines, the new ones and a word on why.
    const html2 = render(diff, [c], false, null, false, []);
    const bare = html2.slice(html2.indexOf('<figure class="suggestion">'));
    expect(bare).not.toContain('<tr class="ln del">');
    expect(bare).toContain("does not show all the commented lines");
  });

  it("offers to fold every comment, each by a button that says whether it is open", () => {
    const html = render(diff, ["one", "two"], true);
    expect(html).toContain("Collapse all comments");
    expect(html).toContain("Expand all comments");
    expect(html.match(/aria-expanded="true"/g)).toHaveLength(2);
    expect(html).toContain('aria-label="Comment on a.ts lines 1–2"');
    expect(render(diff, [], true)).not.toContain("all comments");
  });

  describe("folds", () => {
    const two = `diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -1 +1 @@
-a
+b
diff --git a/b.ts b/b.ts
--- a/b.ts
+++ b/b.ts
@@ -1 +1 @@
-a
+b
`;
    const files = parseDiff(two);
    const comments = toLocal({
      decision: "comment",
      body: "",
      comments: [
        { file: "a.ts", start_line: 1, end_line: 1, body: "on a" },
        { file: "b.ts", start_line: 1, end_line: 1, body: "on b" },
        { file: "c.ts", start_line: 1, end_line: 1, body: "outside" },
      ],
    }).comments;
    const placement = placeComments(files, comments);
    const [onA, onB, outside] = comments.map((c) => c[KEY]) as [number, number, number];

    it("leave a file's set as it was when a comment in another file folds", () => {
      const before = foldedPerFile(new Map(), new Set([onB]), placement);
      expect([...(before.get("b.ts") ?? [])]).toEqual([onB]);
      expect(before.has("a.ts")).toBe(false);
      const after = foldedPerFile(before, new Set([onA, onB]), placement);
      // The same object, so that the memoised file of b.ts is not drawn again.
      expect(after.get("b.ts")).toBe(before.get("b.ts"));
      expect([...(after.get("a.ts") ?? [])]).toEqual([onA]);
    });

    it("forget the comments that are gone, and only those", () => {
      const kept = new Set([onA, outside]);
      expect(keptFolds(kept, placement)).toBe(kept);
      const gone = placeComments(files, comments.slice(1));
      expect([...keptFolds(kept, gone)]).toEqual([outside]);
    });
  });
});

describe("Highlighted", () => {
  it("draws each token as an element whose text is escaped, its colours as properties", () => {
    const html = renderToStaticMarkup(
      <Highlighted
        tokens={[
          {
            content: "<img src=x onerror=alert(1)>",
            light: "#cf222e",
            dark: "#ff7b72",
            italic: true,
            bold: false,
          },
          { content: " plain", italic: false, bold: false },
        ]}
      />,
    );
    expect(html).not.toContain("<img");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
    expect(html).toContain('class="tok tok-i" style="--tl:#cf222e;--td:#ff7b72"');
    expect(html).toContain('<span class="tok"> plain</span>');
  });
});