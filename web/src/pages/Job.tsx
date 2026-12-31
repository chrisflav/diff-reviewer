import {
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { createPortal } from "react-dom";
import { Link, Navigate, useBlocker, useNavigate, useParams } from "react-router-dom";
import {
  api,
  ApiError,
  canEdit,
  canPost,
  githubLink,
  isReviewJob,
  jobMoves,
  statusText,
  UnauthorizedError,
  type Decision,
  type InlineComment,
  type Job,
  type JobDiff,
  type JobStatus,
  type NoteInput,
  type PostAction,
  type Repo,
  type Review,
  type RubricView,
  type Side,
  type SinceDraft,
} from "../api";
import {
  accept,
  agentSummaryOf,
  canTakeOver,
  endedRunIds,
  liveRun,
  notesByLine,
  proposalCount,
  reviewed,
  runStateLabel,
  takeOverLatest,
  unreadNotes,
  unreadReplies,
  withoutSummary,
} from "../agentRuns";
import {
  NoteCard,
  NoteForm,
  NotesPanel,
  RunPanel,
  type AnswerNote,
} from "../components/AgentPanel";
import { ChecksFacts } from "../components/Checks";
import { EditedComments, SubRunsFact } from "../components/Edited";
import { HeldOutNote } from "../components/EvalLabels";
import { ActionResults, ReviewActions } from "../components/PostActionsPanel";
import { refusedOf, wantedOf, whatIsSent } from "../postActions";
import { pullKey } from "../reviewNav";
import { ReviewNavBar, useReviewNav } from "../components/ReviewNav";
import { pullPath } from "./Inbox";
import { CommentList } from "../components/CommentList";
import { PickerView } from "../components/Picker";
import { LabelChips, PullRef } from "../components/PullRef";
import {
  CategoryContext,
  CommentCard,
  FormsContext,
  SuggestionChecksContext,
  SuggestionWarningsContext,
  type CategoryRules,
  type CommentActions,
} from "../components/Comments";
import { DiffView, type Reveal } from "../components/DiffView";
import type { FileSource } from "../components/Expand";
import { History } from "../components/History";
import { lineKey, parseDiff, type DiffFile } from "../diff";
import { blobUrl, pullUrl } from "../pull";
import { sinceDraftText } from "../inbox";
import { SinceDraftLine } from "../components/AgentVerdict";
import { proposalsPath } from "../proposals";
import {
  canKeepBoth,
  conflictId,
  freshKeys,
  fromJson,
  KEY,
  MAX_COMMENTS,
  mergeComment,
  placeComments,
  rangeLabel,
  rebase,
  resolve,
  reviewProblem,
  sameReview,
  toLocal,
  toReview,
  type Conflict,
  type LocalComment,
  type LocalReview,
  type Pick,
  type Placement,
} from "../review";
import {
  categoriesFor,
  reviewCategoryProblem,
  rubricLabel,
  rubricOfJob,
  rubricPath,
  storedCategories,
} from "../rubric";
import { inOneHunk, pickLine, type Selection } from "../selection";
import {
  dropActionsStash,
  dropStash,
  reopen,
  stash,
  stashActions,
  unstash,
  unstashActions,
  type ActionsEdit,
  type Edits,
  type Stashed,
} from "../stash";
import { UnsavedContext } from "../unsaved";
import { sendAnswer, takesRunsAt } from "../answer";
import { useLoad } from "../useLoad";
import { Body } from "../components/CodeBlock";

const actionLabel: Partial<Record<JobStatus, string>> = {
  rejected: "Reject",
  stale: "Mark stale",
  draft: "Back to draft",
  pending: "Retry",
};

const decisionLabel = {
  comment: "Comment",
  approve: "Approve",
  request_changes: "Request changes",
} as const;

const emptyReview: Review = { decision: "comment", body: "", comments: [] };

/** A 409 that is about a post that may have reached GitHub: checking GitHub is the way on. */
const claimConflict = /may have reached GitHub|may still be under way|being posted/;

/** The job a failed request carries (a post or a check GitHub refused: `502` with the job). */
function jobOf(err: unknown): Job | null {
  if (!(err instanceof ApiError)) return null;
  const b = err.body;
  if (typeof b !== "object" || b === null || !("job" in b)) return null;
  const j = (b as { job: unknown }).job;
  return typeof j === "object" && j !== null && "id" in j && "version" in j ? (j as Job) : null;
}

/** Where the review's autosave is: shown by its status, and in the bar while it is not saved. */
type SaveState =
  | { kind: "idle" }
  | { kind: "saving" }
  | { kind: "saved" }
  /** `retryIn`: seconds until it is sent again; null when only an edit sends it again. */
  | { kind: "error"; text: string; retryIn: number | null };

/** How long an edit waits for the next before it is saved, in milliseconds. */
const SAVE_DELAY = 800;

/** Whether a failed save is worth sending again as it is: the server was not reached, or failed. */
function retryable(err: unknown): boolean {
  return !(err instanceof ApiError) || err.status >= 500 || err.status === 429;
}

/** Edits moved onto a newer version of the job, and what that left for the person to settle. */
interface Rebased {
  from: number;
  to: number;
  conflicts: Conflict[];
  picks: Record<string, Pick>;
  /** The edits as they were before the move: what is kept in storage until all is settled. */
  source: Edits;
}

type Modify = (f: (r: LocalReview, base: LocalReview) => LocalReview) => void;

/**
 * Whether job `j` is shown on its pull request's page (`/pulls/…?job=<id>`): a review a person
 * edits and posts. An agent run, an eval review and the other kinds keep a page of their own.
 */
export function opensOnPull(j: Job): boolean {
  return isReviewJob(j) && typeof j.runFor !== "string" && j.evalRun !== true;
}

/** Where review job `j` is shown: its pull request's page, the job named. */
export function jobOnPullPath(j: { id: string; owner: string; name: string; prNumber: number }): string {
  return `${pullPath(j.owner, j.name, j.prNumber)}?job=${encodeURIComponent(j.id)}`;
}

/** `/jobs/:id`: a review is shown on its pull request's page; any other job here. */
export function JobPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { id = "" } = useParams();
  // Keyed by the job: nothing one job's page holds (edits above all) may reach another's.
  return <JobRoute key={id} id={id} onUnauthorized={onUnauthorized} />;
}

function JobRoute({ id, onUnauthorized }: { id: string; onUnauthorized: () => void }) {
  const fetchJob = useCallback(() => api.job(id), [id]);
  const { data: job, error } = useLoad<Job>(fetchJob, onUnauthorized);
  if (job === null)
    return error !== null ? <p className="error">{error}</p> : <p className="mute">Loading…</p>;
  if (opensOnPull(job)) return <Navigate replace to={jobOnPullPath(job)} />;
  return <JobView id={id} onUnauthorized={onUnauthorized} />;
}

/** The tabs of a pull request's page, by the end of their path. */
export type PullTab = "review" | "conversation" | "reviews";

/**
 * The job shown on its pull request's page (`PullPage`), on its Review tab: the page's header
 * takes the place of the job's own, its line on the review shown (`statusSlot`) said by the job,
 * whose revisions go to the Reviews tab (`historySlot`); `top` goes above the review.
 */
export interface InPull {
  /** What the review shown is to the pull request: "Current review", "This review". */
  shownAs: string;
  /** The tab the page is on: the job stays, hidden, on the others. */
  tab: PullTab;
  statusSlot: HTMLElement | null;
  historySlot: HTMLElement | null;
  top: (job: Job) => ReactNode;
  /** The person took the review shown over: `draft` is the pull request's review now. */
  onTakenOver: (draft: Job) => void;
}

/** A pull request's page's path without its tab: the same page whichever tab it is on. */
export function pullPageOf(pathname: string): string {
  return pathname.replace(/^(\/pulls\/[^/]+\/[^/]+\/\d+)\/(conversation|reviews)\/?$/, "$1");
}

