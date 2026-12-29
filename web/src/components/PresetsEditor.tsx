import { useState } from "react";
import { api, ApiError, UnauthorizedError, type PresetInput, type Repo } from "../api";
import {
  idFor,
  labelsOf,
  MAX_PRESETS,
  presetProblem,
  presetsProblem,
  presetSummary,
} from "../postActions";
import { InvalidActions } from "./PostActionsPanel";
import { formOf, putBody } from "../repoSettings";

/** A preset as the form edits it: its labels as typed. */
interface Draft {
  name: string;
  message: string;
  addLabels: string;
  removeLabels: string;
  close: boolean;
}

const blank: Draft = { name: "", message: "", addLabels: "", removeLabels: "", close: false };

/** The preset `d` makes, under id `id`. */
function presetOf(d: Draft, id: string): PresetInput {
  return {
    id,
    name: d.name.trim(),
    message: d.message.trim() === "" ? "" : d.message,
    addLabels: labelsOf(d.addLabels),
    removeLabels: labelsOf(d.removeLabels),
    close: d.close,
  };
}

/**
 * A repository's triage presets: the list, and a form for another. Each change is written at once,
 * as a versioned write of the list over the settings as read; the page's other settings are saved
 * first. A preset the GitHub proxy would refuse is shown with why.
 */
