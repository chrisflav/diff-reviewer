import { describe, expect, it } from "vitest";
import type { BuildOutcome, SuggestionChecks } from "./api";
import { buildLines, buildText, checksSummary, durationText, suggestionsText } from "./checks";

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