import { useRef } from "react";
import type { Edited, EditedComment, InlineComment, SubRun } from "../api";
import { rangeLabel } from "../review";
import { CategoryTag, SeverityBadge } from "./Severity";
import { Body } from "./CodeBlock";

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

/** A comment that should, or must, be fixed: leaving it out is worth a look. */
const weighty = (e: EditedComment) =>
  e.comment.severity === "major" || e.comment.severity === "blocker";

/** The first words of a comment, to tell its button from the next one's. */
function firstWords(c: InlineComment): string {
  const text = (c.body.trim() === "" ? (c.suggestion ?? "") : c.body).trim().split("\n")[0] ?? "";
  return text.length > 60 ? `${text.slice(0, 60)}…` : text;
}

/** What was left out, counted by what became of it: `3 dropped, 2 merged by the editor`. */
export function leftOutText(es: EditedComment[]): string {
  const n = (action: EditedComment["action"]) => es.filter((e) => e.action === action).length;
  const by = [
    ...(n("drop") > 0 ? [`${n("drop")} dropped`] : []),
    ...(n("merge") > 0 ? [`${n("merge")} merged into others`] : []),
  ];
  return [
    ...(by.length > 0 ? [`${by.join(" and ")} by the editor`] : []),
    ...(n("cut") > 0 ? [`${n("cut")} cut by the platform`] : []),
  ].join(", ");
}

/**
 * The comments the editor of a fan-out, or the platform, left out of the review, each with why, and a way to put it
 * back: an edit of the review as any other, saved with the rest. A comment goes back whole, by its
 * id, by which the server knows its suggestion's check; one of an agent `run` on a person's draft
 * goes back as a merge of the run brings its comments, named by `fromRun`. A major or a blocker is
 * shown openly, the rest closed until opened. All of it is text an agent wrote.
 */
export function EditedComments({
  edited,
  run,
  comments,
  editable,
  atCap,
  onRestore,
}: {
  edited: Edited;
  /** The agent run whose editor it was, when the review is the draft the run was merged into. */
  run?: string;
  /** The review's comments as the page has them, edits included. */
  comments: InlineComment[];
  editable: boolean;
  /** The review has as many comments as it may. */
  atCap: boolean;
  onRestore: (c: InlineComment) => void;
}) {
  const box = useRef<HTMLElement>(null);
  const left: EditedComment[] = [...edited.dropped, ...edited.merged, ...(edited.cut ?? [])];
  const inReview = (id: string | undefined) =>
    id === undefined
      ? undefined
      : comments.find((c) => (run === undefined ? c.id === id : c.fromRun === `${run}/${id}`));
  const restore = (c: InlineComment) => {
    // The button goes with the click: focus moves to the next one, or to the section.
    const all = [...(box.current?.querySelectorAll<HTMLElement>("button, summary") ?? [])];
    const at = all.indexOf(document.activeElement as HTMLElement);
    const next = all.slice(at + 1).find((b) => b.tagName === "BUTTON") ?? box.current;
    if (run === undefined) onRestore(c);
    else {
      const { id, ...rest } = c;
      onRestore({ ...rest, fromRun: `${run}/${id}` });
    }
    requestAnimationFrame(() => next?.focus());
  };
  const list = (es: EditedComment[]) => (
    <ol className="overview">
      {es.map((e, i) => {
        const c = e.comment;
        const into = inReview(e.into);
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
                  onClick={() => restore(c)}
                  aria-label={`Restore the comment on ${where(c)}: ${firstWords(c)}`}
                >
                  Restore
                </button>
              )
            )}
            <div className="left-out">
              {c.body !== "" && <Body text={c.body} path={c.file} />}
              {c.suggestion !== undefined && (
                <pre className="data">
                  {c.suggestion === "" ? "(deletes the lines)" : c.suggestion}
                </pre>
              )}
              <p className="mute small-text">
                {e.action === "merge"
                  ? `Merged into ${into === undefined ? "another comment" : `the comment on ${where(into)}`}: `
                  : e.action === "drop" && "Dropped: "}
                <span className="body">{e.reason}</span>
              </p>
            </div>
          </li>
        );
      })}
    </ol>
  );
  const open = left.filter(weighty);
  const shut = left.filter((e) => !weighty(e));
  if (edited.error === null && left.length === 0) return null;
  return (
    <section
      ref={box}
      tabIndex={-1}
      className="edited"
      aria-label={
        run === undefined
          ? "What the editor left out"
          : `What the editor of agent run ${run} left out`
      }
    >
      {edited.error !== null && (
        <p className="notice warn-notice">
          {run === undefined
            ? "Unedited: the editor did not finish"
            : `The review of agent run ${run} is unedited: its editor did not finish`}
          , so it is the sub-runs' reviews, merged.{" "}
          <span className="body">{edited.error}</span>
        </p>
      )}
      {open.length > 0 && (
        <div className="notice warn-notice">
          <p>
            Left out of {run === undefined ? "this review" : `agent run ${run}'s review`}, and
            marked major or blocker: {leftOutText(open)}.
          </p>
          {list(open)}
        </div>
      )}
      {shut.length > 0 && (
        <details className="comment-list">
          <summary>
            {run !== undefined && `Agent run ${run}: `}
            {leftOutText(shut)}
          </summary>
          {list(shut)}
        </details>
      )}
    </section>
  );
}