/**
 * The review as the job page edits it, and where its comments land in a diff.
 *
 * Pure functions only, so that what the page shows can be checked without a browser.
 */

import {
  severities,
  type Decision,
  type InlineComment,
  type Review,
  type Severity,
  type SuggestionWarning,
} from "./api";
import { displayPath, lineKey, type DiffFile } from "./diff";
import { blankAscii, charLength } from "./text";

/**
 * The key a comment is known by while the page edits it. A symbol, so that it can never clash
 * with a field of the review, and `JSON.stringify` leaves it out on its own.
 */
export const KEY: unique symbol = Symbol("comment key");

/** A comment with a key that stays put while comments around it are added and deleted. */
export interface LocalComment extends InlineComment {
  [KEY]: number;
}

export interface LocalReview {
  decision: Decision;
  body: string;
  comments: LocalComment[];
  [field: string]: unknown;
}

/** Key `r`'s comments: by `keys` where given (a stored edit), else by position. */
export function toLocal(r: Review, keys?: number[]): LocalReview {
  return { ...r, comments: r.comments.map((c, i) => ({ ...c, [KEY]: keys?.[i] ?? i })) };
}

/** The review as the API takes it: every field it came with, the keys dropped. */
export function toReview(r: LocalReview): Review {
  return { ...r, comments: r.comments.map(withoutKey) };
}

function withoutKey(c: LocalComment): InlineComment {
  const out: Partial<LocalComment> & InlineComment = { ...c };
  delete out[KEY];
  return out;
}

export function nextKey(r: LocalReview): number {
  return r.comments.reduce((k, c) => Math.max(k, c[KEY] + 1), 0);
}

/**
 * `old` with the fields a form edits replaced by `edited`'s, and the rest kept. A suggestion
 * turned off is removed, not left behind. With `classified`, the form edited the category and
 * severity too, and one it left empty is removed; without, they are kept as they were.
 */
export function mergeComment(
  old: LocalComment,
  edited: InlineComment,
  classified = false,
): LocalComment {
  const out: LocalComment = {
    ...old,
    file: edited.file,
    start_line: edited.start_line,
    end_line: edited.end_line,
    body: edited.body,
  };
  const fields = classified
    ? (["suggestion", "category", "severity"] as const)
    : (["suggestion"] as const);
  for (const f of ["side", ...fields] as const) {
    if (edited[f] === undefined) delete out[f];
    else (out as Record<string, unknown>)[f] = edited[f];
  }
  return out;
}

/** Equality of JSON values; symbol keys (the comment keys) do not count. */
export function same(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a) && Array.isArray(b))
    return a.length === b.length && a.every((x, i) => same(x, b[i]));
  const ra = a as Record<string, unknown>;
  const rb = b as Record<string, unknown>;
  const ka = Object.keys(ra).filter((k) => ra[k] !== undefined);
  const kb = Object.keys(rb).filter((k) => rb[k] !== undefined);
  return ka.length === kb.length && ka.every((k) => same(ra[k], rb[k]));
}

/** Whether two reviews say the same, keys aside. */
export function sameReview(a: LocalReview, b: LocalReview): boolean {
  return same(toReview(a), toReview(b));
}

/** Whether a comment carries the stable id a newer backend gives every comment. */
function hasId(c: InlineComment): boolean {
  return c.id !== undefined && c.id !== null;
}

/**
 * Whether `k` and `o` may be paired by a guess. Two comments that both carry ids are the same
 * comment exactly when their ids are equal, so no guess applies to them.
 */
function guessable(k: InlineComment, o: InlineComment): boolean {
  return !(hasId(k) && hasId(o));
}

/**
 * Give each of `other`'s comments without a key yet the key of the first comment of `known` that
 * `fits` it and is not taken; among several, the one `rank` puts lowest.
 */
function pair(
  known: LocalComment[],
  other: InlineComment[],
  keys: (number | undefined)[],
  used: Set<number>,
  fits: (k: LocalComment, o: InlineComment) => boolean,
  rank: (k: LocalComment) => number = () => 0,
) {
  other.forEach((o, i) => {
    if (keys[i] !== undefined) return;
    let best: LocalComment | undefined;
    for (const k of known)
      if (!used.has(k[KEY]) && fits(k, o) && (best === undefined || rank(k) < rank(best))) best = k;
    if (best === undefined) return;
    keys[i] = best[KEY];
    used.add(best[KEY]);
  });
}

