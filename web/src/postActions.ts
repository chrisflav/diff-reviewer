import type { ActionWanted, PostAction, PostActionRun, Preset, PresetInput } from "./api";

/**
 * Post-review actions (API 1.33.0): a repository's triage presets, the checks of their list, which
 * mirror `PostActions.Preset.ofJson` in Lean, what a preset does as actions, and what the review
 * page shows of each. Pure functions only.
 */

/** The most presets a repository lists, labels one adds or removes, and actions a review holds. */
export const MAX_PRESETS = 20;
export const MAX_PRESET_LABELS = 5;
export const MAX_PLANNED = 20;
export const MAX_NAME = 80;
export const MAX_LABEL = 50;
export const MAX_BODY = 8000;

export const kindLabel: Record<PostAction["kind"], string> = {
  addLabel: "Add a label",
  removeLabel: "Remove a label",
  comment: "Comment",
  close: "Close the pull request",
};

/** Why label `l` would be refused, or null. */
export function labelProblem(l: string): string | null {
  if (!/^[A-Za-z0-9._-]{1,50}$/.test(l))
    return `A label is 1 to ${MAX_LABEL} of letters, digits, '-', '_' and '.': what the GitHub proxy can match, not '${l}'.`;
  if (l === "." || l === "..") return "A label is not '.' or '..'.";
  return null;
}

/** Why preset `p` would be refused, or null. */
export function presetProblem(p: PresetInput): string | null {
  if (!/^[a-z0-9-]{1,40}$/.test(p.id)) return "An id is 1 to 40 of a–z, 0–9 and '-'.";
  const name = p.name.trim();
  if (name === "" || name.length > MAX_NAME) return `A name is 1 to ${MAX_NAME} characters.`;
  if (p.message.length > MAX_BODY) return `A message is at most ${MAX_BODY} characters.`;
  if (!/^[\x20-\x7e\n]*$/.test(p.message))
    return "A message is printable ASCII and line breaks: nothing that could not be seen, or told apart, in what is posted.";
  for (const l of [...p.addLabels, ...p.removeLabels]) {
    const why = labelProblem(l);
    if (why !== null) return why;
  }
  if (p.addLabels.length > MAX_PRESET_LABELS || p.removeLabels.length > MAX_PRESET_LABELS)
    return `A preset adds at most ${MAX_PRESET_LABELS} labels and removes at most ${MAX_PRESET_LABELS}.`;
  if (p.addLabels.some((l) => p.removeLabels.includes(l)))
    return "A label is not both added and removed.";
  if (presetActions(p).length === 0)
    return "A preset does something: a message, a label or closing.";
  return null;
}

/** Why the list would be refused, or null. */
export function presetsProblem(list: PresetInput[]): string | null {
  if (list.length > MAX_PRESETS) return `A repository lists at most ${MAX_PRESETS} presets.`;
  const ids = new Set<string>();
  for (const p of list) {
    const why = presetProblem(p);
    if (why !== null) return `${p.name || p.id}: ${why}`;
    if (ids.has(p.id)) return `Two presets have the id '${p.id}'.`;
    ids.add(p.id);
  }
  return null;
}

/** An id for a preset named `name`, not among `taken`. */
export function idFor(name: string, taken: string[]): string {
  const base =
    name
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 36) || "preset";
  let id = base;
  for (let i = 2; taken.includes(id); i++) id = `${base}-${i}`;
  return id;
}

/** Labels typed as a list: split at commas and spaces, each once. */
export function labelsOf(text: string): string[] {
  return [...new Set(text.split(/[\s,]+/).filter((l) => l !== ""))];
}

/** Where an action of a kind runs: the comment, labels removed, labels added, the close. */
const rank: Record<PostAction["kind"], number> = {
  comment: 0,
  removeLabel: 1,
  addLabel: 2,
  close: 3,
};

