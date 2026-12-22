import { describe, expect, it } from "vitest";
import type { DiscoveryRule } from "./api";
import {
  blankRule,
  formOfRule,
  poolText,
  readyTargetOf,
  ruleChoices,
  ruleLabel,
  ruleSummary,
  ruleWrite,
} from "./rules";

const rule: DiscoveryRule = {
  id: "r1",
  repository: "acme/widgets",
  name: "Quick",
  query: "label:easy",
  search: "repo:acme/widgets is:pr is:open draft:false label:easy",
  maxLines: 50,
  maxFiles: null,
  maxJobsPerDay: 5,
  enabled: true,
  fanout: false,
  pickN: null,
  criteria: "",
  pickEveryHours: 24,
  version: 3,
  createdAt: "2026-12-01T00:00:00Z",
  updatedAt: "2026-12-01T00:00:00Z",
  ranAt: null,
  error: null,
  jobsToday: 0,
};

describe("ruleWrite", () => {
  it("writes what the form holds, a blank limit as none", () => {
    expect(ruleWrite({ ...blankRule, name: " Quick ", maxLines: "50" })).toEqual({
      name: "Quick",
      query: "",
      maxLines: 50,
      maxFiles: null,
      maxJobsPerDay: 10,
      enabled: true,
      fanout: true,
      pickN: null,
      criteria: "",
      pickEveryHours: 24,
      priority: null,
    });
  });

  it("has no daily limit with a priority, when asked", () => {
    expect(ruleWrite({ ...blankRule, name: "R", priority: "1" })).toMatchObject({
      priority: 1,
      maxJobsPerDay: null,
    });
    expect(
      ruleWrite({ ...blankRule, name: "R", priority: "1", noLimit: false, maxJobsPerDay: "7" }),
    ).toMatchObject({ maxJobsPerDay: 7 });
    expect(ruleWrite({ ...blankRule, name: "R", noLimit: true })).toMatchObject({
      priority: null,
      maxJobsPerDay: 10,
    });
    expect(ruleWrite({ ...blankRule, name: "R", maxJobsPerDay: "" })).toMatch(/required/);
    const unlimited = { ...rule, priority: 2, maxJobsPerDay: null };
    expect(formOfRule(unlimited)).toMatchObject({ noLimit: true, maxJobsPerDay: "10" });
    expect(formOfRule(rule).noLimit).toBe(false);
    expect(ruleSummary(unlimited)).toMatch(/no daily limit of its own/);
  });

  it("sends a priority, but none with a picker", () => {
    expect(ruleWrite({ ...blankRule, name: "R", priority: " 2 " })).toMatchObject({ priority: 2 });
    expect(formOfRule({ ...rule, priority: 3 }).priority).toBe("3");
    expect(ruleWrite(formOfRule(rule))).toMatchObject({ priority: null });
    expect(
      ruleWrite({ ...blankRule, name: "P", pick: true, priority: "2", criteria: "Any." }),
    ).toMatchObject({ priority: null });
    expect(ruleWrite({ ...blankRule, name: "R", priority: "0" })).toMatch(/Priority.*1 to 1000/);
    expect(ruleSummary({ ...rule, priority: 2 })).toMatch(/priority 2 in the ready target/);
  });

  it("round-trips a rule", () => {
    const w = ruleWrite(formOfRule(rule));
    expect(w).toMatchObject({ name: "Quick", maxLines: 50, maxFiles: null, fanout: false });
  });

  it("sends pickN only with a picker", () => {
    expect(ruleWrite({ ...blankRule, name: "P", pick: true, pickN: "4" })).toMatchObject({
      pickN: 4,
    });
    expect(ruleWrite({ ...blankRule, name: "P", pick: false, pickN: "4" })).toMatchObject({
      pickN: null,
    });
  });

  it("says what is wrong", () => {
    expect(ruleWrite({ ...blankRule, name: "" })).toBe("A rule needs a name.");
    expect(ruleWrite({ ...blankRule, name: "a", maxLines: "0" })).toMatch(/Most lines/);
    expect(ruleWrite({ ...blankRule, name: "a", maxJobsPerDay: "" })).toMatch(/required/);
    expect(ruleWrite({ ...blankRule, name: "a", pick: true, pickN: "51" })).toMatch(/1 to 50/);
    expect(ruleWrite({ ...blankRule, name: "a", query: "x".repeat(201) })).toMatch(/200/);
  });
});

describe("the ready target", () => {
  it("reads a target as typed", () => {
    expect(readyTargetOf(" 20 ")).toBe(20);
    expect(readyTargetOf("")).toBeNull();
    expect(readyTargetOf("0")).toMatch(/1 to 500/);
    expect(readyTargetOf("501")).toMatch(/1 to 500/);
  });

  it("says where it stands", () => {
    expect(poolText({ target: 20, ready: 18, underWay: 2, gap: 0 })).toBe(
      "18 of 20 ready, 2 under way",
    );
    expect(poolText({ target: 20, ready: 5, underWay: 0, gap: 15 })).toBe("5 of 20 ready");
  });
});

describe("rule choices", () => {
  it("names a rule with its repository only among several", () => {
    const one = ruleChoices([{ owner: "acme", name: "widgets", items: [rule] }], true);
    expect(one.map((c) => c.label)).toEqual(["autoReview", "Asked for by hand", "Quick"]);
    const two = ruleChoices(
      [
        { owner: "acme", name: "widgets", items: [rule] },
        { owner: "acme", name: "gears", items: [] },
      ],
      false,
    );
    expect(two.map((c) => c.label)).toEqual(["autoReview", "acme/widgets: Quick"]);
  });

  it("labels a job's rule, and one deleted", () => {
    const cs = ruleChoices([{ owner: "acme", name: "widgets", items: [rule] }], false);
    expect(ruleLabel("r1", cs)).toBe("Quick");
    expect(ruleLabel("autoReview", cs)).toBe("autoReview");
    expect(ruleLabel("gone", cs)).toBe("a deleted rule (gone)");
    expect(ruleLabel("gone", [], false)).toBe("a rule");
    expect(ruleLabel("autoReview", ruleChoices([], false), false)).toBe("autoReview");
    expect(ruleLabel(null, cs)).toBeNull();
  });

  it("summarizes a rule", () => {
    expect(ruleSummary(rule)).toBe(
      "reviews every match, at most 50 lines, up to 5 reviews a day, one run each",
    );
    expect(ruleSummary({ ...rule, pickN: 3, fanout: true, maxLines: null })).toBe(
      "a picker picks 3 every 24 h, up to 5 reviews a day",
    );
  });
});