const byId = (k: InlineComment, o: InlineComment) => hasId(k) && hasId(o) && same(k.id, o.id);

/** Whether a comment is on the lines of the file before the change. */
export function onOldSide(c: { side?: unknown }): boolean {
  return c.side === "LEFT";
}

/** Whether two comments are at one place: the same file, lines and side of the diff. */
export function samePlace(k: InlineComment, o: InlineComment): boolean {
  return (
    k.file === o.file &&
    k.start_line === o.start_line &&
    k.end_line === o.end_line &&
    onOldSide(k) === onOldSide(o)
  );
}

/**
 * Key `other`'s comments by the comments of `known` they are: by id where both carry one;
 * otherwise first those that are the same, then those at the same place (an edited comment keeps
 * its place). With `positional`, the comments left over then pair up in order, as an edit of the
 * same list does; without it, they are new. Without ids this is a guess, and what it gets wrong
 * shows up as a conflict, not as a lost edit.
 */
export function align(
  known: LocalComment[],
  other: InlineComment[],
  positional: boolean,
  fresh: () => number,
): LocalComment[] {
  const keys: (number | undefined)[] = other.map(() => undefined);
  const used = new Set<number>();
  const go = (fits: (k: LocalComment, o: InlineComment) => boolean) =>
    pair(known, other, keys, used, fits);
  go(byId);
  go((k, o) => guessable(k, o) && same(withoutKey(k), o));
  go((k, o) => guessable(k, o) && samePlace(k, o));
  // The first comment not yet taken, in order.
  if (positional) go(guessable);
  return other.map((o, i) => ({ ...o, [KEY]: keys[i] ?? fresh() }));
}

/** A counter past every key in `rs`, for comments that are new to all of them. */
export function freshKeys(...rs: LocalReview[]): () => number {
  let next = Math.max(0, ...rs.map(nextKey));
  return () => next++;
}

/**
 * The review `text` (JSON someone edited) says, keyed against `current` so that edits stay edits
 * of the same comments; new comments get keys `base` has not used either.
 */
export function fromJson(
  text: string,
  current: LocalReview,
  base: LocalReview,
): LocalReview | string {
  const r = parseReview(text);
  if (typeof r === "string") return r;
  return { ...r, comments: align(current.comments, r.comments, true, freshKeys(current, base)) };
}

/**
 * Where this person and another writer changed the same thing differently. For a comment, `key`
 * is its key in the base; `theirs` may carry another key, when it is the comment that took its
 * place on their side (deleted there, and one added in the same file).
 */
export type Conflict =
  | { kind: "field"; name: string; mine: unknown; theirs: unknown }
  | { kind: "comment"; key: number; mine: LocalComment | null; theirs: LocalComment | null };

export function conflictId(c: Conflict): string {
  return c.kind === "field" ? `field:${c.name}` : `comment:${c.key}`;
}

export interface Rebased {
  /** `theirs` with this person's changes made to it; where both changed a thing, theirs. */
  review: LocalReview;
  /** `theirs`, keyed like the edits: what the edits are now changes to. */
  base: LocalReview;
  conflicts: Conflict[];
}

/**
 * Three-way merge of the fields of `base` (an object), `mine` and `theirs`: what only one side
 * changed takes that change. Answers the merge and the names both changed differently.
 */
function mergeFields<T extends Record<string, unknown>>(
  base: T,
  mine: T,
  theirs: T,
  skip: string[] = [],
): [Record<string, unknown>, string[]] {
  const out: Record<string, unknown> = { ...theirs };
  const clashes: string[] = [];
  const names = new Set([...Object.keys(base), ...Object.keys(mine), ...Object.keys(theirs)]);
  for (const name of names) {
    if (skip.includes(name)) continue;
    const [b, m, t] = [base[name], mine[name], theirs[name]];
    let v = t;
    if (same(t, b)) v = m;
    else if (!same(m, b) && !same(m, t)) clashes.push(name);
    if (v === undefined) delete out[name];
    else out[name] = v;
  }
  return [out, clashes];
}

