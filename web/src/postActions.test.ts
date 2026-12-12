import { describe, expect, it } from "vitest";
import type { PostAction, PostActionRun } from "./api";
import {
  actionProblem,
  canRetry,
  idFor,
  listProblem,
  preselected,
  runLabel,
  whatIsSent,
} from "./postActions";

// mathlib4's two, as an example.
const awaiting: PostAction = {
  id: "awaiting-author",
  name: "Add awaiting-author",
  kind: "addLabel",
  label: "awaiting-author",
  trigger: "request_changes",
};
const thanks: PostAction = {
  id: "thanks",
  name: "Thanks, and maintainer merge",
  kind: "comment",
  body: "Thanks!\n\nmaintainer merge",
  trigger: null,
};

const run = (more: Partial<PostActionRun>): PostActionRun => ({
  ...thanks,
  state: "pending",
  error: null,
  startedAt: null,
  doneAt: null,
  url: null,
  ...more,
});

describe("post-review actions", () => {
  it("are checked as the server checks them", () => {
    expect(listProblem([awaiting, thanks])).toBeNull();
    expect(actionProblem({ ...awaiting, label: "awaiting author" })).toMatch(/GitHub proxy/);
    expect(actionProblem({ ...awaiting, label: "" })).toMatch(/1 to 50/);
    expect(actionProblem({ ...thanks, body: "  " })).toMatch(/says something/);
    expect(actionProblem({ ...thanks, body: "a\rb" })).toMatch(/printable ASCII/);
    expect(actionProblem({ ...thanks, body: "Thanks!\u202e egrem" })).toMatch(/printable ASCII/);
    expect(actionProblem({ ...thanks, body: "maintainer\u200b merge" })).toMatch(/printable/);
    expect(actionProblem({ ...thanks, trigger: "approve" })).toMatch(/never preselected/);
    expect(actionProblem({ ...awaiting, label: "." })).toMatch(/'\.'/);
    expect(actionProblem({ ...awaiting, label: ".." })).toMatch(/'\.\.'/);
    expect(actionProblem({ ...thanks, id: "Thanks" })).toMatch(/id/);
    expect(listProblem([awaiting, { ...thanks, id: "awaiting-author" }])).toMatch(/Two actions/);
    const many = Array.from({ length: 11 }, (_, i) => ({ ...awaiting, id: `a${i}` }));
    expect(listProblem(many)).toMatch(/at most 10/);
  });

  it("are given ids from their names", () => {
    expect(idFor("Add awaiting-author", [])).toBe("add-awaiting-author");
    expect(idFor("Thanks!", ["thanks"])).toBe("thanks-2");
    expect(idFor("!!!", [])).toBe("action");
  });

  it("are preselected by the review's decision", () => {
    expect(preselected([awaiting, thanks], "request_changes")).toEqual(["awaiting-author"]);
    expect(preselected([awaiting, thanks], "approve")).toEqual([]);
    // A comment with a trigger, as an older list may hold, is still never preselected.
    expect(preselected([{ ...thanks, trigger: "approve" }], "approve")).toEqual([]);
    expect(preselected([awaiting, thanks], "comment")).toEqual([]);
  });

  it("say what they send", () => {
    expect(whatIsSent(awaiting)).toBe("adds the label awaiting-author");
    expect(whatIsSent({ ...awaiting, kind: "removeLabel" })).toBe(
      "removes the label awaiting-author",
    );
    expect(whatIsSent(thanks)).toMatch(/hidden marker/);
  });

  it("say what became of them, and are retried only once posted and not done", () => {
    expect(runLabel(run({ state: "done", doneAt: "t" }))).toBe("done t");
    expect(runLabel(run({ state: "failed" }))).toBe("failed");
    expect(runLabel(run({ state: "failed", startedAt: "t" }))).toMatch(/looked for/);
    expect(canRetry("posted", [run({ state: "failed" })])).toBe(true);
    expect(canRetry("posted", [run({ state: "done" })])).toBe(false);
    expect(canRetry("approved", [run({ state: "pending" })])).toBe(false);
  });
});