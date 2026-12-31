import { useContext, useEffect, useId, useRef, useState } from "react";
import { Link } from "react-router-dom";
import {
  anchorLabel,
  byAgent,
  liveRun,
  MAX_NOTE_CHARS,
  noteAuthor,
  noteFate,
  noteFree,
  noteProblem,
  replyAuthor,
  runBlocker,
  runStateLabel,
} from "../agentRuns";
import type {
  AgentNote,
  Job,
  NoteAnchorInput,
  NoteInput,
  NoteReply,
  NoteScope,
} from "../api";
import { checksSummary } from "../checks";
import { FormsContext } from "./Comments";
import { Body } from "./CodeBlock";

/** The most runs listed; the job carries at most 20. */
const RUNS_SHOWN = 5;

/**
 * Running the agent on a person's draft: the run under way, the last runs with how they ended,
 * and the action itself. The run's review goes into the draft beside the person's.
 */
export function RunPanel({
  job,
  dirty,
  busy,
  onStart,
}: {
  job: Job;
  dirty: boolean;
  busy: boolean;
  onStart: () => void;
}) {
  const runs = job.agentRuns ?? [];
  const live = liveRun(job);
  const blocker = runBlocker(job, dirty);
  const ran = runs.length > 0;
  return (
    <section className="agent-runs" aria-labelledby="runs-h">
      <h2 id="runs-h">The agent</h2>
      <p className="mute small-text">
        The agent reviews the pull request at this head, with your notes below. Its comments are
        added to this draft beside yours, marked as proposed, for you to accept, edit or delete;
        your summary and decision stand, and its own are offered beside them.
      </p>
      {ran && (
        <ul className="plain runs">
          {runs.slice(0, RUNS_SHOWN).map((r) => (
            <li key={r.id}>
              <Link className="data" to={`/jobs/${encodeURIComponent(r.id)}`}>
                {r.id}
              </Link>{" "}
              <span className={`status s-${r.status}`}>{r.status}</span>{" "}
              <span className="mute small-text">
                {runStateLabel(r.status)}, {r.updatedAt}
                {typeof r.takenOverAt === "string" && " · the platform's review, taken over"}
              </span>
              {r.checks != null && (
                <span className="mute small-text"> · {checksSummary(r.checks)}</span>
              )}
              {r.error !== null && (r.status === "failed" || r.status === "stale") && (
                <span className="error small-text">
                  {" "}
                  <span className="body">{r.error}</span>
                </span>
              )}
            </li>
          ))}
        </ul>
      )}
      <div className="actions">
        <button
          type="button"
          onClick={onStart}
          disabled={busy || blocker !== null}
          aria-describedby={blocker === null ? undefined : "run-blocker"}
        >
          {live !== null
            ? "The agent is at work…"
            : ran
              ? "Run the agent again"
              : "Start an agent review"}
        </button>
        {blocker !== null && live === null && (
          <span id="run-blocker" className="mute small-text">
            Not now: {blocker}
          </span>
        )}
      </div>
    </section>
  );
}

/**
 * A form for a note to the agent: its text and its scope. `anchor`, when given, is the lines it
 * is about.
 */