/** What preset `p` does, as actions, in the order they run; mirrors `Preset.actions` in Lean. */
export function presetActions(p: PresetInput): PostAction[] {
  const of = (kind: PostAction["kind"], what: string, more: Partial<PostAction>): PostAction => ({
    id: p.id,
    name: `${p.name}: ${what}`,
    kind,
    label: null,
    body: null,
    trigger: null,
    preset: p.id,
    ...more,
  });
  return [
    ...(p.message.trim() === "" ? [] : [of("comment", "comment", { body: p.message })]),
    ...p.removeLabels.map((l) => of("removeLabel", `remove ${l}`, { label: l })),
    ...p.addLabels.map((l) => of("addLabel", `add ${l}`, { label: l })),
    ...(p.close ? [of("close", "close", {})] : []),
  ];
}

/** Whether two actions do the same on GitHub. */
export function sameAction(a: PostAction, b: PostAction): boolean {
  return (
    a.kind === b.kind &&
    (a.label ?? null) === (b.label ?? null) &&
    (a.body ?? null) === (b.body ?? null)
  );
}

/**
 * The actions after adding preset `p` to `current`: each once, in the order they run, as the
 * server orders them (`PostActions.plan`).
 */
export function withPreset(current: PostAction[], p: PresetInput): PostAction[] {
  const out = [...current];
  for (const a of presetActions(p)) if (!out.some((b) => sameAction(a, b))) out.push(a);
  return out.slice().sort((a, b) => rank[a.kind] - rank[b.kind]);
}

/** Whether every action of preset `p` is among `current` already. */
export function presetApplied(current: PostAction[], p: PresetInput): boolean {
  const as = presetActions(p);
  return as.length > 0 && as.every((a) => current.some((b) => sameAction(a, b)));
}

/** What a review's actions are sent as (`PUT /api/v1/jobs/{id}/actions`): each one as it is. */
export function wantedOf(actions: PostAction[]): ActionWanted[] {
  return actions.map((a) => ({
    id: a.id,
    name: a.name,
    kind: a.kind,
    label: a.label ?? null,
    body: a.body ?? null,
    preset: a.preset ?? a.id,
  }));
}

/** Why the GitHub proxy would refuse action `a`, by its preset's `notAllowed`; empty if nothing. */
export function refusedOf(a: PostAction, presets: Preset[]): string[] {
  const p = presets.find((x) => x.id === (a.preset ?? a.id));
  if (p === undefined) return [];
  const why = p.notAllowed ?? [];
  const mine = (w: string) =>
    a.kind === "close"
      ? /closed/.test(w)
      : a.kind === "comment"
        ? /comment/.test(w)
        : (a.label ?? "") !== "" &&
          w.includes(`'${a.label ?? ""}'`) &&
          w.includes(a.kind === "addLabel" ? "added" : "removed");
  return why.filter((w) => mine(w) || /lists no post-review action/.test(w));
}

/** Exactly what an action sends GitHub, as the review shows it. */
export function whatIsSent(a: PostAction): string {
  switch (a.kind) {
    case "addLabel":
      return `adds the label ${a.label ?? ""}`;
    case "removeLabel":
      return `removes the label ${a.label ?? ""}`;
    case "close":
      return "closes the pull request";
    default:
      return "comments, followed by the job's hidden marker:";
  }
}

/** What a preset does, in a few words. */
export function presetSummary(p: PresetInput): string {
  const parts: string[] = [];
  if (p.message.trim() !== "") parts.push("comments");
  if (p.removeLabels.length > 0) parts.push(`removes ${p.removeLabels.join(", ")}`);
  if (p.addLabels.length > 0) parts.push(`adds ${p.addLabels.join(", ")}`);
  if (p.close) parts.push("closes the PR");
  return parts.join(", ");
}

/** What became of an action of a job, in words. */
export function runLabel(r: PostActionRun): string {
  if (r.state === "done") return r.doneAt === null ? "done" : `done ${r.doneAt}`;
  if (r.state === "pending") return "runs after the post";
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