export function PresetsEditor({
  repo,
  blocked,
  onSaved,
  onUnauthorized,
}: {
  repo: Repo;
  /** The page's other settings hold unsaved edits. */
  blocked: boolean;
  onSaved: (r: Repo) => void;
  onUnauthorized: () => void;
}) {
  const [draft, setDraft] = useState<Draft>(blank);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  if (!("presets" in repo))
    return (
      <>
        <h2 id="actions-h">Triage presets</h2>
        <p className="mute">The server does not have triage presets (API 1.33.0).</p>
      </>
    );
  const list = repo.presets ?? [];
  const invalid = repo.invalidPresets ?? [];

  const write = (next: PresetInput[]) => {
    const p = presetsProblem(next);
    setProblem(p);
    if (p !== null) return;
    setBusy(true);
    api
      .putRepoSettings(repo.owner, repo.name, {
        ...putBody(repo, formOf(repo)),
        presets: next.map(({ id, name, message, addLabels, removeLabels, close }) => ({
          id,
          name,
          message,
          addLabels,
          removeLabels,
          close,
        })),
        version: repo.version,
      })
      .then((r) => {
        onSaved(r);
        setDraft(blank);
      })
      .catch((e: unknown) => {
        if (e instanceof UnauthorizedError) return onUnauthorized();
        setProblem(
          e instanceof ApiError && e.status === 409
            ? `The settings changed since this page read them: reload it. (${e.message})`
            : e instanceof Error
              ? e.message
              : String(e),
        );
      })
      .finally(() => setBusy(false));
  };

  const candidate = presetOf(
    draft,
    idFor(
      draft.name,
      list.map((x) => x.id),
    ),
  );
  const draftProblem = draft.name.trim() === "" ? null : presetProblem(candidate);

  const move = (i: number, by: number) => {
    const next = [...list];
    const [a] = next.splice(i, 1);
    if (a === undefined) return;
    next.splice(i + by, 0, a);
    write(next);
  };

  const disabled = busy || blocked;
  const refused = list.filter((p) => (p.notAllowed ?? []).length > 0).length;
  return (
    <section aria-labelledby="actions-h">
      <h2 id="actions-h">Triage presets</h2>
      <p className="mute small-text">
        What a review may do on its pull request once it is posted: a comment of a fixed text,
        labels to add or remove, and closing it. On the review page one click adds a preset's
        actions to the review, and the agent may propose them; they are posted with the review, in
        the order comment, labels, close. The deployment's GitHub proxy lets through only the labels
        and texts it lists, exactly, per repository:{" "}
        {repo.postAllowlist === true ? (
          <>
            a preset it would refuse is marked here, cannot be added to a review, and a review
            holding one is not posted.
          </>
        ) : (
          <>
            this server is not told that list (<code>DIFF_REVIEWER_POST_ALLOWLIST_FILE</code>), so
            it takes the repository's post-review actions of before for it, which the proxy was set
            up for: a preset doing anything else is marked here and cannot be added to a review.
          </>
        )}
      </p>
      {refused > 0 && (
        <p className="warn small-text" role="status">
          {refused === 1 ? "One preset is" : `${refused} presets are`} not allowed by the GitHub
          proxy yet: add {refused === 1 ? "its" : "their"} texts and labels to the proxy's list
          (castor.diffReviewer.postActions) first.
        </p>
      )}
      {blocked && <p className="mute small-text">Save or discard the settings above first.</p>}
      {invalid.length > 0 && (
        <InvalidActions
          entries={invalid}
          note={
            "They are kept as they are and never offered. A change of the list below writes it " +
            "anew, and leaves them out."
          }
        />
      )}
      {list.length === 0 ? (
        <p className="mute">None.</p>
      ) : (
        <ol className="post-actions presets">
          {list.map((p, i) => (
            <li key={p.id}>
              <strong>{p.name}</strong> <span className="mute">— {presetSummary(p)}</span>
              {p.message !== "" && <pre className="data sent">{p.message}</pre>}
              {(p.notAllowed ?? []).length > 0 && (
                <ul className="warn small-text not-allowed">
                  {(p.notAllowed ?? []).map((w) => (
                    <li key={w}>Not allowed yet: {w}</li>
                  ))}
                </ul>
              )}
              <span className="tools">
                <button
                  type="button"
                  className="ghost small"
                  disabled={disabled || i === 0}
                  aria-label={`Move ${p.name} up`}
                  onClick={() => move(i, -1)}
                >
                  Up
                </button>
                <button
                  type="button"
                  className="ghost small danger"
                  disabled={disabled}
                  aria-label={`Remove ${p.name}`}
                  onClick={() => write(list.filter((x) => x.id !== p.id))}
                >
                  Remove
                </button>
              </span>
            </li>
          ))}
        </ol>
      )}
      {list.length < MAX_PRESETS && (
        <fieldset className="post-action-form" disabled={disabled}>
          <legend>Another preset</legend>
          <label>
            Name
            <input
              value={draft.name}
              placeholder="e.g. Please split this PR"
              onChange={(e) => setDraft({ ...draft, name: e.target.value })}
            />
          </label>
          <label>
            Message
            <textarea
              rows={4}
              value={draft.message}
              placeholder={"e.g. Thanks!\nmaintainer merge"}
              onChange={(e) => setDraft({ ...draft, message: e.target.value })}
            />
          </label>
          <label>
            Labels to add
            <input
              className="data"
              value={draft.addLabels}
              placeholder="e.g. awaiting-author"
              onChange={(e) => setDraft({ ...draft, addLabels: e.target.value })}
            />
          </label>
          <label>
            Labels to remove
            <input
              className="data"
              value={draft.removeLabels}
              onChange={(e) => setDraft({ ...draft, removeLabels: e.target.value })}
            />
          </label>
          <label className="check">
            <input
              type="checkbox"
              checked={draft.close}
              onChange={(e) => setDraft({ ...draft, close: e.target.checked })}
            />
            Close the pull request
          </label>
          {draftProblem !== null && <p className="error small-text">{draftProblem}</p>}
          <div className="actions">
            <button
              type="button"
              onClick={() => write([...list, candidate])}
              disabled={disabled || draft.name.trim() === "" || draftProblem !== null}
            >
              Add the preset
            </button>
          </div>
        </fieldset>
      )}
      {problem !== null && (
        <p className="error small-text" role="alert">
          {problem}
        </p>
      )}
    </section>
  );
}