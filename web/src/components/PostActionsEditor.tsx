import { useState } from "react";
import {
  api,
  ApiError,
  UnauthorizedError,
  type Decision,
  type PostAction,
  type Repo,
} from "../api";
import {
  idFor,
  kindLabel,
  listProblem,
  MAX_ACTIONS,
  whatIsSent,
} from "../postActions";
import { InvalidActions } from "./PostActionsPanel";
import { formOf, putBody } from "../repoSettings";

const triggerLabel: Record<Decision, string> = {
  comment: "a comment",
  approve: "an approval",
  request_changes: "a request for changes",
};

/** An action as the form edits it, before it is checked. */
const blank: PostAction = {
  id: "",
  name: "",
  kind: "addLabel",
  label: "",
  body: "",
  trigger: null,
};

/**
 * A repository's post-review actions: the list, and a form for another. Saved on its own, as a
 * versioned write of the list over the settings as read; the page's other settings are saved first.
 */
export function PostActionsEditor({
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
  const [draft, setDraft] = useState<PostAction>(blank);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  if (!("postActions" in repo))
    return (
      <>
        <h2 id="actions-h">After a review is posted</h2>
        <p className="mute">
          The server does not have post-review actions (API 1.8.0).
        </p>
      </>
    );
  const list = repo.postActions ?? [];
  const invalid = repo.invalidPostActions ?? [];

  const write = (next: PostAction[]) => {
    const p = listProblem(next);
    setProblem(p);
    if (p !== null) return;
    setBusy(true);
    api
      .putRepoSettings(repo.owner, repo.name, {
        ...putBody(repo, formOf(repo)),
        postActions: next,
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

  const add = () => {
    const a: PostAction = {
      id: idFor(
        draft.name,
        list.map((x) => x.id),
      ),
      name: draft.name.trim(),
      kind: draft.kind,
      // A comment is never preselected: each is ticked by hand at approval.
      trigger: draft.kind === "comment" ? null : (draft.trigger ?? null),
      ...(draft.kind === "comment"
        ? { body: draft.body ?? "" }
        : { label: (draft.label ?? "").trim() }),
    };
    write([...list, a]);
  };

  const move = (i: number, by: number) => {
    const next = [...list];
    const [a] = next.splice(i, 1);
    if (a === undefined) return;
    next.splice(i + by, 0, a);
    write(next);
  };

  const disabled = busy || blocked;
  return (
    <section aria-labelledby="actions-h">
      <h2 id="actions-h">After a review is posted</h2>
      <p className="mute small-text">
        What may be done on the pull request once its review is posted: add or
        remove a label, or comment a fixed text. Approving a review is where you
        pick which of them run, each shown as it is sent. A label's trigger
        ticks it for you by the review's decision; a comment is always ticked by
        hand. They run in this order, and one that fails does not stop the rest.
        The deployment's GitHub proxy lets through only the labels and texts it
        lists, exactly: one it does not list is refused there, and the job says
        so.
      </p>
      {blocked && (
        <p className="mute small-text">
          Save or discard the settings above first.
        </p>
      )}
      {invalid.length > 0 && (
        <InvalidActions
          entries={invalid}
          note={
            "They are kept as they are and never offered at approval. A change of the list " +
            "below writes it anew, and leaves them out."
          }
        />
      )}
      {list.length === 0 ? (
        <p className="mute">None.</p>
      ) : (
        <ol className="post-actions">
          {list.map((a, i) => (
            <li key={a.id}>
              <strong>{a.name}</strong>{" "}
              <span className="mute">— {whatIsSent(a)}</span>
              {a.kind === "comment" && (
                <pre className="data sent">{a.body}</pre>
              )}
              {a.trigger != null && (
                <span className="mute small-text">
                  {" "}
                  Picked for {triggerLabel[a.trigger]}.
                </span>
              )}
              <span className="tools">
                <button
                  type="button"
                  className="ghost small"
                  disabled={disabled || i === 0}
                  aria-label={`Move ${a.name} up`}
                  onClick={() => move(i, -1)}
                >
                  Up
                </button>
                <button
                  type="button"
                  className="ghost small danger"
                  disabled={disabled}
                  aria-label={`Remove ${a.name}`}
                  onClick={() => write(list.filter((x) => x.id !== a.id))}
                >
                  Remove
                </button>
              </span>
            </li>
          ))}
        </ol>
      )}
      {list.length < MAX_ACTIONS && (
        <fieldset className="post-action-form" disabled={disabled}>
          <legend>Another action</legend>
          <label>
            Name
            <input
              value={draft.name}
              placeholder="e.g. Add awaiting-author"
              onChange={(e) => setDraft({ ...draft, name: e.target.value })}
            />
          </label>
          <label>
            Does
            <select
              value={draft.kind}
              onChange={(e) =>
                setDraft({
                  ...draft,
                  kind: e.target.value as PostAction["kind"],
                })
              }
            >
              {(Object.keys(kindLabel) as PostAction["kind"][]).map((k) => (
                <option key={k} value={k}>
                  {kindLabel[k]}
                </option>
              ))}
            </select>
          </label>
          {draft.kind === "comment" ? (
            <label>
              Text
              <textarea
                rows={4}
                value={draft.body ?? ""}
                placeholder={"e.g. Thanks!\n\nmaintainer merge"}
                onChange={(e) => setDraft({ ...draft, body: e.target.value })}
              />
            </label>
          ) : (
            <label>
              Label
              <input
                className="data"
                value={draft.label ?? ""}
                placeholder="e.g. awaiting-author"
                onChange={(e) => setDraft({ ...draft, label: e.target.value })}
              />
            </label>
          )}
          {draft.kind !== "comment" && (
            <label>
              Picked for
              <select
                value={draft.trigger ?? ""}
                onChange={(e) =>
                  setDraft({
                    ...draft,
                    trigger:
                      e.target.value === ""
                        ? null
                        : (e.target.value as Decision),
                  })
                }
              >
                <option value="">no decision (picked by hand)</option>
                <option value="approve">an approval</option>
                <option value="request_changes">a request for changes</option>
                <option value="comment">a comment</option>
              </select>
            </label>
          )}
          <div className="actions">
            <button
              type="button"
              onClick={add}
              disabled={disabled || draft.name.trim() === ""}
            >
              Add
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