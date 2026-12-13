import type {
  BuildOutcome,
  InlineComment,
  Review,
  SuggestionChecks,
  SuggestionStatus,
  SuggestionVerdict,
} from "./api";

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

/** A suggestion's badge: its words, its class (which colours it), and its tooltip. */
export interface CheckBadge {
  text: string;
  className: string;
  title: string;
}

type BadgeWords = { text: string; className: string; title: string };

const badgeWords: Record<SuggestionStatus, BadgeWords> = {
  compiled: { text: "compiled", className: "check-ok", title: "The agent's check compiled it" },
  failed: {
    text: "failed to compile",
    className: "check-bad",
    title: "The agent's last check of it did not compile",
  },
  couldNotCheck: {
    text: "could not check",
    className: "check-warn",
    title: "The agent's check could not elaborate the file",
  },
  notChecked: {
    text: "not checked",
    className: "check-none",
    title: "The agent did not check this suggestion as it is",
  },
  noBuild: {
    text: "no build",
    className: "check-warn",
    title: "The agent had no build of the pull request to check it against",
  },
  edited: {
    text: "edited",
    className: "check-none",
    title: "Changed since the agent drafted it: nothing checked it as it is",
  },
  unknown: { text: "", className: "", title: "" },
};

/** The badge of verdict `v`, or null where nothing is shown (`unknown`, or a status not known). */
export function checkBadge(v: SuggestionVerdict): CheckBadge | null {
  const words = (badgeWords as Partial<Record<string, BadgeWords>>)[v.status];
  if (words === undefined || v.status === "unknown") return null;
  const details = [
    v.withHelper ? "with the lemma from the comment" : null,
    v.exitCode === null ? null : `exit ${v.exitCode}`,
    v.at === null ? null : v.at,
  ].filter((d): d is string => d !== null);
  const text = v.withHelper && v.status === "compiled" ? "compiled, with the lemma" : words.text;
  return {
    text,
    className: words.className,
    title: details.length === 0 ? words.title : `${words.title} (${details.join(", ")})`,
  };
}

/**
 * The verdict of comment `c` as the page shows it: the server's for its id, unless the page holds
 * an edit of its suggestion, file or lines not yet saved (`stored`, the review as the server has
 * it), which makes it `edited`. Null for a comment the server lists none of (a person's own, or
 * new).
 */
export function verdictFor(
  checks: SuggestionChecks | null | undefined,
  stored: Review | null | undefined,
  c: InlineComment,
): SuggestionVerdict | null {
  if (c.id === undefined || c.suggestion === undefined) return null;
  const v = checks?.suggestions?.find((s) => s.id === c.id);
  if (v === undefined) return null;
  const was = stored?.comments.find((s) => s.id === c.id);
  const same =
    was !== undefined &&
    was.file === c.file &&
    was.start_line === c.start_line &&
    was.end_line === c.end_line &&
    was.suggestion !== undefined &&
    normaliseSuggestion(was.suggestion) === normaliseSuggestion(c.suggestion);
  return same ? v : { ...v, status: "edited", exitCode: null, at: null, withHelper: false };
}

/**
 * A suggestion as the server compares it: `\r\n` made `\n`, and one newline after its last line
 * dropped.
 */
export function normaliseSuggestion(s: string): string {
  const t = s.split("\r\n").join("\n");
  return t.endsWith("\n") ? t.slice(0, -1) : t;
}

/** "5 compiled, 1 failed, 1 not checked": the statuses that have any, or null when none has. */
export function statusesText(c: SuggestionChecks): string | null {
  const s = c.statuses;
  if (s === undefined) return null;
  const words: [SuggestionStatus, string][] = [
    ["compiled", "compiled"],
    ["failed", "failed"],
    ["couldNotCheck", "could not check"],
    ["notChecked", "not checked"],
    ["noBuild", "no build"],
    ["edited", "edited"],
  ];
  const parts = words.flatMap(([k, w]) => ((s[k] ?? 0) > 0 ? [`${s[k]} ${w}`] : []));
  return parts.length === 0 ? null : parts.join(", ");
}