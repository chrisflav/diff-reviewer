/**
 * The inbox as its pages show it: which tab a pull request is under and in what order, how old
 * something is, a timeline event in words, and the operator's threads grouped by the review they
 * were in.
 *
 * Pure functions only, so that what the pages do can be checked without a browser.
 */

import type {
  AgentReview,
  SinceDraft,
  CommentAssessment,
  Decision,
  InboxItem,
  ReviewThread,
  ThreadStatus,
  TimelineEvent,
} from "./api";

export type InboxTab =
  "waiting" | "mine" | "found" | "requested" | "assigned" | "author" | "closed";

export const inboxTabs: { id: InboxTab; label: string }[] = [
  { id: "waiting", label: "Waiting for me" },
  { id: "mine", label: "My pull requests" },
  { id: "found", label: "Found for you" },
  { id: "requested", label: "Requested" },
  { id: "assigned", label: "Assigned" },
  { id: "author", label: "Waiting on author" },
  { id: "closed", label: "Recently closed" },
];

/**
 * The tab a pull request is under. A mention of someone who never reviewed it is under
 * *requested*, with its reason saying so; an approval waits on its author like any review that
 * fired nothing. Null for a state this build does not know.
 */
export function tabOf(state: string): InboxTab | null {
  switch (state) {
    case "waitingForMe":
      return "waiting";
    case "requested":
    case "mentioned":
      return "requested";
    case "assigned":
      return "assigned";
    case "waitingOnAuthor":
    case "approved":
      return "author";
    case "merged":
    case "closed":
      return "closed";
    case "found":
      return "found";
    case "mine":
      return "mine";
    default:
      return null;
  }
}

/**
 * The pull requests under `tab`, in the order to work through them: those waiting for the
 * operator longest waiting first; the operator's own what is their move first (`ownFirst`); those
 * closed most recently closed first; the rest most recently updated first.
 */
export function itemsOf(items: InboxItem[], tab: InboxTab): InboxItem[] {
  const under = items.filter((i) => tabOf(i.state) === tab && !noLongerMatches(i));
  if (tab === "found") return [...under].sort(quickestFirst);
  if (tab === "mine") return [...under].sort(ownFirst);
  const key = (i: InboxItem): string =>
    (tab === "waiting"
      ? i.since
      : tab === "closed"
        ? i.closedAt
        : i.updatedAt) ?? "";
  return [...under].sort((a, b) => {
    const c = key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0;
    return tab === "waiting" ? c : -c;
  });
}

/**
 * The operator's own pull requests in the order of what needs them: changes requested, CI
 * failing, a merge conflict, new comments, then what waits on others; each most recently updated
 * first.
 */
export function ownFirst(a: InboxItem, b: InboxItem): number {
  const rank = (i: InboxItem): number => i.own?.rank ?? 4;
  if (rank(a) !== rank(b)) return rank(a) - rank(b);
  const ua = a.updatedAt ?? "";
  const ub = b.updatedAt ?? "";
  return ua < ub ? 1 : ua > ub ? -1 : 0;
}

/** The kinds of what one of the operator's own waits on that are the operator's move. */
export const ownMoves = ["changesRequested", "ciFailing", "conflict", "newComments"];

/** Whether a pull request discovery found no longer matches the rule that found it. */
export function noLongerMatches(i: InboxItem): boolean {
  return i.state === "found" && i.found != null && (i.found.noLongerMatches ?? null) !== null;
}

/** The found pull requests that no longer match their rule: kept apart, not in the tab. */
export function leftOutOf(items: InboxItem[]): InboxItem[] {
  return items.filter(noLongerMatches).sort(quickestFirst);
}

const reviewStateText: Record<string, string> = {
  APPROVED: "an approval",
  CHANGES_REQUESTED: "a request for changes",
  COMMENTED: "a review",
};

/** One thing that happened since the agent's review began: a label it names, and the rest. */
export interface SincePart {
  label: string | null;
  text: string;
}

/**
 * What happened since the agent's review began, one part each: "awaiting-author" (a label) "added
 * by alice", "1 comment by alice". Empty when nothing did.
 */
