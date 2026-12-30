/**
 * What the evaluation pages show of the numbers, worked out apart from the pages so that it can be
 * checked without a browser: recall with what it is made of, the cost of a run, and the flips
 * between two runs.
 */

import type {
  CommentLabel,
  EvalAssessment,
  EvalCompare,
  EvalDifference,
  EvalEstimate,
  EvalExtraVerdict,
  EvalFlip,
  EvalInterval,
  EvalLabel,
  EvalTally,
  EvalVerdict,
} from "./api";
import { formatRatio } from "./calibration";

/** Recall as the pages show it: the percentage, and the verdicts it is made of. */
export interface ShownRecall {
  /** `"38%"`, or `"—"` with no comments. */
  percent: string;
  /** `"1 caught, 1 partly, 2 missed of 4"`. */
  detail: string;
  /** Whether it rests on few comments. */
  few: boolean;
}

/**
 * `t`'s recall: a caught comment counts one, a partly caught one a half. The server's value is
 * taken when it gave one, so that the page shows what it computed.
 */
export function recallOf(t: EvalTally): ShownRecall {
  const r = formatRatio(2 * t.caught + t.partial, 2 * t.comments, t.recall);
  return {
    percent: r.percent,
    detail: `${t.caught} caught, ${t.partial} partly, ${t.missed} missed of ${t.comments}`,
    few: t.comments > 0 && r.few,
  };
}

/** What one run of a version costs, said plainly, and whether it fits what the day has left. */
/** Why `m` is no model's name for an eval run, as the server checks it; null when it is one. */
export function modelProblem(m: string): string | null {
  if (m.length > 64) return "A model's name is at most 64 characters.";
  if (!/^[a-z0-9.-]+$/.test(m)) return "A model's name is lower-case letters, digits, '.' and '-'.";
  return null;
}

/** A run's model as its label shows it: "on claude-opus-5-6", or "" for the default. */
export function modelText(m: string | null | undefined): string {
  return m == null ? "" : `on ${m}`;
}

export function costLine(e: EvalEstimate): string {
  const review =
    e.fanoutWeight === 1 ? "1 review" : `${e.fanoutWeight} review sub-runs`;
  const runs = `${e.samples} ${e.samples === 1 ? "sample" : "samples"} × (${review} + 1 judge) = ${
    e.agentRuns
  } agent runs`;
  const left = `${e.chargedToday} of ${e.cap} charged in the last 24 hours`;
  const on = (e.model ?? null) === null ? "" : `, reviews on ${e.model} (judges on the default)`;
  return e.fits
    ? `${runs}${on}; ${left}.`
    : `${runs}${on}: more than the ${e.left} left (${left}).`;
}

/** The facts of a candidate, in a line: its substantive comments, size, area and topics. */
export function candidateFacts(a: EvalAssessment | null): string {
  if (a === null) return "";
  const parts = [
    `${a.substantive} substantive of ${a.kept}`,
    `${a.lines} lines`,
    ...(a.area === "" ? [] : [a.area]),
    ...(a.topics.length === 0 ? [] : [a.topics.join(", ")]),
  ];
  return parts.join(" · ");
}

/** The class a verdict is shown with. */
export function verdictClass(v: EvalVerdict | EvalExtraVerdict | null): string {
  switch (v) {
    case "caught":
    case "valid":
      return "agree";
    case "partial":
    case "doubtful":
      return "warn";
    case "missed":
    case "wrong":
      return "disagree";
    default:
      return "mute";
  }
}

/** How a flip reads: `missed → caught`. */
export function flipText(f: EvalFlip): string {
  return `${f.a} → ${f.b}`;
}

/** The flips of a comparison, by sample, those that went down first: what to look at first. */
export function flipsBySample(c: EvalCompare): [string, EvalFlip[]][] {
  const by = new Map<string, EvalFlip[]>();
  for (const f of c.flips) by.set(f.sampleId, [...(by.get(f.sampleId) ?? []), f]);
  const downs = (fs: EvalFlip[]) => fs.filter((f) => f.direction === "down").length;
  return [...by.entries()].sort((x, y) => downs(y[1]) - downs(x[1]) || x[0].localeCompare(y[0]));
}

