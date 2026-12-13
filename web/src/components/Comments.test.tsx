import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { InlineComment } from "../api";
import { toLocal } from "../review";
import { CommentCard, SuggestionChecksContext, type CommentActions } from "./Comments";

const actions: CommentActions = {
  add: () => {},
  update: () => {},
  remove: () => {},
  cancelSelection: () => {},
};

function card(c: InlineComment, folded: boolean, foldable = true) {
  const [comment] = toLocal({ decision: "comment", body: "", comments: [c] }).comments;
  return renderToStaticMarkup(
    <CommentCard
      comment={comment!}
      editable
      actions={actions}
      folded={folded}
      {...(foldable ? { onFold: () => {} } : {})}
    />,
  );
}

const c: InlineComment = {
  file: "a.ts",
  start_line: 3,
  end_line: 4,
  body: "Say what the lemma is for.\nAnd more.",
  severity: "nit",
  category: "style",
  suggestion: "x",
};

describe("CommentCard", () => {
  it("marks a comment the agent proposed, and offers to accept it", () => {
    const [proposed] = toLocal({
      decision: "comment",
      body: "",
      comments: [{ ...c, origin: "agent" }],
    }).comments;
    const html = renderToStaticMarkup(
      <CommentCard comment={proposed!} editable actions={{ ...actions, accept: () => {} }} />,
    );
    expect(html).toContain('class="comment proposed"');
    expect(html).toContain("proposed by the agent");
    expect(html).toContain(">Accept<");
    const mine = card(c, false);
    expect(mine).not.toContain("proposed");
    expect(mine).not.toContain(">Accept<");
  });

  it("folds to one line: its place, severity, category and first words", () => {
    const html = card(c, true);
    expect(html).toContain('aria-expanded="false"');
    expect(html).toContain("lines 3–4");
    expect(html).toContain("nit");
    expect(html).toContain("style");
    expect(html).toContain('<span class="excerpt">Say what the lemma is for. And more.</span>');
    expect(html).not.toContain('class="body"');
    expect(html).not.toContain("suggestion");
    expect(html).not.toContain(">Edit<");
  });

  it("names a folded bare suggestion as one", () => {
    expect(card({ ...c, body: "" }, true)).toContain(
      '<span class="excerpt">Suggested change</span>',
    );
  });

  it("shows everything unfolded, and is not foldable without a way to fold it", () => {
    const open = card(c, false);
    expect(open).toContain('aria-expanded="true"');
    expect(open).toContain('<p class="body">');
    expect(open).toContain('<figure class="suggestion">');
    expect(open).toContain(">Edit<");
    expect(open).not.toContain("excerpt");
    const fixed = card(c, true, false);
    expect(fixed).not.toContain("aria-expanded");
    expect(fixed).toContain('<p class="body">');
  });

  it("shows what its suggestion's check came to, with the details in its tooltip", () => {
    const stored = { decision: "comment" as const, body: "", comments: [{ ...c, id: "c1" }] };
    const [comment] = toLocal(stored).comments;
    const render = (status: string) =>
      renderToStaticMarkup(
        <SuggestionChecksContext.Provider
          value={{
            checks: {
              builds: [],
              compiled: 1,
              failed: 0,
              couldNotCheck: 0,
              suggestions: [
                {
                  comment: 1,
                  id: "c1",
                  file: "a.ts",
                  startLine: 3,
                  endLine: 4,
                  status,
                  exitCode: 1,
                  at: "2026-12-13T12:48:00Z",
                  withHelper: false,
                },
              ],
            },
            stored,
          }}
        >
          <CommentCard comment={comment!} editable actions={actions} />
        </SuggestionChecksContext.Provider>,
      );
    const failed = render("failed");
    expect(failed).toContain('class="tag check check-bad"');
    expect(failed).toContain(">failed to compile<");
    expect(failed).toContain("exit 1, 2026-12-13T12:48:00Z");
    expect(render("unknown")).not.toContain("tag check");
    expect(card(c, false)).not.toContain("tag check");
  });
});