export function sinceDraftParts(events: SinceDraft[] | undefined): SincePart[] {
  const parts: SincePart[] = [];
  const counted = new Map<string, number>();
  for (const e of events ?? []) {
    const by = e.actor || "someone";
    switch (e.kind) {
      case "labeled":
        parts.push({ label: e.label ?? "?", text: `added by ${by}` });
        break;
      case "unlabeled":
        parts.push({ label: e.label ?? "?", text: `removed by ${by}` });
        break;
      case "comment":
        counted.set(by, (counted.get(by) ?? 0) + 1);
        break;
      case "review":
        parts.push({ label: null, text: `${reviewStateText[e.state ?? ""] ?? "a review"} by ${by}` });
        break;
      default:
        parts.push({ label: null, text: `${stateChangeText[e.kind] ?? e.kind} by ${by}` });
    }
  }
  for (const [actor, n] of counted)
    parts.push({ label: null, text: `${n} comment${n === 1 ? "" : "s"} by ${actor}` });
  return parts;
}

/** The same in a sentence, labels in quotes; null when nothing happened. */
export function sinceDraftText(events: SinceDraft[] | undefined): string | null {
  const parts = sinceDraftParts(events);
  if (parts.length === 0) return null;
  return parts.map((p) => (p.label === null ? p.text : `“${p.label}” ${p.text}`)).join("; ");
}

const stateChangeText: Record<string, string> = {
  merged: "merged",
  closed: "closed",
  reopened: "reopened",
  convertToDraft: "made a draft",
  readyForReview: "marked ready for review",
};

/** Its size in lines changed; null when not read. */
export function linesOf(i: InboxItem): number | null {
  return i.size == null ? null : i.size.additions + i.size.deletions;
}

/**
 * Found pull requests, quickest to act on first: a plain approval of the whole latest version,
 * then the smallest, then the one found last.
 */
function quickestFirst(a: InboxItem, b: InboxItem): number {
  const approves = (i: InboxItem) => (i.agentReview?.approves === true ? 0 : 1);
  if (approves(a) !== approves(b)) return approves(a) - approves(b);
  const la = linesOf(a) ?? Infinity;
  const lb = linesOf(b) ?? Infinity;
  if (la !== lb) return la < lb ? -1 : 1;
  const fa = a.found?.at ?? "";
  const fb = b.found?.at ?? "";
  return fa < fb ? 1 : fa > fb ? -1 : 0;
}

/** A picker's reason, cut for the row: the whole is shown on asking. */
export function shortReason(reason: string, max = 120): { short: string; cut: boolean } {
  const one = reason.replace(/\s+/g, " ").trim();
  return one.length <= max
    ? { short: one, cut: false }
    : { short: `${one.slice(0, max - 1)}…`, cut: true };
}

/** How many pull requests are under each tab. */
export function tabCounts(items: InboxItem[]): Record<InboxTab, number> {
  const out: Record<InboxTab, number> = {
    waiting: 0,
    mine: 0,
    found: 0,
    requested: 0,
    assigned: 0,
    author: 0,
    closed: 0,
  };
  for (const i of items) {
    if (noLongerMatches(i)) continue;
    const t = tabOf(i.state);
    if (t !== null) out[t]++;
  }
  return out;
}

/** How long ago instant `iso` was, at `now`: `40s`, `12m`, `5h`, `3d`, `7w`; `—` without one. */
export function age(iso: string | null | undefined, now: number): string {
  if (iso === null || iso === undefined || iso === "") return "—";
  const t = Date.parse(iso);
  if (Number.isNaN(t)) return "—";
  const s = Math.max(0, Math.floor((now - t) / 1000));
  if (s < 60) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  if (s < 86400) return `${Math.floor(s / 3600)}h`;
  if (s < 86400 * 14) return `${Math.floor(s / 86400)}d`;
  return `${Math.floor(s / (86400 * 7))}w`;
}