export function NoteForm({
  anchor,
  busy,
  onSubmit,
  onCancel,
  submitLabel = "Leave the note",
  runScope = true,
}: {
  anchor: NoteAnchorInput | null;
  busy: boolean;
  onSubmit: (n: NoteInput) => Promise<boolean>;
  onCancel?: () => void;
  submitLabel?: string;
  /** Whether a run may still be started on the job: a note for the next one is offered then. */
  runScope?: boolean;
}) {
  const [body, setBody] = useState("");
  const [picked, setScope] = useState<NoteScope>(runScope ? "run" : "all");
  // Once no run may be started on the job, a note is for every run, whatever was picked.
  const scope: NoteScope = runScope ? picked : "all";
  const group = useId();
  const [problem, setProblem] = useState<string | null>(null);
  const submit = () => {
    const p = noteProblem(body);
    setProblem(p);
    if (p !== null) return;
    void onSubmit({ scope, body, anchor }).then((ok) => {
      if (ok) setBody("");
    });
  };
  return (
    <div className="note-form">
      <label>
        Note to the agent
        <textarea
          rows={3}
          maxLength={MAX_NOTE_CHARS}
          value={body}
          onChange={(e) => setBody(e.target.value)}
        />
      </label>
      <fieldset className="scope">
        <legend className="small-text">For</legend>
        {runScope && (
          <label className="check">
            <input
              type="radio"
              name={group}
              value="run"
              checked={scope === "run"}
              onChange={() => setScope("run")}
            />
            the next agent run you start
          </label>
        )}
        <label className="check">
          <input
            type="radio"
            name={group}
            value="all"
            checked={scope === "all"}
            onChange={() => setScope("all")}
          />
          every run of this pull request, later heads too
        </label>
      </fieldset>
      {problem !== null && (
        <p className="error small-text" role="alert">
          {problem}
        </p>
      )}
      <div className="actions">
        <button type="button" onClick={submit} disabled={busy}>
          {submitLabel}
        </button>
        {onCancel !== undefined && (
          <button type="button" className="ghost" onClick={onCancel}>
            Cancel
          </button>
        )}
      </div>
    </div>
  );
}

/**
 * Send `body` under `note`; `widen` makes a note for the next run one for every run. Answers why it
 * was refused, or null.
 */
export type AnswerNote = (
  note: AgentNote,
  body: string,
  widen: boolean,
) => Promise<string | null>;

/** The start of `text`, to name something by. */
function shortened(text: string): string {
  const line = text.trim().split("\n")[0] ?? "";
  return line.length <= 60 ? line : `${line.slice(0, 59)}…`;
}