export function JobView({
  id,
  onUnauthorized,
  inPull,
}: {
  id: string;
  onUnauthorized: () => void;
  inPull?: InPull;
}) {
  const fetchJob = useCallback(() => api.job(id), [id]);
  const {
    data: job,
    error,
    reload,
    setError,
    setData: setJob,
  } = useLoad<Job>(fetchJob, onUnauthorized);
  const navigate = useNavigate();
  // What happened on the pull request since the agent's draft: `GET` alone says, and a write's
  // answer leaves it as it was.
  const [sinceDraft, setSinceDraft] = useState<SinceDraft[] | undefined>(undefined);
  useEffect(() => {
    if (job?.sinceDraft !== undefined) setSinceDraft(job.sinceDraft);
  }, [job]);

  // Fetched once the job is known, and again when its head moves; a status move leaves it be.
  const loaded = job !== null;
  const headSha = job?.headSha;
  // A proposal job is of the repository, not of a pull request: it has no diff; nor a picker.
  const proposalJob = job?.kind === "proposal" || job?.kind === "picker";
  const fetchDiff = useCallback(
    () => (loaded && !proposalJob ? api.diff(id) : Promise.resolve(null)),
    [id, loaded, headSha, proposalJob],
  );
  const { data: diff, error: diffError } = useLoad<JobDiff | null>(fetchDiff, onUnauthorized);
  const files = useMemo<DiffFile[] | null>(
    () => (diff === null ? null : parseDiff(diff.diff)),
    [diff],
  );
  // The lines the diff leaves out, a file at a time, once the person asks for them.
  const diffHead = diff?.headSha;
  const ofOwner = job?.owner;
  const ofName = job?.name;
  const source = useMemo<FileSource | undefined>(() => {
    if (diffHead === undefined || ofOwner === undefined || ofName === undefined) return undefined;
    return {
      load: async (path) => {
        try {
          const file = await api.file(id, path);
          if (file.headSha !== diffHead)
            throw new Error("the job has moved to another commit; reload the page.");
          return file.text;
        } catch (e) {
          if (e instanceof UnauthorizedError) onUnauthorized();
          throw e;
        }
      },
      url: (path) => blobUrl(ofOwner, ofName, diffHead, path),
    };
  }, [id, diffHead, ofOwner, ofName, onUnauthorized]);
  // The notes to the agent, of a review job: fetched once the job is known, and after each write.
  const fetchNotes = useCallback(
    () => (loaded && !proposalJob ? api.notes(id) : Promise.resolve(null)),
    [id, loaded, proposalJob],
  );
  const {
    data: notes,
    error: notesError,
    reload: reloadNotes,
  } = useLoad(fetchNotes, onUnauthorized);

  // The agents' replies to them, and their notes, that were unread: marked for this visit, and told
  // to the server as seen once the page shows them in a tab that is looked at.
  const [fresh, setFresh] = useState<ReadonlySet<string>>(() => new Set());
  const showsNotes = job !== null && isReviewJob(job) && typeof job.runFor !== "string";
  useEffect(() => {
    const ids = unreadReplies(notes ?? []);
    const noteIds = unreadNotes(notes ?? []);
    if (!showsNotes || ids.length + noteIds.length === 0) return;
    setFresh((f) => new Set([...f, ...ids, ...noteIds]));
    const tell = () => {
      if (document.visibilityState !== "visible") return;
      document.removeEventListener("visibilitychange", tell);
      // Not told, they are news on the next visit too.
      api.notesSeen(id, ids, noteIds).catch(() => {});
    };
    document.addEventListener("visibilitychange", tell);
    tell();
    return () => document.removeEventListener("visibilitychange", tell);
  }, [notes, showsNotes, id]);
  // The diff draws a note's card from memory: its answer goes through what the page is now.
  const answerRef = useRef<AnswerNote>(async () => null);

  const [edits, setEdits] = useState<Edits | null>(null);
  const [selection, setSelection] = useState<Selection | null>(null);
  // A 409: the job is not what this page last saw. Shown until the person picks a way on.
  const [conflict, setConflict] = useState<string | null>(null);
  const [rebased, setRebased] = useState<Rebased | null>(null);
  const [busy, setBusy] = useState(false);
  const [confirmPost, setConfirmPost] = useState(false);
  const [saveState, setSaveState] = useState<SaveState>({ kind: "idle" });
  // The save on its way, and how many failed in a row, for the wait before the next.
  const inflight = useRef<Promise<boolean> | null>(null);
  const failures = useRef(0);
  // Set once the page knows the job: whether an edit may be saved now (editable, nothing to
  // settle), and the save itself, which reads the latest edits.
  const autoRef = useRef(false);
  const saveRef = useRef<() => Promise<boolean>>(() => Promise.resolve(false));
  // A comment deleted, to be brought back.
  const [removed, setRemoved] = useState<LocalComment | null>(null);
  // Edits an earlier page of this job left in the tab's storage, until restored or discarded.
  const [offer, setOffer] = useState<Stashed | null>(() => {
    const s = unstash(id);
    return s !== null && (s.pending !== null || !sameReview(s.base, s.review)) ? s : null;
  });

  const saved = useMemo(() => toLocal(job?.review ?? emptyReview), [job?.review]);
  const current = edits?.review ?? saved;

  // The edit actions are stable, so that the diff's files need not redraw when they are made;
  // they read the latest job and edits through refs.
  const baseRef = useRef({ version: 0, review: saved });
  baseRef.current = { version: job?.version ?? 0, review: saved };
  const editsRef = useRef(edits);
  editsRef.current = edits;

  const modify = useCallback<Modify>(
    (f) =>
      setEdits((e) => {
        if (e !== null) return { ...e, review: f(e.review, e.base) };
        const { version, review } = baseRef.current;
        return { jobId: id, version, base: review, review: f(review, review) };
      }),
    [id],
  );

  const actions = useMemo<CommentActions>(
    () => ({
      add: (c: InlineComment) => {
        // A key neither the edits nor their base has used: a key the base had is that comment.
        modify((r, b) => ({ ...r, comments: [...r.comments, { ...c, [KEY]: freshKeys(r, b)() }] }));
        setSelection(null);
      },
      // A comment the agent proposed is the person's once they edit it.
      update: (key: number, c: InlineComment) =>
        modify((r) => ({
          ...r,
          comments: r.comments.map((old) =>
            old[KEY] === key ? accept(mergeComment(old, c, true)) : old,
          ),
        })),
      accept: (key: number) =>
        modify((r) => ({
          ...r,
          comments: r.comments.map((old) => (old[KEY] === key ? accept(old) : old)),
        })),
      remove: (key: number) =>
        modify((r) => {
          const gone = r.comments.find((c) => c[KEY] === key);
          if (gone !== undefined) setRemoved(gone);
          return { ...r, comments: r.comments.filter((c) => c[KEY] !== key) };
        }),
      cancelSelection: () => setSelection(null),
    }),
    [modify],
  );

  // Open comment forms holding text: unsaved too, though not in the edits yet.
  const openForms = useRef(new Set<string>());
  const [formsDirty, setFormsDirty] = useState(false);
  const reportForm = useCallback((formId: string, dirty: boolean) => {
    if (dirty) openForms.current.add(formId);
    else openForms.current.delete(formId);
    setFormsDirty(openForms.current.size > 0);
  }, []);

  const unresolved =
    rebased !== null && rebased.conflicts.some((c) => rebased.picks[conflictId(c)] === undefined);
  const dirty = edits !== null || formsDirty;

  // Every change is kept in the tab's storage, so that a 401, a reload or leaving loses nothing.
  // While conflicts are open, what is kept is the edits from before the move, which restoring
  // moves again: the conflicts come back rather than being settled for the person.
  const [memoryOnly, setMemoryOnly] = useState(false);
  useEffect(() => {
    if (edits === null) return;
    // With the conflicts still open and the sides picked so far, so that a 401 or a reload brings
    // back the page as it was.
    const pending =
      unresolved && rebased !== null
        ? { from: rebased.from, source: rebased.source, picks: rebased.picks }
        : null;
    setMemoryOnly(!stash(edits, pending));
  }, [edits, rebased, unresolved]);

  const unsaved = useContext(UnsavedContext);
  useEffect(() => {
    unsaved.current = dirty;
    return () => {
      unsaved.current = false;
    };
  }, [unsaved, dirty]);

  useEffect(() => {
    if (!dirty) return;
    const warn = (e: BeforeUnloadEvent) => e.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [dirty]);

  // Each edit is saved once the next has not come for a moment; a failure the server may get over
  // is sent again after a wait that grows, and one it will not (a 400, a 409) waits for the person.
  useEffect(() => {
    if (edits === null) return;
    const t = window.setTimeout(() => {
      if (autoRef.current && inflight.current === null) void saveRef.current();
    }, SAVE_DELAY);
    return () => window.clearTimeout(t);
  }, [edits, unresolved, conflict]);

  // A retry due after the page is gone is not sent.
  useEffect(
    () => () => {
      autoRef.current = false;
    },
    [],
  );

  /** Save what is unsaved, waiting for a save on its way first; true once nothing is left. */
  const flush = useCallback(async (): Promise<boolean> => {
    for (let i = 0; i < 3; i++) {
      if (inflight.current !== null) await inflight.current;
      if (editsRef.current === null) return true;
      if (!autoRef.current) return false;
      if (!(await saveRef.current())) return false;
    }
    return editsRef.current === null;
  }, []);

  // Leaving the page saves the edits first; only what cannot be saved asks. Another tab of the
  // pull request's page is not leaving: the review stays, and saves (below).
  const blocker = useBlocker(
    ({ currentLocation, nextLocation }) =>
      (dirty || inflight.current !== null) &&
      (pullPageOf(currentLocation.pathname) !== pullPageOf(nextLocation.pathname) ||
        currentLocation.search !== nextLocation.search),
  );
  // Another tab: what is unsaved is saved now, not after the usual delay.
  const tab = inPull?.tab;
  const firstTab = useRef(true);
  useEffect(() => {
    if (firstTab.current) {
      firstTab.current = false;
      return;
    }
    if (editsRef.current !== null && autoRef.current) void flush();
  }, [tab, flush]);
  const leaving = useRef(false);
  useEffect(() => {
    if (blocker.state !== "blocked" || leaving.current) return;
    const ask = () => {
      if (
        window.confirm(
          "This review has edits that could not be saved. Leave anyway? They are kept in this tab and offered back when you open this job again.",
        )
      )
        blocker.proceed();
      else blocker.reset();
    };
    if (openForms.current.size > 0) {
      ask();
      return;
    }
    leaving.current = true;
    void flush().then((ok) => {
      leaving.current = false;
      if (ok) blocker.proceed();
      else ask();
    });
  }, [blocker, flush]);

  const placement = useMemo(() => placeComments(files ?? [], current.comments), [files, current]);

  // While an agent run is under way the job is read again now and then, to show how it goes and
  // its review once merged. Over unsaved edits only the runs are taken: the edits stay on the
  // version they were made to, and saving them moves them onto the merge as any other change.
  const running = job !== null && liveRun(job) !== null;
  const dirtyRef = useRef(false);
  dirtyRef.current = dirty;
  const baseJobRef = useRef<Job | null>(null);
  baseJobRef.current = job;
  // The newest version read, polls included: a note does not change the job, but is checked
  // against its version, which a merge moved on even while unsaved edits keep the page on the old.
  const seenVersion = useRef(0);
  if (job !== null) seenVersion.current = Math.max(seenVersion.current, job.version);
  useEffect(() => {
    if (!running) return;
    const t = window.setInterval(() => {
      api
        .job(id)
        .then((j) => {
          seenVersion.current = Math.max(seenVersion.current, j.version);
          if (!dirtyRef.current) setJob(j);
          else setJob({ ...(baseJobRef.current ?? j), agentRuns: j.agentRuns ?? [] });
          if (liveRun(j) === null) reloadNotes();
        })
        .catch(() => {
          /* the next tick tries again; the page shows the job as last read */
        });
    }, 5000);
    return () => window.clearInterval(t);
  }, [running, id, setJob, reloadNotes]);

  // No agent run is started on a job done with.
  // The page may stay on an older version for its unsaved edits: `seen` is then what the job is now.
  const [seen, setSeen] = useState<{ id: string; version: number; status: string } | null>(null);
  const knownStatus =
    seen !== null && seen.id === job?.id && seen.version > job.version ? seen.status : job?.status;
  const takesRuns = takesRunsAt(knownStatus);
  // Notes anchored in the diff, on either side, drawn with their threads under the line they end on.
  const noteNodes = useMemo(() => {
    const out = new Map<string, Map<number, ReactNode>>();
    for (const [file, byLine] of notesByLine(notes ?? [])) {
      const m = new Map<number, ReactNode>();
      for (const [line, ns] of byLine)
        m.set(
          line,
          ns.map((n) => (
            <NoteCard
              key={n.id}
              note={n}
              showAnchor={false}
              fresh={fresh}
              jobId={id}
              runScope={takesRuns}
              onAnswer={showsNotes ? (...a) => answerRef.current(...a) : undefined}
            />
          )),
        );
      out.set(file, m);
    }
    return out;
  }, [notes, fresh, id, takesRuns, showsNotes]);

  // The rubric the review was written to, for the categories its comments may carry.
  const owner = job?.owner;
  const repoName = job?.name;
  const wanted = job === null ? null : rubricOfJob(job);
  const rubricWanted = wanted === null ? null : wanted.kind === "sha" ? wanted.sha : wanted.kind;
  const fetchRubric = useCallback((): Promise<RubricView | null> => {
    if (owner === undefined || repoName === undefined || rubricWanted === null)
      return Promise.resolve(null);
    if (rubricWanted === "none") return Promise.resolve(null);
    if (rubricWanted === "current") return api.rubrics(owner, repoName);
    return api.rubricAt(owner, repoName, rubricWanted);
  }, [owner, repoName, rubricWanted]);
  const { data: rubric, error: rubricError } = useLoad(fetchRubric, onUnauthorized);
  // The repository, for the post-review actions an approval picks among.
  const fetchRepo = useCallback(
    (): Promise<Repo | null> =>
      owner === undefined || repoName === undefined || proposalJob
        ? Promise.resolve(null)
        : api.repo(owner, repoName),
    [owner, repoName, proposalJob],
  );
  const { data: repo } = useLoad(fetchRepo, onUnauthorized);
  // The review's actions as changed on the page, until the server has them, each change numbered
  // (`seq`) so that the server keeps the newest whatever order the writes arrive in; kept in the
  // tab's storage meanwhile, so that a failed save, a reload or a 401 loses nothing.
  const [actionsEdit, setActionsEdit] = useState<ActionsEdit<PostAction> | null>(() =>
    unstashActions<PostAction>(id),
  );
  const actionsDraft = actionsEdit?.actions ?? null;
  const lastSeq = useRef(0);
  const setActionsDraft = useCallback((next: PostAction[]) => {
    // Numbered by the clock, so that a later page's writes come after an earlier page's.
    const seq = Math.max(Date.now(), lastSeq.current + 1);
    lastSeq.current = seq;
    setActionsEdit({ seq, actions: next });
  }, []);
  const [actionsState, setActionsState] = useState<{ text: string; error: boolean } | null>(null);
  const actionsFailures = useRef(0);
  const [actionsTry, setActionsTry] = useState(0);
  useEffect(() => {
    if (actionsEdit === null) return;
    lastSeq.current = Math.max(lastSeq.current, actionsEdit.seq);
    const memoryOnly = !stashActions(id, actionsEdit);
    let live = true;
    setActionsState({ text: "Saving…", error: false });
    api
      .putActions(id, wantedOf(actionsEdit.actions), actionsEdit.seq)
      .then((j) => {
        if (!live) return;
        actionsFailures.current = 0;
        dropActionsStash(id);
        // Written without a new version: the rest of the job is as the page has it.
        const base = baseJobRef.current;
        setJob(
          base === null
            ? j
            : {
                ...base,
                postActions: j.postActions ?? [],
                invalidPostActions: j.invalidPostActions ?? [],
              },
        );
        setActionsEdit(null);
        setActionsState({ text: "Saved", error: false });
      })
      .catch((e: unknown) => {
        if (!live) return;
        if (e instanceof UnauthorizedError) return onUnauthorized();
        const why = e instanceof Error ? e.message : String(e);
        if (e instanceof ApiError && e.status === 409) {
          // A newer write — another page's — is on the server: these are dropped, not forced.
          dropActionsStash(id);
          setActionsEdit(null);
          setActionsState({ text: `Not saved: ${why}. Reload the page to see them.`, error: true });
          return;
        }
        if (retryable(e) && actionsFailures.current < 6) {
          const wait = 2 ** ++actionsFailures.current;
          setActionsState({ text: `Not saved: ${why}. Trying again in ${wait} s.`, error: true });
          window.setTimeout(() => {
            if (live) setActionsTry((n) => n + 1);
          }, wait * 1000);
          return;
        }
        // Kept, on the page and in the tab, until the next change or a reload sends them again.
        const kept = memoryOnly ? "Kept on this page only" : "Kept in this tab";
        setActionsState({
          text: `Not saved: ${why}. ${kept}; change them again, or reload, to send them again.`,
          error: true,
        });
      });
    return () => {
      live = false;
    };
  }, [actionsEdit, actionsTry, id, onUnauthorized, setJob]);
  const stored = useMemo(() => storedCategories(job?.review ?? null), [job?.review]);
  // What each suggestion's check came to, against the review as the server has it.
  const suggestionChecks = useMemo(
    () => ({ checks: job?.checks ?? null, stored: job?.review ?? null }),
    [job?.checks, job?.review],
  );
  const rules = useMemo<CategoryRules>(() => {
    const none = { allowed: [], descriptions: new Map<string, string>(), stored };
    if (rubricWanted === "none")
      return {
        ...none,
        note: "The review was written with no rubric, so a category is free text.",
      };
    if (rubricError !== null)
      return {
        ...none,
        note: `The rubric could not be loaded (${rubricError}), so a category is free text here; the server checks it on save.`,
      };
    if (rubric === null) return { ...none, note: "Loading the rubric's categories…" };
    if (rubric.sha === null || (rubricWanted !== "current" && rubric.error !== null))
      return {
        ...none,
        note: `The rubric cannot be read${rubric.error === null ? "" : ` (${rubric.error.message})`}, so a category is free text here; the server checks it on save.`,
      };
    const doc = rubric;
    const prType = job?.prType ?? null;
    const allowed = categoriesFor(doc, prType);
    const descriptions = new Map<string, string>();
    const t = doc.prTypes.find((x) => x.name === prType);
    for (const x of t === undefined ? doc.prTypes : [t])
      for (const c of x.categories)
        if (!descriptions.has(c.name)) descriptions.set(c.name, c.description);
    return { allowed, descriptions, note: null, stored };
  }, [rubricWanted, rubric, rubricError, job?.prType, stored]);

  // A comment picked in the list: its file and the comment are unfolded, and focus goes to it once
  // it is drawn.
  const [reveal, setReveal] = useState<Reveal | null>(null);
  const showComment = useCallback((c: LocalComment) => {
    setReveal({ file: c.file, line: lineKey(c.side, c.end_line), key: c[KEY] });
    let tries = 0;
    const go = () => {
      const el = document.getElementById(`comment-${c[KEY]}`);
      if (el !== null) {
        el.scrollIntoView({ block: "center" });
        el.focus({ preventScroll: true });
      } else if (tries++ < 10) requestAnimationFrame(go);
    };
    requestAnimationFrame(go);
  }, []);

  // The list the review was opened from, and where it is in it; `j`, `k` and `u` move on. On its
  // pull request's page, that page has them.
  const nav = useReviewNav(
    job === null || inPull !== undefined
      ? null
      : [pullKey(job.owner, job.name, job.prNumber), `job:${job.id}`],
  );

  if (job === null)
    return error !== null ? <p className="error">{error}</p> : <p className="mute">Loading…</p>;
  if (job.kind === "picker") return <PickerView job={job} error={error} reload={reload} />;

  // A post that may have reached GitHub: until it is settled, what the review says is what may
  // have been posted, and the server refuses edits and moves (409). The page does not offer them.
  const claimed = job.postStartedAt !== null;
  // A calibration job's review is what the agent submitted, scored as it was: never edited.
  const reviewJob = isReviewJob(job);
  // An agent run's review goes into its job's draft, which is edited instead.
  const agentRun = typeof job.runFor === "string";
  // The platform's review whose agent's review is not in yet: reviewed by hand by taking it over,
  // never edited here, since the agent's review would replace the edits.
  const takeOverOffered = canTakeOver(job) && !claimed;
  const editable =
    reviewJob &&
    !agentRun &&
    !takeOverOffered &&
    canEdit(job.status) &&
    job.reviewError === null &&
    offer === null &&
    !claimed;
  const atCap = current.comments.length >= MAX_COMMENTS;

  const fail = (err: unknown) => {
    if (err instanceof UnauthorizedError) return onUnauthorized();
    const j = jobOf(err);
    if (j !== null && j.id === job.id) setJob(j);
    if (err instanceof ApiError && err.status === 409) setConflict(err.message);
    else setError(err instanceof Error ? err.message : String(err));
  };

  const run = (p: Promise<Job>, after?: () => void) => {
    setBusy(true);
    setError(null);
    setConflict(null);
    p.then((j) => {
      setJob(j);
      after?.();
    })
      .catch(fail)
      .finally(() => setBusy(false));
  };

  /**
   * Move edits `e` onto job `j`. `announce`: say so even when nothing conflicts, because the
   * person did not ask for it to happen quietly (a reload after a 409, a restore).
   */
  const mergeOnto = (j: Job, e: Edits, announce: boolean) => {
    setJob(j);
    if (j.reviewError !== null) {
      setEdits(e);
      setError(
        "The job's review can no longer be read by this version, so your edits could not be moved onto it. They are kept here; Edit as JSON shows them.",
      );
      return;
    }
    const r = rebase(e.base, e.review, j.review ?? emptyReview);
    if (r.conflicts.length === 0 && sameReview(r.review, r.base)) {
      setEdits(null);
      setRebased(null);
      dropStash(id);
      return;
    }
    setEdits({ jobId: id, version: j.version, base: r.base, review: r.review });
    setRebased(
      announce || r.conflicts.length > 0
        ? { from: e.version, to: j.version, conflicts: r.conflicts, picks: {}, source: e }
        : null,
    );
  };

  // What may be saved now, for the autosave, which runs outside the render.
  autoRef.current = editable && !unresolved && conflict === null;

  /**
   * Save the edits as they are now; true once saved. A failure is shown beside the review: one the
   * server may get over is sent again after a wait (2, 4, … up to 60 seconds), a 409 opens the
   * conflict's choices, and a problem with the review itself waits for the next edit.
   */
  const save = (): Promise<boolean> => {
    const sent = editsRef.current;
    if (sent === null) return Promise.resolve(true);
    if (unresolved) return Promise.resolve(false);
    if (sent.jobId !== job.id) {
      setSaveState({
        kind: "error",
        text: "These edits were made to another job; they are not saved here.",
        retryIn: null,
      });
      return Promise.resolve(false);
    }
    const review = toReview(sent.review);
    // The categories too, as the server checks them, when the rubric they are checked by is known.
    const problem =
      reviewProblem(review) ??
      (rules.note === null ? reviewCategoryProblem(review, rules.allowed, rules.stored) : null);
    if (problem !== null) {
      setSaveState({ kind: "error", text: problem, retryIn: null });
      return Promise.resolve(false);
    }
    setSaveState({ kind: "saving" });
    const p = api
      .putReview(job.id, sent.version, review)
      .then((j) => {
        failures.current = 0;
        const now = editsRef.current;
        if (now === null || now === sent) {
          setJob(j);
          setEdits(null);
          setRebased(null);
          dropStash(id);
        } else {
          // Edits made while the save was on its way: what was sent is saved now, and the
          // rest are changes to it, saved next.
          mergeOnto(j, { ...now, version: sent.version, base: sent.review }, false);
        }
        setSaveState({ kind: "saved" });
        return true;
      })
      .catch((err: unknown) => {
        if (err instanceof UnauthorizedError) {
          onUnauthorized();
          return false;
        }
        const why = err instanceof Error ? err.message : String(err);
        if (err instanceof ApiError && err.status === 409) {
          fail(err);
          setSaveState({ kind: "error", text: "The job changed on the server.", retryIn: null });
        } else if (retryable(err)) {
          const wait = Math.min(60, 2 ** ++failures.current);
          setSaveState({ kind: "error", text: why, retryIn: wait });
          window.setTimeout(() => {
            if (autoRef.current && inflight.current === null && editsRef.current !== null)
              void saveRef.current();
          }, wait * 1000);
        } else setSaveState({ kind: "error", text: why, retryIn: null });
        return false;
      })
      .finally(() => {
        inflight.current = null;
      });
    inflight.current = p;
    return p;
  };
  saveRef.current = save;

  const discard = () => {
    setEdits(null);
    setRebased(null);
    dropStash(id);
    setError(null);
    setSaveState({ kind: "idle" });
  };

  const reloadDiscarding = () => {
    discard();
    setConflict(null);
    reload();
  };

  const reloadMerging = () => {
    setBusy(true);
    api
      .job(id)
      .then((j) => {
        setConflict(null);
        const e = editsRef.current;
        if (e === null) setJob(j);
        else mergeOnto(j, e, true);
      })
      .catch(fail)
      .finally(() => setBusy(false));
  };

  const pick = (c: Conflict, which: Pick) => {
    setRebased((rb) =>
      rb === null ? rb : { ...rb, picks: { ...rb.picks, [conflictId(c)]: which } },
    );
    modify((r) => resolve(r, c, which));
  };

  const restore = () => {
    if (offer === null) return;
    setOffer(null);
    if (offer.pending === null) {
      mergeOnto(job, offer, offer.version !== job.version);
      return;
    }
    const back = reopen(offer);
    if (back === null) {
      // The open conflicts cannot be worked out again: the edits from before them are moved anew.
      mergeOnto(job, offer.pending.source, true);
      return;
    }
    setEdits(back.edits);
    setRebased(back.rebased);
    if (offer.version !== job.version)
      setError(
        `The job is at version ${job.version} now. Settle the conflicts above first; saving then offers to move your edits onto version ${job.version}.`,
      );
  };

  const dropOffer = () => {
    dropStash(id);
    setOffer(null);
  };

  const checkGitHub = () => run(api.reconcileJob(job.id, job.version));

  // The person's draft is a job of its own, which the pull request's page shows in this one's
  // place.
  const takeOver = () => {
    setBusy(true);
    setError(null);
    setConflict(null);
    takeOverLatest(job, api.takeOver, api.job)
      .then((draft) => {
        if (inPull !== undefined) inPull.onTakenOver(draft);
        else navigate(jobOnPullPath(draft));
      })
      .catch(fail)
      .finally(() => setBusy(false));
  };

  // The run is a job of its own; this job is read again to list it.
  const startRun = () => {
    setBusy(true);
    setError(null);
    setConflict(null);
    api
      .startRun(job.id, job.version)
      .then(() => {
        reload();
        reloadNotes();
      })
      .catch(fail)
      .finally(() => setBusy(false));
  };

  const createNote = (n: NoteInput): Promise<boolean> => {
    setBusy(true);
    setError(null);
    return api
      .createNote(job.id, Math.max(job.version, seenVersion.current), n)
      .then(() => {
        reloadNotes();
        return true;
      })
      .catch((e: unknown) => {
        fail(e);
        return false;
      })
      .finally(() => setBusy(false));
  };

  const answerNote: AnswerNote = async (n, body, widen) => {
    const version = Math.max(job.version, seenVersion.current);
    const { refused, now } = await sendAnswer(
      { version, status: knownStatus ?? job.status },
      () => api.answerNote(job.id, version, n.id, body, widen),
      () => api.job(job.id),
      (e) => {
        if (e instanceof UnauthorizedError) onUnauthorized();
      },
    );
    if (now !== null) {
      seenVersion.current = Math.max(seenVersion.current, now.version);
      setSeen({ id: now.id, version: now.version, status: now.status });
      // With nothing else unsaved the page shows it too; edits stay on the version they are of.
      if (editsRef.current === null && openForms.current.size <= 1) setJob(now);
    }
    // Sent, or refused for what somebody else did, which may have been a reply.
    if (refused === null || now !== null) reloadNotes();
    return refused;
  };
  answerRef.current = answerNote;
  // Of the notes shown: another job's may have been marked before.
  const newReplies = (notes ?? [])
    .flatMap((n) => n.replies ?? [])
    .filter((r) => fresh.has(r.id)).length;

  // A person's edit of the draft, made on the server: none while the page holds edits of its own,
  // nor before the job has a review, which would then never be run (`reviewed`).
  const promoteNote = (n: { id: string }, to: "comment" | "summary") => {
    if (dirty) {
      setError(
        "Wait for the edits to be saved (or discard them) first: the note is added to the draft as it is saved.",
      );
      return;
    }
    setBusy(true);
    setError(null);
    api
      .promoteNote(job.id, job.version, n.id, to)
      .then((j) => {
        setJob(j);
        reloadNotes();
      })
      .catch(fail)
      .finally(() => setBusy(false));
  };

  const deleteNote = (n: { id: string }) => {
    setError(null);
    api
      .deleteNote(job.id, n.id)
      .then(() => reloadNotes())
      .catch(fail);
  };

  const composeNote = (s: Selection) => (
    <details className="note-compose">
      <summary className="small-text">Or a note to the agent about these lines</summary>
      <NoteForm
        anchor={{ file: s.file, side: s.side, startLine: s.start, endLine: s.end }}
        busy={busy}
        runScope={takesRuns}
        onSubmit={(n) =>
          createNote(n).then((ok) => {
            if (ok) setSelection(null);
            return ok;
          })
        }
      />
    </details>
  );

  const proposals = proposalCount(current);
  // The agent's summary and decision, offered and neither used nor set aside: posting waits.
  const summaryOffered = agentSummaryOf(current) !== null;
  const presets = reviewJob && !agentRun ? (repo?.presets ?? []) : [];
  const notesOpen = reviewJob && !agentRun;
  const endedRuns = endedRunIds(job.agentRuns ?? []);
  // The review's actions, as the page shows them: those changed here until the server has them.
  const reviewActions: PostAction[] = actionsDraft ?? job.postActions ?? [];
  const actionsEditable = editable && job.status !== "posted";
  const refused = reviewActions.filter((a) => refusedOf(a, presets).length > 0);

  const moves = jobMoves(job);
  const postable = reviewJob && !agentRun && canPost(job.status);
  const blockers = [
    ...postBlockers(job, dirty || inflight.current !== null, diff, diffError, placement),
    ...(job.review === null ? ["the review is empty: write it, or start an agent review."] : []),
    ...(proposals > 0 ? ["accept or delete the agent's proposed comments first."] : []),
    ...(summaryOffered ? ["use or set aside the agent's summary and decision first."] : []),
    ...(actionsDraft !== null ? ["the actions after posting are being saved."] : []),
    ...(refused.length > 0
      ? [
          `the GitHub proxy does not allow ${refused.map((a) => a.name).join(", ")} yet; remove ${refused.length === 1 ? "it" : "them"}.`,
        ]
      : []),
  ];
  const posted = githubLink(job.postedUrl);
  const splitCount = placement.split.size;

  const emptyDraft =
    reviewJob &&
    !agentRun &&
    job.status === "draft" &&
    edits === null &&
    (job.agentRuns ?? []).length === 0 &&
    (job.review === null || (job.review.body === "" && job.review.comments.length === 0));

  return (
    <FormsContext.Provider value={reportForm}>
      {inPull !== undefined ? (
        inPull.statusSlot !== null &&
        createPortal(
          <>
            {inPull.shownAs}:{" "}
            <span className={`status s-${job.status}`}>{statusText(job)}</span>
            {editable && <SaveIndicator state={saveState} dirty={edits !== null} />}
          </>,
          inPull.statusSlot,
        )
      ) : (
        <>
          <p className="crumbs">
            {reviewJob && nav !== null ? (
              <ReviewNavBar nav={nav} />
            ) : reviewJob ? (
              <Link to="/jobs">Reviews</Link>
            ) : job.kind === "proposal" ? (
              <Link to="/jobs?kind=proposal">Proposal jobs</Link>
            ) : job.kind === "judge" || job.kind === "curation" ? (
              <Link to={`/jobs?kind=${job.kind}`}>
                {job.kind === "judge" ? "Judge jobs" : "Curation jobs"}
              </Link>
            ) : (
              <Link to="/jobs?kind=calibration">Calibration jobs</Link>
            )}
          </p>
          <h1>
            {job.kind === "proposal" || job.kind === "curation" ? (
              `${job.owner}/${job.name}#${job.prNumber}`
            ) : (
              <PullRef job={job} />
            )}{" "}
            <span className={`status s-${job.status}`}>{statusText(job)}</span>
            {editable && <SaveIndicator state={saveState} dirty={edits !== null} />}
          </h1>
          {job.title !== null && <p className="pr-title">{job.title}</p>}
          <LabelChips labels={job.labels} />
          {job.prBody !== null && job.prBody.trim() !== "" && (
            <details className="pr-body">
              <summary>The pull request's description</summary>
              <p className="body">{job.prBody}</p>
            </details>
          )}
        </>
      )}
      {inPull?.top(job)}
      <JobFacts open={inPull === undefined} job={job}>
        <dl className="facts">
          <dt>Job</dt>
          <dd className="data">{job.id}</dd>
          <dt>Head</dt>
          <dd className="data">{job.headSha ?? "—"}</dd>
          <dt>Base</dt>
          <dd className="data">{job.baseSha ?? "—"}</dd>
          <dt>Type</dt>
          <dd>{job.prType ?? <span className="mute">—</span>}</dd>
          <dt>Rubric</dt>
          <dd>
            {typeof job.rubricSha === "string" ? (
              <Link
                className="data"
                to={rubricPath(job.owner, job.name, job.rubricSha)}
                title={job.rubricSha}
              >
                {rubricLabel(job)}
                {job.prType !== null && `, type ${job.prType}`}
              </Link>
            ) : job.rubricVersion === null ? (
              <>
                <span className="mute">none recorded; categories are checked against the </span>
                <Link to={rubricPath(job.owner, job.name)}>rubric in use</Link>
              </>
            ) : job.rubricVersion === 0 ? (
              <span className="mute">none (reviewed with no rubric)</span>
            ) : (
              <>
                <span className="data">{rubricLabel(job)}</span>
                {job.prType !== null && `, type ${job.prType}`}
                <span className="mute">
                  {" "}
                  (from before the rubrics repository; categories are checked against the{" "}
                </span>
                <Link to={rubricPath(job.owner, job.name)}>rubric in use</Link>
                <span className="mute">)</span>
              </>
            )}
          </dd>
          {typeof job.notesVersion === "number" && job.rubricSha === null && (
            <>
              {/* Style notes come with the rubric now: a version is a legacy job's. */}
              <dt>Style notes</dt>
              <dd>
                {job.notesVersion === 0 ? (
                  <span className="mute">none (the agent was given no style notes)</span>
                ) : (
                  <span className="data">v{job.notesVersion}</span>
                )}
              </dd>
            </>
          )}
          {job.ruleId != null && (
            <>
              <dt>Found by</dt>
              <dd>
                <Link to={`/jobs?kind=all&rule=${encodeURIComponent(job.ruleId)}`} className="data">
                  {job.ruleId === "autoReview" ? "autoReview" : `rule ${job.ruleId}`}
                </Link>
                {job.pickerJob != null && (
                  <>
                    , picked by{" "}
                    <Link to={`/jobs/${encodeURIComponent(job.pickerJob)}`}>a picker</Link>
                    {job.pickReason != null && (
                      <>
                        : <span className="body">{job.pickReason}</span>
                      </>
                    )}
                  </>
                )}
                {job.fanoutOff === true && <span className="mute"> (one run, no fan-out)</span>}
              </dd>
            </>
          )}
          <dt>Attempts</dt>
          <dd className="data">{job.attempts}</dd>
          <dt>Queue entry</dt>
          <dd className="data">{job.queueEntry ?? "—"}</dd>
          {(job.runBudget != null || (job.budgetNote ?? null) !== null) && (
            <>
              <dt>Budget</dt>
              <dd>
                <span className="data">{budgetText(job)}</span>
                {(job.budgetNote ?? null) !== null && (
                  <p className="warn small-text">{job.budgetNote}</p>
                )}
              </dd>
            </>
          )}
          {(job.model ?? null) !== null && (
            <>
              <dt>Model</dt>
              <dd className="data">{job.model}</dd>
            </>
          )}
          <SubRunsFact subRuns={job.subRuns ?? []} />
          {job.checks != null && <ChecksFacts checks={job.checks} />}
          <dt>Updated</dt>
          <dd className="data">{job.updatedAt}</dd>
        </dl>
      </JobFacts>

      {sinceDraftText(sinceDraft) !== null && (
        <div className="notice warn-notice">
          <SinceDraftLine events={sinceDraft} url={pullUrl(job.owner, job.name, job.prNumber)} />
        </div>
      )}
      {newReplies > 0 && (
        <p className="notice small-text" role="status">
          <a href="#notes-h">
            {newReplies === 1 ? "One new reply" : `${newReplies} new replies`} to your notes
          </a>
        </p>
      )}
      {!reviewJob && <CalibrationNotice job={job} />}
      {emptyDraft && (
        <div className="notice" role="status">
          <p>
            An empty review of the pull request's head: write it here, or have an agent write a
            draft first. Nothing is queued until you ask.
          </p>
          {notesOpen && (
            <div className="actions">
              <button type="button" onClick={startRun} disabled={busy || !takesRuns}>
                Start an agent review
              </button>
            </div>
          )}
        </div>
      )}
      {takeOverOffered && (
        <div className="notice" role="status">
          <p>
            The agent's review of this head is {runStateLabel(job.status)}. When it is in it
            replaces this review, so it is not written here. Reviewing by hand makes a draft of
            yours at this head; the agent goes on, and its review is added to your draft when it is
            in, its comments marked as proposed.
          </p>
          <div className="actions">
            <button type="button" onClick={takeOver} disabled={busy}>
              Review by hand now
            </button>
          </div>
        </div>
      )}
      {job.heldOut === true && <HeldOutNote one />}
      {agentRun && (
        <p className="notice">
          An agent run of{" "}
          <Link to={`/jobs/${encodeURIComponent(job.runFor ?? "")}`}>job {job.runFor}</Link>: its
          review goes into that job's draft, where it is edited and posted. The run itself is not.
          {typeof job.takenOverAt === "string" &&
            ` It was the platform's review of the head until a person took it over, at ${
              job.takenOverAt
            }.`}
        </p>
      )}
      {offer !== null && (
        <div className="notice warn-notice" role="alert">
          <p>
            This tab holds unsaved edits to this review from earlier (made to version{" "}
            {offer.version}, kept {offer.savedAt}).
            {offer.version !== job.version &&
              ` The job is at version ${job.version} now; restoring moves them onto it, and asks where both changed the same thing.`}
          </p>
          <div className="actions">
            <button type="button" onClick={restore}>
              Restore them
            </button>
            <button type="button" className="ghost" onClick={dropOffer}>
              Discard them
            </button>
          </div>
        </div>
      )}
      {job.status === "failed" && (
        <p className="notice danger-notice">
          The agent's run ended without submitting a review.
          {agentRun
            ? " Run the agent again from its job."
            : " Retry puts the job back in the queue."}
        </p>
      )}
      {job.error !== null && (
        <p className="notice danger-notice">
          The platform's last step on this job failed: <span className="body">{job.error}</span>
        </p>
      )}
      {claimed && (
        <div className="notice warn-notice" role="status">
          <p>
            Posting this review began at <span className="data">{job.postStartedAt}</span> and may
            have reached GitHub. Until that is known the review cannot be edited, moved or posted
            again from here: what it says is what may have been posted.
          </p>
          <div className="actions">
            <button type="button" onClick={checkGitHub} disabled={busy}>
              Check GitHub
            </button>
          </div>
        </div>
      )}
      {(posted !== null || job.postedUrl !== null || job.postNote !== null) && (
        <p className="notice">
          {posted !== null ? (
            <a href={posted} target="_blank" rel="noopener noreferrer">
              The posted review on GitHub
            </a>
          ) : (
            job.postedUrl !== null && (
              <>
                Posted at <span className="data">{job.postedUrl}</span>
              </>
            )
          )}
          {job.postNote !== null && (
            <>
              {(posted !== null || job.postedUrl !== null) && <br />}
              <span className="body">{job.postNote}</span>
            </>
          )}
        </p>
      )}
      {error !== null && (
        <p className="error" role="alert">
          {error}
        </p>
      )}
      {conflict !== null && (
        <div className="notice warn-notice" role="alert">
          <p>
            {claimConflict.test(conflict)
              ? "A post of this job may still be on its way to GitHub, so nothing was done: "
              : "The job changed since this page loaded it, so nothing was done: "}
            {conflict}
          </p>
          {claimConflict.test(conflict) && (
            <div className="actions">
              <button type="button" onClick={checkGitHub} disabled={busy}>
                Check GitHub
              </button>
            </div>
          )}
          {edits !== null ? (
            <>
              <p>
                Your edits are still here. Reload the job and move them onto it (where you and the
                other change touched the same thing, you choose), or drop them.
              </p>
              <div className="actions">
                <button type="button" onClick={reloadMerging} disabled={busy}>
                  Reload and keep my edits
                </button>
                <button type="button" className="ghost" onClick={reloadDiscarding}>
                  Reload, discard my edits
                </button>
              </div>
            </>
          ) : (
            <div className="actions">
              <button type="button" onClick={reloadDiscarding}>
                Reload
              </button>
            </div>
          )}
        </div>
      )}
      {rebased !== null && edits !== null && <ConflictNotice rebased={rebased} onPick={pick} />}

      {(moves.length > 0 || postable) && (
        <div className="actions review-moves">
          {postable && (
            <button
              type="button"
              className="primary"
              disabled={busy || blockers.length > 0 || confirmPost}
              aria-describedby={blockers.length > 0 ? "post-blockers" : undefined}
              onClick={() => setConfirmPost(true)}
            >
              {job.status === "approved" ? "Post review again…" : "Post review…"}
            </button>
          )}
          {moves.map((s) => (
            <button
              key={s}
              type="button"
              className={s === "pending" ? "" : "ghost"}
              disabled={busy || dirty || claimed}
              onClick={() => run(api.setStatus(job.id, job.version, s))}
            >
              {actionLabel[s] ?? s}
            </button>
          ))}
          {dirty && moves.length > 0 && (
            <span className="mute small-text">Saving your edits first…</span>
          )}
        </div>
      )}
      {postable && blockers.length > 0 && (
        <ul id="post-blockers" className="mute small-text blockers">
          {blockers.map((b) => (
            <li key={b}>Not postable yet: {b}</li>
          ))}
        </ul>
      )}
      {job.status === "approved" && !claimed && (
        <p className="notice warn-notice small-text">
          Its post was asked for and did not reach GitHub
          {job.error !== null ? " (the reason is above)" : ""}. Post it again, or move it back to
          draft.
        </p>
      )}
      {confirmPost && postable && blockers.length === 0 && (
        <PostDialog
          job={job}
          review={current}
          actions={reviewActions}
          busy={busy}
          onPost={() => {
            // Closed either way: a refusal (502, with the job and its error) or a 409 is
            // reported on the page, and a second click must not post twice.
            setConfirmPost(false);
            run(api.post(job.id, job.version, wantedOf(reviewActions) as PostAction[]));
          }}
          onClose={() => setConfirmPost(false)}
        />
      )}

      {!proposalJob && <h2 id="review-h">Review</h2>}
      {proposalJob ? null : job.reviewError !== null ? (
        <p className="error">The stored review cannot be read by this version: {job.reviewError}</p>
      ) : job.review === null && !editable && edits === null ? (
        <p className="mute">No review yet.</p>
      ) : (
        <Summary review={current} editable={editable} modify={modify} />
      )}
      {!proposalJob && job.reviewError === null && (
        <AgentSummaryBox review={current} editable={editable} modify={modify} />
      )}
      {job.status === "posted" ? (
        <ActionResults
          runs={job.postActions ?? []}
          invalid={job.invalidPostActions ?? []}
          status={job.status}
          busy={busy}
          onRetry={() => run(api.runPostActions(job.id, job.version))}
        />
      ) : (
        reviewJob &&
        !agentRun && (
          <ReviewActions
            actions={reviewActions}
            presets={presets}
            editable={actionsEditable}
            status={actionsState}
            onChange={(next) => {
              actionsFailures.current = 0;
              setActionsDraft(next);
            }}
          />
        )
      )}
      {proposals > 0 && (
        <div className="notice" role="status">
          <p>
            The agent proposed {proposals === 1 ? "one comment" : `${proposals} comments`}, marked
            below. Accept, edit or delete each; the review is posted once none is left proposed.
          </p>
          {editable && (
            <div className="actions">
              <button
                type="button"
                className="ghost"
                onClick={() =>
                  modify((r) => ({ ...r, comments: r.comments.map((c) => accept(c)) }))
                }
              >
                Accept all
              </button>
            </div>
          )}
        </div>
      )}

      {job.reviewError === null && !proposalJob && (
        <SuggestionChecksContext.Provider value={suggestionChecks}>
          <CommentList comments={current.comments} onShow={showComment} />
        </SuggestionChecksContext.Provider>
      )}

      {job.reviewError === null && !proposalJob && (
        <CategoryContext.Provider value={rules}>
          <SuggestionWarningsContext.Provider value={job.suggestionWarnings ?? []}>
            <SuggestionChecksContext.Provider value={suggestionChecks}>
              <DiffSection
                job={job}
                diff={diff}
                diffError={diffError}
                files={files}
                placement={placement}
                comments={current.comments}
                editable={editable}
                canAdd={editable && !atCap}
                selection={selection}
                setSelection={setSelection}
                actions={actions}
                reveal={reveal}
                notes={noteNodes}
                source={source}
                composeNote={notesOpen ? composeNote : undefined}
              />
            </SuggestionChecksContext.Provider>
          </SuggestionWarningsContext.Provider>
        </CategoryContext.Provider>
      )}

      {job.edited != null && job.reviewError === null && !proposalJob && (
        <EditedComments
          edited={job.edited}
          comments={current.comments}
          editable={editable}
          atCap={atCap}
          onRestore={actions.add}
        />
      )}
      {job.reviewError === null &&
        (job.agentRuns ?? []).map(
          (r) =>
            r.edited != null && (
              <EditedComments
                key={r.id}
                run={r.id}
                edited={r.edited}
                comments={current.comments}
                editable={editable}
                atCap={atCap}
                onRestore={actions.add}
              />
            ),
        )}

      {removed !== null && editable && (
        <p className="notice small-text undo-notice" role="status">
          Deleted the comment on {removed.file}, {rangeLabel(removed)}.{" "}
          <button
            type="button"
            className="link"
            onClick={() => {
              const back = removed;
              setRemoved(null);
              modify((r) =>
                r.comments.some((c) => c[KEY] === back[KEY])
                  ? r
                  : { ...r, comments: [...r.comments, back] },
              );
            }}
          >
            Undo
          </button>{" "}
          <button type="button" className="link mute" onClick={() => setRemoved(null)}>
            Dismiss
          </button>
        </p>
      )}

      {(editable || edits !== null) && (
        <RawEditor review={current} base={edits?.base ?? saved} modify={modify} />
      )}

      {notesOpen && (job.status === "draft" || (job.agentRuns ?? []).length > 0) && (
        <RunPanel job={job} dirty={dirty} busy={busy} onStart={startRun} />
      )}
      {notesOpen && (
        <NotesPanel
          notes={notes}
          error={notesError}
          canWrite
          busy={busy}
          onCreate={createNote}
          onDelete={deleteNote}
          onPromote={editable && reviewed(job.status) ? promoteNote : undefined}
          endedRuns={endedRuns}
          head={job.headSha}
          runScope={takesRuns}
          onAnswer={answerNote}
          fresh={fresh}
          jobId={job.id}
        />
      )}

      {inPull === undefined ? (
        <History jobId={job.id} jobVersion={job.version} onUnauthorized={onUnauthorized} />
      ) : (
        inPull.historySlot !== null &&
        createPortal(
          <History
            jobId={job.id}
            jobVersion={job.version}
            onUnauthorized={onUnauthorized}
            title={`${inPull.shownAs}: its revisions`}
          />,
          inPull.historySlot,
        )
      )}

      {edits !== null && (!editable || unresolved || saveState.kind === "error" || memoryOnly) && (
        <div className="savebar" role="region" aria-label="Unsaved changes">
          <span>
            Not saved yet.
            {memoryOnly && " This tab cannot store the edits, so they are held in memory only."}
            {!editable
              ? ` A ${job.status} job's review is not edited; discard, or copy them from Edit as JSON first.`
              : unresolved
                ? " Choose a side for each conflict above; the edits are saved then."
                : saveState.kind === "error"
                  ? ` ${saveState.text}${saveState.retryIn !== null ? ` Trying again in ${saveState.retryIn} s.` : ""}`
                  : ""}
            {splitCount > 0 && (
              <span className="warn">
                {" "}
                {splitCount === 1 ? "One comment spans" : `${splitCount} comments span`} more than
                one hunk; GitHub refuses such comments, so the review cannot be posted until each
                lies within one.
              </span>
            )}
          </span>
          <span className="actions">
            {editable && saveState.kind === "error" && saveState.retryIn !== null && (
              <button
                type="button"
                onClick={() => void save()}
                disabled={inflight.current !== null}
              >
                Try now
              </button>
            )}
            <button type="button" className="ghost" onClick={discard} disabled={busy}>
              Discard
            </button>
          </span>
        </div>
      )}
    </FormsContext.Provider>
  );
}

/** What a job that is not a review is: never posted, and for a calibration job, what it is of. */
function CalibrationNotice({ job }: { job: Job }) {
  const base = `/repos/${encodeURIComponent(job.owner)}/${encodeURIComponent(job.name)}/calibration`;
  if (job.kind === "proposal")
    return (
      <div className="notice calibration-notice">
        <p>
          <strong>A rubric proposal job: never posted.</strong> An agent reads the repository's
          calibration data and the people's edits of its drafts, and proposes a rubric, as a pull
          request on the rubrics repository for a person to merge or close. It is of the
          repository, not of a pull request.
        </p>
        <p>
          <Link to={proposalsPath(job.owner, job.name)}>The repository's rubric proposals</Link>
          {["pending", "queued", "running"].includes(job.status) && " · It can be cancelled there."}
        </p>
      </div>
    );
  const evalBase = `/repos/${encodeURIComponent(job.owner)}/${encodeURIComponent(job.name)}/eval`;
  const evalRunLink = job.runId !== null && job.runId !== undefined && (
    <Link to={`${evalBase}/runs/${encodeURIComponent(job.runId)}`}>Its eval run</Link>
  );
  if (job.kind === "curation")
    return (
      <div className="notice calibration-notice">
        <p>
          <strong>An eval curator job: never posted.</strong> An agent reads the candidates the
          pre-filter passed and proposes samples for the repository's eval set, each with why; a
          person accepts or rejects each. It is of the repository, not of a pull request.
        </p>
        <p>
          <Link to={evalBase}>The repository's evaluation</Link>
        </p>
      </div>
    );
  if (job.kind === "judge")
    return (
      <div className="notice calibration-notice">
        <p>
          <strong>An eval judge job: never posted.</strong> An agent reads a trusted reviewer's
          review of a past commit and the agent's review of it, and says of each of the person's
          comments whether the agent's review caught it. It is the only job shown the person's
          review, and is never run beside a review of the same pull request.
        </p>
        <p>
          {evalRunLink}
          {job.status === "failed" &&
            " · Running it again is charged to the repository's daily cap of eval jobs."}
        </p>
      </div>
    );
  if (job.kind === "calibration" && job.evalRun === true)
    return (
      <div className="notice calibration-notice">
        <p>
          <strong>A review of an eval run: never posted.</strong> The agent reviewed a past commit
          of the repository's frozen eval set, and a judge says what of the trusted reviewer's
          review it caught. It cannot be approved, edited or posted.
        </p>
        <p>
          {evalRunLink}
          {job.status === "failed" &&
            " · Running it again is charged to the repository's daily cap of eval jobs."}
        </p>
      </div>
    );
  if (job.kind !== "calibration")
    return (
      <p className="notice warn-notice">
        A <span className="data">{String(job.kind)}</span> job, of a kind this version does not
        know: it is never posted, and shown read-only.
      </p>
    );
  return (
    <div className="notice calibration-notice">
      <p>
        <strong>A calibration job: never posted.</strong> The agent reviewed a past commit a trusted
        reviewer has reviewed, and its draft is scored against that review. It cannot be approved,
        edited or posted, in a direct repository too.
      </p>
      <p>
        {job.sampleId !== null && job.sampleId !== undefined && (
          <>
            <Link to={`${base}/samples/${encodeURIComponent(job.sampleId)}`}>Its sample</Link>
            {" · "}
          </>
        )}
        {job.runId !== null && job.runId !== undefined && (
          <Link to={`${base}/runs/${encodeURIComponent(job.runId)}`}>its run and score</Link>
        )}
        {job.status === "failed" &&
          " · Running it again is charged to the repository's daily cap of calibration jobs."}
      </p>
    </div>
  );
}

/** A job's run budget as its facts say it: the amount, and of what kind of run. */
export function budgetText(job: {
  runBudget?: number | null;
  subagents?: boolean;
  subRuns?: unknown[];
}): string {
  const b = job.runBudget ?? null;
  if (b === null) return "the orchestra client's default";
  const usd = Number.isInteger(b) ? `$${b}` : `$${b.toFixed(2)}`;
  if (job.subagents === true) return `${usd}, one run by subagents`;
  return (job.subRuns ?? []).length > 0 ? `${usd} each run` : usd;
}

/** Why the review cannot be posted as it stands, if it cannot; empty when it can. */
export function postBlockers(
  job: Job,
  dirty: boolean,
  diff: JobDiff | null,
  diffError: string | null,
  placement: Placement,
): string[] {
  const out: string[] = [];
  if (job.postStartedAt !== null)
    out.push("a post of it may have reached GitHub; check GitHub first.");
  if (dirty) out.push("the edits are not saved yet, or a comment form holds text not added.");
  if (diffError !== null || diff === null)
    out.push("the diff is not loaded, so where the comments land cannot be checked.");
  else if (job.headSha === null || diff.headSha !== job.headSha)
    out.push(
      `the diff is of ${diff.headSha.slice(0, 12)}, not of the job's head ${job.headSha?.slice(0, 12) ?? "(none)"}.`,
    );
  const n = placement.outside.length;
  if (diff !== null && n > 0)
    out.push(
      `${n} ${n === 1 ? "comment is" : "comments are"} outside the diff; GitHub refuses them.`,
    );
  const m = placement.split.size;
  if (m > 0)
    out.push(
      `${m} ${m === 1 ? "comment spans" : "comments span"} more than one hunk; GitHub refuses them.`,
    );
  return out;
}

/**
 * The last question before posting, as a modal dialog: the browser keeps focus inside it and
 * Escape closes it. Focus starts on Cancel, since posting cannot be taken back.
 */
function PostDialog({
  job,
  review,
  actions,
  busy,
  onPost,
  onClose,
}: {
  job: Job;
  review: LocalReview;
  actions: PostAction[];
  busy: boolean;
  onPost: () => void;
  onClose: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const cancel = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    const d = dialog.current;
    if (d === null) return;
    if (!d.open) d.showModal();
    cancel.current?.focus();
    return () => d.close();
  }, []);
  const n = review.comments.length;
  const todo = actions.filter((a) => (a as { state?: string }).state !== "done");
  return (
    <dialog
      ref={dialog}
      className="confirm post-confirm"
      aria-labelledby="post-q"
      aria-modal="true"
      onCancel={(e) => {
        e.preventDefault();
        onClose();
      }}
    >
      <p id="post-q">
        <strong>
          Post this review to {job.owner}/{job.name}#{job.prNumber}
          {job.headSha !== null && (
            <>
              {" "}
              at <span className="data">{job.headSha.slice(0, 12)}</span>
            </>
          )}
          ?
        </strong>{" "}
        It is posted under the operator's GitHub account, and cannot be taken back from here.
      </p>
      <dl className="facts post-what">
        <dt>Decision</dt>
        <dd>
          <span className={`decision d-${review.decision}`}>{decisionLabel[review.decision]}</span>
        </dd>
        <dt>Summary</dt>
        <dd>
          {review.body.trim() === "" ? (
            <span className="mute">none</span>
          ) : (
            <Body text={review.body} className="data sent" as="pre" />
          )}
        </dd>
        <dt>Comments</dt>
        <dd>{n === 0 ? <span className="mute">none</span> : `${n} on the diff`}</dd>
        <dt>Then</dt>
        <dd>
          {todo.length === 0 ? (
            <span className="mute">nothing else</span>
          ) : (
            <ol className="post-actions">
              {todo.map((a) => (
                <li key={`${a.kind}:${a.label ?? ""}:${a.body ?? ""}`}>
                  <strong>{a.name}</strong> <span className="mute">— {whatIsSent(a)}</span>
                  {a.kind === "comment" && <pre className="data sent">{a.body}</pre>}
                </li>
              ))}
            </ol>
          )}
        </dd>
      </dl>
      <div className="actions">
        <button ref={cancel} type="button" className="ghost" onClick={onClose}>
          Cancel
        </button>
        <button type="button" className="primary" disabled={busy} onClick={onPost}>
          Post review
          {todo.length > 0 &&
            ` and ${todo.length === 1 ? "one action" : `${todo.length} actions`}`}
        </button>
      </div>
    </dialog>
  );
}

