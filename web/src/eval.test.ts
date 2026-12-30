import { describe, expect, it } from "vitest";
import type { EvalCompare, EvalEstimate, EvalFlip } from "./api";
import {
  candidateFacts,
  costLine,
  modelProblem,
  modelText,
  deltaText,
  differenceText,
  flipsBySample,
  intervalText,
  labelProblem,
  recallDelta,
  recallOf,
  sameLabels,
  shareText,
  verdictClass,
  withLabel,
} from "./eval";

describe("recallOf", () => {
  it("counts a partly caught comment as a half", () => {
    const r = recallOf({ comments: 4, caught: 1, partial: 1, missed: 2, recall: 0.375 });
    expect(r.percent).toBe("37.5%");
    expect(r.detail).toBe("1 caught, 1 partly, 2 missed of 4");
    expect(r.few).toBe(true);
  });

  it("works it out when the server gave none", () => {
    expect(recallOf({ comments: 2, caught: 1, partial: 0, missed: 1, recall: undefined as never })
      .percent).toBe("50%");
  });

  it("has nothing to show with no comments", () => {
    const r = recallOf({ comments: 0, caught: 0, partial: 0, missed: 0, recall: null });
    expect(r.percent).toBe("—");
    expect(r.few).toBe(false);
  });
});

const estimate: EvalEstimate = {
  version: 1,
  samples: 30,
  fanoutWeight: 1,
  reviewRuns: 30,
  judgeRuns: 30,
  agentRuns: 60,
  chargedToday: 10,
  cap: 100,
  left: 90,
  fits: true,
  rubricSha: null,
};

describe("costLine", () => {
  it("says what a run costs", () => {
    expect(costLine(estimate)).toBe(
      "30 samples × (1 review + 1 judge) = 60 agent runs; 10 of 100 charged in the last 24 hours.",
    );
  });

  it("says when it does not fit", () => {
    const e = { ...estimate, fanoutWeight: 3, agentRuns: 120, fits: false };
    expect(costLine(e)).toBe(
      "30 samples × (3 review sub-runs + 1 judge) = 120 agent runs: more than the 90 left (10 of 100 charged in the last 24 hours).",
    );
  });

  it("says the model the reviews run on, and that the judges do not", () => {
    expect(costLine({ ...estimate, model: "claude-opus-5-6" })).toBe(
      "30 samples × (1 review + 1 judge) = 60 agent runs, reviews on claude-opus-5-6 (judges on the default); 10 of 100 charged in the last 24 hours.",
    );
  });
});

describe("a run's model", () => {
  it("is checked as the server checks it", () => {
    expect(modelProblem("claude-opus-5-6")).toBeNull();
    expect(modelProblem("claude-sonnet-5.6")).toBeNull();
    expect(modelProblem("Claude")).not.toBeNull();
    expect(modelProblem("a b")).not.toBeNull();
    expect(modelProblem("a".repeat(65))).not.toBeNull();
    expect(modelText("claude-opus-5-6")).toBe("on claude-opus-5-6");
    expect(modelText(null)).toBe("");
  });
});

describe("candidateFacts", () => {
  it("puts a candidate in a line", () => {
    expect(
      candidateFacts({
        version: 1,
        passed: true,
        score: 20,
        reasons: [],
        kept: 8,
        substantive: 6,
        trivial: 1,
        external: 0,
        commands: 0,
        thanks: 1,
        suggestions: 2,
        topics: ["generality", "api"],
        substantiveIds: [],
        lines: 119,
        area: "Mathlib/RingTheory",
      }),
    ).toBe("6 substantive of 8 · 119 lines · Mathlib/RingTheory · generality, api");
    expect(candidateFacts(null)).toBe("");
  });
});

describe("verdicts", () => {
  it("are shown by how they went", () => {
    expect(verdictClass("caught")).toBe("agree");
    expect(verdictClass("partial")).toBe("warn");
    expect(verdictClass("wrong")).toBe("disagree");
    expect(verdictClass(null)).toBe("mute");
  });
});

