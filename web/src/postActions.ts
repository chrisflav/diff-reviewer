import type { Decision, PostAction, PostActionRun } from "./api";

/**
 * Post-review actions (API 1.7.0): what a repository may do on a pull request once its review is
 * posted, the checks of its list, which mirror `PostActions.Action.ofJson` in Lean, and what the
 * approval shows of each. Pure functions only.
 */

/** The most actions a repository lists, and the longest name, label and comment. */
export const MAX_ACTIONS = 10;
export const MAX_NAME = 80;
export const MAX_LABEL = 50;
export const MAX_BODY = 8000;

export const kindLabel: Record<PostAction["kind"], string> = {
  addLabel: "Add a label",
  removeLabel: "Remove a label",
  comment: "Comment",
};

/** Why `a` would be refused, or null. */
export function actionProblem(a: PostAction): string | null {
  if (!/^[a-z0-9-]{1,40}$/.test(a.id))
    return "An id is 1 to 40 of a–z, 0–9 and '-'.";
  const name = a.name.trim();
  if (name === "" || name.length > MAX_NAME)
    return `A name is 1 to ${MAX_NAME} characters.`;
  if (a.kind === "comment") {
    const body = a.body ?? "";
    if (body.trim() === "") return "A comment says something.";
    if (body.length > MAX_BODY)
      return `A comment is at most ${MAX_BODY} characters.`;
    if (!/^[\x20-\x7e\n]*$/.test(body))
      return "A comment is printable ASCII and line breaks: nothing that could not be seen, or told apart, in what you approve.";
    if (a.trigger != null)
      return "A comment is never preselected: each is ticked by hand.";
    return null;
  }
  const label = a.label ?? "";
  if (!/^[A-Za-z0-9._-]{1,50}$/.test(label))
    return "A label is 1 to 50 of letters, digits, '-', '_' and '.': what the GitHub proxy can match.";
  if (label === "." || label === "..") return "A label is not '.' or '..'.";
  return null;
}

/** Why the list would be refused, or null. */
export function listProblem(list: PostAction[]): string | null {
  if (list.length > MAX_ACTIONS)
    return `A repository lists at most ${MAX_ACTIONS} actions.`;
  const ids = new Set<string>();
  for (const a of list) {
    const p = actionProblem(a);
    if (p !== null) return `${a.name || a.id}: ${p}`;
    if (ids.has(a.id)) return `Two actions have the id '${a.id}'.`;
    ids.add(a.id);
  }
  return null;
}

/** An id for an action named `name`, not among `taken`. */
export function idFor(name: string, taken: string[]): string {
  const base =
    name
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 36) || "action";
  let id = base;
  for (let i = 2; taken.includes(id); i++) id = `${base}-${i}`;
  return id;
}

/**
 * The actions a review with `decision` starts with picked: the labels it triggers. A comment is
 * never preselected, so that approving without looking posts no text under your name.
 */
export function preselected(list: PostAction[], decision: Decision): string[] {
  return list
    .filter((a) => a.kind !== "comment" && a.trigger === decision)
    .map((a) => a.id);
}

/** Exactly what an action sends GitHub, as the approval shows it. */
export function whatIsSent(a: PostAction): string {
  switch (a.kind) {
    case "addLabel":
      return `adds the label ${a.label ?? ""}`;
    case "removeLabel":
      return `removes the label ${a.label ?? ""}`;
    default:
      return "comments, followed by the job's hidden marker:";
  }
}

/** What became of an action of a job, in words. */
export function runLabel(r: PostActionRun): string {
  if (r.state === "done")
    return r.doneAt === null ? "done" : `done ${r.doneAt}`;
  if (r.state === "pending") return "not run yet";
  if (r.state === "failed")
    return r.startedAt === null
      ? "failed"
      : "failed; whether it reached GitHub is not known, and it is looked for before it runs again";
  return r.state;
}

/** Whether a posted job has actions to run again. */
export function canRetry(status: string, runs: PostActionRun[]): boolean {
  return status === "posted" && runs.some((r) => r.state !== "done");
}