/**
 * Key the other writer's comments by the comments they are: those of `base`, or this person's
 * new ones (`added`) where the other side has the very same (a save of these edits that landed
 * though its answer was lost, or a second tab with the same edits). By id where both carry one;
 * else, in turn: the same as in the base, the same as this person's version of it, the same as
 * one of this person's new ones, at the same place, and — a comment moved — in the same file with
 * the same body or suggestion. Among several equal candidates, one this person edited is taken
 * first and one they deleted last, so that the other side's edits and deletions of identical
 * comments land where they lose least.
 */
function alignTheirs(
  base: LocalReview,
  mine: LocalReview,
  theirs: InlineComment[],
  fresh: () => number,
): LocalComment[] {
  const inBase = new Set(base.comments.map((c) => c[KEY]));
  const mineBy = new Map(mine.comments.map((c) => [c[KEY], c]));
  const added = mine.comments.filter((c) => !inBase.has(c[KEY]));
  const rank = (k: LocalComment) => {
    const m = mineBy.get(k[KEY]);
    return m === undefined ? 2 : same(m, k) ? 1 : 0;
  };
  const keys: (number | undefined)[] = theirs.map(() => undefined);
  const used = new Set<number>();
  const go = (
    known: LocalComment[],
    fits: (k: LocalComment, o: InlineComment) => boolean,
    r?: (k: LocalComment) => number,
  ) => pair(known, theirs, keys, used, fits, r);
  const all = [...base.comments, ...added];
  go(all, byId);
  go(base.comments, (k, o) => guessable(k, o) && same(withoutKey(k), o), rank);
  go(
    base.comments,
    (k, o) => {
      const m = mineBy.get(k[KEY]);
      return m !== undefined && guessable(m, o) && same(withoutKey(m), o);
    },
    rank,
  );
  go(added, (k, o) => guessable(k, o) && same(withoutKey(k), o));
  // The guesses: an edited comment keeps its place, a moved one its words. Each pairs only
  // where the pairing is the one possible, both ways: two comments at one place, or saying the
  // same ("nit: naming"), are not told apart by a guess, and what is left unpaired goes to the
  // conflict path instead.
  const unique = (fits: (k: LocalComment, o: InlineComment) => boolean) => {
    const freeBase = base.comments.filter((k) => !used.has(k[KEY]));
    const freeTheirs = theirs.filter((_, i) => keys[i] === undefined);
    theirs.forEach((o, i) => {
      if (keys[i] !== undefined) return;
      const ks = freeBase.filter((k) => !used.has(k[KEY]) && fits(k, o));
      const k = ks[0];
      if (ks.length !== 1 || k === undefined) return;
      if (freeTheirs.filter((x) => fits(k, x)).length !== 1) return;
      keys[i] = k[KEY];
      used.add(k[KEY]);
    });
  };
  unique((k, o) => guessable(k, o) && samePlace(k, o));
  unique(
    (k, o) =>
      guessable(k, o) &&
      k.file === o.file &&
      ((k.body.trim() !== "" && k.body === o.body) ||
        (k.suggestion !== undefined && k.suggestion === o.suggestion)),
  );
  return theirs.map((o, i) => ({ ...o, [KEY]: keys[i] ?? fresh() }));
}

/** Where a comment is: its lines, and the suggestion, which is written for exactly those. */
const placeFields = ["file", "start_line", "end_line", "side", "suggestion"];

function placeOf(c: InlineComment): unknown[] {
  return placeFields.map((f) => c[f]);
}

/**
 * A comment both sides changed, merged: its place (file, lines and suggestion, as one) and each
 * other field take the change of the side that made one. `null` where both changed the place,
 * or another field, differently: a line moved on one side and a file or a suggestion changed on
 * the other would mix two places.
 */
export function mergeComment3(
  bc: LocalComment,
  mc: LocalComment,
  tc: LocalComment,
): LocalComment | null {
  const [pb, pm, pt] = [placeOf(bc), placeOf(mc), placeOf(tc)];
  if (!same(pm, pb) && !same(pt, pb) && !same(pm, pt)) return null;
  const [merged, clash] = mergeFields(bc, mc, tc, placeFields);
  if (clash.length > 0) return null;
  const from = same(pt, pb) ? mc : tc;
  const out = { ...merged, [KEY]: bc[KEY] } as LocalComment;
  for (const f of placeFields) {
    if (from[f] === undefined) delete out[f];
    else out[f] = from[f];
  }
  return out;
}

