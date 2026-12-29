/**
 * A repository's settings as the settings page edits them: the checks of a trusted reviewer's
 * login, which mirror `validLogin` and `maxTrustedReviewers` in Lean; the body of a versioned
 * write, which sends back every field read; and a three-way merge, for a save that met a newer
 * version (409).
 *
 * Pure functions only, so that what the page does can be checked without a browser.
 */

import type { PostingMode, Repo, RepoSettings } from "./api";
import { same } from "./review";

/** The most trusted reviewers a repository names (`maxTrustedReviewers`). */
export const MAX_TRUSTED_REVIEWERS = 50;
/** The longest GitHub login. */
export const MAX_LOGIN_LENGTH = 39;
/** The share of pull requests held out when a repository has not said (`Repo.evalShare`). */
export const DEFAULT_EVAL_SHARE = 50;
/** The re-review triggers of a repository that has not said (`defaultTriggers`). */
export const DEFAULT_TRIGGERS = ["mention", "reRequest"];
/** The most triggers a repository names (`maxTriggers`). */
export const MAX_TRIGGERS = 10;
/** The longest label a trigger names (`maxTriggerLabelChars`). */
export const MAX_TRIGGER_LABEL = 100;

/** What the page edits of a repository's settings. */
export interface RepoForm {
  mode: PostingMode;
  autoReview: boolean;
  /** In lower case, once each, as the server stores them. */
  trustedReviewers: string[];
  /** Percent of new pull requests held out as `eval`, 0 to 100. */
  evalShare: number;
  /** Whether the agent checks its code suggestions in a sandbox; off when the server says none. */
  checkSuggestions: boolean;
  /** What puts a pull request the operator reviewed back in the inbox's "waiting for me". */
  reReviewTriggers: string[];
}

/** The fields of a repository that are about the record, not settings a write sends. */
const metaFields = ["owner", "name", "createdAt", "version"];

export function formOf(r: Repo): RepoForm {
  return {
    mode: r.mode,
    autoReview: r.autoReview,
    trustedReviewers: normalLogins(r.trustedReviewers ?? []),
    evalShare: typeof r.evalShare === "number" ? r.evalShare : DEFAULT_EVAL_SHARE,
    checkSuggestions: r.checkSuggestions === true,
    reReviewTriggers: Array.isArray(r.reReviewTriggers)
      ? r.reReviewTriggers.filter((t): t is string => typeof t === "string")
      : DEFAULT_TRIGGERS,
  };
}

/**
 * Fields a server older than API 1.0.0 sent that are not settings any more: the style notes live
 * in the rubrics repository, and a write naming them is a 400. Never sent back.
 */
const retiredFields = ["styleNotes", "styleNotesVersion", "fromProposal"];

/**
 * The triage presets, written only by their own editor (API 1.33.0; the post-review actions
 * before them, which a write never sends: the server refuses them now): a write of the other
 * settings leaves the stored list as it is, the entries the server does not read among them.
 */
const actionFields = [
  "postActions",
  "invalidPostActions",
  "presets",
  "invalidPresets",
  "postAllowlist",
  "allowedFrom",
];

/**
 * The body of a write of `form` over `read`, the settings at the version last read: every field
 * read that is not about the record, a newer build's settings among them, so that a write from
 * this page leaves them as they were, but the post-review actions, which their editor writes; the
 * form on top; and the version, so that a write over a
 * newer one is a 409. The share held out is sent only when the server has it (API 0.6.0), and
 * `checkSuggestions` only when it has that (API 1.2.0), so that an older one is not sent a field
 * it does not know.
 */
export function putBody(read: Repo, form: RepoForm): RepoSettings {
  const out: Record<string, unknown> = { ...read };
  for (const f of [...metaFields, ...retiredFields, ...actionFields]) delete out[f];
  return {
    ...out,
    mode: form.mode,
    autoReview: form.autoReview,
    trustedReviewers: form.trustedReviewers,
    ...("evalShare" in read ? { evalShare: form.evalShare } : {}),
    ...("checkSuggestions" in read ? { checkSuggestions: form.checkSuggestions } : {}),
    ...("reReviewTriggers" in read ? { reReviewTriggers: form.reReviewTriggers } : {}),
    version: read.version,
  };
}

/**
 * What a 409 refusing a write over version `sent` said, when `theirs`, the settings read after it,
 * are still at that version: not that they moved, which a merge mends, but something else, to be
 * shown as the server put it. Null when they moved.
 */
export function saveRefusal(
  sent: number,
  theirs: Pick<Repo, "version">,
  message: string,
): string | null {
  return theirs.version === sent ? message : null;
}

/** The body that registers a repository not registered yet. */
export function registerBody(mode: PostingMode, autoReview: boolean): RepoSettings {
  return { mode, autoReview, version: 0 };
}

