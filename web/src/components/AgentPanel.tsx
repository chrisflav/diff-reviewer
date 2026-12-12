import { useState } from "react";
import { Link } from "react-router-dom";
import {
  anchorLabel,
  liveRun,
  MAX_NOTE_CHARS,
  noteFate,
  noteProblem,
  runBlocker,
  runStateLabel,
} from "../agentRuns";
import type { AgentNote, Job, NoteAnchorInput, NoteInput, NoteScope } from "../api";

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
              </span>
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
          {live !== null ? "The agent is at work…" : ran ? "Run the agent again" : "Run the agent"}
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
}: {
  anchor: NoteAnchorInput | null;
  busy: boolean;
  onSubmit: (n: NoteInput) => Promise<boolean>;
  onCancel?: () => void;
  submitLabel?: string;
}) {
  const [body, setBody] = useState("");
  const [scope, setScope] = useState<NoteScope>("run");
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
        <label className="check">
          <input
            type="radio"
            checked={scope === "run"}
            onChange={() => setScope("run")}
          />
          the next run
        </label>
        <label className="check">
          <input
            type="radio"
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

/** One note to the agent, as text; never posted. */
export function NoteCard({
  note,
  onDelete,
  showAnchor = true,
}: {
  note: AgentNote;
  onDelete?: ((n: AgentNote) => void) | undefined;
  showAnchor?: boolean;
}) {
  const where = anchorLabel(note);
  const gone = note.deletedAt !== null;
  // A note given to a run is part of that run's history; the server refuses its deletion.
  const deletable = !gone && onDelete !== undefined && (note.scope !== "run" || note.runJob === null);
  return (
    <article className={`agent-note${gone ? " gone" : ""}`} aria-label="Note to the agent">
      <header>
        <span className="tag note-tag">note to the agent</span>
        {showAnchor && where !== null && <span className="where data">{where}</span>}
        {note.anchor?.outdated === true && (
          <span className="tag warn" title="Its lines changed since; the note is not moved.">
            outdated
          </span>
        )}
        <span className="mute small-text">{noteFate(note)}</span>
        {deletable && (
          <span className="tools">
            <button type="button" className="ghost small danger" onClick={() => onDelete(note)}>
              Delete
            </button>
          </span>
        )}
      </header>
      <p className="body">{note.body}</p>
      {showAnchor && note.anchor !== null && note.anchor.code !== "" && (
        <pre className="data note-code">{note.anchor.code}</pre>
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
}: {
  notes: AgentNote[] | null;
  error: string | null;
  canWrite: boolean;
  busy: boolean;
  onCreate: (n: NoteInput) => Promise<boolean>;
  onDelete: (n: AgentNote) => void;
}) {
  return (
    <section className="agent-notes" aria-labelledby="notes-h">
      <h2 id="notes-h">Notes to the agent</h2>
      <p className="mute small-text">
        Where to look, for the agent: never posted. A note about particular lines is left from the
        diff: pick the lines, as for a comment.
      </p>
      {error !== null && <p className="error">The notes could not be loaded: {error}</p>}
      {notes !== null && notes.length === 0 && <p className="mute">No notes.</p>}
      {notes?.map((n) => (
        <NoteCard key={n.id} note={n} onDelete={canWrite ? onDelete : undefined} />
      ))}
      {canWrite && <NoteForm anchor={null} busy={busy} onSubmit={onCreate} />}
    </section>
  );
}