/** Whether two comments' ranges overlap or lie within a few lines of each other. */
function near(a: InlineComment, b: InlineComment): boolean {
  return (
    onOldSide(a) === onOldSide(b) &&
    Math.max(a.start_line, b.start_line) - Math.min(a.end_line, b.end_line) <= 3
  );
}

/**
 * Move this person's edits (`mine`, made to `base`) onto a newer version (`theirs`): what only
 * one side changed takes that side's change, field by field, comments included; what both changed
 * alike is that; and what both changed differently is a conflict, left at their version until the
 * person picks one. Nothing the other writer did is undone without the person choosing so.
 */
export function rebase(base: LocalReview, mine: LocalReview, theirsReview: Review): Rebased {
  const theirs: LocalReview = {
    ...theirsReview,
    comments: alignTheirs(base, mine, theirsReview.comments, freshKeys(base, mine)),
  };
  const conflicts: Conflict[] = [];
  const [fields, clashes] = mergeFields(base, mine, theirs, ["comments"]);
  const review = { ...fields, comments: [] } as unknown as LocalReview;
  for (const name of clashes)
    conflicts.push({ kind: "field", name, mine: mine[name], theirs: theirs[name] });

  const byKey = (cs: LocalComment[]) => new Map(cs.map((c) => [c[KEY], c]));
  const [b, m, t] = [byKey(base.comments), byKey(mine.comments), byKey(theirs.comments)];
  const comment = (
    key: number,
    bc: LocalComment,
    mc: LocalComment | null,
    tc: LocalComment | null,
  ): LocalComment | null => {
    if (mc !== null && same(mc, bc)) return tc;
    if (tc !== null && same(tc, bc)) return mc;
    if (mc === null && tc === null) return null;
    if (mc !== null && tc !== null) {
      if (same(mc, tc)) return tc;
      const merged = mergeComment3(bc, mc, tc);
      if (merged !== null) return merged;
    }
    conflicts.push({ kind: "comment", key, mine: mc, theirs: tc });
    return tc;
  };
  for (const tc of theirs.comments) {
    const bc = b.get(tc[KEY]);
    const out = bc === undefined ? tc : comment(tc[KEY], bc, m.get(tc[KEY]) ?? null, tc);
    if (out !== null) review.comments.push(out);
  }
  // Their new comments, which may stand where a comment of the base was.
  const stand = theirs.comments.filter((c) => !b.has(c[KEY]) && !m.has(c[KEY]));
  // The base comments they deleted and this person edited.
  const orphans = base.comments.filter((bc) => {
    const mc = m.get(bc[KEY]);
    return !t.has(bc[KEY]) && mc !== undefined && !same(mc, bc);
  });
  const by = (x: InlineComment, y: InlineComment) =>
    x.file === y.file && guessable(x, y) && near(x, y);
  // The one new comment of theirs by `bc`'s lines, when it is by no other such comment: with two
  // candidates either way, a pairing would be a guess, and a wrong one would drop a comment.
  const standIn = (bc: LocalComment): LocalComment | undefined => {
    const cs = stand.filter((c) => by(c, bc));
    const c = cs[0];
    if (cs.length !== 1 || c === undefined) return undefined;
    return orphans.filter((o) => by(c, o)).length === 1 ? c : undefined;
  };
  for (const bc of base.comments) {
    if (t.has(bc[KEY])) continue;
    const mc = m.get(bc[KEY]) ?? null;
    const sub = mc === null || same(mc, bc) ? undefined : standIn(bc);
    if (sub !== undefined) {
      // Deleted on their side, with a new comment at or just by its lines, and edited on this
      // one: perhaps the same comment, changed by both. Their new one stays until the person
      // picks, and "both" is a choice, since it may be another comment altogether.
      stand.splice(stand.indexOf(sub), 1);
      conflicts.push({ kind: "comment", key: bc[KEY], mine: mc, theirs: sub });
      continue;
    }
    const out = comment(bc[KEY], bc, mc, null);
    if (out !== null) review.comments.push(out);
  }
  // This person's new comments; one the other side has too is there already.
  for (const mc of mine.comments) if (!b.has(mc[KEY]) && !t.has(mc[KEY])) review.comments.push(mc);
  return { review, base: theirs, conflicts };
}