/** Where the review's autosave is, beside its status. */
function SaveIndicator({ state, dirty }: { state: SaveState; dirty: boolean }) {
  const text =
    state.kind === "saving"
      ? "Saving…"
      : state.kind === "error"
        ? state.retryIn !== null
          ? "Not saved, retrying"
          : "Not saved"
        : dirty
          ? "Editing…"
          : state.kind === "saved"
            ? "Saved"
            : null;
  if (text === null) return null;
  return (
    <span
      className={state.kind === "error" ? "save-state error" : "save-state"}
      role="status"
      aria-live="polite"
    >
      {text}
    </span>
  );
}

/**
 * The way back to the list the review was opened from, its filters kept, and on to the previous
 * and next of it: `k` and `j`, and `u` for the list.
 */
/**
 * The job's own facts: shown as they are on the job's page; on its pull request's page, folded
 * under one line, the pull request's header saying what matters.
 */
function JobFacts({ open, job, children }: { open: boolean; job: Job; children: ReactNode }) {
  if (open) return <>{children}</>;
  return (
    <details className="job-about">
      <summary className="small-text">
        About this review: job <span className="data">{job.id}</span>, of head{" "}
        <span className="data">{(job.headSha ?? "—").slice(0, 10)}</span>
        {job.prType !== null && <>, type {job.prType}</>}
      </summary>
      {children}
    </details>
  );
}

