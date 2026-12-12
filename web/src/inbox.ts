/**
 * The inbox as its pages show it: which tab a pull request is under and in what order, how old
 * something is, a timeline event in words, and the operator's threads grouped by the review they
 * were in.
 *
 * Pure functions only, so that what the pages do can be checked without a browser.
 */

import type {
  CommentAssessment,
  InboxItem,
  ReviewThread,
  ThreadStatus,
  TimelineEvent,
} from "./api";

export type InboxTab =
  "waiting" | "requested" | "assigned" | "author" | "closed";

export const inboxTabs: { id: InboxTab; label: string }[] = [
  { id: "waiting", label: "Waiting for me" },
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
    default:
      return null;
  }
}

/**
 * The pull requests under `tab`, in the order to work through them: those waiting for the
 * operator longest waiting first, those closed most recently closed first, the rest most recently
 * updated first.
 */
export function itemsOf(items: InboxItem[], tab: InboxTab): InboxItem[] {
  const under = items.filter((i) => tabOf(i.state) === tab);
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

/** How many pull requests are under each tab. */
export function tabCounts(items: InboxItem[]): Record<InboxTab, number> {
  const out: Record<InboxTab, number> = {
    waiting: 0,
    requested: 0,
    assigned: 0,
    author: 0,
    closed: 0,
  };
  for (const i of items) {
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