import { describe, expect, it } from "vitest";
import type { BuildOutcome, Review, SuggestionChecks, SuggestionVerdict } from "./api";
import {
  buildLines,
  buildText,
  checkBadge,
  checksSummary,
  durationText,
  statusesText,
  suggestionsText,
  normaliseSuggestion,
  verdictFor,
} from "./checks";

const build = (b: Partial<BuildOutcome>): BuildOutcome => ({
  subRun: null,
  exitCode: 0,
  durationMs: 252000,
  errorClass: "ok",
  lines: [],
  at: "2026-12-13T12:48:00Z",
  ...b,
});

const checks = (c: Partial<SuggestionChecks>): SuggestionChecks => ({
  builds: [],
  compiled: 0,
  failed: 0,
  couldNotCheck: 0,
  ...c,
});

describe("checks", () => {
  it("says durations as a person reads them", () => {
    expect(durationText(252000)).toBe("4m12s");
    expect(durationText(38400)).toBe("38s");
    expect(durationText(3720000)).toBe("1h02m");
  });

  it("says what a fetch came to", () => {
    expect(buildText(build({}))).toBe("fetched in 4m12s");
    expect(buildText(build({ exitCode: 1, errorClass: "dns", durationMs: 38000 }))).toBe(
      "failed: dns, after 38s",
    );
    expect(buildText(build({ exitCode: 2, errorClass: null, durationMs: 0 }))).toBe(
      "failed: exit 2, after 0s",
    );
  });

  it("says a build that was not fetched was not run", () => {
    expect(buildLines(checks({}))).toEqual([{ label: "Build", text: "not run", build: null }]);
  });

  it("names a sub-run's build", () => {
    const lines = buildLines(
      checks({
        builds: [build({}), build({ subRun: "style", exitCode: 1, errorClass: "timeout" })],
      }),
    );
    expect(lines.map((l) => [l.label, l.text])).toEqual([
      ["Build", "fetched in 4m12s"],
      ["Build (style)", "failed: timeout, after 4m12s"],
    ]);
  });

  it("counts the checks", () => {
    expect(suggestionsText(checks({}))).toBe("none");
    expect(suggestionsText(checks({ compiled: 3, failed: 1, couldNotCheck: 2 }))).toBe(
      "3 compiled, 1 failed, 2 could not check",
    );
    expect(checksSummary(checks({ builds: [build({})], compiled: 1 }))).toBe(
      "build fetched in 4m12s; suggestions checked: 1 compiled, 0 failed, 0 could not check",
    );
  });
});

const verdict = (v: Partial<SuggestionVerdict>): SuggestionVerdict => ({
  comment: 1,
  id: "c1",
  file: "A.lean",
  startLine: 4,
  endLine: 4,
  status: "compiled",
  exitCode: 0,
  at: "2026-12-13T12:48:00Z",
  withHelper: false,
  ...v,
});

describe("suggestion checks", () => {
  it("gives each status its badge, and none for unknown", () => {
    expect(checkBadge(verdict({}))?.text).toBe("compiled");
    expect(checkBadge(verdict({}))?.className).toBe("check-ok");
    expect(checkBadge(verdict({ status: "failed", exitCode: 1 }))?.text).toBe("failed to compile");
    expect(checkBadge(verdict({ status: "failed" }))?.className).toBe("check-bad");
    expect(checkBadge(verdict({ status: "couldNotCheck" }))?.text).toBe("could not check");
    expect(checkBadge(verdict({ status: "notChecked", exitCode: null }))?.text).toBe("not checked");
    expect(checkBadge(verdict({ status: "noBuild" }))?.className).toBe("check-warn");
    expect(checkBadge(verdict({ status: "edited" }))?.text).toBe("edited");
    expect(checkBadge(verdict({ status: "unknown" }))).toBeNull();
    expect(checkBadge(verdict({ status: "a newer one" }))).toBeNull();
  });

  it("says in the tooltip how it was checked", () => {
    const b = checkBadge(verdict({ withHelper: true }));
    expect(b?.text).toBe("compiled, with the lemma");
    expect(b?.title).toBe(
      "The agent's check compiled it " +
        "(with the lemma from the comment, exit 0, 2026-12-13T12:48:00Z)",
    );
  });

  it("shows a suggestion edited on the page, not yet saved, as edited", () => {
    const stored: Review = {
      decision: "comment",
      body: "",
      comments: [
        { id: "c1", file: "A.lean", start_line: 4, end_line: 4, body: "", suggestion: "x" },
      ],
    };
    const c = checks({ suggestions: [verdict({})] });
    const same = { ...stored.comments[0]!, body: "Reworded." };
    expect(verdictFor(c, stored, same)?.status).toBe("compiled");
    expect(verdictFor(c, stored, { ...same, suggestion: "y" })?.status).toBe("edited");
    expect(verdictFor(c, stored, { ...same, side: "LEFT" })?.status).toBe("edited");
    expect(verdictFor(c, stored, { ...same, suggestion: `${same.suggestion}\n` })?.status).toBe(
      "compiled",
    );
    expect(verdictFor(c, stored, { ...same, id: "mine" })).toBeNull();
    const { suggestion: _, ...plain } = same;
    expect(verdictFor(c, stored, plain)).toBeNull();
  });

  it("normalises a suggestion as the server does", () => {
    expect(normaliseSuggestion("a\r\nb\r\n")).toBe("a\nb");
    expect(normaliseSuggestion("a\n\n")).toBe("a\n");
    expect(normaliseSuggestion("a")).toBe("a");
  });

  it("counts the statuses that have any", () => {
    expect(
      statusesText(checks({ statuses: { compiled: 5, failed: 1, notChecked: 1, unknown: 3 } })),
    ).toBe("5 compiled, 1 failed, 1 not checked");
    expect(statusesText(checks({ statuses: { compiled: 0, unknown: 2 } }))).toBeNull();
    expect(statusesText(checks({}))).toBeNull();
  });
});