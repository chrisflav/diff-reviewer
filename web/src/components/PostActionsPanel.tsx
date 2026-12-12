import { useState } from "react";
import type { Decision, PostAction, PostActionRun } from "../api";
import { githubLink } from "../api";
import { canRetry, preselected, runLabel, whatIsSent } from "../postActions";

/**
 * The approval of a review, with the repository's post-review actions to pick: a label's
 * preselected by the review's decision, a comment never, and shown as it is sent — the label, or the whole text. Nothing runs
 * that is not picked here.
 */
export function ApprovePanel({
  actions,
  decision,
  busy,
  onApprove,
  onCancel,
}: {
  actions: PostAction[];
  decision: Decision;
  busy: boolean;
  onApprove: (picked: PostAction[]) => void;
  onCancel: () => void;
}) {
  const [picked, setPicked] = useState<string[]>(() =>
    preselected(actions, decision),
  );
  const toggle = (id: string, on: boolean) =>
    setPicked((p) => (on ? [...p, id] : p.filter((x) => x !== id)));
  return (
    <section className="notice approve-panel" aria-labelledby="approve-h">
      <p id="approve-h">
        <strong>Approve the review.</strong> Once it is posted, these run on the
        pull request, in this order, under your name:
      </p>
      <ul className="plain">
        {actions.map((a) => (
          <li key={a.id}>
            <label className="check">
              <input
                type="checkbox"
                checked={picked.includes(a.id)}
                onChange={(e) => toggle(a.id, e.target.checked)}
              />
              <span>
                <strong>{a.name}</strong>{" "}
                <span className="mute">— {whatIsSent(a)}</span>
              </span>
            </label>
            {a.kind === "comment" && <pre className="data sent">{a.body}</pre>}
          </li>
        ))}
      </ul>
      <div className="actions">
        <button
          type="button"
          disabled={busy}
          onClick={() =>
            onApprove(actions.filter((a) => picked.includes(a.id)))
          }
        >
          Approve
          {picked.length > 0 &&
            `, with ${picked.length === 1 ? "one action" : `${picked.length} actions`}`}
        </button>
        <button type="button" className="ghost" onClick={onCancel}>
          Cancel
        </button>
      </div>
    </section>
  );
}

/** What became of a job's post-review actions, and the retry of those not done. */
export function ActionResults({
  runs,
  status,
  busy,
  onRetry,
}: {
  runs: PostActionRun[];
  status: string;
  busy: boolean;
  onRetry: () => void;
}) {
  if (runs.length === 0) return null;
  return (
    <section aria-labelledby="post-actions-h">
      <h2 id="post-actions-h">After the post</h2>
      <ol className="post-actions">
        {runs.map((r) => {
          const link = githubLink(r.url);
          return (
            <li key={r.id}>
              <strong>{r.name}</strong>{" "}
              <span className="mute">— {whatIsSent(r)}</span>
              {r.kind === "comment" && (
                <pre className="data sent">{r.body}</pre>
              )}
              <span
                className={`status s-${r.state === "done" ? "posted" : r.state}`}
              >
                {" "}
                {runLabel(r)}
              </span>
              {link !== null && (
                <>
                  {" · "}
                  <a href={link} target="_blank" rel="noopener noreferrer">
                    on GitHub
                  </a>
                </>
              )}
              {r.error !== null && (
                <p className="error small-text">
                  <span className="body">{r.error}</span>
                </p>
              )}
            </li>
          );
        })}
      </ol>
      {canRetry(status, runs) && (
        <div className="actions">
          <button type="button" onClick={onRetry} disabled={busy}>
            Run what is not done
          </button>
          <span className="mute small-text">
            What is done is never run again; what may have reached GitHub is
            looked for first.
          </span>
        </div>
      )}
    </section>
  );
}