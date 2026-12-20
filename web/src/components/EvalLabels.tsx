import { useCallback, useState, type ReactNode } from "react";
import {
  api,
  type CommentLabel,
  type EvalItem,
  type EvalLabel,
  type EvalSplit,
  type HumanComment,
} from "../api";
import { commentLabels, labelProblem, labelText, MAX_REASON, withLabel } from "../eval";
import { useLoad } from "../useLoad";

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
  return (
    <li>
      <span className="data small-text">
        {comment.path}:{comment.line} ({comment.id})
      </span>
      <div className="body small-text">{comment.body}</div>
      <div className="actions">
        <label>
          Label{" "}
          <select value={label.label} onChange={(e) => set(e.target.value as CommentLabel)}>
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
  onSave: (labels: EvalLabel[]) => void;
  onUnauthorized: () => void;
}) {
  const fetch = useCallback(
    () => api.calibrationSample(owner, name, item.sampleId),
    [owner, name, item.sampleId],
  );
  const { data, error } = useLoad(fetch, onUnauthorized);
  const [labels, setLabels] = useState<EvalLabel[]>(item.labels ?? []);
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
      {problem !== null && <p className="warn small-text">{problem}</p>}
      <div className="actions">
        <button type="button" disabled={problem !== null} onClick={() => onSave(labels)}>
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

/** What says a held-out sample comment by comment: shut, behind why it is best left so. */
export function HeldOut({ children }: { children: ReactNode }) {
  return (
    <details className="held-out">
      <summary>The test split, comment by comment</summary>
      <p className="notice warn-notice small-text">
        These samples are held out. Reading them to change the rubric spoils the split: what it then
        measures is how well the rubric was fitted to it. The figures above are free to read.
      </p>
      {children}
    </details>
  );
}