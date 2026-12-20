import { isValidElement, type ReactElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import type { Edited, InlineComment, SubRun } from "../api";
import { toLocal, toReview } from "../review";
import { EditedComments, SubRunsFact } from "./Edited";

const comment = (id: string, line: number, body: string): InlineComment => ({
  id,
  file: "A.lean",
  start_line: line,
  end_line: line,
  body,
  severity: "nit",
  category: "naming",
});

const dropped = { ...comment("d1", 4, "<b>Wrong.</b>"), suggestion: "fixed", extra: 1 };
const edited: Edited = {
  dropped: [{ action: "drop", reason: "It is there already.", subRun: "naming", comment: dropped }],
  merged: [
    {
      action: "merge",
      reason: "The same point.",
      into: "k1",
      subRun: "default",
      comment: comment("m1", 6, "Again."),
    },
  ],
  error: null,
};
const kept = comment("k1", 5, "Rename it.");

const props = {
  edited,
  comments: [kept],
  editable: true,
  atCap: false,
  onRestore: () => {},
};

/** Every button in an element tree, without a browser. */
function buttons(n: ReactNode): ReactElement<{ onClick: () => void }>[] {
  if (Array.isArray(n)) return n.flatMap(buttons);
  if (!isValidElement<{ children?: ReactNode }>(n)) return [];
  if (n.type === "button") return [n as unknown as ReactElement<{ onClick: () => void }>];
  return buttons(n.props.children);
}

describe("EditedComments", () => {
  it("lists what the editor left out, closed, with why, as text", () => {
    const html = renderToStaticMarkup(<EditedComments {...props} />);
    expect(html).toContain("<summary>Dropped by the editor (2)</summary>");
    expect(html).not.toContain("<details open");
    expect(html).toContain("&lt;b&gt;Wrong.&lt;/b&gt;");
    expect(html).toContain("It is there already.");
    expect(html).toContain("Merged into the comment on A.lean, line 5");
    expect(html.match(/>Restore</g)).toHaveLength(2);
  });

  it("puts a comment back whole, its id included", () => {
    const onRestore = vi.fn();
    const [first] = buttons(EditedComments({ ...props, onRestore }));
    first!.props.onClick();
    expect(onRestore).toHaveBeenCalledWith(dropped);
    const review = toLocal({ decision: "comment", body: "", comments: [kept, dropped] });
    expect(toReview(review).comments[1]).toEqual(dropped);
  });

  it("offers no restore of one in the review again, nor where the review is not edited", () => {
    const again = renderToStaticMarkup(<EditedComments {...props} comments={[kept, dropped]} />);
    expect(again.match(/>Restore</g)).toHaveLength(1);
    expect(again).toContain("in the review again");
    expect(renderToStaticMarkup(<EditedComments {...props} editable={false} />)).not.toContain(
      "Restore",
    );
    expect(renderToStaticMarkup(<EditedComments {...props} atCap />)).toContain("disabled");
  });

  it("says that the editor failed, and shows nothing when it left nothing out", () => {
    const failed = { dropped: [], merged: [], error: "the run ended (failed)" };
    const html = renderToStaticMarkup(<EditedComments {...props} edited={failed} />);
    expect(html).toContain("The editor failed");
    expect(html).toContain("the run ended (failed)");
    expect(html).not.toContain("<details");
    expect(
      renderToStaticMarkup(<EditedComments {...props} edited={{ ...failed, error: null }} />),
    ).toBe("");
  });
});

describe("SubRunsFact", () => {
  const sub = (s: Partial<SubRun>): SubRun => ({
    key: "default",
    category: null,
    status: "submitted",
    queueEntry: null,
    attempts: 1,
    error: null,
    comments: 2,
    updatedAt: "",
    ...s,
  });
  const fact = (subRuns: SubRun[]) =>
    renderToStaticMarkup(
      <dl>
        <SubRunsFact subRuns={subRuns} />
      </dl>,
    );

  it("names the editor among the sub-runs", () => {
    const html = fact([
      sub({}),
      sub({ key: "naming", category: "naming", comments: 1 }),
      sub({ key: "editor", status: "waiting", attempts: 0, comments: null }),
    ]);
    expect(html).toContain(">general<");
    expect(html).toContain("submitted, 1 comment<");
    expect(html).toContain(">editor<");
    expect(html).toContain("waiting for the others");
    expect(fact([sub({ key: "editor", comments: 3 })])).toContain("submitted, 3 comments kept");
    expect(fact([sub({ key: "editor", status: "skipped", comments: null })])).toContain(
      "nothing to edit",
    );
  });

  it("shows nothing of a review of one run", () => {
    expect(fact([])).toBe("<dl></dl>");
  });
});