/** `r` with a conflict settled one way. Picking again settles it the other way. */
export type Pick = "mine" | "theirs" | "both";

/** Whether keeping both sides is a choice: both are there, as two comments (not one changed). */
export function canKeepBoth(c: Conflict): boolean {
  return (
    c.kind === "comment" && c.mine !== null && c.theirs !== null && c.mine[KEY] !== c.theirs[KEY]
  );
}

export function resolve(r: LocalReview, c: Conflict, pick: Pick): LocalReview {
  if (c.kind === "field") {
    const out: LocalReview = { ...r };
    const v = pick === "mine" ? c.mine : c.theirs;
    if (v === undefined) delete out[c.name];
    else out[c.name] = v;
    return out;
  }
  // Either side's comment goes, whatever its key, and the one picked takes the first's place.
  const keys = new Set([c.key]);
  if (c.theirs !== null) keys.add(c.theirs[KEY]);
  if (c.mine !== null) keys.add(c.mine[KEY]);
  const keep =
    pick === "both" && canKeepBoth(c) ? [c.theirs, c.mine] : [pick === "mine" ? c.mine : c.theirs];
  const at = r.comments.findIndex((x) => keys.has(x[KEY]));
  const comments = r.comments.filter((x) => !keys.has(x[KEY]));
  comments.splice(at < 0 ? comments.length : at, 0, ...keep.filter((x) => x !== null));
  return { ...r, comments };
}

/** A local review as JSON can hold it: the keys beside the review, not in it. */
export interface Frozen {
  review: Review;
  keys: number[];
}

export function freeze(r: LocalReview): Frozen {
  return { review: toReview(r), keys: r.comments.map((c) => c[KEY]) };
}

export function thaw(f: unknown): LocalReview | null {
  if (typeof f !== "object" || f === null) return null;
  const { review, keys } = f as { review?: unknown; keys?: unknown };
  const r = parseReview(JSON.stringify(review ?? null), false);
  if (typeof r === "string" || !Array.isArray(keys) || keys.length !== r.comments.length)
    return null;
  if (!keys.every((k) => Number.isInteger(k))) return null;
  return toLocal(r, keys as number[]);
}

/** Why the server would refuse `c`, or `null`; mirrors `Review.validate` in Lean. */
export function commentProblem(c: InlineComment): string | null {
  if (c.file.trim() === "") return "The comment names no file.";
  if (!Number.isInteger(c.start_line) || c.start_line < 1) return "Lines start at 1.";
  if (!Number.isInteger(c.end_line) || c.end_line < c.start_line)
    return "The last line is before the first.";
  if (c.body.trim() === "" && c.suggestion === undefined) return "The comment says nothing.";
  if (onOldSide(c) && c.suggestion !== undefined)
    return "A comment on the old version cannot suggest a change: GitHub applies one to the new version only.";
  if (
    c.category !== undefined &&
    (blankAscii(c.category) || charLength(c.category) > MAX_CATEGORY_LENGTH)
  )
    return `The category must be 1 to ${MAX_CATEGORY_LENGTH} characters.`;
  return null;
}

/** The longest category a comment may carry, a rubric's or free text; mirrors Lean's. */
export const MAX_CATEGORY_LENGTH = 100;

/** The most inline comments a review may carry; mirrors `maxInlineComments` in Lean. */
export const MAX_COMMENTS = 200;

/** Why the server would refuse `r`, or `null`; mirrors `Review.validate` in Lean. */
export function reviewProblem(r: Review): string | null {
  if (r.comments.length > MAX_COMMENTS)
    return `The review carries ${r.comments.length} inline comments; a review may carry at most ${MAX_COMMENTS}.`;
  if (r.decision !== "approve" && r.body.trim() === "" && r.comments.length === 0)
    return (
      "The review says nothing: the summary is empty and there are no inline comments. " +
      "GitHub requires one or the other unless the review approves."
    );
  for (const [i, c] of r.comments.entries()) {
    const p = commentProblem(c);
    if (p !== null) return `Comment ${i + 1}: ${p}`;
  }
  return null;
}

