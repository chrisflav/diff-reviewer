import {
  AUTO_REVIEW,
  type DiscoveryRule,
  type PickerPick,
  type ReadyPool,
  type RuleWrite,
} from "./api";

/** What the platform refuses of a rule; it checks again, this only says it sooner. */
export const MAX_RULES = 20;
export const MAX_QUERY_CHARS = 200;
export const MAX_CRITERIA_CHARS = 4000;
export const MAX_PICKS = 50;
export const MAX_PRIORITY = 1000;
export const MAX_READY_TARGET = 500;

/** A rule as its form edits it: numbers as typed, "" for none. */
export interface RuleForm {
  name: string;
  query: string;
  maxLines: string;
  maxFiles: string;
  maxJobsPerDay: string;
  /** No daily limit of its own: taken only with a priority, which the ready target stops. */
  noLimit: boolean;
  enabled: boolean;
  fanout: boolean;
  pick: boolean;
  pickN: string;
  criteria: string;
  pickEveryHours: string;
  /** Its place in the ready target; "" for none. */
  priority: string;
}

export const blankRule: RuleForm = {
  name: "",
  query: "",
  maxLines: "",
  maxFiles: "",
  maxJobsPerDay: "10",
  noLimit: true,
  enabled: true,
  fanout: true,
  pick: false,
  pickN: "3",
  criteria: "",
  pickEveryHours: "24",
  priority: "",
};

export function formOfRule(r: DiscoveryRule): RuleForm {
  return {
    name: r.name,
    query: r.query,
    maxLines: r.maxLines === null ? "" : String(r.maxLines),
    maxFiles: r.maxFiles === null ? "" : String(r.maxFiles),
    maxJobsPerDay: r.maxJobsPerDay === null ? "10" : String(r.maxJobsPerDay),
    noLimit: r.maxJobsPerDay === null,
    enabled: r.enabled,
    fanout: r.fanout,
    pick: r.pickN !== null,
    pickN: r.pickN === null ? "3" : String(r.pickN),
    criteria: r.criteria,
    pickEveryHours: String(r.pickEveryHours),
    priority: r.priority == null ? "" : String(r.priority),
  };
}

/** A whole number from `lo` to `hi` as typed, or why not; "" is `null` when `optional`. */
function wholeIn(
  text: string,
  what: string,
  lo: number,
  hi: number,
  optional: boolean,
): number | null | string {
  const t = text.trim();
  if (t === "") return optional ? null : `${what} is required.`;
  const n = Number(t);
  if (!/^[0-9]+$/.test(t) || n < lo || n > hi)
    return `${what} must be a whole number from ${lo} to ${hi}.`;
  return n;
}

/**
 * The write a form makes, or what is wrong with it. Every field is sent, so that the form is the
 * rule; the platform checks the query's scope itself.
 */
export function ruleWrite(f: RuleForm): RuleWrite | string {
  const name = f.name.trim();
  if (name === "") return "A rule needs a name.";
  if (name.length > 100) return "The name is at most 100 characters.";
  const query = f.query.trim();
  if (query.length > MAX_QUERY_CHARS)
    return `The query is at most ${MAX_QUERY_CHARS} characters.`;
  if (f.criteria.length > MAX_CRITERIA_CHARS)
    return `The criteria are at most ${MAX_CRITERIA_CHARS} characters.`;
  const maxLines = wholeIn(f.maxLines, "Most lines", 1, 1_000_000, true);
  if (typeof maxLines === "string") return maxLines;
  const maxFiles = wholeIn(f.maxFiles, "Most files", 1, 1_000_000, true);
  if (typeof maxFiles === "string") return maxFiles;
  const priority = f.pick ? null : wholeIn(f.priority, "Priority", 1, MAX_PRIORITY, true);
  if (typeof priority === "string") return priority;
  // A rule with a priority may have no daily limit of its own; one without needs one.
  const unlimited = priority !== null && f.noLimit;
  const perDay = unlimited ? null : wholeIn(f.maxJobsPerDay, "Reviews a day", 1, 1000, false);
  if (typeof perDay === "string") return perDay;
  if (perDay === null && !unlimited) return "Reviews a day is required.";
  let pickN: number | null = null;
  if (f.pick) {
    const n = wholeIn(f.pickN, "Picks a run", 1, MAX_PICKS, false);
    if (typeof n === "string") return n;
    pickN = n;
  }
  const every = wholeIn(f.pickEveryHours, "Hours between pickers", 1, 720, false);
  if (typeof every === "string" || every === null) return every ?? "";
  return {
    name,
    query,
    maxLines,
    maxFiles,
    maxJobsPerDay: perDay,
    enabled: f.enabled,
    fanout: f.fanout,
    pickN,
    criteria: f.criteria,
    pickEveryHours: every,
    priority,
  };
}

