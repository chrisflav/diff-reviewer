import type { BuildOutcome, SuggestionChecks } from "./api";

/**
 * What a review's agent reported of the pull request's build and of its suggestion checks (API
 * 1.12.0), in words: why a suggestion is "Untested.".
 */

/** `ms` as a person reads a duration: `4m12s`, `38s`, `1h02m`. */
export function durationText(ms: number): string {
  const s = Math.floor(Math.max(0, ms) / 1000);
  const two = (n: number) => String(n).padStart(2, "0");
  if (s < 60) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m${two(s % 60)}s`;
  return `${Math.floor(s / 3600)}h${two(Math.floor((s % 3600) / 60))}m`;
}

/** Whether `b` fetched the build. */
export function fetched(b: BuildOutcome): boolean {
  return b.exitCode === 0 && (b.errorClass === null || b.errorClass === "ok");
}

/** What came of a fetch: "fetched in 4m12s", "failed: dns, after 12s". */
export function buildText(b: BuildOutcome): string {
  if (fetched(b)) return `fetched in ${durationText(b.durationMs)}`;
  const cls = b.errorClass ?? `exit ${b.exitCode}`;
  return `failed: ${cls}, after ${durationText(b.durationMs)}`;
}

/** Each fetch's line, `Build` or `Build (sub-run key)`; "not run" when none was reported. */
export function buildLines(
  c: SuggestionChecks,
): { label: string; text: string; build: BuildOutcome | null }[] {
  if (c.builds.length === 0) return [{ label: "Build", text: "not run", build: null }];
  return c.builds.map((b) => ({
    label: b.subRun === null ? "Build" : `Build (${b.subRun})`,
    text: buildText(b),
    build: b,
  }));
}

/** "3 compiled, 1 failed, 0 could not check", or "none" when nothing was checked. */
export function suggestionsText(c: SuggestionChecks): string {
  if (c.compiled + c.failed + c.couldNotCheck === 0) return "none";
  return `${c.compiled} compiled, ${c.failed} failed, ${c.couldNotCheck} could not check`;
}

/** A run's checks in one line, for a list of runs. */
export function checksSummary(c: SuggestionChecks): string {
  const builds = buildLines(c)
    .map((l) => `${l.label.toLowerCase()} ${l.text}`)
    .join("; ");
  return `${builds}; suggestions checked: ${suggestionsText(c)}`;
}