const decisions: readonly string[] = ["comment", "approve", "request_changes"];

/**
 * Read a review someone typed as JSON; answers why it is not one, as a string, if it is not.
 * Fields it does not know are kept. `validate` checks it as the server will.
 */
export function parseReview(text: string, validate = true): Review | string {
  let j: unknown;
  try {
    j = JSON.parse(text);
  } catch {
    return "The review is not valid JSON.";
  }
  if (!isObject(j)) return "The review must be a JSON object.";
  if (typeof j.decision !== "string" || !decisions.includes(j.decision))
    return `"decision" must be one of ${decisions.join(", ")}.`;
  if (typeof j.body !== "string") return '"body" must be a string.';
  if (!Array.isArray(j.comments)) return '"comments" must be an array.';
  const comments: InlineComment[] = [];
  for (const [i, c] of (j.comments as unknown[]).entries()) {
    const at = `Comment ${i + 1}`;
    if (!isObject(c)) return `${at} must be an object.`;
    if (typeof c.file !== "string") return `${at}: "file" must be a string.`;
    if (typeof c.start_line !== "number" || typeof c.end_line !== "number")
      return `${at}: "start_line" and "end_line" must be numbers.`;
    if (typeof c.body !== "string") return `${at}: "body" must be a string.`;
    if (c.side !== undefined && c.side !== null && c.side !== "LEFT" && c.side !== "RIGHT")
      return `${at}: "side" must be "LEFT" or "RIGHT".`;
    if (c.suggestion !== undefined && c.suggestion !== null && typeof c.suggestion !== "string")
      return `${at}: "suggestion" must be a string.`;
    if (c.category !== undefined && c.category !== null && typeof c.category !== "string")
      return `${at}: "category" must be a string.`;
    if (
      c.severity !== undefined &&
      c.severity !== null &&
      !severities.includes(c.severity as Severity)
    )
      return `${at}: "severity" must be one of ${severities.join(", ")}.`;
    const out: InlineComment = {
      ...c,
      file: c.file,
      start_line: c.start_line,
      end_line: c.end_line,
      body: c.body,
    };
    // `null` is how some writers say "none"; the server reads it so too.
    if (typeof c.suggestion !== "string") delete out.suggestion;
    // The head's side is what a comment without one is on, and is written so.
    if (c.side !== "LEFT") delete out.side;
    if (typeof c.category !== "string") delete out.category;
    if (typeof c.severity !== "string") delete out.severity;
    comments.push(out);
  }
  const review: Review = { ...j, decision: j.decision as Decision, body: j.body, comments };
  return (validate ? reviewProblem(review) : null) ?? review;
}

function isObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

const hunksByLine = new WeakMap<DiffFile, ReadonlyMap<number, number>>();

/**
 * For each line a file's diff shows, by its `lineKey` on each side that has it, the index of the
 * hunk that shows it.
 */
export function lineHunks(f: DiffFile): ReadonlyMap<number, number> {
  const known = hunksByLine.get(f);
  if (known !== undefined) return known;
  const m = new Map<number, number>();
  hunksByLine.set(f, m);
  f.hunks.forEach((h, hi) => {
    for (const l of h.lines) {
      if (l.newLine !== null) m.set(l.newLine, hi);
      if (l.oldLine !== null) m.set(lineKey("LEFT", l.oldLine), hi);
    }
  });
  return m;
}

export interface Placement {
  /** Per file path, per line (its `lineKey`): the comments that end on it, in review order. */
  anchored: Map<string, Map<number, LocalComment[]>>;
  /** Comments whose last line the diff does not show, or whose file it does not touch. */
  outside: LocalComment[];
  /** Keys of anchored comments whose first line is not in the hunk of the last: GitHub refuses those. */
  split: Set<number>;
  /** Per file path, the lines some comment covers, by `lineKey`. */
  covered: Map<string, Set<number>>;
}

