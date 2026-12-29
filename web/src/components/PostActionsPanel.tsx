import { useState } from "react";
import type { InvalidPostAction, PostAction, PostActionRun, Preset } from "../api";
import { githubLink } from "../api";
import {
  canRetry,
  presetApplied,
  presetSummary,
  refusedOf,
  runLabel,
  whatIsSent,
  withPreset,
} from "../postActions";

/**
 * What the review does on its pull request once it is posted, part of the review: its actions,
 * each shown as it is sent and removable, and the repository's presets, one click each to add.
 * Every change is saved at once (`onChange`). A preset or action the GitHub proxy would refuse is
 * marked, and cannot be added.
 */
export function ReviewActions({
  actions,
  presets,
  editable,
  status,
  onChange,
}: {
  actions: PostAction[];
  presets: Preset[];
  editable: boolean;
  /** "Saving…", "Saved", or what went wrong; null before any change. */
  status: { text: string; error: boolean } | null;
  onChange: (next: PostAction[]) => void;
}) {
  const [removed, setRemoved] = useState<{ at: number; action: PostAction } | null>(null);
  if (actions.length === 0 && (presets.length === 0 || !editable)) return null;
  return (
    <section className="review-actions" aria-labelledby="review-actions-h">
      <h3 id="review-actions-h">
        After posting{" "}
        {status !== null && (
          <span className={status.error ? "save-state error" : "save-state"} role="status">
            {status.text}
          </span>
        )}
      </h3>
      {actions.length === 0 ? (
        <p className="mute small-text">Nothing: the review alone is posted.</p>
      ) : (
        <ol className="post-actions">
          {actions.map((a, i) => {
            const refused = refusedOf(a, presets);
            return (
              <li key={`${a.kind}:${a.label ?? ""}:${a.body ?? ""}`}>
                <strong>{a.name}</strong> <span className="mute">— {whatIsSent(a)}</span>
                {a.kind === "comment" && <pre className="data sent">{a.body}</pre>}
                {refused.map((w) => (
                  <p key={w} className="warn small-text">
                    Not allowed yet: {w}
                  </p>
                ))}
                {editable && (
                  <span className="tools">
                    <button
                      type="button"
                      className="ghost small danger"
                      aria-label={`Remove ${a.name}`}
                      onClick={() => {
                        setRemoved({ at: i, action: a });
                        onChange(actions.filter((_, j) => j !== i));
                      }}
                    >
                      Remove
                    </button>
                  </span>
                )}
              </li>
            );
          })}
        </ol>
      )}
      {removed !== null && editable && (
        <p className="mute small-text" role="status">
          Removed “{removed.action.name}”.{" "}
          <button
            type="button"
            className="link"
            onClick={() => {
              const next = [...actions];
              next.splice(Math.min(removed.at, next.length), 0, removed.action);
              setRemoved(null);
              onChange(next);
            }}
          >
            Undo
          </button>
        </p>
      )}
      {editable && presets.length > 0 && (
        <div className="preset-row" role="group" aria-label="Triage presets">
          <span className="mute small-text">Add:</span>
          {presets.map((p) => {
            const refused = (p.notAllowed ?? []).length > 0;
            const applied = presetApplied(actions, p);
            return (
              <button
                key={p.id}
                type="button"
                className={refused ? "chip ghost refused" : "chip ghost"}
                disabled={applied || refused}
                title={
                  refused
                    ? `Not allowed by the GitHub proxy yet: ${(p.notAllowed ?? []).join("; ")}`
                    : `${presetSummary(p)}${p.message === "" ? "" : `: ${p.message}`}`
                }
                onClick={() => {
                  setRemoved(null);
                  onChange(withPreset(actions, p));
                }}
              >
                {p.name}
                {applied ? " ✓" : ""}
                {refused && <span className="small-text"> · not allowed yet</span>}
              </button>
            );
          })}
        </div>
      )}
    </section>
  );
}

/** Stored post-review actions the server does not read, as stored, with why. */
export function InvalidActions({
  entries,
  note,
}: {
  entries: InvalidPostAction[];
  note: string;
}) {
  return (
    <div className="invalid-actions">
      <p className="error small-text">
        {entries.length === 1
          ? "One stored action does not read as one."
          : `${entries.length} stored actions do not read as ones.`}{" "}
        {note}
      </p>
      <ul>
        {entries.map((x) => (
          <li key={x.index}>
            <span className="mute small-text">
              Number {x.index + 1}: {x.why}
            </span>
            <pre className="data sent">{JSON.stringify(x.raw)}</pre>
          </li>
        ))}
      </ul>
    </div>
  );
}

/** What became of a job's post-review actions, and the retry of those not done. */
export function ActionResults({
  runs,
  invalid = [],
  status,
  busy,
  onRetry,
}: {
  runs: PostActionRun[];
  /** Picked actions the server does not read: never run. */
  invalid?: InvalidPostAction[];
  status: string;
  busy: boolean;
  onRetry: () => void;
}) {
  // Before the post the review's actions are shown with it (`ReviewActions`).
  if (status !== "posted" && invalid.length === 0) return null;
  if (runs.length === 0 && invalid.length === 0) return null;
  return (
    <section aria-labelledby="post-actions-h">
      <h2 id="post-actions-h">After the post</h2>
      {invalid.length > 0 && (
        <InvalidActions entries={invalid} note="They are kept as they are and never run." />
      )}
      <ol className="post-actions">
        {runs.map((r) => {
          const link = githubLink(r.url);
          return (
            <li key={`${r.kind}:${r.label ?? ""}:${r.body ?? ""}`}>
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