/** The head's checks, in a word, and the class that colours it. */
export function ciOf(ci: string | null): {
  text: string;
  tone: "ok" | "bad" | "wait" | "none";
} {
  switch (ci) {
    case "SUCCESS":
      return { text: "passing", tone: "ok" };
    case "FAILURE":
    case "ERROR":
      return { text: "failing", tone: "bad" };
    case "PENDING":
    case "EXPECTED":
      return { text: "running", tone: "wait" };
    default:
      return { text: "—", tone: "none" };
  }
}

const decisionText: Record<Decision, string> = {
  approve: "approve",
  request_changes: "request changes",
  comment: "comment",
};

const sinceText: Record<Decision, string> = {
  approve: "approve the changes",
  request_changes: "request changes to the changes",
  comment: "comment on the changes",
};

/**
 * The agent's review of a pull request in words, and the class that colours it. The verdict is the
 * agent's own, with what limits it — the changes since an earlier review only, a part not reviewed,
 * another run that says otherwise, a version that may be out of date — and what became of the
 * review. Only what the server calls a plain approval is coloured as one.
 */
export function agentVerdict(r: AgentReview): {
  text: string;
  tone: "approve" | "request_changes" | "comment" | "wait" | "older" | "plain";
} | null {
  switch (r.state) {
    case "inProgress":
      return { text: "agent review in progress", tone: "wait" };
    case "older":
      return { text: "agent reviewed an older version", tone: "older" };
    case "current": {
      const d = r.decision;
      let first = "agent: reviewed";
      if (d !== null)
        first =
          r.incrementalSince === null
            ? `agent: ${decisionText[d]}`
            : `agent: ${sinceText[d]} since ${r.incrementalSince.slice(0, 7)}`;
      if (r.newestRejected) first += " (an earlier run; the newest was rejected)";
      const out = [first];
      if (r.before !== null && r.before.decision !== null)
        out.push(`before: ${decisionText[r.before.decision]}`);
      for (const o of r.others)
        out.push(`another run: ${o === null ? "not readable" : decisionText[o]}`);
      if (r.partial) out.push("a part not reviewed");
      if (r.mayBeOutdated) out.push("of a version that may be out of date");
      if (r.anotherUnderWay === true)
        out.push("another agent review of this version is under way");
      if ((r.sinceDraft ?? []).length > 0) out.push("not the latest word");
      const what = r.outcome === null ? undefined : outcomeText[r.outcome.status];
      if (what !== undefined) {
        const now = r.outcome?.decision ?? null;
        out.push(now === null || now === d ? what : `${what}: ${decisionText[now]}`);
      }
      const tone = r.mayBeOutdated
        ? "older"
        : r.anotherUnderWay === true
          ? "plain"
        : r.approves
          ? "approve"
          : d === "request_changes"
            ? d
            : "comment";
      return { text: out.join(", "), tone };
    }
    default:
      return null;
  }
}

const outcomeText: Partial<Record<string, string>> = {
  posted: "posted",
  draft: "draft",
  approved: "draft",
};

/** How much the agent commented, and what of it is to be fixed: "3 comments: 1 blocker". */
export function agentComments(r: AgentReview): string {
  if (r.comments === null) return "";
  const by = (["blocker", "major"] as const)
    .filter((s) => (r.severities?.[s] ?? 0) > 0)
    .map((s) => `${r.severities?.[s]} ${s}`);
  const n = `${r.comments} comment${r.comments === 1 ? "" : "s"}`;
  return by.length === 0 ? n : `${n}: ${by.join(", ")}`;
}

/** What the inbox may be narrowed to by the agent's review. */
export const agentFilters = [
  { id: "approve", label: "approves" },
  { id: "approveSince", label: "approves only the changes since" },
  { id: "request_changes", label: "requests changes" },
  { id: "comment", label: "comments" },
  { id: "inProgress", label: "in progress" },
  { id: "none", label: "none known of the latest version" },
] as const;

