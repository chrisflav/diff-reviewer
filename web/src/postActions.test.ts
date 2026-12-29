import { describe, expect, it } from "vitest";
import type { PostActionRun, Preset } from "./api";
import {
  canRetry,
  idFor,
  labelsOf,
  presetActions,
  presetApplied,
  presetProblem,
  presetsProblem,
  presetSummary,
  refusedOf,
  runLabel,
  wantedOf,
  whatIsSent,
  withPreset,
} from "./postActions";

// Three of mathlib4's, as an example.
const awaiting: Preset = {
  id: "awaiting-author",
  name: "Awaiting author",
  message: "Please address the comments.",
  addLabels: ["awaiting-author"],
  removeLabels: [],
  close: false,
};
const thanks: Preset = {
  id: "maintainer-merge",
  name: "Maintainer merge",
  message: "Thanks!\nmaintainer merge",
  addLabels: [],
  removeLabels: [],
  close: false,
};
const stale: Preset = {
  id: "stale",
  name: "Close as stale",
  message: "Closing: stale.",
  addLabels: [],
  removeLabels: ["awaiting-author"],
  close: true,
};

const run = (more: Partial<PostActionRun>): PostActionRun => ({
  ...(presetActions(thanks)[0] ?? { id: "", name: "", kind: "comment" }),
  state: "pending",
  error: null,
  startedAt: null,
  doneAt: null,
  url: null,
  ...more,
});

describe("triage presets", () => {
  it("are checked as the server checks them", () => {
    expect(presetsProblem([awaiting, thanks, stale])).toBeNull();
    expect(presetProblem({ ...awaiting, addLabels: ["awaiting author"] })).toMatch(/GitHub proxy/);
    expect(presetProblem({ ...awaiting, addLabels: ["."] })).toMatch(/'\.'/);
    expect(presetProblem({ ...thanks, message: "a\rb" })).toMatch(/printable ASCII/);
    expect(presetProblem({ ...thanks, message: "Thanks!\u202e egrem" })).toMatch(/printable/);
    expect(presetProblem({ ...thanks, message: "  " })).toMatch(/does something/);
    expect(presetProblem({ ...awaiting, removeLabels: ["awaiting-author"] })).toMatch(/both/);
    expect(presetProblem({ ...thanks, id: "Thanks" })).toMatch(/id/);
    expect(presetsProblem([awaiting, { ...thanks, id: "awaiting-author" }])).toMatch(/Two presets/);
    const many = Array.from({ length: 21 }, (_, i) => ({ ...awaiting, id: `a${i}` }));
    expect(presetsProblem(many)).toMatch(/at most 20/);
  });

  it("are given ids from their names, and labels from what is typed", () => {
    expect(idFor("Please split this PR", [])).toBe("please-split-this-pr");
    expect(idFor("Thanks!", ["thanks"])).toBe("thanks-2");
    expect(idFor("!!!", [])).toBe("preset");
    expect(labelsOf(" a, b  a ")).toEqual(["a", "b"]);
  });

  it("do their actions in the server's order: comment, labels removed, added, close", () => {
    expect(presetActions(stale).map((a) => a.kind)).toEqual(["comment", "removeLabel", "close"]);
    expect(presetActions(stale).every((a) => a.preset === "stale")).toBe(true);
    const both = withPreset(presetActions(awaiting), stale);
    expect(both.map((a) => `${a.kind} ${a.label ?? ""}`.trim())).toEqual([
      "comment",
      "comment",
      "removeLabel awaiting-author",
      "addLabel awaiting-author",
      "close",
    ]);
    expect(withPreset(both, stale)).toHaveLength(5);
    expect(presetApplied(both, stale)).toBe(true);
    expect(presetApplied(both, thanks)).toBe(false);
    expect(presetSummary(stale)).toBe("comments, removes awaiting-author, closes the PR");
    expect(wantedOf(presetActions(thanks))[0]).toMatchObject({ preset: "maintainer-merge" });
  });

  it("say what the proxy would refuse of an action", () => {
    const refusing: Preset = {
      ...stale,
      notAllowed: [
        "the GitHub proxy does not let the label 'awaiting-author' be removed",
        "the GitHub proxy does not let the PR be closed",
      ],
    };
    const [comment, remove, close] = presetActions(stale);
    expect(comment && refusedOf(comment, [refusing])).toEqual([]);
    expect(remove && refusedOf(remove, [refusing])).toHaveLength(1);
    expect(close && refusedOf(close, [refusing])).toEqual([
      "the GitHub proxy does not let the PR be closed",
    ]);
    expect(close && refusedOf(close, [stale])).toEqual([]);
  });

  it("say what they send", () => {
    const [comment, remove, close] = presetActions(stale);
    expect(remove && whatIsSent(remove)).toBe("removes the label awaiting-author");
    expect(close && whatIsSent(close)).toBe("closes the pull request");
    expect(comment && whatIsSent(comment)).toMatch(/hidden marker/);
  });

  it("say what became of them, and are retried only once posted and not done", () => {
    expect(runLabel(run({ state: "done", doneAt: "t" }))).toBe("done t");
    expect(runLabel(run({}))).toBe("runs after the post");
    expect(runLabel(run({ state: "failed", startedAt: "t" }))).toMatch(/looked for/);
    expect(canRetry("posted", [run({ state: "failed" })])).toBe(true);
    expect(canRetry("draft", [run({ state: "failed" })])).toBe(false);
    expect(canRetry("posted", [run({ state: "done" })])).toBe(false);
  });
});