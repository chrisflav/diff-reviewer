import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { PostAction } from "../api";
import { ActionResults, ApprovePanel } from "./PostActionsPanel";

const actions: PostAction[] = [
  {
    id: "awaiting-author",
    name: "Add awaiting-author",
    kind: "addLabel",
    label: "awaiting-author",
    trigger: "request_changes",
  },
  {
    id: "thanks",
    name: "Thanks, and maintainer merge",
    kind: "comment",
    body: "Thanks!\n\nmaintainer merge",
    trigger: null,
  },
];

const panel = (decision: "approve" | "request_changes" | "comment") =>
  renderToStaticMarkup(
    <ApprovePanel
      actions={actions}
      decision={decision}
      busy={false}
      onApprove={() => {}}
      onCancel={() => {}}
    />,
  );

describe("ApprovePanel", () => {
  it("shows each action as it is sent, a label preselected by the decision", () => {
    const html = panel("request_changes");
    expect(html).toContain("adds the label awaiting-author");
    expect(html).toContain("Thanks!\n\nmaintainer merge");
    expect(html.match(/checked=""/g)?.length).toBe(1);
    expect(html).toContain("with one action");
    expect(panel("comment")).not.toContain('checked=""');
  });

  it("never preselects a comment", () => {
    const html = panel("approve");
    expect(html).not.toContain('checked=""');
    expect(html).not.toContain("with one action");
  });
});

describe("ActionResults", () => {
  it("shows a failure with its error, and offers a retry once posted", () => {
    const html = renderToStaticMarkup(
      <ActionResults
        runs={[
          {
            ...actions[1]!,
            state: "failed",
            error: "the GitHub proxy refused the request (403): kleis: no check passed",
            startedAt: null,
            doneAt: null,
            url: null,
          },
        ]}
        status="posted"
        busy={false}
        onRetry={() => {}}
      />,
    );
    expect(html).toContain("the GitHub proxy refused the request");
    expect(html).toContain("Run what is not done");
  });

  it("shows an action the server does not read as invalid, never run", () => {
    const html = renderToStaticMarkup(
      <ActionResults
        runs={[]}
        invalid={[{ index: 0, raw: { id: "later", kind: "reaction" }, why: "unknown kind" }]}
        status="posted"
        busy={false}
        onRetry={() => {}}
      />,
    );
    expect(html).toContain("does not read");
    expect(html).toContain("never run");
    expect(html).toContain("unknown kind");
    expect(html).toContain("reaction");
    expect(html).not.toContain("Run what is not done");
  });

  it("shows nothing when nothing was picked", () => {
    expect(
      renderToStaticMarkup(
        <ActionResults runs={[]} status="posted" busy={false} onRetry={() => {}} />,
      ),
    ).toBe("");
  });
});