const fieldLabel: Record<string, string> = { decision: "The decision", body: "The summary" };

function show(v: unknown): string {
  if (v === undefined) return "(none)";
  if (typeof v === "string") return v === "" ? "(empty)" : v;
  return JSON.stringify(v, null, 2);
}

function showComment(c: LocalComment | null): string {
  if (c === null) return "(deleted)";
  // The place too: a comment moved on one side reads as the same text otherwise.
  return (
    `${c.file}, ${rangeLabel(c)}:\n${c.body}` +
    (c.suggestion === undefined ? "" : `\n\nSuggested change:\n${c.suggestion}`)
  );
}

function conflictLabel(c: Conflict): string {
  if (c.kind === "field") return fieldLabel[c.name] ?? `The field "${c.name}"`;
  const any = c.mine ?? c.theirs;
  return any === null ? "A comment" : `The comment on ${any.file}, ${rangeLabel(any)}`;
}

/** What a move onto a newer version did, and a choice for each thing both sides changed. */
function ConflictNotice({
  rebased,
  onPick,
}: {
  rebased: Rebased;
  onPick: (c: Conflict, which: Pick) => void;
}) {
  const open = rebased.conflicts.filter((c) => rebased.picks[conflictId(c)] === undefined).length;
  return (
    <section className="notice warn-notice" aria-labelledby="rebase-h">
      <p id="rebase-h">
        Your edits were moved from version {rebased.from} onto version {rebased.to}, which someone
        or something else changed. They are not saved yet.
        {rebased.conflicts.length === 0
          ? " Nothing you changed was changed there too."
          : open > 0
            ? ` Both sides changed ${open === 1 ? "one thing" : `${open} things`}; choose which to keep.`
            : " Every conflict has a side; save when ready."}
      </p>
      {rebased.conflicts.map((c) => {
        const cid = conflictId(c);
        const [mine, theirs] =
          c.kind === "field"
            ? [show(c.mine), show(c.theirs)]
            : [showComment(c.mine), showComment(c.theirs)];
        return (
          <fieldset key={cid} className="conflict">
            <legend>{conflictLabel(c)}</legend>
            <label className="side">
              <input
                type="radio"
                name={cid}
                checked={rebased.picks[cid] === "mine"}
                onChange={() => onPick(c, "mine")}
              />
              <span>
                Keep mine
                <span className="value">{mine}</span>
              </span>
            </label>
            <label className="side">
              <input
                type="radio"
                name={cid}
                checked={rebased.picks[cid] === "theirs"}
                onChange={() => onPick(c, "theirs")}
              />
              <span>
                Keep theirs (version {rebased.to})<span className="value">{theirs}</span>
              </span>
            </label>
            {canKeepBoth(c) && (
              <label className="side">
                <input
                  type="radio"
                  name={cid}
                  checked={rebased.picks[cid] === "both"}
                  onChange={() => onPick(c, "both")}
                />
                <span>Keep both, as two comments</span>
              </label>
            )}
          </fieldset>
        );
      })}
    </section>
  );
}

