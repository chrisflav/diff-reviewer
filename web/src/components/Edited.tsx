import type { Edited, EditedComment, InlineComment, SubRun } from "../api";
import { rangeLabel } from "../review";
import { CategoryTag, SeverityBadge } from "./Severity";

/** What a sub-run is, in words: the editor, the general review, or its category's. */
function subRunName(s: SubRun): string {
  if (s.category !== null) return s.category;
  return s.key === "editor" ? "editor" : "general";
}

/** How a sub-run stands: an editor waits for the others, or had nothing to edit. */
function subRunState(s: SubRun): string {
  if (s.status === "waiting") return "waiting for the others";
  if (s.status === "skipped") return "nothing to edit";
  const n = s.comments;
  if (n === null) return s.status;
  const kept = s.key === "editor" && s.category === null ? " kept" : "";
  return `${s.status}, ${n} ${n === 1 ? "comment" : "comments"}${kept}`;
}

/** The sub-runs of a fan-out review, for the job's `dl.facts`; nothing for one run. */
export function SubRunsFact({ subRuns }: { subRuns: SubRun[] }) {
  if (subRuns.length === 0) return null;
  return (
    <>
      <dt>Sub-runs</dt>
      <dd>
        <ul className="plain">
          {subRuns.map((s) => (
            <li key={s.key}>
              <span className="data">{subRunName(s)}</span>{" "}
              <span className="mute small-text">{subRunState(s)}</span>
              {s.error !== null && (
                <>
                  {" "}
                  <span className="body small-text">{s.error}</span>
                </>
              )}
            </li>
          ))}
        </ul>
      </dd>
    </>
  );
}

const where = (c: InlineComment) => `${c.file}, ${rangeLabel(c)}`;

/**
 * The comments the editor of a fan-out left out of the draft, each with why, and a way to put it
 * back: an edit of the review as any other, saved with the rest. A comment goes back whole, its id
 * included, by which the server knows its suggestion's check. Closed until opened; all of it is
 * text an agent wrote.
 */
export function EditedComments({
  edited,
  comments,
  editable,
  atCap,
  onRestore,
}: {
  edited: Edited;
  /** The review's comments as the page has them, edits included. */
  comments: InlineComment[];
  editable: boolean;
  /** The review has as many comments as it may. */
  atCap: boolean;
  onRestore: (c: InlineComment) => void;
}) {
  const left: EditedComment[] = [...edited.dropped, ...edited.merged];
  const inReview = (id: unknown) => comments.find((c) => c.id !== undefined && c.id === id);
  return (
    <>
      {edited.error !== null && (
        <p className="notice warn-notice">
          The editor failed, so this is the sub-runs' reviews merged, unedited:{" "}
          <span className="body">{edited.error}</span>
        </p>
      )}
      {left.length > 0 && (
        <details className="comment-list">
          <summary>Dropped by the editor ({left.length})</summary>
          <ol className="overview">
            {left.map((e, i) => {
              const c = e.comment;
              const into = e.into === undefined ? undefined : inReview(e.into);
              return (
                <li key={c.id ?? i}>
                  <span className="labels">
                    <SeverityBadge severity={c.severity} />
                    <CategoryTag category={c.category} />
                  </span>
                  <span className="data">{where(c)}</span>
                  {inReview(c.id) !== undefined ? (
                    <span className="mute small-text">in the review again</span>
                  ) : (
                    editable && (
                      <button
                        type="button"
                        className="ghost small"
                        disabled={atCap}
                        onClick={() => onRestore(c)}
                        aria-label={`Restore the comment on ${where(c)}`}
                      >
                        Restore
                      </button>
                    )
                  )}
                  <div className="left-out">
                    {c.body !== "" && <p className="body">{c.body}</p>}
                    {c.suggestion !== undefined && (
                      <pre className="data">
                        {c.suggestion === "" ? "(deletes the lines)" : c.suggestion}
                      </pre>
                    )}
                    <p className="mute small-text">
                      {e.action === "merge"
                        ? `Merged into ${into === undefined ? "another comment" : `the comment on ${where(into)}`}: `
                        : "Dropped: "}
                      <span className="body">{e.reason}</span>
                    </p>
                  </div>
                </li>
              );
            })}
          </ol>
        </details>
      )}
    </>
  );
}