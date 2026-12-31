import type {
  AgentNote,
  AgentRun,
  AgentSummary,
  Decision,
  InlineComment,
  Job,
  NoteReply,
  Review,
} from "./api";
import { ApiError } from "./api";
import { lineKey } from "./diff";

/**
 * Agent runs a person starts on a review, the agent's proposals in its draft, and notes for the
 * agent (API 1.7.0): what the job's page shows of them, worked out apart from the page.
 */

/** The field marking a comment the agent proposed, until a person accepts or edits it. */
export const ORIGIN = "origin";

/** Where the merge of a run leaves the agent's summary and decision in the draft. */
export const SUMMARY = "agentSummary";

/** The most characters a note holds, and the most open notes a pull request holds. */
export const MAX_NOTE_CHARS = 4000;
export const MAX_NOTES = 50;

/** The statuses of a run under way: one at a time per job. */
const liveStatuses = ["pending", "queued", "running", "draft"];

/** The run of `job` under way, if any. */
export function liveRun(job: Pick<Job, "agentRuns">): AgentRun | null {
  return job.agentRuns?.find((r) => liveStatuses.includes(r.status)) ?? null;
}

/** The statuses in which the agent's review of a job is not in yet. */
const underWayStatuses = ["pending", "queued", "running"];

/**
 * Whether `job` is the platform's review of its head whose agent's review is not in yet, which a
 * person reviews by hand by taking it over (API 1.35.0): a review, not an agent run, not an eval
 * review, that no person started. The agent's review goes into the person's draft once it is in.
 */
export function canTakeOver(
  job: Pick<Job, "kind" | "status" | "runFor" | "startedBy" | "evalRun">,
): boolean {
  return (
    (job.kind === undefined || job.kind === "review") &&
    !job.runFor &&
    job.startedBy !== "person" &&
    job.evalRun !== true &&
    underWayStatuses.includes(job.status)
  );
}

/**
 * Take `job` over with `take`, as it was read; when that is refused (`409`) because the job moved
 * on meanwhile — queued, then running — and it may still be taken over, read it again with `read`
 * and take it over as it is now, once. Any other refusal is the caller's.
 */
export async function takeOverLatest(
  job: Pick<Job, "id" | "version">,
  take: (id: string, version: number) => Promise<Job>,
  read: (id: string) => Promise<Job>,
): Promise<Job> {
  try {
    return await take(job.id, job.version);
  } catch (e) {
    if (!(e instanceof ApiError) || e.status !== 409) throw e;
    const now = await read(job.id);
    if (now.version === job.version || !canTakeOver(now)) throw e;
    return take(now.id, now.version);
  }
}

/** What a run's status means to the person waiting on it. */
export function runStateLabel(status: string): string {
  switch (status) {
    case "pending":
      return "waiting to be queued";
    case "queued":
      return "queued";
    case "running":
      return "running";
    case "draft":
      return "its review is in, and goes into this draft once the draft can take it";
    case "merged":
      return "its review is in this draft";
    case "failed":
      return "failed";
    case "stale":
      return "dropped";
    default:
      return status;
  }
}

/**
 * Why the agent cannot be run on `job` now, or null when it can: a draft of a review that is no
 * run itself, with nothing unsaved and no run under way.
 */
export function runBlocker(job: Job, dirty: boolean): string | null {
  if (job.runFor) return "this is an agent run; run the agent again from its job.";
  if (job.kind !== undefined && job.kind !== "review") return "only a review is run on.";
  if (job.status !== "draft") return "the agent is run on a draft.";
  if (job.postStartedAt !== null) return "a post of the review may have reached GitHub.";
  if (job.headSha === null) return "the job has no head.";
  const live = liveRun(job);
  if (live !== null) return `a run is under way (${runStateLabel(live.status)}).`;
  if (dirty) return "save or discard your edits first.";
  return null;
}

/** Whether comment `c` is one the agent proposed that no person has taken yet. */
export function isProposed(c: InlineComment): boolean {
  return c[ORIGIN] === "agent";
}

/** `c` taken by the person: the agent's mark dropped. */
export function accept<C extends InlineComment>(c: C): C {
  if (!(ORIGIN in c)) return c;
  const out = { ...c };
  delete out[ORIGIN];
  return out;
}

/** How many comments of `r` the agent proposed and no person has taken yet. */
export function proposalCount(r: Pick<Review, "comments">): number {
  return r.comments.filter(isProposed).length;
}

const decisions: Decision[] = ["comment", "approve", "request_changes"];

/**
 * The agent's summary a merge left in review `r`, when it is there: as the server counts it, any
 * value under the key is an offer standing, one that does not read as a summary `readable: false`.
 */