/**
 * Why `login` is not a GitHub login, as `validLogin` says it, or null: ASCII letters, digits and
 * single hyphens, not at either end, at most 39 characters.
 */
export function loginProblem(login: string): string | null {
  if (login === "") return "A login cannot be empty.";
  if (login.length > MAX_LOGIN_LENGTH)
    return `A GitHub login has at most ${MAX_LOGIN_LENGTH} characters.`;
  if (!/^[A-Za-z0-9-]*$/.test(login)) return "A GitHub login has only letters, digits and hyphens.";
  if (login.startsWith("-") || login.endsWith("-"))
    return "A GitHub login does not start or end with a hyphen.";
  if (login.includes("--")) return "A GitHub login has no two hyphens in a row.";
  return null;
}

/** Logins as the server stores them: lower case, once each, in the order first given. */
export function normalLogins(logins: string[]): string[] {
  const out: string[] = [];
  for (const l of logins) {
    const n = l.toLowerCase();
    if (!out.includes(n)) out.push(n);
  }
  return out;
}

/**
 * What adding `input` (one or more logins, separated by spaces or commas, an `@` before each
 * allowed) to `list` gives: the new list, or why it is refused.
 */
export function addLogins(list: string[], input: string): { list: string[] } | { problem: string } {
  const given = input
    .split(/[\s,]+/)
    .map((l) => l.replace(/^@/, ""))
    .filter((l) => l !== "");
  if (given.length === 0) return { problem: "Name a GitHub login." };
  for (const l of given) {
    const why = loginProblem(l);
    if (why !== null) return { problem: `'${l}': ${why}` };
  }
  const next = normalLogins([...list, ...given]);
  if (next.length > MAX_TRUSTED_REVIEWERS)
    return { problem: `A repository names at most ${MAX_TRUSTED_REVIEWERS} trusted reviewers.` };
  const fresh = next.length - list.length;
  if (fresh === 0)
    return { problem: given.length === 1 ? "Already listed." : "All of them are listed already." };
  return { list: next };
}

/** Why the form cannot be written, or null; what the server checks, so that it never says 400. */
export function formProblem(f: RepoForm): string | null {
  if (f.mode !== "staged" && f.mode !== "direct") return `'${String(f.mode)}' is not a mode.`;
  if (f.trustedReviewers.length > MAX_TRUSTED_REVIEWERS)
    return `A repository names at most ${MAX_TRUSTED_REVIEWERS} trusted reviewers.`;
  for (const l of f.trustedReviewers) {
    const why = loginProblem(l);
    if (why !== null) return `'${l}': ${why}`;
  }
  return evalShareProblem(f.evalShare);
}

/** Why the server would refuse `evalShare` `n`, or null. */
export function evalShareProblem(n: number): string | null {
  return Number.isInteger(n) && n >= 0 && n <= 100
    ? null
    : "The share held out is a whole number of percent, 0 to 100.";
}

export function sameForm(a: RepoForm, b: RepoForm): boolean {
  return (
    a.mode === b.mode &&
    a.autoReview === b.autoReview &&
    a.evalShare === b.evalShare &&
    a.checkSuggestions === b.checkSuggestions &&
    a.reReviewTriggers.length === b.reReviewTriggers.length &&
    a.reReviewTriggers.every((t, i) => b.reReviewTriggers[i] === t) &&
    a.trustedReviewers.length === b.trustedReviewers.length &&
    a.trustedReviewers.every((l, i) => b.trustedReviewers[i] === l)
  );
}

/** A setting both this page and another write changed, to different values. */
export type RepoConflict =
  | { field: "mode"; mine: PostingMode; theirs: PostingMode }
  | { field: "autoReview"; mine: boolean; theirs: boolean }
  | { field: "evalShare"; mine: number; theirs: number }
  | { field: "checkSuggestions"; mine: boolean; theirs: boolean };

export interface RepoMerged {
  /** The merge, with the other write's value wherever there is a conflict. */
  form: RepoForm;
  conflicts: RepoConflict[];
}

/**
 * The edits from `base` to `mine`, moved onto `theirs`, a newer version. A setting only one side
 * changed takes that side's value. The trusted reviewers merge as a set: the logins this page
 * added are added, those it removed are removed, and every other change of the other write is
 * kept, so that neither side's additions or removals are lost. A mode or `autoReview` both
 * changed to different values is a conflict, left at theirs until a side is picked: nothing is
 * overwritten unasked. With today's two-valued settings no conflict arises (two sides that both
 * changed a setting from its base changed it to the same value); the page still asks, and keeps
 * the sides picked across a reload, so that a setting of more values cannot be overwritten. The
 * share held out both sides changed differently is a conflict.
 */