/** The operator's answer in a note's thread: a button until it is wanted. */
function AnswerForm({
  note,
  onAnswer,
  runScope,
}: {
  note: AgentNote;
  onAnswer: AnswerNote;
  runScope: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [body, setBody] = useState("");
  const [sending, setSending] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const button = useRef<HTMLButtonElement>(null);
  // Closing the form takes the focused element away: the focus goes back to the button.
  const closed = useRef(false);
  useEffect(() => {
    if (open || !closed.current) return;
    closed.current = false;
    button.current?.focus();
  }, [open]);
  // Text in it is unsaved, as a comment form's is.
  const report = useContext(FormsContext);
  const formId = useId();
  const unsent = open && body.trim() !== "";
  useEffect(() => {
    report(formId, unsent);
    return () => report(formId, false);
  }, [report, formId, unsent]);
  const close = () => {
    closed.current = true;
    setProblem(null);
    setBody("");
    setOpen(false);
  };
  // No run is started on a job posted or stale: there the answer makes the note one for later runs.
  const widen = note.scope === "run" && !runScope;
  if (!open)
    return (
      <button
        ref={button}
        type="button"
        className="ghost small"
        aria-label={`Answer under the note “${shortened(note.body)}”`}
        onClick={() => setOpen(true)}
      >
        Answer
      </button>
    );
  const send = () => {
    const p = noteProblem(body);
    setProblem(p);
    if (p !== null) return;
    setSending(true);
    void onAnswer(note, body, widen).then((refused) => {
      setSending(false);
      if (refused === null) close();
      else setProblem(refused);
    });
  };
  return (
    <div className="note-form">
      <label>
        Your answer
        <textarea
          rows={2}
          autoFocus
          maxLength={MAX_NOTE_CHARS}
          value={body}
          onChange={(e) => setBody(e.target.value)}
        />
      </label>
      <p className="mute small-text">
        {widen
          ? "No agent run is started on this job any more: your answer makes the note one for every later run of the pull request."
          : note.scope === "run"
            ? "The note goes, with this thread, to the next agent run you start."
            : "The note goes, with this thread, to every agent run of the pull request."}
      </p>
      {problem !== null && (
        <p className="error small-text" role="alert">
          {problem}
        </p>
      )}
      <div className="actions">
        <button type="button" onClick={send} disabled={sending}>
          Send
        </button>
        <button type="button" className="ghost" onClick={close} disabled={sending}>
          Cancel
        </button>
      </div>
    </div>
  );
}

/** What was said under a note, oldest first. An agent wrote its replies: shown as text. */
function NoteThread({
  replies,
  fresh,
  jobId,
  path,
}: {
  replies: NoteReply[];
  /** The file the note is on, if it is: a code block with no language is in its language. */
  path: string | null;
  fresh: ReadonlySet<string>;
  jobId: string | undefined;
}) {
  if (replies.length === 0) return null;
  return (
    <ol className="note-thread" aria-label="Replies">
      {replies.map((r) => (
        <li key={r.id} className={r.author === "agent" ? "from-agent" : undefined}>
          <p className="small-text">
            <strong>{replyAuthor(r)}</strong>{" "}
            <span className="mute">
              {r.runJob !== null && r.runJob !== jobId && (
                <>
                  run{" "}
                  <Link className="data" to={`/jobs/${encodeURIComponent(r.runJob)}`}>
                    {r.runJob}
                  </Link>
                  ,{" "}
                </>
              )}
              {r.createdAt}
            </span>
            {(r.unread || fresh.has(r.id)) && <span className="tag note-new">new</span>}
          </p>
          <Body text={r.body} path={path} />
        </li>
      ))}
    </ol>
  );
}

const nothingFresh: ReadonlySet<string> = new Set();

/** One note to the agent, with its thread, as text; never posted. */
export function NoteCard({
  note,
  onDelete,
  onPromote,
  showAnchor = true,
  endedRuns = [],
  ownHead = true,
  onAnswer,
  fresh = nothingFresh,
  jobId,
  runScope = true,
}: {
  note: AgentNote;
  onDelete?: ((n: AgentNote) => void) | undefined;
  /** Make it part of the draft: a comment on its lines, or a paragraph of the summary. */
  onPromote?: ((n: AgentNote, to: "comment" | "summary") => void) | undefined;
  showAnchor?: boolean;
  /** The runs that ended without a review (`failed`, `stale`): their notes wait for the next. */
  endedRuns?: string[];
  /** Whether the note was written at the head the page shows. */
  ownHead?: boolean;
  /** Answer under it; without it, the thread is only shown. */
  onAnswer?: AnswerNote | undefined;
  /** The replies that were unread when the page first showed them: marked for the visit. */
  fresh?: ReadonlySet<string>;
  /** The job the page is of, whose own run a reply does not name. */
  jobId?: string;
  /** Whether a run may still be started on the job. */
  runScope?: boolean;
}) {
  const where = anchorLabel(note);
  const gone = note.deletedAt !== null;
  // A note given to a run under way or merged is part of that run's history; the server refuses
  // its deletion. One given to a run that ended without a review waits for the next, and may go.
  const deletable =
    !gone && onDelete !== undefined && (note.scope !== "run" || noteFree(note, endedRuns));
  const unchecked = !ownHead && note.anchor !== null && note.anchor.outdated === null;
  const agents = byAgent(note);
  // On its lines only where they are known not to have changed; the summary takes any.
  const asComment =
    note.anchor !== null &&
    note.anchor.outdated !== true &&
    (ownHead || note.anchor.outdated === false);
  const author = noteAuthor(note);
  return (
    <article
      className={`agent-note${gone ? " gone" : ""}${agents ? " from-agent" : ""}`}
      aria-label={author.charAt(0).toUpperCase() + author.slice(1)}
    >
      <header>
        <span className={`tag note-tag${agents ? " agent-tag" : ""}`}>{author}</span>
        {agents && (note.unread === true || fresh.has(note.id)) && (
          <span className="tag note-new">new</span>
        )}
        {agents && note.authorRun != null && note.authorRun !== jobId && (
          <span className="mute small-text">
            run{" "}
            <Link className="data" to={`/jobs/${encodeURIComponent(note.authorRun)}`}>
              {note.authorRun}
            </Link>
          </span>
        )}
        {showAnchor && where !== null && <span className="where data">{where}</span>}
        {note.anchor?.outdated === true && (
          <span className="tag warn" title="Its lines changed since; the note is not moved.">
            outdated
          </span>
        )}
        {unchecked && (
          <span
            className="tag"
            title="The diff could not be read, so whether its lines changed is not known."
          >
            couldn't check
          </span>
        )}
        {noteFate(note) !== "" && <span className="mute small-text">{noteFate(note)}</span>}
        {(deletable || (!gone && onPromote !== undefined)) && (
          <span className="tools">
            {!gone && onPromote !== undefined && asComment && (
              <button
                type="button"
                className="ghost small"
                title="A comment of yours on its lines, in the draft; the note is resolved."
                onClick={() => onPromote(note, "comment")}
              >
                Make it a comment
              </button>
            )}
            {!gone && onPromote !== undefined && (
              <button
                type="button"
                className="ghost small"
                title="A paragraph at the end of the summary, in the draft; the note is resolved."
                onClick={() => onPromote(note, "summary")}
              >
                Add to the summary
              </button>
            )}
            {deletable && (
              <button type="button" className="ghost small danger" onClick={() => onDelete(note)}>
                {agents ? "Resolve" : "Delete"}
              </button>
            )}
          </span>
        )}
      </header>
      <Body text={note.body} path={note.anchor?.file ?? null} />
      {showAnchor && note.anchor !== null && note.anchor.code !== "" && (
        <pre className="data note-code">{note.anchor.code}</pre>
      )}
      <NoteThread
        replies={note.replies ?? []}
        fresh={fresh}
        jobId={jobId}
        path={note.anchor?.file ?? null}
      />
      {!gone && onAnswer !== undefined && (agents || (note.replies ?? []).length > 0) && (
        <AnswerForm note={note} onAnswer={onAnswer} runScope={runScope} />
      )}
    </article>
  );
}

/**
 * The notes for the agent of this job, each with what became of it, and a general note's form; a
 * note about particular lines is left from the diff.
 */
export function NotesPanel({
  notes,
  error,
  canWrite,
  busy,
  onCreate,
  onDelete,
  onPromote,
  endedRuns = [],
  head = null,
  runScope = true,
  onAnswer,
  fresh,
  jobId,
}: {
  notes: AgentNote[] | null;
  error: string | null;
  canWrite: boolean;
  busy: boolean;
  onCreate: (n: NoteInput) => Promise<boolean>;
  onDelete: (n: AgentNote) => void;
  onPromote?: ((n: AgentNote, to: "comment" | "summary") => void) | undefined;
  endedRuns?: string[];
  /** The head the page shows. */
  head?: string | null;
  runScope?: boolean;
  onAnswer?: AnswerNote;
  fresh?: ReadonlySet<string>;
  jobId?: string;
}) {
  return (
    <section className="agent-notes" aria-labelledby="notes-h">
      <h2 id="notes-h">Notes</h2>
      <p className="mute small-text">
        Yours, for the agent: where to look; and the agent's, for you: what it could not check, ideas, questions. Never posted;
        each side may answer under the other's. A note about particular lines is left from the diff: pick the lines, as for a
        comment.
      </p>
      {error !== null && <p className="error">The notes could not be loaded: {error}</p>}
      {notes !== null && notes.length === 0 && <p className="mute">No notes.</p>}
      {notes?.map((n) => (
        <NoteCard
          key={n.id}
          note={n}
          onDelete={canWrite ? onDelete : undefined}
          onPromote={onPromote}
          endedRuns={endedRuns}
          ownHead={n.headSha === head}
          onAnswer={onAnswer}
          fresh={fresh ?? nothingFresh}
          {...(jobId === undefined ? {} : { jobId })}
          runScope={runScope}
        />
      ))}
      {canWrite && (
        <NoteForm anchor={null} busy={busy} onSubmit={onCreate} runScope={runScope} />
      )}
    </section>
  );
}