describe("comparisons", () => {
  const flip = (sampleId: string, commentId: number, direction: "up" | "down"): EvalFlip => ({
    sampleId,
    commentId,
    a: direction === "up" ? "missed" : "caught",
    b: direction === "up" ? "caught" : "missed",
    direction,
  });

  it("put the samples that went down first", () => {
    const c = { flips: [flip("a", 1, "up"), flip("b", 2, "down"), flip("a", 3, "up")] };
    expect(flipsBySample(c as EvalCompare).map(([s, fs]) => [s, fs.length])).toEqual([
      ["b", 1],
      ["a", 2],
    ]);
  });

  it("say a share with its parts", () => {
    expect(shareText(3, 4)).toBe("3 of 4 (75%)");
    expect(shareText(0, 0)).toBe("none of 0");
  });

  it("say the change in points", () => {
    expect(deltaText(recallDelta(0.5, 0.625))).toBe("+12.5");
    expect(deltaText(recallDelta(0.5, 0.47))).toBe("−3");
    expect(deltaText(recallDelta(0.5, 0.5))).toBe("0");
    expect(deltaText(recallDelta(null, 0.5))).toBe("—");
  });
});

describe("labels", () => {
  const wrong = { id: 1, label: "wrong", reason: "Not of this one." } as const;

  it("keeps one label a comment, and none for a valid one", () => {
    expect(withLabel([wrong], { ...wrong, reason: "No." })).toEqual([{ ...wrong, reason: "No." }]);
    expect(withLabel([wrong], { id: 1, label: "valid", reason: "" })).toEqual([]);
  });

  it("says what the server would refuse", () => {
    expect(labelProblem([wrong])).toBeNull();
    expect(labelProblem([{ ...wrong, reason: " " }])).toContain("Say why");
    expect(labelProblem([wrong, { id: 2, label: "repeat", of: 1, reason: "x" }])).toContain(
      "does not count",
    );
    expect(labelProblem([{ id: 2, label: "repeat", of: 3, reason: "x" }])).toBeNull();
  });
});

describe("intervals", () => {
  const i = { low: 0.4123, high: 0.63, pulls: 30, approximate: false };

  it("shows an interval, how far to trust it, and why there is none", () => {
    expect(intervalText(i)).toBe("95%: 41.2% to 63%");
    expect(intervalText({ ...i, pulls: 8, approximate: true })).toBe(
      "95%: 41.2% to 63%, approximate (8 pull requests)",
    );
    expect(intervalText({ low: null, high: null, pulls: 3, approximate: false })).toBe(
      "no interval below 5 pull requests (3)",
    );
    expect(intervalText({ low: null, high: null, pulls: 0, approximate: false })).toBe("");
    expect(intervalText(undefined)).toBe("");
  });

  it("does not round a bound to 0 that is not", () => {
    expect(intervalText({ ...i, low: 0.0004 })).toBe("95%: 0.04% to 63%");
    expect(intervalText({ ...i, low: 0 })).toBe("95%: 0% to 63%");
    expect(differenceText({ ...i, value: 0.1, low: 0.0004, high: 0.2 })).toBe("95%: +0.04 to +20");
    expect(differenceText({ ...i, value: 0.1, low: -0.0004, high: 0.2 })).toBe(
      "95%: −0.04 to +20, no clear difference",
    );
  });

  it("calls a difference clear only without 0 and over ten pull requests", () => {
    const d = { value: 0.1, low: 0.02, high: 0.2, approximate: true };
    expect(differenceText({ ...d, pulls: 10 })).toBe(
      "95%: +2 to +20, approximate (10 pull requests)",
    );
    expect(differenceText({ ...d, pulls: 9 })).toContain("no clear difference");
    expect(differenceText({ ...d, low: 0, pulls: 30 })).toContain("no clear difference");
    expect(differenceText({ ...d, low: null, high: null, pulls: 2 })).toBe(
      "no interval below 5 pull requests (2)",
    );
    expect(differenceText(null)).toBe("");
  });
});

describe("sameLabels", () => {
  it("compares what labels say, not their order nor an explicit valid", () => {
    const a = { id: 1, label: "wrong", reason: "x" } as const;
    const b = { id: 2, label: "repeat", of: 3, reason: "y" } as const;
    expect(sameLabels([a, b], [b, a])).toBe(true);
    expect(sameLabels([a], [a, { id: 9, label: "valid", reason: "" }])).toBe(true);
    expect(sameLabels([a], [{ ...a, reason: "z" }])).toBe(false);
    expect(sameLabels([b], [{ ...b, of: 4 }])).toBe(false);
  });
});