/** Whether `i` is under filter `f` of `agentFilters`; anything is under one not known. */
export function underAgentFilter(i: InboxItem, f: string): boolean {
  const r = i.agentReview ?? null;
  // Of the latest version, for all the inbox knows.
  const known = r !== null && r.state === "current" && !r.mayBeOutdated;
  switch (f) {
    case "approve":
      return r !== null && r.approves;
    case "approveSince":
      return (
        known &&
        r.decision === "approve" &&
        r.incrementalSince !== null &&
        !r.partial &&
        !r.newestRejected &&
        r.others.length === 0
      );
    case "request_changes":
    case "comment":
      return known && r.decision === f;
    case "inProgress":
      return r?.state === "inProgress";
    case "none":
      return !known && r?.state !== "inProgress";
    default:
      return true;
  }
}

const reviewStates: Record<string, string> = {
  APPROVED: "approved",
  CHANGES_REQUESTED: "requested changes",
  COMMENTED: "commented",
  DISMISSED: "review dismissed",
};

/** A timeline event in words, after its actor: "approved", "removed the label awaiting-author". */
export function eventText(e: TimelineEvent): string {
  const short = (sha: string | null) => (sha === null ? "" : sha.slice(0, 7));
  const subject = e.subject === null ? "someone" : e.subject;
  switch (e.kind) {
    case "review":
      return e.reply === true
        ? "replied in a thread"
        : (reviewStates[e.state ?? ""] ?? "reviewed");
    case "comment":
      return "commented";
    case "commit":
      return `pushed ${short(e.commit)}${e.body === null ? "" : `: ${e.body}`}`;
    case "forcePush":
      return `force-pushed to ${short(e.commit)}`;
    case "mention":
      return e.place === "description"
        ? "mentioned you in the description"
        : `mentioned you in a ${e.place ?? "comment"}`;
    case "reviewRequested":
      return `requested a review from ${e.team ? "team " : ""}${subject}`;
    case "reviewRequestRemoved":
      return `removed the review request of ${e.team ? "team " : ""}${subject}`;
    case "labeled":
      return `added the label ${e.label ?? ""}`;
    case "unlabeled":
      return `removed the label ${e.label ?? ""}`;
    case "assigned":
      return `assigned ${subject}`;
    case "unassigned":
      return `unassigned ${subject}`;
    case "merged":
      return "merged it";
    case "closed":
      return "closed it";
    case "reopened":
      return "reopened it";
    case "readyForReview":
      return "marked it ready for review";
    case "convertToDraft":
      return "made it a draft";
    default:
      return e.kind;
  }
}

/** One of the operator's reviews and the threads they started in it. */
export interface ReviewGroup {
  /** The review, when the timeline has it. */
  review: TimelineEvent | null;
  threads: ReviewThread[];
}

/**
 * The threads the operator started, under the review of theirs each was posted with, oldest
 * review first; threads whose review the timeline does not have come last, under none.
 */
export function threadsByReview(
  threads: ReviewThread[],
  events: TimelineEvent[],
): ReviewGroup[] {
  const reviews = events.filter((e) => e.kind === "review" && e.mine);
  const groups = new Map<number | null, ReviewThread[]>();
  for (const t of threads) {
    if (!t.mine) continue;
    const id = t.comments[0]?.reviewId ?? null;
    const key = id !== null && reviews.some((r) => r.id === id) ? id : null;
    groups.set(key, [...(groups.get(key) ?? []), t]);
  }
  const out: ReviewGroup[] = [];
  for (const r of reviews) {
    const ts = groups.get(r.id);
    if (ts !== undefined && !out.some((g) => g.review?.id === r.id))
      out.push({ review: r, threads: ts });
  }
  const loose = groups.get(null);
  if (loose !== undefined) out.push({ review: null, threads: loose });
  return out;
}

export const threadStatusText: Record<ThreadStatus, string> = {
  open: "open",
  replied: "author replied",
  outdated: "outdated",
  resolved: "resolved",
};

/** What the agent said of a comment, in a word. */
export function addressedText(a: Pick<CommentAssessment, "addressed">): string {
  return a.addressed === true
    ? "addressed"
    : a.addressed === false
      ? "not addressed"
      : "partly";
}