/**
 * Where each comment goes: under the line it ends on, which is where GitHub shows it too.
 * Every comment lands somewhere, so a review whose lines moved loses nothing.
 */
export function placeComments(files: DiffFile[], comments: LocalComment[]): Placement {
  const hunksOf = new Map<string, Map<number, number>>();
  for (const f of files) {
    const path = displayPath(f);
    // A path may be both of a file deleted and of one added in its place.
    hunksOf.set(path, new Map([...(hunksOf.get(path) ?? []), ...lineHunks(f)]));
  }
  const p: Placement = { anchored: new Map(), outside: [], split: new Set(), covered: new Map() };
  for (const c of comments) {
    const lines = hunksOf.get(c.file);
    const end = lineKey(c.side, c.end_line);
    const start = lineKey(c.side, c.start_line);
    const endHunk = lines?.get(end);
    if (lines === undefined || endHunk === undefined) {
      p.outside.push(c);
      continue;
    }
    if (lines.get(start) !== endHunk) p.split.add(c[KEY]);
    let byLine = p.anchored.get(c.file);
    if (byLine === undefined) p.anchored.set(c.file, (byLine = new Map()));
    const at = byLine.get(end);
    if (at === undefined) byLine.set(end, [c]);
    else at.push(c);
    let cov = p.covered.get(c.file);
    if (cov === undefined) p.covered.set(c.file, (cov = new Set()));
    // Over the lines shown, not the range: an agent's range can be absurdly long.
    const [from, to] = [Math.min(start, end), Math.max(start, end)];
    for (const n of lines.keys()) if (n >= from && n <= to) cov.add(n);
  }
  return p;
}

/**
 * How many comments a file carries, for its header. Those on lines it shows: a file whose type
 * changed is two entries of one path, the old deleted and the new added.
 */
export function commentsIn(p: Placement, f: DiffFile): number {
  const byLine = p.anchored.get(displayPath(f));
  if (byLine === undefined) return 0;
  let n = 0;
  const lines = lineHunks(f);
  for (const [at, cs] of byLine) if (lines.has(at)) n += cs.length;
  return n;
}

export function rangeLabel(c: { start_line: number; end_line: number; side?: unknown }): string {
  const lines =
    c.start_line === c.end_line ? `line ${c.end_line}` : `lines ${c.start_line}–${c.end_line}`;
  return onOldSide(c) ? `${lines} of the old version` : lines;
}

/** How long a folded comment's first words may be, in characters. */
export const EXCERPT_LENGTH = 80;

/** A folded comment in one line: its first words, or what it is when it has none. */
export function commentExcerpt(c: InlineComment): string {
  const words = c.body.replace(/\s+/g, " ").trim();
  if (words === "") return c.suggestion !== undefined ? "Suggested change" : "";
  const chars = Array.from(words);
  return chars.length <= EXCERPT_LENGTH ? words : `${chars.slice(0, EXCERPT_LENGTH).join("")}…`;
}

/** A line of a suggestion shown as a diff against the lines it replaces. */
export interface SuggestionLine {
  kind: "del" | "add";
  /** A replaced line's number in the head; an added line's, counted from the first replaced. */
  line: number;
  text: string;
  /** What changed of the line, in characters (code points) from `from` to `to`, where known. */
  changed?: { from: number; to: number };
}

/**
 * Suggestion `suggestion` for the lines from `start` on, whose text in the head is `original`
 * (null when the diff does not show them all): the replaced lines, then the new ones, as GitHub
 * shows a suggested change. An empty suggestion deletes the lines. When as many lines go as come,
 * each pair that differs marks what changed between them, in whole words.
 */
export function suggestionLines(
  original: string | null,
  suggestion: string,
  start: number,
): SuggestionLine[] {
  const before = original === null ? [] : original.split("\n");
  const after = suggestion === "" ? [] : suggestion.split("\n");
  const dels = before.map((text, i): SuggestionLine => ({ kind: "del", line: start + i, text }));
  const adds = after.map((text, i): SuggestionLine => ({ kind: "add", line: start + i, text }));
  if (dels.length === adds.length)
    dels.forEach((d, i) => {
      const a = adds[i]!;
      const span = changedSpan(d.text, a.text);
      if (span === null) return;
      d.changed = { from: span.prefix, to: span.before - span.suffix };
      a.changed = { from: span.prefix, to: span.after - span.suffix };
    });
  return [...dels, ...adds];
}