function Summary({
  review,
  editable,
  modify,
}: {
  review: LocalReview;
  editable: boolean;
  modify: Modify;
}) {
  if (!editable)
    return (
      <section className="review">
        <p>
          <span className={`decision d-${review.decision}`}>{decisionLabel[review.decision]}</span>
        </p>
        {review.body !== "" && <Body text={review.body} />}
      </section>
    );
  return (
    <section className="review summary-edit">
      <label>
        Decision
        <select
          value={review.decision}
          onChange={(e) => {
            const decision = e.target.value as Decision;
            modify((r) => ({ ...r, decision }));
          }}
        >
          {Object.entries(decisionLabel).map(([k, v]) => (
            <option key={k} value={k}>
              {v}
            </option>
          ))}
        </select>
      </label>
      <label>
        Summary
        <textarea
          rows={Math.min(16, Math.max(4, review.body.split("\n").length + 1))}
          value={review.body}
          onChange={(e) => {
            const body = e.target.value;
            modify((r) => ({ ...r, body }));
          }}
        />
      </label>
    </section>
  );
}

/**
 * The summary and decision an agent run offered beside the person's, which stand until the
 * person uses them or sets them aside.
 */
function AgentSummaryBox({
  review,
  editable,
  modify,
}: {
  review: LocalReview;
  editable: boolean;
  modify: Modify;
}) {
  const s = agentSummaryOf(review);
  if (s === null) return null;
  const setAside = () => modify((r) => withoutSummary(r));
  if (!s.readable)
    return (
      <section className="agent-summary" aria-label="The agent's summary">
        <p className="small-text">
          An agent run offered a summary and decision this page cannot read. The review is
          approved once you have set it aside.
        </p>
        {editable && (
          <div className="actions">
            <button type="button" className="ghost" onClick={setAside}>
              Set it aside
            </button>
          </div>
        )}
      </section>
    );
  return (
    <section className="agent-summary" aria-label="The agent's summary">
      <p className="small-text">
        Agent run <span className="data">{s.run}</span> proposes{" "}
        <span className={`decision d-${s.decision}`}>{decisionLabel[s.decision]}</span>
        {s.body === "" ? ", with no summary" : ", with this summary"}. Yours stand until you use
        it; the review is approved once you have used it or set it aside.
      </p>
      {s.body !== "" && <Body text={s.body} />}
      <p className="mute small-text">
        It added {s.added} {s.added === 1 ? "comment" : "comments"}
        {s.repeats > 0 && `, left out ${s.repeats} repeating one already here`}
        {s.dropped > 0 && `, and ${s.dropped} past the most a review carries`}.
      </p>
      {editable && (
        <div className="actions">
          <button
            type="button"
            className="ghost"
            onClick={() =>
              modify((r) => ({ ...withoutSummary(r), decision: s.decision, body: s.body }))
            }
          >
            Use the agent's
          </button>
          <button type="button" className="ghost" onClick={setAside}>
            Set it aside
          </button>
        </div>
      )}
    </section>
  );
}

