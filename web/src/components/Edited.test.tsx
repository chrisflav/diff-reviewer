import { isValidElement, type ReactElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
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

/** Render `el` and press its `n`th button, without a browser: hooks need a renderer. */
function press(el: ReactElement, n: number) {
  let tree: ReactNode = null;
  function Probe() {
    tree = EditedComments(el.props as Parameters<typeof EditedComments>[0]);
    return null;
  }
  renderToStaticMarkup(<Probe />);
  buttons(tree)[n]!.props.onClick();
}

describe("EditedComments", () => {
  beforeEach(() => {
    vi.stubGlobal("document", { activeElement: null });
    vi.stubGlobal("requestAnimationFrame", () => 0);
  });
  afterEach(() => vi.unstubAllGlobals());

  it("lists what was left out, closed, dropped told from merged, as text", () => {
    const html = renderToStaticMarkup(<EditedComments {...props} />);
    expect(html).toContain("<summary>1 dropped and 1 merged into others by the editor</summary>");
    expect(html).not.toContain("<details open");
    expect(html).toContain("&lt;b&gt;Wrong.&lt;/b&gt;");
    expect(html).toContain("It is there already.");
    expect(html).toContain("Merged into the comment on A.lean, line 5");
    expect(html.match(/>Restore</g)).toHaveLength(2);
  });

  it("gives every Restore a name of its own", () => {
    const twice = { ...edited, merged: [{ ...edited.merged[0]!, comment: comment("m2", 4, "B") }] };
    const html = renderToStaticMarkup(<EditedComments {...props} edited={twice} />);
    const names = [...html.matchAll(/aria-label="(Restore[^"]*)"/g)].map((m) => m[1]);
    expect(new Set(names).size).toBe(2);
  });

  it("shows a major or a blocker openly", () => {
    const major = { ...edited.dropped[0]!, comment: { ...dropped, severity: "major" as const } };
    const html = renderToStaticMarkup(
      <EditedComments {...props} edited={{ ...edited, dropped: [major] }} />,
    );
    const at = html.indexOf("&lt;b&gt;Wrong.");
    expect(at).toBeGreaterThan(-1);
    expect(at).toBeLessThan(html.indexOf("<details"));
    expect(html).toContain("<summary>1 merged into others by the editor</summary>");
  });

  it("says what the platform cut, not the editor", () => {
    const cut = [{ ...edited.dropped[0]!, action: "cut" as const, reason: "Cut by the platform." }];
    const html = renderToStaticMarkup(
      <EditedComments {...props} edited={{ dropped: [], merged: [], cut, error: null }} />,
    );
    expect(html).toContain("<summary>1 cut by the platform</summary>");
    expect(html).not.toContain("Dropped: ");
  });

  it("puts a comment back whole, its id included", () => {
    const onRestore = vi.fn();
    press(<EditedComments {...props} onRestore={onRestore} />, 0);
    expect(onRestore).toHaveBeenCalledWith(dropped);
    const review = toLocal({ decision: "comment", body: "", comments: [kept, dropped] });
    expect(toReview(review).comments[1]).toEqual(dropped);
  });

  it("puts back a comment of an agent run as the run's merge would bring it", () => {
    const onRestore = vi.fn();
    press(<EditedComments {...props} run="r1" onRestore={onRestore} />, 0);
    const { id, ...rest } = dropped;
    expect(onRestore).toHaveBeenCalledWith({ ...rest, fromRun: `r1/${id}` });
    const back = { ...rest, id: "new", fromRun: "r1/d1" };
    const html = renderToStaticMarkup(<EditedComments {...props} run="r1" comments={[back]} />);
    expect(html).toContain("Agent run r1: ");
    expect(html).toContain("in the review again");
    expect(html.match(/>Restore</g)).toHaveLength(1);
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

  it("says that the review is unedited, and shows nothing when it left nothing out", () => {
    const failed = { dropped: [], merged: [], error: "the run ended (failed)" };
    const html = renderToStaticMarkup(<EditedComments {...props} edited={failed} />);
    expect(html).toContain("Unedited: the editor did not finish");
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