export function agentSummaryOf(r: Record<string, unknown>): AgentSummary | null {
  if (!(SUMMARY in r)) return null;
  const s = r[SUMMARY];
  const o = typeof s === "object" && s !== null ? (s as Record<string, unknown>) : {};
  const n = (k: string) => (typeof o[k] === "number" ? (o[k] as number) : 0);
  const readable = typeof o.body === "string" && decisions.includes(o.decision as Decision);
  return {
    readable,
    run: typeof o.run === "string" ? o.run : "",
    decision: readable ? (o.decision as Decision) : "comment",
    body: readable ? (o.body as string) : "",
    added: n("added"),
    repeats: n("repeats"),
    dropped: n("dropped"),
  };
}

/** `r` without the agent's summary: once the person has used it or set it aside. */
export function withoutSummary<R extends Record<string, unknown>>(r: R): R {
  if (!(SUMMARY in r)) return r;
  const out = { ...r };
  delete out[SUMMARY];
  return out;
}

/** Why `body` is not a note, or null when it is one. */
export function noteProblem(body: string): string | null {
  if (body.trim() === "") return "A note says something.";
  if (body.length > MAX_NOTE_CHARS)
    return `A note is at most ${MAX_NOTE_CHARS} characters; this one is ${body.length}.`;
  return null;
}

/** What became, or becomes, of a note. */
export function noteFate(n: AgentNote): string {
  if (n.deletedAt !== null) return byAgent(n) ? `resolved ${n.deletedAt}` : `deleted ${n.deletedAt}`;
  if (byAgent(n)) return "";
  if (n.scope === "all") return "for every agent run of the pull request";
  if (n.scope !== "run") return `scope ${n.scope}`;
  if (n.runJob === null) return "for the next agent run you start";
  return n.reopened === true
    ? "answered: for the next agent run you start"
    : `given to run ${n.runJob}`;
}

/** The ids of the agents' notes in `notes` the operator has not been shown. */
export function unreadNotes(notes: AgentNote[]): string[] {
  return notes.filter((n) => n.unread === true).map((n) => n.id);
}

/** Whether a job has a review a note may be made part of: not one waiting for its agent review. */
export function reviewed(status: string): boolean {
  return status === "draft" || status === "approved" || status === "rejected";
}

/** Whether an agent wrote it, for the operator. */
export function byAgent(n: AgentNote): boolean {
  return n.author === "agent";
}

/** Who wrote a note, as its card names it. */
export function noteAuthor(n: AgentNote): string {
  if (!byAgent(n)) return "note to the agent";
  const part = n.part ?? null;
  if (part === null) return "note from the agent";
  return part === "general" ? "note from the agent, general review" : `note from the agent on ${part}`;
}

/** The ids of the replies in `notes` the operator has not been shown. */
export function unreadReplies(notes: AgentNote[]): string[] {
  return notes.flatMap((n) => (n.replies ?? []).filter((r) => r.unread).map((r) => r.id));
}

/** Who a reply is of, as its thread names them: the agent with its part, or the operator. */
export function replyAuthor(r: NoteReply): string {
  if (r.author !== "agent") return "you";
  if (r.part === null) return "the agent";
  return r.part === "general" ? "the agent, general review" : `the agent on ${r.part}`;
}

/** Whether a `run` note may still be deleted: not given to a run, answered since, or to one that ended without a
 * review (`endedRuns`), whose notes wait for the next. */
export function noteFree(n: AgentNote, endedRuns: string[]): boolean {
  return n.runJob === null || n.reopened === true || endedRuns.includes(n.runJob);
}

/** The runs of `runs` that ended without a review: their `run` notes go to the next. */
export function endedRunIds(runs: { id: string; status: string }[]): string[] {
  return runs.filter((r) => r.status === "failed" || r.status === "stale").map((r) => r.id);
}

/** Where a note is anchored, as the page names it. */
export function anchorLabel(n: AgentNote): string | null {
  const a = n.anchor;
  if (a === null) return null;
  const lines = a.startLine === a.endLine ? `line ${a.startLine}` : `lines ${a.startLine}–${a.endLine}`;
  return `${a.file}, ${lines}${a.side === "LEFT" ? " of the old version" : ""}`;
}

/**
 * The open notes anchored in the diff, by file and by the line they end on (its `lineKey`): where
 * the diff draws them. An outdated one is not drawn there, since its lines changed; it is listed instead.
 */
export function notesByLine(notes: AgentNote[]): Map<string, Map<number, AgentNote[]>> {
  const out = new Map<string, Map<number, AgentNote[]>>();
  for (const n of notes) {
    const a = n.anchor;
    if (n.deletedAt !== null || a === null || a.outdated === true) continue;
    const byLine = out.get(a.file) ?? new Map<number, AgentNote[]>();
    const at = lineKey(a.side, a.endLine);
    byLine.set(at, [...(byLine.get(at) ?? []), n]);
    out.set(a.file, byLine);
  }
  return out;
}

/** How many notes of `notes` are open: not deleted, and not given to a run already. */
export function openNoteCount(notes: AgentNote[]): number {
  return notes.filter((n) => n.deletedAt === null && n.runJob === null && !byAgent(n)).length;
}