/** `num` of `den` as a share, `"3 of 4 (75%)"`, or `"none of 0"` when there is nothing. */
export function shareText(num: number, den: number): string {
  if (den === 0) return "none of 0";
  return `${num} of ${den} (${formatRatio(num, den).percent})`;
}

/** The change in recall from `a` to `b`, in points, or null when either has none. */
export function recallDelta(a: number | null, b: number | null): number | null {
  if (a === null || b === null) return null;
  return Math.round((b - a) * 1000) / 10;
}

/** A change in points as the pages show it: `+12.5`, `−3`, `0`. */
export function deltaText(d: number | null): string {
  if (d === null) return "—";
  if (d === 0) return "0";
  return d > 0 ? `+${d}` : `−${-d}`;
}

/** The labels, the default first. */
export const commentLabels: CommentLabel[] = [
  "valid",
  "disputed",
  "wrong",
  "outOfScope",
  "repeat",
];

/** The longest reason the server takes. */
export const MAX_REASON = 300;

/** A label in words. */
export function labelText(label: string, of: number | null): string {
  if (label === "outOfScope") return "out of scope";
  return label === "repeat" && of !== null ? `repeat of ${of}` : label;
}

/** `labels` with `l` in place of the comment's own; a valid comment needs no label. */
export function withLabel(labels: EvalLabel[], l: EvalLabel): EvalLabel[] {
  const rest = labels.filter((x) => x.id !== l.id);
  return l.label === "valid" ? rest : [...rest, l];
}

/** Why the server would refuse `labels`, or null; it checks them again. */
export function labelProblem(labels: EvalLabel[]): string | null {
  for (const l of labels) {
    if (l.label !== "valid" && l.reason.trim() === "")
      return `Say why comment ${l.id} is ${labelText(l.label, null)}.`;
    const target = labels.find((x) => x.id === l.of);
    if (l.label === "repeat" && target !== undefined && target.label !== "valid")
      return `Comment ${l.id} repeats comment ${l.of}, which does not count itself.`;
  }
  return null;
}

/** The fewest pull requests an interval is given for, and a difference is called clear for. */
const MIN_PULLS = 5;
const CLEAR_PULLS = 10;

/** `x` at one decimal, or at two when it would read as 0 there and is not. */
function rounded(x: number): number {
  const one = Math.round(x * 10) / 10;
  return one === 0 ? Math.round(x * 100) / 100 : one;
}

/** How far to trust an interval, after it. */
function trust(i: EvalInterval): string {
  return i.approximate ? `, approximate (${i.pulls} pull requests)` : "";
}

function noInterval(i: EvalInterval): string {
  return i.pulls === 0 ? "" : `no interval below ${MIN_PULLS} pull requests (${i.pulls})`;
}

/** An interval as the pages show it, or nothing: `95%: 41% to 63%`. */
export function intervalText(i: EvalInterval | null | undefined): string {
  if (i == null) return "";
  if (i.low === null || i.high === null) return noInterval(i);
  return `95%: ${rounded(i.low * 100)}% to ${rounded(i.high * 100)}%${trust(i)}`;
}

/**
 * A difference's interval in points, with whether it tells the runs apart: only when it leaves out
 * 0, as the server gave it rather than as it is rounded here, and over enough pull requests.
 */
export function differenceText(d: EvalDifference | undefined): string {
  if (d == null) return "";
  if (d.low === null || d.high === null) return noInterval(d);
  const points = (x: number) => deltaText(rounded(x * 100));
  const clear = (d.low > 0 || d.high < 0) && d.pulls >= CLEAR_PULLS;
  return `95%: ${points(d.low)} to ${points(d.high)}${trust(d)}${clear ? "" : ", no clear difference"}`;
}

/** Whether two sets of labels say the same, in whatever order. */
export function sameLabels(a: EvalLabel[], b: EvalLabel[]): boolean {
  const key = (ls: EvalLabel[]) =>
    ls
      .filter((l) => l.label !== "valid")
      .map((l) => JSON.stringify([l.id, l.label, l.of ?? null, l.reason.trim()]))
      .sort()
      .join();
  return key(a) === key(b);
}