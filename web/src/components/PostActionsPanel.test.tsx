import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { PostAction, Preset } from "../api";
import { ActionResults, ReviewActions } from "./PostActionsPanel";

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

const presets: Preset[] = [
  {
    id: "awaiting-author",
    name: "Awaiting author",
    message: "",
    addLabels: ["awaiting-author"],
    removeLabels: [],
    close: false,
  },
  {
    id: "stale",
    name: "Close as stale",
    message: "Closing: stale.",
    addLabels: [],
    removeLabels: [],
    close: true,
    notAllowed: ["the GitHub proxy does not let the PR be closed"],
  },
];

const panel = (planned: PostAction[], editable = true) =>
  renderToStaticMarkup(
    <ReviewActions
      actions={planned}
      presets={presets}
      editable={editable}
      status={null}
      onChange={() => {}}
    />,
  );

describe("ReviewActions", () => {
  it("shows the review's actions as they are sent, and a button per preset", () => {
    const html = panel(actions);
    expect(html).toContain("adds the label awaiting-author");
    expect(html).toContain("Thanks!\n\nmaintainer merge");
    expect(html).toContain("Remove Add awaiting-author");
    expect(html).toContain("Awaiting author");
  });

  it("marks a preset the proxy would refuse, and offers none it cannot add", () => {
    const html = panel([]);
    expect(html).toContain("Nothing: the review alone is posted.");
    expect(html).toMatch(/class="chip ghost refused" disabled=""/);
    expect(html).toContain("Not allowed by the GitHub proxy yet");
  });

  it("is read only, and absent with nothing to show, when the review is not edited", () => {
    expect(panel([], false)).toBe("");
    expect(panel(actions, false)).not.toContain("Remove");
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