export function mergeRepoSettings(base: RepoForm, mine: RepoForm, theirs: RepoForm): RepoMerged {
  const conflicts: RepoConflict[] = [];
  const scalar = <K extends RepoConflict["field"]>(k: K): RepoForm[K] => {
    if (mine[k] === base[k] || mine[k] === theirs[k]) return theirs[k];
    if (theirs[k] === base[k]) return mine[k];
    conflicts.push({ field: k, mine: mine[k], theirs: theirs[k] } as RepoConflict);
    return theirs[k];
  };
  const mode = scalar("mode");
  const autoReview = scalar("autoReview");
  const evalShare = scalar("evalShare");
  const checkSuggestions = scalar("checkSuggestions");
  const b = new Set(normalLogins(base.trustedReviewers));
  const m = normalLogins(mine.trustedReviewers);
  const mSet = new Set(m);
  const added = m.filter((l) => !b.has(l));
  const removed = new Set([...b].filter((l) => !mSet.has(l)));
  const trustedReviewers = normalLogins([
    ...normalLogins(theirs.trustedReviewers).filter((l) => !removed.has(l)),
    ...added,
  ]);
  // The triggers merge as a set too, in the other write's order, this page's additions after.
  const bt = new Set(base.reReviewTriggers);
  const mt = new Set(mine.reReviewTriggers);
  const reReviewTriggers = [
    ...theirs.reReviewTriggers.filter((t) => !(bt.has(t) && !mt.has(t))),
    ...mine.reReviewTriggers.filter((t) => !bt.has(t) && !theirs.reReviewTriggers.includes(t)),
  ];
  return {
    form: { mode, autoReview, trustedReviewers, evalShare, checkSuggestions, reReviewTriggers },
    conflicts,
  };
}

/** `form` with conflict `c` settled for `pick`. */
export function resolveRepoConflict(
  form: RepoForm,
  c: RepoConflict,
  pick: "mine" | "theirs",
): RepoForm {
  return { ...form, [c.field]: pick === "mine" ? c.mine : c.theirs };
}

/** Which side of each conflict was picked, by field. */
export type RepoPicks = Partial<Record<RepoConflict["field"], "mine" | "theirs">>;

/** The conflicts of a merge not yet given a side. */
export function openConflicts(conflicts: RepoConflict[], picks: RepoPicks): RepoConflict[] {
  return conflicts.filter((c) => picks[c.field] === undefined);
}

/**
 * Whether `now`, the settings read after a 409, differ from `read`, what the person saw, in
 * `autoReview` alone (or not at all): the mode, the trusted reviewers and every other setting, a
 * newer build's among them, as they were. Only then may a toggle of `autoReview` be written over
 * `now` without asking: turning automatic reviews on is a different decision for a repository
 * whose mode became `direct` meanwhile.
 */
export function onlyAutoReviewChanged(read: Repo, now: Repo): boolean {
  const settings = (r: Repo) => {
    const b: Record<string, unknown> = { ...putBody(r, formOf(r)) };
    delete b.autoReview;
    delete b.version;
    return b;
  };
  return same(settings(read), settings(now));
}

/** A re-review trigger as the page shows it, in words. */
export function triggerLabel(t: string): string {
  if (t === "mention") return "they are mentioned";
  if (t === "reRequest") return "their review is requested again";
  if (t === "newCommits") return "new commits are pushed";
  if (t.startsWith("labelRemoved:"))
    return `the label ${t.slice("labelRemoved:".length)} is removed`;
  return t;
}

/**
 * What adding trigger `t` (`mention`, `reRequest`, `newCommits`, or `labelRemoved:` and a label's
 * name) to `list` gives, as `Trigger.ofString?` and `maxTriggers` check it: the new list, or why
 * it is refused.
 */
export function addTrigger(list: string[], t: string): { list: string[] } | { problem: string } {
  let name = t.trim();
  if (name.startsWith("labelRemoved:")) {
    const label = name.slice("labelRemoved:".length).trim();
    if (label === "") return { problem: "Name the label." };
    if ([...label].length > MAX_TRIGGER_LABEL)
      return { problem: `A label has at most ${MAX_TRIGGER_LABEL} characters.` };
    if ([...label].some((c) => c.charCodeAt(0) < 32))
      return { problem: "A label has no control characters." };
    name = `labelRemoved:${label}`;
  } else if (!["mention", "reRequest", "newCommits"].includes(name))
    return { problem: `'${name}' is not a trigger.` };
  if (list.includes(name)) return { problem: "Already listed." };
  if (list.length >= MAX_TRIGGERS)
    return { problem: `A repository names at most ${MAX_TRIGGERS} triggers.` };
  return { list: [...list, name] };
}