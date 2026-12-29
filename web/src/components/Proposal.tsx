import type { ReactNode } from "react";
import type {
  Category,
  ConcernUse,
  FlagChange,
  PrType,
  RubricProposalDiff,
  TextChange,
} from "../api";
import {
  noteChanges,
  parseRationale,
  rubricUnchanged,
  type Block,
  type Inline,
} from "../proposals";
import { TextDiff } from "./History";
import { CodeBlock } from "./CodeBlock";
import { fenceLanguage } from "../highlight";

/**
 * A rationale: markdown an agent wrote, shown through the small subset `parseRationale` reads.
 * Every piece is a text node, which React escapes: no HTML of it is ever made, and a link is its
 * text with its address beside it, never something to follow.
 */
export function Rationale({ text }: { text: string }) {
  const blocks = parseRationale(text);
  if (blocks.length === 0) return <p className="mute">(empty)</p>;
  return <div className="rationale">{blocks.map((b, i) => block(b, i))}</div>;
}

function block(b: Block, key: number): ReactNode {
  switch (b.kind) {
    case "heading": {
      // Under the page's own headings: a rationale's `#` is the page's fourth level.
      const level = Math.min(6, b.level + 3);
      const H = `h${level}` as "h4" | "h5" | "h6";
      return <H key={key}>{inlines(b.children)}</H>;
    }
    case "paragraph":
      return (
        <p key={key} className="body">
          {inlines(b.children)}
        </p>
      );
    case "quote":
      return (
        <blockquote key={key} className="body">
          {inlines(b.children)}
        </blockquote>
      );
    case "code":
      return (
        <CodeBlock key={key} text={b.text} lang={fenceLanguage(b.info, null)} />
      );
    case "list": {
      const items = b.items.map((it, i) => (
        <li key={i} className="body">
          {inlines(it)}
        </li>
      ));
      return b.ordered ? <ol key={key}>{items}</ol> : <ul key={key}>{items}</ul>;
    }
  }
}

function inlines(xs: Inline[]): ReactNode[] {
  return xs.map((x, i) => {
    switch (x.kind) {
      case "text":
        return x.text;
      case "code":
        return <code key={i}>{x.text}</code>;
      case "strong":
        return <strong key={i}>{inlines(x.children)}</strong>;
      case "em":
        return <em key={i}>{inlines(x.children)}</em>;
      case "link":
        return (
          <span key={i} className="inert-link">
            {inlines(x.children)}
            {x.target !== "" && (
              <>
                {" "}
                <span className="mute data">({x.target})</span>
              </>
            )}
          </span>
        );
    }
  });
}

/** A text before and after, or a note that it did not change. */
function Change({ label, change, code }: { label: string; change: TextChange; code?: boolean }) {
  if (change === null) return null;
  return (
    <div className="change">
      <h5>{label}</h5>
      <TextDiff before={change.before} after={change.after} label={label} code={code ?? false} />
    </div>
  );
}

/**
 * A flag before and after — fan-out, which multiplies what a review costs — or nothing when it did
 * not change.
 */
function FlagChangeView({ label, change }: { label: string; change: FlagChange | undefined }) {
  if (change === null || change === undefined) return null;
  const word = (b: boolean) => (b ? "on" : "off");
  return (
    <div className="change">
      <h5>{label}</h5>
      <p className="body">
        <span className="diff-removed">{word(change.before)}</span> →{" "}
        <span className="diff-added">{word(change.after)}</span>
      </p>
    </div>
  );
}

function Categories({ cs }: { cs: Category[] }) {
  if (cs.length === 0) return <p className="mute small-text">No categories: free text.</p>;
  return (
    <dl className="cats-shown">
      {cs.map((c, j) => (
        <div key={j}>
          <dt className="data">{c.name}</dt>
          <dd className="body">{c.description}</dd>
        </div>
      ))}
    </dl>
  );
}

/** A list before and after, or nothing when it is the same. */
function ListChangeView({
  label,
  change,
}: {
  label: string;
  change: { before: string[]; after: string[] } | null | undefined;
}) {
  if (change === null || change === undefined) return null;
  const list = (xs: string[]) => (xs.length === 0 ? "(none)" : xs.join(", "));
  return (
    <div className="change">
      <h5>{label}</h5>
      <p className="body">
        <span className="diff-removed">{list(change.before)}</span> →{" "}
        <span className="diff-added">{list(change.after)}</span>
      </p>
    </div>
  );
}

/** A concern a type uses, as a list of them shows it. */
function concernLabel(u: ConcernUse): string {
  return u.note === "" ? u.name : `${u.name} (with a note)`;
}

