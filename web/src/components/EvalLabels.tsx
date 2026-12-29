import { useCallback, useEffect, useState, type ReactNode } from "react";
import {
  api,
  type CommentLabel,
  type EvalItem,
  type EvalLabel,
  type EvalSplit,
  type HumanComment,
} from "../api";
import {
  commentLabels,
  labelProblem,
  labelText,
  MAX_REASON,
  sameLabels,
  withLabel,
} from "../eval";
import { useLoad } from "../useLoad";
import { Body } from "./CodeBlock";

/** A comment's label, where it has one that keeps it from counting on its own, and why. */
export function LabelTag({
  label,
  of,
  reason,
}: {
  label: string | undefined;
  of?: number | null | undefined;
  reason?: string | null | undefined;
}) {
  if (label === undefined || label === "valid") return null;
  return (
    <>
      <span className="tag warn">{labelText(label, of ?? null)}</span>
      {reason != null && reason !== "" && <span className="mute small-text"> {reason}</span>}
    </>
  );
}

/** The fields of one comment's label. */
export function LabelFields({
  comment,
  label,
  others,
  onChange,
}: {
  comment: HumanComment;
  label: EvalLabel;
  /** The sample's other comments, that a repeat may name. */
  others: HumanComment[];
  onChange: (l: EvalLabel) => void;
}) {
  const set = (kind: CommentLabel) => {
    const next: EvalLabel = { id: comment.id, label: kind, reason: label.reason };
    if (kind === "repeat" && others[0] !== undefined) next.of = label.of ?? others[0].id;
    onChange(next);
  };
  // Each control says whose it is: there is one of each for every comment of the sample.
  const whose = `the comment on ${comment.path}:${comment.line} (${comment.id})`;
  return (
    <li>
      <span className="data small-text">
        {comment.path}:{comment.line} ({comment.id})
      </span>
      <Body text={comment.body} path={comment.path} className="body small-text" as="div" />
      <div className="actions">
        <label>
          Label{" "}
          <select
            aria-label={`Label of ${whose}`}
            value={label.label}
            onChange={(e) => set(e.target.value as CommentLabel)}
          >
            {commentLabels.map((k) => (
              <option key={k} value={k} disabled={k === "repeat" && others.length === 0}>
                {labelText(k, null)}
              </option>
            ))}
          </select>
        </label>
        {label.label === "repeat" && (
          <label>
            of{" "}
            <select
              aria-label={`What ${whose} repeats`}
              value={label.of}
              onChange={(e) => onChange({ ...label, of: Number(e.target.value) })}
            >
              {others.map((o) => (
                <option key={o.id} value={o.id}>
                  {o.path}:{o.line} ({o.id})
                </option>
              ))}
            </select>
          </label>
        )}
        {label.label !== "valid" && (
          <label>
            Why{" "}
            <input
              aria-label={`Why, of ${whose}`}
              value={label.reason}
              maxLength={MAX_REASON}
              onChange={(e) => onChange({ ...label, reason: e.target.value })}
            />
          </label>
        )}
      </div>
    </li>
  );
}

/** An item's labels, each beside its comment, to be changed and saved together. */
export function LabelEditor({
  owner,
  name,
  item,
  onSave,
  onUnauthorized,
}: {
  owner: string;
  name: string;
  item: EvalItem;
  /** `version` is the item's, as the labels edited were read. */
  onSave: (labels: EvalLabel[], version: number | undefined) => void;
  onUnauthorized: () => void;
}) {
  const fetch = useCallback(
    () => api.calibrationSample(owner, name, item.sampleId),
    [owner, name, item.sampleId],
  );
  const { data, error } = useLoad(fetch, onUnauthorized);
  const stored = item.labels ?? [];
  const [labels, setLabels] = useState<EvalLabel[]>(stored);
  // What the edits were made to. The item may be read again meanwhile, for another change of it:
  // labels that somebody else changed are not silently written over, nor taken for the edits' base.
  const [base, setBase] = useState({ labels: stored, version: item.version });
  const moved = !sameLabels(stored, base.labels);
  const saved = sameLabels(stored, labels);
  useEffect(() => {
    if (saved && moved) setBase({ labels: stored, version: item.version });
  }, [saved, moved, stored, item.version]);
  if (error !== null) return <p className="error">{error}</p>;
  if (data === null) return <p className="mute">Loading…</p>;
  const problem = labelProblem(labels);
  return (
    <>
      <p className="mute small-text">
        Only valid comments count in recall; a repeat counts with the comment it repeats, as one.
        The versions frozen already keep the labels they have.
      </p>
      <ul>
        {data.comments.map((c) => (
          <LabelFields
            key={c.id}
            comment={c}
            label={labels.find((l) => l.id === c.id) ?? { id: c.id, label: "valid", reason: "" }}
            others={data.comments.filter((o) => o.id !== c.id)}
            onChange={(l) => setLabels((ls) => withLabel(ls, l))}
          />
        ))}
      </ul>
      {item.labelsError != null && (
        <p className="error small-text">
          {item.labelsError}. Saving replaces them; until then the item is not frozen.
        </p>
      )}
      {moved && !saved && (
        <p className="warn small-text">
          These labels were changed elsewhere since you began.{" "}
          <button
            type="button"
            className="ghost small"
            onClick={() => {
              setLabels(stored);
              setBase({ labels: stored, version: item.version });
            }}
          >
            Drop my changes and show them
          </button>
        </p>
      )}
      {problem !== null && <p className="warn small-text">{problem}</p>}
      <div className="actions">
        <button
          type="button"
          disabled={problem !== null}
          onClick={() => onSave(labels, moved && !saved ? base.version : item.version)}
        >
          Save labels
        </button>
      </div>
    </>
  );
}

/**
 * A button that puts a sample in the set, and the split it goes to: none is chosen at first, and
 * the button waits for one, so that an item meant to be held out is never `dev` by oversight.
 */
export function SplitButton({
  action,
  what,
  onPick,
}: {
  action: string;
  /** The sample, for the names of the controls. */
  what: string;
  onPick: (split: EvalSplit) => void;
}) {
  const [split, setSplit] = useState<EvalSplit | "">("");
  return (
    <>
      <select
        aria-label={`Split of ${what}`}
        value={split}
        onChange={(e) => setSplit(e.target.value as EvalSplit | "")}
      >
        <option value="">split…</option>
        <option value="dev">dev</option>
        <option value="test">test (held out)</option>
      </select>
      <button
        type="button"
        disabled={split === ""}
        title={split === "" ? "Choose its split first" : undefined}
        aria-label={`${action} ${what}`}
        onClick={() => split !== "" && onPick(split)}
      >
        {action}
      </button>
    </>
  );
}

/** What reading a held-out sample costs. */
export function HeldOutNote({ one = false }: { one?: boolean }) {
  return (
    <p className="notice warn-notice small-text">
      {one ? "This sample is held out" : "These samples are held out"} (the test split). Reading{" "}
      {one ? "it" : "them"} to change the rubric spoils the split: what it then measures is how well
      the rubric was fitted to it. {one ? "The run's figures" : "The figures above"} are free to
      read.
    </p>
  );
}

/** What says a held-out sample comment by comment: shut, behind why it is best left so. */
export function HeldOut({ children }: { children: ReactNode }) {
  return (
    <details className="held-out">
      <summary>The test split, comment by comment</summary>
      <HeldOutNote />
      {children}
    </details>
  );
}