/** A ready target as typed: a whole number, `null` for none ("" clears it), or why not. */
export function readyTargetOf(text: string): number | null | string {
  return wholeIn(text, "The ready target", 1, MAX_READY_TARGET, true);
}

/** Where a ready target stands, in a few words: "18 of 20 ready, 2 under way". */
export function poolText(p: ReadyPool): string {
  return `${p.ready} of ${p.target} ready${p.underWay > 0 ? `, ${p.underWay} under way` : ""}`;
}

/** What a rule does, in a line. */
export function ruleSummary(r: DiscoveryRule): string {
  const size = [
    r.maxLines === null ? null : `at most ${r.maxLines} lines`,
    r.maxFiles === null ? null : `at most ${r.maxFiles} files`,
  ].filter((x) => x !== null);
  const what =
    r.pickN === null
      ? "reviews every match"
      : `a picker picks ${r.pickN} every ${r.pickEveryHours} h`;
  return [
    what,
    ...size,
    ...(r.priority == null ? [] : [`priority ${r.priority} in the ready target`]),
    r.maxJobsPerDay === null
      ? "no daily limit of its own while there is a ready target, 10 a day otherwise"
      : `up to ${r.maxJobsPerDay} reviews a day`,
    ...(r.fanout ? [] : ["one run each"]),
  ].join(", ");
}

/** A choice of the rule filter: its value for `?rule=`, and what it is called. */
export interface RuleChoice {
  value: string;
  label: string;
}

/**
 * The rules one may filter by: autoReview, by hand (`none`, where `withNone`), and each rule of
 * each repository, named with its repository when there are several.
 */
export function ruleChoices(
  rules: { owner: string; name: string; items: DiscoveryRule[] }[],
  withNone: boolean,
): RuleChoice[] {
  const several = rules.length > 1;
  return [
    { value: AUTO_REVIEW, label: "autoReview" },
    ...(withNone ? [{ value: "none", label: "Asked for by hand" }] : []),
    ...rules.flatMap((r) =>
      r.items.map((x) => ({
        value: x.id,
        label: several ? `${r.owner}/${r.name}: ${x.name}` : x.name,
      })),
    ),
  ];
}

/**
 * What a job's `ruleId` is called, given the rules known; until they are `loaded`, a rule not
 * among them is only "a rule", not taken for deleted.
 */
export function ruleLabel(
  id: string | null | undefined,
  choices: RuleChoice[],
  loaded = true,
): string | null {
  if (id === null || id === undefined) return null;
  const known = choices.find((c) => c.value === id)?.label;
  if (known !== undefined) return known;
  return loaded ? `a deleted rule (${id})` : "a rule";
}

/** What became of a pick, in words. */
export function outcomeText(o: NonNullable<PickerPick["outcome"]> | string): string {
  switch (o) {
    case "made":
      return "Made into a review job.";
    case "exists":
      return "Its head already had a review job.";
    case "capped":
      return "Not made: the rule's or the platform's daily cap was reached.";
    case "closed":
      return "Not made: closed since.";
    case "draft":
      return "Not made: a draft since.";
    case "own":
      return "Not made: your own pull request, which discovery never reviews.";
    case "ruleOff":
      return "Not made: its rule was disabled or deleted since.";
    case "failed":
      return "Not made: it could not be.";
    default:
      return o;
  }
}