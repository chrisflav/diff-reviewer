/**
 * What the evaluation pages show of the numbers, worked out apart from the pages so that it can be
 * checked without a browser: recall with what it is made of, the cost of a run, and the flips
 * between two runs.
 */

import type {
  EvalAssessment,
  EvalCompare,
  EvalEstimate,
  EvalExtraVerdict,
  EvalFlip,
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
export function costLine(e: EvalEstimate): string {
  const review =
    e.fanoutWeight === 1 ? "1 review" : `${e.fanoutWeight} review sub-runs`;
  const runs = `${e.samples} ${e.samples === 1 ? "sample" : "samples"} × (${review} + 1 judge) = ${
    e.agentRuns
  } agent runs`;
  const left = `${e.chargedToday} of ${e.cap} charged in the last 24 hours`;
  return e.fits ? `${runs}; ${left}.` : `${runs}: more than the ${e.left} left (${left}).`;
}

/** The model an eval run's reviews run on, in words; the default is orchestra's to name. */
export function modelText(model: string | null | undefined): string {
  return model ?? "default";
}

/** What a review's runs cost, in words; empty until they have ended, or when no run says. */
export function usageText(u: EvalResult["usage"]): string {
  if (u == null || u.costUsd === null) return "";
  const of = u.models.length === 0 ? "" : ` on ${u.models.join(", ")}`;
  return `${u.complete ? "" : "at least "}$${u.costUsd.toFixed(2)}${of}`;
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