function DiffSection({
  job,
  diff,
  diffError,
  files,
  placement,
  comments,
  editable,
  canAdd,
  selection,
  setSelection,
  actions,
  reveal,
  notes,
  source,
  composeNote,
}: {
  job: Job;
  diff: JobDiff | null;
  diffError: string | null;
  files: DiffFile[] | null;
  placement: Placement;
  comments: LocalComment[];
  editable: boolean;
  /** New comments may be added: editable, and below the cap. */
  canAdd: boolean;
  selection: Selection | null;
  setSelection: (f: (s: Selection | null) => Selection | null) => void;
  actions: CommentActions;
  reveal: Reveal | null;
  notes: ReadonlyMap<string, ReadonlyMap<number, ReactNode>>;
  source: FileSource | undefined;
  composeNote: ((s: Selection) => ReactNode) | undefined;
}) {
  const onSelect = useCallback(
    (file: string, side: Side, line: number, extend: boolean) =>
      setSelection((s) => pickLine(files ?? [], s, file, side, line, extend)),
    [files, setSelection],
  );

  // A range typed into the form moves the selection only when one hunk of the diff shows it all,
  // since the form lives under the last line.
  const onRangeChange = useCallback(
    (start: number, end: number) =>
      setSelection((s) =>
        s !== null && inOneHunk(files ?? [], s.file, s.side, start, end)
          ? { ...s, start, end, anchor: start }
          : s,
      ),
    [files, setSelection],
  );

  // Each file's new-side lines by number, read once per diff and file, not once per comment drawn.
  const lineTexts = useMemo(() => new Map<string, Map<number, string>>(), [files]);
  const suggestionSeed = useCallback(
    (file: string, start: number, end: number): string | null => {
      let byLine = lineTexts.get(file);
      if (byLine === undefined) {
        const f = files?.find((x) => x.newPath === file);
        if (f === undefined) return null;
        byLine = new Map();
        for (const h of f.hunks)
          for (const l of h.lines) if (l.newLine !== null) byLine.set(l.newLine, l.text);
        lineTexts.set(file, byLine);
      }
      const out: string[] = [];
      for (let n = start; n <= end; n++) {
        const t = byLine.get(n);
        if (t === undefined) return null;
        out.push(t);
      }
      return out.join("\n");
    },
    [files, lineTexts],
  );

  return (
    <>
      <h2 id="diff-h" tabIndex={-1}>
        Diff
      </h2>
      {diffError !== null ? (
        <p className="error">The diff could not be loaded: {diffError}</p>
      ) : files === null ? (
        <p className="mute">Loading the diff…</p>
      ) : (
        <>
          {diff !== null && job.headSha !== null && diff.headSha !== job.headSha && (
            <p className="notice warn-notice">
              This diff is of <span className="data">{diff.headSha.slice(0, 12)}</span>, not of the
              job's head <span className="data">{job.headSha.slice(0, 12)}</span>.
            </p>
          )}
          {editable && !canAdd && (
            <p className="notice warn-notice">
              The review carries {comments.length} inline comments, the most a review may carry (
              {MAX_COMMENTS}). Delete or merge one to add another.
            </p>
          )}
          <DiffView
            files={files}
            placement={placement}
            editable={editable}
            canAdd={canAdd}
            selection={selection}
            onSelect={onSelect}
            onRangeChange={onRangeChange}
            actions={actions}
            suggestionSeed={suggestionSeed}
            reveal={reveal}
            notes={notes}
            source={source}
            {...(composeNote === undefined ? {} : { composeNote })}
          />
        </>
      )}

      {(placement.outside.length > 0 || (files === null && comments.length > 0)) && (
        <section aria-labelledby="outside-h">
          <h2 id="outside-h" tabIndex={-1}>
            {files === null ? "Comments" : "Outside the diff"}
          </h2>
          <p className="mute small-text">
            {files === null
              ? "Listed by place until the diff is shown."
              : "These comments name lines the diff does not show, or a file it does not touch. GitHub refuses such comments: move them onto lines of the diff, or delete them, before posting."}
          </p>
          {(files === null ? comments : placement.outside).map((c) => (
            <CommentCard
              key={c[KEY]}
              comment={c}
              editable={editable}
              actions={actions}
              showFile
              suggestionSeed={suggestionSeed}
            />
          ))}
        </section>
      )}
    </>
  );
}