const wordChar = /[\p{L}\p{N}_]/u;

/**
 * The common start and end of `a` and `b`, in code points and cut back to whole words; null when
 * the lines are the same, or have nothing in common to set the change off from.
 */
function changedSpan(
  a: string,
  b: string,
): { prefix: number; suffix: number; before: number; after: number } | null {
  if (a === b) return null;
  const x = Array.from(a);
  const y = Array.from(b);
  const inWord = (s: string[], i: number) => i >= 0 && i < s.length && wordChar.test(s[i]!);
  let p = 0;
  while (p < x.length && p < y.length && x[p] === y[p]) p++;
  while (p > 0 && inWord(x, p - 1) && (inWord(x, p) || inWord(y, p))) p--;
  let s = 0;
  while (s < x.length - p && s < y.length - p && x[x.length - 1 - s] === y[y.length - 1 - s]) s++;
  while (
    s > 0 &&
    inWord(x, x.length - s) &&
    (inWord(x, x.length - s - 1) || inWord(y, y.length - s - 1))
  )
    s--;
  if (p + s === 0) return null;
  return { prefix: p, suffix: s, before: x.length, after: y.length };
}

/**
 * The job's warning about comment `c`'s suggestion, in words, while `c` is still the comment it
 * was computed for: the same id (when both have one), file, range and number of lines. An edit not
 * yet saved that changes any of these leaves the warning out, until the server, reading the saved
 * review, says again.
 */
export function suggestionWarningFor(
  warnings: SuggestionWarning[] | undefined,
  c: InlineComment,
): string | null {
  if (warnings === undefined || c.suggestion === undefined) return null;
  const lines = c.suggestion.split("\n").length;
  const w = warnings.find(
    (w) =>
      (w.id === null || c.id === undefined || w.id === c.id) &&
      w.file === c.file &&
      w.startLine === c.start_line &&
      w.endLine === c.end_line &&
      w.lines === lines,
  );
  return w?.message ?? null;
}

/** A severity's rank, from 0 (`nit`) to 3 (`blocker`); -1 for a comment without one. */
export function severityRank(s: unknown): number {
  return severities.indexOf(s as Severity);
}

/** How many of `r`'s comments carry severity `s`. */
export function countSeverity(r: Review | null, s: Severity): number {
  return r === null ? 0 : r.comments.filter((c) => c.severity === s).length;
}

export interface CommentFilter {
  /** The severities shown; empty shows all. "none" stands for a comment without one. */
  severities: (Severity | "none")[];
  /** The category shown, "" for all, or `null` for comments without one. */
  category: string | null;
}

export type CommentSort = "place" | "severity" | "category";

/** The comments `f` lets through, in the order `by` puts them. Review order breaks ties. */
export function filterComments<C extends InlineComment>(
  cs: C[],
  f: CommentFilter,
  by: CommentSort,
): C[] {
  const kept = cs.filter((c) => {
    const s = severityRank(c.severity) < 0 ? "none" : (c.severity as Severity);
    if (f.severities.length > 0 && !f.severities.includes(s)) return false;
    if (f.category === null) return c.category === undefined;
    return f.category === "" || c.category === f.category;
  });
  const at = new Map(cs.map((c, i) => [c, i]));
  const order = (a: C, b: C): number => {
    if (by === "severity") {
      const d = severityRank(b.severity) - severityRank(a.severity);
      if (d !== 0) return d;
    } else if (by === "category") {
      // Comments without a category last.
      const [x, y] = [a.category, b.category];
      if (x !== y) {
        if (x === undefined) return 1;
        if (y === undefined) return -1;
        return x < y ? -1 : 1;
      }
    }
    if (by !== "place") return (at.get(a) ?? 0) - (at.get(b) ?? 0);
    if (a.file !== b.file) return a.file < b.file ? -1 : 1;
    if (a.end_line !== b.end_line) return a.end_line - b.end_line;
    return (at.get(a) ?? 0) - (at.get(b) ?? 0);
  };
  return [...kept].sort(order);
}