/** What a type adds to the concerns it uses, as the type is shown whole. */
function ConcernNotes({ us }: { us: ConcernUse[] }) {
  const noted = us.filter((u) => u.note !== "");
  if (noted.length === 0) return null;
  return (
    <dl className="cats-shown">
      {noted.map((u, j) => (
        <div key={j}>
          <dt className="data">For {u.name}</dt>
          <dd className="body">{u.note}</dd>
        </div>
      ))}
    </dl>
  );
}

/** Names removed, as chips. */
function Removed({ names }: { names: string[] }) {
  return (
    <ul className="chips removed">
      {names.map((n, i) => (
        <li key={i} className="data">
          <span className="sr-only">Removed: </span>
          {n}
        </li>
      ))}
    </ul>
  );
}

function ShownType({ t, added }: { t: PrType; added: boolean }) {
  return (
    <article className={added ? "shown-type diff-added" : "shown-type"}>
      <h5 className="data">
        {added && <span className="sr-only">Added: </span>}
        {t.name}
      </h5>
      {t.description !== "" && <p className="body">{t.description}</p>}
      <div className="preview body">
        {t.rubric === "" ? <span className="mute">(no rubric of its own)</span> : t.rubric}
      </div>
      <Categories cs={t.categories ?? []} />
      {(t.concerns ?? []).length > 0 && (
        <p className="small-text">
          Concerns: {(t.concerns ?? []).map((u) => u.name).join(", ")}
        </p>
      )}
      <ConcernNotes us={t.concerns ?? []} />
      {(t.references ?? []).length > 0 && (
        <p className="small-text">References: {(t.references ?? []).join(", ")}</p>
      )}
    </article>
  );
}

/**
 * What a proposal changes of the rubric it was written from, or one commit of the rubric of
 * another, as the server worked it out: the default rubric's text, references and fan-out, the
 * types added and removed, and each type changed — its description, its rubric, its fan-out, its
 * categories, its concerns and references — and the concerns and references added, removed and
 * changed. All of it text. `subject` names what changes, for when nothing does.
 */
