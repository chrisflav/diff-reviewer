import { useCallback, useState } from "react";
import { Link } from "react-router-dom";
import {
  api,
  ApiError,
  UnauthorizedError,
  type DiscoveryRule,
  type RulePreview,
  type RuleRun,
} from "../api";
import {
  blankRule,
  formOfRule,
  MAX_RULES,
  poolText,
  readyTargetOf,
  ruleSummary,
  ruleWrite,
  type RuleForm,
} from "../rules";
import { useLoad } from "../useLoad";

/**
 * A repository's discovery rules (API 1.15.0): the list, a form to add or change one, a preview
 * of what one matches and a button to run it now. Each is saved on its own, apart from the page's
 * other settings.
 */
export function RulesEditor({
  owner,
  name,
  onUnauthorized,
}: {
  owner: string;
  name: string;
  onUnauthorized: () => void;
}) {
  const fetchRules = useCallback(() => api.rules(owner, name), [owner, name]);
  const { data, error, reload } = useLoad(fetchRules, onUnauthorized);
  // The rule the form edits: its id, "" for a new one, null when closed.
  const [editing, setEditing] = useState<string | null>(null);
  const [form, setForm] = useState<RuleForm>(blankRule);
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [preview, setPreview] = useState<{ id: string; p: RulePreview } | null>(null);
  const [ran, setRan] = useState<{ id: string; r: RuleRun } | null>(null);
  // The ready target as typed; null until it is edited.
  const [target, setTarget] = useState<string | null>(null);

  const fail = (e: unknown) => {
    if (e instanceof UnauthorizedError) return onUnauthorized();
    setProblem(
      e instanceof ApiError && e.status === 409 && editing !== null
        ? `${e.message} (reload to see the rule as it is now)`
        : e instanceof Error
          ? e.message
          : String(e),
    );
  };
  const act = (p: Promise<unknown>) => {
    setBusy(true);
    setProblem(null);
    p.catch(fail).finally(() => setBusy(false));
  };

  if (error !== null && data === null)
    return (
      <section aria-labelledby="rules-h">
        <h2 id="rules-h">Discovery rules</h2>
        <p className="mute">
          {error.startsWith("404")
            ? "The server does not have discovery rules (API 1.15.0)."
            : error}
        </p>
      </section>
    );
  const rules = data?.items ?? [];
  const current = rules.find((r) => r.id === editing) ?? null;

  const open = (r: DiscoveryRule | null) => {
    setEditing(r === null ? "" : r.id);
    setForm(r === null ? blankRule : formOfRule(r));
    setProblem(null);
  };
  const save = () => {
    const w = ruleWrite(form);
    if (typeof w === "string") return setProblem(w);
    act(
      (current === null
        ? api.createRule(owner, name, w)
        : api.updateRule(owner, name, current.id, { ...w, version: current.version })
      ).then(() => {
        setEditing(null);
        reload();
      }),
    );
  };
  const remove = (r: DiscoveryRule) => {
    if (!window.confirm(`Delete the rule "${r.name}"? The jobs it made keep its name.`)) return;
    act(api.deleteRule(owner, name, r.id).then(reload));
  };
  const previewOf = (r: DiscoveryRule) => {
    // A rule being edited is previewed as the form has it, unsaved.
    let edits = {};
    if (editing === r.id) {
      const w = ruleWrite(form);
      if (typeof w === "string") return setProblem(w);
      edits = w;
    }
    act(api.previewRule(owner, name, r.id, edits).then((p) => setPreview({ id: r.id, p })));
  };
  const saveTarget = () => {
    const t = readyTargetOf(target ?? "");
    if (typeof t === "string") return setProblem(t);
    act(
      api.setReadyTarget(owner, name, t).then(() => {
        setTarget(null);
        reload();
      }),
    );
  };
  const run = (r: DiscoveryRule) =>
    act(
      api.runRule(owner, name, r.id).then((x) => {
        setRan({ id: r.id, r: x });
        reload();
      }),
    );

  const field = (k: keyof RuleForm) => ({
    value: form[k] as string,
    onChange: (e: { target: { value: string } }) => setForm({ ...form, [k]: e.target.value }),
  });

  return (
    <section aria-labelledby="rules-h">
      <h2 id="rules-h">Discovery rules</h2>
      <p className="mute small-text">
        Which open pull requests the platform reviews by itself. A rule is a GitHub search (
        <code>label:easy</code>, <code>-label:WIP author:someone</code>, …) that the platform
        puts{" "}
        <code>
          repo:{owner}/{name} is:pr is:open draft:false
        </code>{" "}
        in front of; it cannot name another repository, nor hold <code>OR</code>,{" "}
        <code>AND</code>, <code>NOT</code> or parentheses. Each makes at most its own number of
        reviews a day, under the platform's cap. With a picker, an agent picks the few to review
        from what it matches, by your criteria, at most once a period. "Review open pull requests on
        its own" above is the rule that reviews every one of them
        {data?.autoReview === true ? " (on)." : " (off)."}
      </p>
      {data !== null && data.readyTarget !== undefined && (
        <div className="ready-target">
          <label className="field">
            Ready target
            <span className="pair">
              <input
                value={target ?? (data.readyTarget === null ? "" : String(data.readyTarget))}
                onChange={(e) => setTarget(e.target.value)}
                inputMode="numeric"
                className="narrow"
                placeholder="none"
                disabled={busy}
              />
              {target !== null && (
                <button type="button" className="small" disabled={busy} onClick={saveTarget}>
                  Save
                </button>
              )}
            </span>
          </label>
          <p className="mute small-text">
            How many pull requests to keep reviewed and waiting for you in "Found for you": open,
            not yours, none you are in otherwise, with an agent review of their current head you
            have not acted on yet.{" "}
            {data.pool != null && <strong>{poolText(data.pool)}.</strong>} Rules with a priority
            run together, every 5 minutes or when you run one of them now: while fewer are ready
            or under way than the target, they review their matches, the lower priority number
            first and the longest open first within a rule, among each rule's 500 most recently
            updated matches. A ready pull request pushed to since is reviewed again before any new
            one. One whose review you approved or posted is done, whatever is pushed; one whose
            review you rejected is left alone for 14 days, unless you ask for a review by hand.
            After a review job of theirs fails, they make none for an hour. A rule with a priority
            may have no daily limit of its own; the platform's daily cap for the repository
            (--max-jobs-per-day) still bounds them all. Pull requests other rules found count
            toward the target; rules without a priority, and pickers, run on their own.
          </p>
        </div>
      )}
      {problem !== null && (
        <p className="error" role="alert">
          {problem}
        </p>
      )}
      {data === null ? (
        <p className="mute">Loading…</p>
      ) : rules.length === 0 ? (
        <p className="mute">None.</p>
      ) : (
        <ol className="rules">
          {rules.map((r) => (
            <li key={r.id}>
              <strong>{r.name}</strong>
              {!r.enabled && <span className="tag"> off</span>}{" "}
              <code className="data">{r.query === "" ? "(every open pull request)" : r.query}</code>
              <div className="mute small-text">
                {ruleSummary(r)}. {r.jobsToday ?? 0} reviews in the last 24 h; last run{" "}
                {r.ranAt ?? "never"}.{" "}
                <Link to={`/jobs?kind=all&rule=${encodeURIComponent(r.id)}`}>Its jobs</Link>
              </div>
              {r.error !== null && <p className="warn small-text">{r.error}</p>}
              <span className="tools">
                <button
                  type="button"
                  className="ghost small"
                  disabled={busy}
                  onClick={() => open(r)}
                >
                  Edit
                </button>
                <button
                  type="button"
                  className="ghost small"
                  disabled={busy}
                  onClick={() => previewOf(r)}
                >
                  Preview
                </button>
                <button
                  type="button"
                  className="ghost small"
                  disabled={busy}
                  onClick={() => run(r)}
                  title={
                    r.priority != null && data.readyTarget != null
                      ? "Runs every rule of the ready target, in their order"
                      : undefined
                  }
                >
                  Run now
                </button>
                <button
                  type="button"
                  className="ghost small danger"
                  disabled={busy}
                  onClick={() => remove(r)}
                >
                  Delete
                </button>
              </span>
              {ran?.id === r.id && (
                <RunResult run={ran.r} group={r.priority != null && data.readyTarget != null} />
              )}
              {preview?.id === r.id && (
                <PreviewView owner={owner} name={name} preview={preview.p} />
              )}
            </li>
          ))}
        </ol>
      )}
      {editing === null ? (
        rules.length < MAX_RULES &&
        data !== null && (
          <button type="button" onClick={() => open(null)}>
            Add a rule
          </button>
        )
      ) : (
        <fieldset className="rule-form" disabled={busy}>
          <legend>{current === null ? "A new rule" : `Change "${current.name}"`}</legend>
          <label className="field">
            Name
            <input {...field("name")} placeholder="e.g. Quick reviews" maxLength={100} />
          </label>
          <label className="field">
            Query
            <input
              {...field("query")}
              className="data"
              placeholder="e.g. label:easy -label:WIP (empty: every open pull request)"
              maxLength={200}
            />
          </label>
          <div className="pair">
            <label className="field">
              Most changed lines
              <input {...field("maxLines")} inputMode="numeric" className="narrow" />
            </label>
            <label className="field">
              Most changed files
              <input {...field("maxFiles")} inputMode="numeric" className="narrow" />
            </label>
            {!(form.priority.trim() !== "" && !form.pick && form.noLimit) && (
              <label className="field">
                Reviews a day
                <input {...field("maxJobsPerDay")} inputMode="numeric" className="narrow" />
              </label>
            )}
            {!form.pick && (
              <label className="field">
                Priority
                <input
                  {...field("priority")}
                  inputMode="numeric"
                  className="narrow"
                  placeholder="none"
                  title="Its place in the ready target, the lower first; none: outside it"
                />
              </label>
            )}
          </div>
          {form.priority.trim() !== "" && !form.pick && (
            <label className="check">
              <input
                type="checkbox"
                checked={form.noLimit}
                onChange={(e) => setForm({ ...form, noLimit: e.target.checked })}
              />
              No daily limit of its own while the repository has a ready target, which stops it;
              10 a day otherwise (the platform's daily cap still bounds the repository)
            </label>
          )}
          <label className="check">
            <input
              type="checkbox"
              checked={form.enabled}
              onChange={(e) => setForm({ ...form, enabled: e.target.checked })}
            />
            Run it on its own (off: only "Run now")
          </label>
          <label className="check">
            <input
              type="checkbox"
              checked={form.fanout}
              onChange={(e) => setForm({ ...form, fanout: e.target.checked })}
            />
            Fan out as the rubric says (off: each review is one run)
          </label>
          <label className="check">
            <input
              type="checkbox"
              checked={form.pick}
              onChange={(e) => setForm({ ...form, pick: e.target.checked })}
            />
            Have an agent pick which to review
          </label>
          {form.pick && (
            <>
              <div className="pair">
                <label className="field">
                  Picks a run
                  <input {...field("pickN")} inputMode="numeric" className="narrow" />
                </label>
                <label className="field">
                  Hours between pickers
                  <input {...field("pickEveryHours")} inputMode="numeric" className="narrow" />
                </label>
              </div>
              <label className="field">
                Criteria
                <textarea
                  {...field("criteria")}
                  rows={4}
                  maxLength={4000}
                  placeholder={
                    "e.g. Prefer algebraic geometry and first-time contributors; " +
                    "skip pure renames."
                  }
                />
              </label>
            </>
          )}
          <p className="actions">
            <button type="button" onClick={save}>
              {current === null ? "Add the rule" : "Save the rule"}
            </button>
            {current !== null && (
              <button type="button" className="ghost" onClick={() => previewOf(current)}>
                Preview as edited
              </button>
            )}
            <button type="button" className="ghost" onClick={() => setEditing(null)}>
              Cancel
            </button>
          </p>
          {current === null && (
            <p className="mute small-text">A new rule is previewed once it is saved.</p>
          )}
        </fieldset>
      )}
      <p className="small-text">
        <Link to="/jobs?kind=picker">Picker jobs</Link>
      </p>
    </section>
  );
}

function RunResult({ run, group }: { run: RuleRun; group: boolean }) {
  return (
    <p className="notice small-text" role="status">
      {group && "Ran every rule of the ready target, in their order; this one: "}
      {run.pickerJob !== null ? (
        <>
          A picker job was made:{" "}
          <Link to={`/jobs/${encodeURIComponent(run.pickerJob)}`}>{run.pickerJob}</Link>.
        </>
      ) : (
        <>
          Matched {run.matched ?? 0}, {run.fit ?? 0} within the size limit; made{" "}
          {run.made.length} review job{run.made.length === 1 ? "" : "s"}
          {run.made.length > 0 && ": "}
          {run.made.map((j, i) => (
            <span key={j.id}>
              {i > 0 && ", "}
              <Link to={`/jobs/${encodeURIComponent(j.id)}`}>#{j.prNumber}</Link>
            </span>
          ))}
          .
        </>
      )}
      {run.note != null && <span className="warn"> {run.note}</span>}
    </p>
  );
}

function PreviewView({
  owner,
  name,
  preview,
}: {
  owner: string;
  name: string;
  preview: RulePreview;
}) {
  const p = preview;
  return (
    <div className="notice small-text">
      <p>
        <code className="data">{p.search}</code> matches {p.matched}
        {p.matched >= 100 && " (the first 100 shown)"}; {p.fit} open, ready and within the size
        limit, {p.new} of them{" "}
        {p.rule.pickN === null ? "without a review of their head" : "not under review"}.{" "}
        {(p.mine ?? 0) > 0 &&
          `${p.mine} ${p.mine === 1 ? "is" : "are"} your own, left out: discovery never reviews \
those by itself. `}
        {p.rule.pickN === null
          ? `A run now would make ${p.wouldMake} review job${p.wouldMake === 1 ? "" : "s"}`
          : `A picker would pick at most ${p.wouldPick}`}{" "}
        (this rule made {p.ruleJobsToday} in the last 24 h, the repository {p.repoJobsToday}
        {p.target != null && `; the ready target: ${poolText(p.target)}`}).
        {p.targetNote != null && <span className="warn"> {p.targetNote}.</span>} Nothing was
        made.
      </p>
      {p.items.length > 0 && (
        <div className="table-scroll">
          <table>
            <thead>
              <tr>
                <th>Pull request</th>
                <th>Author</th>
                <th>Lines</th>
                <th>Files</th>
                <th>Within the limit</th>
                <th>Review</th>
              </tr>
            </thead>
            <tbody>
              {p.items.map((i) => (
                <tr
                  key={i.number}
                  className={
                    i.fits && i.ready !== false && (i.leftOut ?? null) === null
                      ? undefined
                      : "dimmed"
                  }
                >
                  <td>
                    <a
                      href={`https://github.com/${owner}/${name}/pull/${i.number}`}
                      target="_blank"
                      rel="noreferrer"
                    >
                      #{i.number}
                    </a>{" "}
                    {i.title}
                  </td>
                  <td>{i.author}</td>
                  <td className="data">
                    {i.additions === null ? "—" : `+${i.additions} −${i.deletions ?? 0}`}
                  </td>
                  <td className="data">{i.changedFiles ?? "—"}</td>
                  <td>
                    {i.ready === false ? "no (closed or a draft now)" : i.fits ? "yes" : "no"}
                  </td>
                  <td>
                    {(i.leftOut ?? null) !== null && i.reviewJob === null ? (
                      <span className="mute">left out: {i.leftOut}</span>
                    ) : i.reviewJob === null ? (
                      <span className="mute">—</span>
                    ) : (
                      <Link to={`/jobs/${encodeURIComponent(i.reviewJob)}`}>its job</Link>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}