/** The review as JSON, for what the forms do not do: moving a comment to another file, bulk edits. */
function RawEditor({
  review,
  base,
  modify,
}: {
  review: LocalReview;
  base: LocalReview;
  modify: Modify;
}) {
  const [open, setOpen] = useState(false);
  const [text, setText] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const [applied, setApplied] = useState(false);

  const apply = () => {
    // Keyed against the edits, so that a comment changed here is the same comment to an open
    // form and to a later merge, not a deleted one and a new one.
    const r = fromJson(text, review, base);
    if (typeof r === "string") {
      setProblem(r);
      return;
    }
    setProblem(null);
    setApplied(true);
    modify(() => r);
  };

  return (
    <details
      open={open}
      onToggle={(e) => {
        const now = e.currentTarget.open;
        if (now === open) return;
        setOpen(now);
        if (now) {
          setText(JSON.stringify(toReview(review), null, 2));
          setProblem(null);
          setApplied(false);
        }
      }}
    >
      <summary>Edit as JSON</summary>
      <p className="mute small-text">
        The review with the edits so far, fields this page does not know included. Applying replaces
        the edits, which are then saved.
      </p>
      <textarea
        className="data"
        aria-label="The review as JSON"
        rows={18}
        spellCheck={false}
        value={text}
        onChange={(e) => {
          setText(e.target.value);
          setApplied(false);
        }}
      />
      {problem !== null && (
        <p className="error" role="alert">
          {problem}
        </p>
      )}
      {applied && (
        <p className="mute small-text" role="status">
          Applied.
        </p>
      )}
      <div className="actions">
        <button type="button" onClick={apply}>
          Apply JSON
        </button>
        <button
          type="button"
          className="ghost"
          onClick={() => setText(JSON.stringify(toReview(review), null, 2))}
        >
          Reset to the current edits
        </button>
      </div>
    </details>
  );
}