export function ProposalDiffView({
  diff,
  subject = "The proposal changes",
}: {
  diff: RubricProposalDiff;
  subject?: string;
}) {
  if (rubricUnchanged(diff)) return <p className="mute">{subject} nothing of the rubric.</p>;
  return (
    <div className="proposal-diff">
      {diff.defaultRubric === null ? (
        <p className="mute small-text">The default rubric is unchanged.</p>
      ) : (
        <Change label="Default rubric" change={diff.defaultRubric} />
      )}
      <FlagChangeView label="Fan-out of every review" change={diff.fanout} />
      <FlagChangeView label="Editor of every fan-out" change={diff.edit} />
      {diff.typesAdded.length > 0 && (
        <section aria-labelledby="types-added-h">
          <h4 id="types-added-h">Types added ({diff.typesAdded.length})</h4>
          {diff.typesAdded.map((t, i) => (
            <ShownType key={i} t={t} added />
          ))}
        </section>
      )}
      {diff.typesRemoved.length > 0 && (
        <section aria-labelledby="types-removed-h">
          <h4 id="types-removed-h">Types removed ({diff.typesRemoved.length})</h4>
          <ul className="chips removed">
            {diff.typesRemoved.map((n, i) => (
              <li key={i} className="data">
                <span className="sr-only">Removed: </span>
                {n}
              </li>
            ))}
          </ul>
        </section>
      )}
      {diff.typesChanged.length > 0 && (
        <section aria-labelledby="types-changed-h">
          <h4 id="types-changed-h">Types changed ({diff.typesChanged.length})</h4>
          {diff.typesChanged.map((t, i) => (
            <article key={i} className="shown-type diff-changed">
              <h5 className="data">{t.name}</h5>
              <Change label={`Description of ${t.name}`} change={t.description} />
              <Change label={`Rubric of ${t.name}`} change={t.rubric} />
              <FlagChangeView label={`Fan-out of ${t.name}`} change={t.fanout} />
              <FlagChangeView label={`Editor of ${t.name}`} change={t.edit} />
              {t.categoriesAdded.length > 0 && (
                <div className="change">
                  <h5>Categories added</h5>
                  <Categories cs={t.categoriesAdded} />
                </div>
              )}
              {t.categoriesRemoved.length > 0 && (
                <div className="change">
                  <h5>Categories removed</h5>
                  <ul className="chips removed">
                    {t.categoriesRemoved.map((n, j) => (
                      <li key={j} className="data">
                        <span className="sr-only">Removed: </span>
                        {n}
                      </li>
                    ))}
                  </ul>
                </div>
              )}
              {t.categoriesChanged.map((c, j) => (
                <Change
                  key={`c${j}`}
                  label={`Category ${c.name} of ${t.name}`}
                  change={{ before: c.before, after: c.after }}
                />
              ))}
              <ListChangeView
                label={`Concerns of ${t.name}`}
                change={
                  t.concerns === null || t.concerns === undefined
                    ? null
                    : {
                        before: t.concerns.before.map(concernLabel),
                        after: t.concerns.after.map(concernLabel),
                      }
                }
              />
              {t.concerns !== null &&
                t.concerns !== undefined &&
                noteChanges(t.concerns.before, t.concerns.after).map((c, j) => (
                  <Change
                    key={`n${j}`}
                    label={`What ${t.name} adds to ${c.name}`}
                    change={{ before: c.before, after: c.after }}
                  />
                ))}
              <ListChangeView label={`References of ${t.name}`} change={t.references} />
            </article>
          ))}
        </section>
      )}
      <ListChangeView label="References of the default rubric" change={diff.defaultReferences} />
      {(diff.concernsAdded ?? []).length > 0 && (
        <section aria-labelledby="concerns-added-h">
          <h4 id="concerns-added-h">Concerns added ({(diff.concernsAdded ?? []).length})</h4>
          {(diff.concernsAdded ?? []).map((c, i) => (
            <article key={i} className="shown-type diff-added">
              <h5 className="data">
                <span className="sr-only">Added: </span>
                {c.name}
              </h5>
              {c.description !== "" && <p className="body">{c.description}</p>}
              <div className="preview body">{c.rubric}</div>
            </article>
          ))}
        </section>
      )}
      {(diff.concernsRemoved ?? []).length > 0 && (
        <section aria-labelledby="concerns-removed-h">
          <h4 id="concerns-removed-h">Concerns removed ({(diff.concernsRemoved ?? []).length})</h4>
          <Removed names={diff.concernsRemoved ?? []} />
        </section>
      )}
      {(diff.concernsChanged ?? []).length > 0 && (
        <section aria-labelledby="concerns-changed-h">
          <h4 id="concerns-changed-h">Concerns changed ({(diff.concernsChanged ?? []).length})</h4>
          {(diff.concernsChanged ?? []).map((c, i) => (
            <article key={i} className="shown-type diff-changed">
              <h5 className="data">{c.name}</h5>
              <Change label={`Description of ${c.name}`} change={c.description} />
              <Change label={`Rubric of ${c.name}`} change={c.rubric} />
              <ListChangeView label={`References of ${c.name}`} change={c.references} />
            </article>
          ))}
        </section>
      )}
      {(diff.referencesAdded ?? []).length > 0 && (
        <section aria-labelledby="references-added-h">
          <h4 id="references-added-h">References added ({(diff.referencesAdded ?? []).length})</h4>
          {(diff.referencesAdded ?? []).map((x, i) => (
            <details key={i} className="shown-type diff-added">
              <summary className="data">
                <span className="sr-only">Added: </span>
                {x.name}
              </summary>
              <div className="preview body">{x.text}</div>
            </details>
          ))}
        </section>
      )}
      {(diff.referencesRemoved ?? []).length > 0 && (
        <section aria-labelledby="references-removed-h">
          <h4 id="references-removed-h">
            References removed ({(diff.referencesRemoved ?? []).length})
          </h4>
          <Removed names={diff.referencesRemoved ?? []} />
        </section>
      )}
      {(diff.referencesChanged ?? []).length > 0 && (
        <section aria-labelledby="references-changed-h">
          <h4 id="references-changed-h">
            References changed ({(diff.referencesChanged ?? []).length})
          </h4>
          {(diff.referencesChanged ?? []).map((x, i) => (
            <article key={i} className="shown-type diff-changed">
              <h5 className="data">{x.name}</h5>
              <Change label={`Description of ${x.name}`} change={x.description} />
              <Change label={`Text of ${x.name}`} change={x.text} />
            </article>
          ))}
        </section>
      )}
    </div>
  );
}

/**
 * A proposal's document in full, for when there is no diff to show: the default rubric and each
 * type, all of it text.
 */
export function ProposedDocumentView({
  doc,
}: {
  doc: { defaultRubric: string; prTypes: PrType[] };
}) {
  return (
    <div className="proposal-diff">
      <div className="change">
        <h5>Default rubric</h5>
        <div className="preview body">
          {doc.defaultRubric === "" ? <span className="mute">(none)</span> : doc.defaultRubric}
        </div>
      </div>
      <section aria-labelledby="types-shown-h">
        <h4 id="types-shown-h">Types ({doc.prTypes.length})</h4>
        {doc.prTypes.length === 0 && <p className="mute small-text">None.</p>}
        {doc.prTypes.map((t, i) => (
          <ShownType key={i} t={t} added={false} />
        ))}
      </section>
    </div>
  );
}

/** The style notes a proposal proposes, against those at its base. */
export function StyleNotesDiff({ change }: { change: TextChange }) {
  if (change === null)
    return (
      <p className="mute small-text">
        The proposal's style notes say what the notes at its base said.
      </p>
    );
  return <TextDiff before={change.before} after={change.after} label="Style notes" />;
}