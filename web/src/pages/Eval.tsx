import { useCallback, useState, type FormEvent } from "react";
import { Link, useParams, useSearchParams } from "react-router-dom";
import {
  api,
  ApiError,
  UnauthorizedError,
  type EvalAggregate,
  type EvalCompare,
  type EvalEstimate,
  type EvalFlip,
  type EvalInterval,
  type EvalItem,
  type EvalRecallInterval,
  type EvalResult,
  type EvalRun,
  type EvalSplit,
  type EvalTally,
} from "../api";
import { AggregateFigures } from "../components/CalibrationParts";
import { HeldOut, LabelEditor, LabelTag, SplitButton } from "../components/EvalLabels";
import {
  candidateFacts,
  costLine,
  deltaText,
  differenceText,
  flipsBySample,
  flipText,
  intervalText,
  modelProblem,
  modelText,
  recallDelta,
  recallOf,
  shareText,
  verdictClass,
} from "../eval";
import { useLoad } from "../useLoad";
import { repoPath, usePoll } from "./Calibration";
import { Body } from "../components/CodeBlock";

function evalPath(owner: string, name: string): string {
  return `${repoPath(owner, name)}/eval`;
}

function samplePath(owner: string, name: string, id: string): string {
  return `${repoPath(owner, name)}/calibration/samples/${encodeURIComponent(id)}`;
}

function comparePath(owner: string, name: string, a: string, b: string): string {
  return `${evalPath(owner, name)}/compare?a=${encodeURIComponent(a)}&b=${encodeURIComponent(b)}`;
}

function EvalCrumbs({ owner, name, here }: { owner: string; name: string; here?: string }) {
  return (
    <p className="crumbs">
      <Link to="/repos">Repositories</Link> /{" "}
      <Link to={repoPath(owner, name)}>
        {owner}/{name}
      </Link>
      {" / "}
      {here === undefined ? (
        "Evaluation"
      ) : (
        <>
          <Link to={evalPath(owner, name)}>Evaluation</Link> / {here}
        </>
      )}
    </p>
  );
}

/** The message of a write refused, with what a 409 or 429 means said first. */
function refusal(err: unknown, onUnauthorized: () => void): string | null {
  if (err instanceof UnauthorizedError) {
    onUnauthorized();
    return null;
  }
  if (err instanceof ApiError && err.status === 429)
    return `Past the repository's daily cap of eval jobs, so nothing was started: ${err.message}`;
  if (err instanceof ApiError && err.status === 409) return `Refused: ${err.message}`;
  return err instanceof Error ? err.message : String(err);
}

function Recall({ t }: { t: EvalTally }) {
  const r = recallOf(t);
  return (
    <span className="ratio" title={r.detail}>
      <span className="pct">{r.percent}</span> <span className="frac small-text">({r.detail})</span>
      {r.few && <span className="few">few</span>}
    </span>
  );
}

/** A recall's 95% interval, beside it. */
function Interval({ i }: { i: EvalInterval | undefined }) {
  const text = intervalText(i);
  return text === "" ? null : <span className="mute small-text"> {text}</span>;
}

export function EvalPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "" } = useParams();
  const [nonce, setNonce] = useState(0);
  const changed = () => setNonce((n) => n + 1);
  const fetch = useCallback(() => api.evalOverview(owner, name), [owner, name, nonce]);
  const { data: o, error, reload } = useLoad(fetch, onUnauthorized);
  usePoll(reload, o?.curator !== null && o?.curator !== undefined);
  const section = { owner, name, nonce, onChanged: changed, onUnauthorized };

  return (
    <>
      <EvalCrumbs owner={owner} name={name} />
      <h1>
        Evaluation of{" "}
        <span className="data">
          {owner}/{name}
        </span>
      </h1>
      <p className="mute small-text">
        Calibration asks where the agent's comments are; evaluation asks what they say. A frozen set
        of past reviews by trusted reviewers is reviewed again by the agent, which is never shown
        them, and a judge, another agent, says of each of the person's comments whether the review
        caught it. Only <code>eval</code> samples are in the set: nothing the agent learns from
        draws on them. Nothing here is posted. See also{" "}
        <Link to={`${repoPath(owner, name)}/calibration`}>calibration</Link>.
      </p>
      <nav className="toc" aria-label="Sections">
        <a href="#set">Set</a>
        <a href="#candidates">Candidates</a>
        <a href="#versions">Versions</a>
        <a href="#runs">Runs</a>
      </nav>
      {error !== null && <p className="error">{error}</p>}
      {o !== null && (
        <dl className="facts">
          <dt>Pre-filter</dt>
          <dd>
            {o.candidates.assessed} of {o.candidates.evalSamples} <code>eval</code> samples
            assessed, {o.candidates.passed} passed (filter version {o.candidates.filterVersion})
          </dd>
          <dt>Set</dt>
          <dd>
            {o.set.accepted} accepted, {o.set.proposed} proposed, {o.set.rejected} rejected; a{" "}
            set of {o.defaultSetSize} is suggested, at most {o.maxSetSize}
          </dd>
          <dt>Eval jobs</dt>
          <dd>
            {o.chargedToday} of {o.cap} charged in the last 24 hours (
            <code>--max-eval-jobs-per-day</code>)
          </dd>
        </dl>
      )}
      <Curator
        owner={owner}
        name={name}
        live={o?.curator ?? null}
        target={o?.defaultSetSize ?? 30}
        onChanged={changed}
        onUnauthorized={onUnauthorized}
      />
      <SetItems {...section} />
      <Candidates {...section} />
      <Versions {...section} />
      <Runs {...section} />
    </>
  );
}

interface SectionProps {
  owner: string;
  name: string;
  nonce: number;
  onChanged: () => void;
  onUnauthorized: () => void;
}

function Curator({
  owner,
  name,
  live,
  target: suggested,
  onChanged,
  onUnauthorized,
}: {
  owner: string;
  name: string;
  live: { jobId: string; status: string; error: string | null } | null;
  target: number;
  onChanged: () => void;
  onUnauthorized: () => void;
}) {
  const [target, setTarget] = useState(String(suggested));
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<string | null>(null);
  const n = Number(target);
  const ok = Number.isInteger(n) && n >= 1 && n <= 60;
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!ok) return;
    setBusy(true);
    setMsg(null);
    api
      .createEvalCuration(owner, name, n)
      .then(onChanged)
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)))
      .finally(() => setBusy(false));
  };
  return (
    <section aria-labelledby="curator">
      <h2 id="curator">Curator</h2>
      <p className="mute small-text">
        An agent reads the candidates the pre-filter ranked best and proposes a diverse set, with
        why each pick has review potential. Its picks are proposed; you accept or reject each.
        One curator is a charge on the daily cap of eval jobs.
      </p>
      {live !== null ? (
        <p>
          A curator is at work:{" "}
          <Link to={`/jobs/${encodeURIComponent(live.jobId)}`}>
            <span className={`status s-${live.status}`}>{live.status}</span>
          </Link>
          {live.error !== null && <span className="error small-text body"> {live.error}</span>}
        </p>
      ) : (
        <form className="inline" onSubmit={submit}>
          <label>
            Picks{" "}
            <input
              type="number"
              min={1}
              max={60}
              className="narrow"
              inputMode="numeric"
              value={target}
              onChange={(e) => setTarget(e.target.value)}
            />
          </label>
          <button type="submit" disabled={busy || !ok}>
            Ask a curator
          </button>
        </form>
      )}
      {msg !== null && <p className="error">{msg}</p>}
    </section>
  );
}

function SetItems({ owner, name, nonce, onChanged, onUnauthorized }: SectionProps) {
  const fetch = useCallback(() => api.evalItems(owner, name), [owner, name, nonce]);
  const { data, error } = useLoad(fetch, onUnauthorized);
  const [msg, setMsg] = useState<string | null>(null);
  const update = (i: EvalItem, body: Parameters<typeof api.updateEvalItem>[3]) => {
    setMsg(null);
    api
      .updateEvalItem(owner, name, i.id, body)
      .then(onChanged)
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)));
  };
  const order = { proposed: 0, accepted: 1, rejected: 2 };
  const items = [...(data?.items ?? [])].sort(
    (a, b) => order[a.status] - order[b.status] || (b.potential ?? 0) - (a.potential ?? 0),
  );
  return (
    <section aria-labelledby="set">
      <h2 id="set">Set</h2>
      {error !== null && <p className="error">{error}</p>}
      {msg !== null && <p className="error">{msg}</p>}
      {data !== null && items.length === 0 ? (
        <p className="mute">
          Nothing in the set yet: ask a curator, or add candidates below by hand.
        </p>
      ) : (
        <div className="table-scroll">
          <table>
            <thead>
              <tr>
                <th scope="col">Sample</th>
                <th scope="col">Status</th>
                <th scope="col">Split</th>
                <th scope="col">Why</th>
                <th scope="col">Facets</th>
                <th scope="col">Decide</th>
              </tr>
            </thead>
            <tbody>
              {items.map((i) => (
                <tr key={i.id} className={i.status === "rejected" ? "dimmed" : undefined}>
                  <td>
                    <Link
                      to={samplePath(owner, name, i.sampleId)}
                    >
                      #{i.sample?.prNumber ?? "?"}{" "}
                      <span className="data">{i.sample?.reviewer ?? ""}</span>
                    </Link>
                    <div className="small-text">{i.sample?.title}</div>
                    {i.sample?.deleted === true && (
                      <span className="tag flag-deleted">deleted</span>
                    )}
                    <ItemLabels
                      owner={owner}
                      name={name}
                      item={i}
                      onSave={(labels, version) => update(i, { labels, version })}
                      onUnauthorized={onUnauthorized}
                    />
                  </td>
                  <td>
                    <span className="tag">{i.status}</span>{" "}
                    <span className="mute small-text">
                      {i.source === "curator" ? "by the curator" : "by hand"}
                      {i.potential !== null && `, potential ${i.potential}`}
                    </span>
                  </td>
                  <td>
                    {i.status === "accepted" ? (
                      <select
                        aria-label={`Split of #${i.sample?.prNumber ?? "?"}`}
                        value={i.split ?? "dev"}
                        onChange={(e) =>
                          update(i, { split: e.target.value as EvalSplit, version: i.version })
                        }
                      >
                        <option value="dev">dev</option>
                        <option value="test">test</option>
                      </select>
                    ) : (
                      <span className="mute small-text">chosen when accepted</span>
                    )}
                  </td>
                  <td className="body small-text">{i.rationale}</td>
                  <td className="small-text">{candidateFacts(i.assessment)}</td>
                  <td>
                    <div className="actions">
                      {i.status !== "accepted" && (
                        <SplitButton
                          action="Accept"
                          what={`#${i.sample?.prNumber ?? "?"}`}
                          onPick={(split) =>
                            update(i, { status: "accepted", split, version: i.version })
                          }
                        />
                      )}
                      {i.status !== "rejected" && (
                        <button
                          type="button"
                          className="ghost"
                          onClick={() => update(i, { status: "rejected", version: i.version })}
                        >
                          Reject
                        </button>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

/** An item's labels, closed until opened, when its comments are read. */
function ItemLabels(props: Parameters<typeof LabelEditor>[0]) {
  const [open, setOpen] = useState(false);
  const n = (props.item.labels ?? []).filter((l) => l.label !== "valid").length;
  return (
    <details open={open} onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary className="small-text">Comments ({n === 0 ? "none" : n} labelled)</summary>
      {open && <LabelEditor {...props} />}
    </details>
  );
}

function Candidates({ owner, name, nonce, onChanged, onUnauthorized }: SectionProps) {
  const [all, setAll] = useState(false);
  const fetch = useCallback(
    () => api.evalCandidates(owner, name, 100, 0, all),
    [owner, name, all, nonce],
  );
  const { data, error } = useLoad(fetch, onUnauthorized);
  const [msg, setMsg] = useState<string | null>(null);
  const add = (sampleId: string, split: EvalSplit) => {
    setMsg(null);
    api
      .addEvalItem(owner, name, sampleId, "", split)
      .then(onChanged)
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)));
  };
  return (
    <section aria-labelledby="candidates">
      <h2 id="candidates">Candidates</h2>
      <p className="mute small-text">
        The <code>eval</code> samples a deterministic pre-filter kept: substantive comments
        (correctness, generality, duplication, API, missing lemmas, proof structure) anchored to a
        diff of a size one can review, not mostly pointing elsewhere or bot commands. The workers
        assess a few samples a pass. A hint, not a verdict: read the comments.
      </p>
      <label className="check">
        <input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} /> Show
        those that did not pass, with why
      </label>
      {error !== null && <p className="error">{error}</p>}
      {msg !== null && <p className="error">{msg}</p>}
      {data !== null && data.items.length === 0 ? (
        <p className="mute">No candidates yet.</p>
      ) : (
        <div className="table-scroll">
          <table>
            <thead>
              <tr>
                <th scope="col">Sample</th>
                <th scope="col">Rank</th>
                <th scope="col">What it has</th>
                <th scope="col" />
              </tr>
            </thead>
            <tbody>
              {(data?.items ?? []).map((c) => (
                <tr key={c.sampleId} className={c.passed ? undefined : "dimmed"}>
                  <td>
                    <Link
                      to={samplePath(owner, name, c.sampleId)}
                    >
                      #{c.prNumber} <span className="data">{c.reviewer}</span>
                    </Link>
                    <div className="small-text">{c.title}</div>
                  </td>
                  <td className="data">{c.score}</td>
                  <td className="small-text">
                    {candidateFacts(c.assessment)}
                    {!c.passed && c.assessment !== null && (
                      <div className="warn">{c.assessment.reasons.join("; ")}</div>
                    )}
                  </td>
                  <td>
                    <div className="actions">
                      <SplitButton
                        action="Add"
                        what={`#${c.prNumber}`}
                        onPick={(split) => add(c.sampleId, split)}
                      />
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

function Versions({ owner, name, nonce, onChanged, onUnauthorized }: SectionProps) {
  const fetch = useCallback(() => api.evalVersions(owner, name), [owner, name, nonce]);
  const { data, error } = useLoad(fetch, onUnauthorized);
  const [note, setNote] = useState("");
  const [msg, setMsg] = useState<string | null>(null);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    setMsg(null);
    api
      .freezeEvalVersion(owner, name, note)
      .then(() => {
        setNote("");
        onChanged();
      })
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)));
  };
  return (
    <section aria-labelledby="versions">
      <h2 id="versions">Versions</h2>
      <p className="mute small-text">
        Freezing takes the accepted samples, with what their reviews say now, as the next version.
        A version never changes; a run is of one, so that two runs of it compare like with like.
      </p>
      <form className="inline" onSubmit={submit}>
        <label>
          Note{" "}
          <input value={note} maxLength={1000} onChange={(e) => setNote(e.target.value)} />
        </label>
        <button type="submit">Freeze the accepted</button>
      </form>
      {error !== null && <p className="error">{error}</p>}
      {msg !== null && <p className="error">{msg}</p>}
      {(data?.items ?? []).length > 0 && (
        <ul>
          {(data?.items ?? []).map((v) => (
            <li key={v.version}>
              Version <span className="data">{v.version}</span>: {v.samples} samples,{" "}
              {v.comments} comments of the person's, <span className="data">{v.createdAt}</span>
              {v.note !== "" && <span className="mute"> — {v.note}</span>}
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

function Runs({ owner, name, nonce, onChanged, onUnauthorized }: SectionProps) {
  const fetch = useCallback(() => api.evalRuns(owner, name), [owner, name, nonce]);
  const { data, error, reload } = useLoad(fetch, onUnauthorized);
  const versions = useLoad(
    useCallback(() => api.evalVersions(owner, name), [owner, name, nonce]),
    onUnauthorized,
  );
  const live = (data?.items ?? []).some(
    (r) => r.progress.judged + r.progress.failed < r.progress.samples,
  );
  usePoll(reload, live);
  const latest = versions.data?.items[0]?.version ?? null;
  const [version, setVersion] = useState<string>("");
  const [sha, setSha] = useState("");
  const [label, setLabel] = useState("");
  const [split, setSplit] = useState<EvalSplit | "">("");
  const [model, setModel] = useState("");
  const [estimate, setEstimate] = useState<EvalEstimate | null>(null);
  const [msg, setMsg] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [picked, setPicked] = useState<string[]>([]);
  const v = version === "" ? latest : Number(version);
  const shaOrNull = sha.trim() === "" ? null : sha.trim();
  const modelOrNull = model.trim() === "" ? null : model.trim();
  const badModel = modelOrNull === null ? null : modelProblem(modelOrNull);

  const estimateIt = () => {
    if (v === null) return;
    setMsg(null);
    api
      .evalEstimate(owner, name, v, shaOrNull, split === "" ? null : split, modelOrNull)
      .then(setEstimate)
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)));
  };
  const start = (e: FormEvent) => {
    e.preventDefault();
    if (v === null) return;
    setBusy(true);
    setMsg(null);
    api
      .createEvalRun(owner, name, {
        version: v,
        rubricSha: shaOrNull,
        label,
        ...(split === "" ? {} : { split }),
        ...(modelOrNull === null ? {} : { model: modelOrNull }),
      })
      .then(() => {
        setEstimate(null);
        onChanged();
      })
      .catch((err: unknown) => setMsg(refusal(err, onUnauthorized)))
      .finally(() => setBusy(false));
  };
  const toggle = (id: string) =>
    setPicked((p) => (p.includes(id) ? p.filter((x) => x !== id) : [...p, id].slice(-2)));

  return (
    <section aria-labelledby="runs">
      <h2 id="runs">Runs</h2>
      <p className="mute small-text">
        A run reviews every sample of a version with one commit of the rubrics repository (the one
        in use unless you name another), exactly as calibration reviews, and then judges each
        review. Every review, every sub-run it fans out to and every judge is charged to the daily
        cap of eval jobs, and a run is refused unless the whole of it fits. See what it costs first.
      </p>
      {latest === null ? (
        <p className="mute">Freeze a version first.</p>
      ) : (
        <form className="inline" onSubmit={start}>
          <label>
            Version{" "}
            <select value={version} onChange={(e) => setVersion(e.target.value)}>
              {(versions.data?.items ?? []).map((x) => (
                <option key={x.version} value={x.version === latest ? "" : String(x.version)}>
                  {x.version} ({x.samples} samples)
                </option>
              ))}
            </select>
          </label>
          <label>
            Samples{" "}
            <select
              value={split}
              onChange={(e) => {
                setSplit(e.target.value as EvalSplit | "");
                setEstimate(null);
              }}
            >
              <option value="">all</option>
              <option value="dev">dev split</option>
              <option value="test">test split</option>
            </select>
          </label>
          <label>
            Rubric commit{" "}
            <input
              value={sha}
              placeholder="in use"
              className="data"
              onChange={(e) => {
                setSha(e.target.value);
                setEstimate(null);
              }}
            />
          </label>
          <label>
            Label <input value={label} maxLength={200} onChange={(e) => setLabel(e.target.value)} />
          </label>
          <label title="The model the run's reviews are queued with; its judges keep the default, so that verdicts compare across runs. It must be one the orchestra client may name.">
            Model{" "}
            <input
              value={model}
              placeholder="default"
              className="data"
              maxLength={64}
              aria-invalid={badModel !== null}
              onChange={(e) => {
                setModel(e.target.value);
                setEstimate(null);
              }}
            />
          </label>
          <button type="button" className="ghost" onClick={estimateIt} disabled={badModel !== null}>
            What it costs
          </button>
          <button
            type="submit"
            disabled={busy || badModel !== null || estimate === null || !estimate.fits}
          >
            Run
          </button>
        </form>
      )}
      {badModel !== null && <p className="warn small-text">{badModel}</p>}
      {estimate !== null && (
        <p className={`notice small-text${estimate.fits ? "" : " warn-notice"}`} role="status">
          {costLine(estimate)}
        </p>
      )}
      {error !== null && <p className="error">{error}</p>}
      {msg !== null && <p className="error">{msg}</p>}
      {(data?.items ?? []).length > 0 && (
        <>
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th scope="col">Compare</th>
                  <th scope="col">Run</th>
                  <th scope="col">Version</th>
                  <th scope="col">Rubric</th>
                  <th scope="col">Recall</th>
                  <th scope="col">Extras valid</th>
                  <th scope="col">Progress</th>
                </tr>
              </thead>
              <tbody>
                {(data?.items ?? []).map((r) => (
                  <RunRow
                    key={r.id}
                    owner={owner}
                    name={name}
                    r={r}
                    picked={picked.includes(r.id)}
                    onPick={() => toggle(r.id)}
                  />
                ))}
              </tbody>
            </table>
          </div>
          {picked.length === 2 && (
            <p>
              <Link
                to={comparePath(owner, name, picked[0] ?? "", picked[1] ?? "")}
              >
                Compare the two runs picked
              </Link>
            </p>
          )}
        </>
      )}
    </section>
  );
}

function progressText(p: EvalRun["progress"]): string {
  const parts = [`${p.judged} of ${p.samples} judged`];
  if (p.reviewing > 0) parts.push(`${p.reviewing} reviewing`);
  if (p.judging > 0) parts.push(`${p.judging} judging`);
  if (p.failed > 0) parts.push(`${p.failed} failed`);
  if (p.waiting > 0) parts.push(`${p.waiting} waiting for the cap`);
  if (p.suspect > 0) parts.push(`${p.suspect} flagged by the leak check`);
  if (p.leakUnknown > 0) parts.push(`${p.leakUnknown} not leak-checked (no diff)`);
  return parts.join(", ");
}

function RunRow({
  owner,
  name,
  r,
  picked,
  onPick,
}: {
  owner: string;
  name: string;
  r: EvalRun;
  picked: boolean;
  onPick: () => void;
}) {
  const extras = r.aggregate.extras;
  return (
    <tr>
      <td>
        <input type="checkbox" checked={picked} onChange={onPick} aria-label={`Compare ${r.id}`} />
      </td>
      <td>
        <Link to={`${evalPath(owner, name)}/runs/${encodeURIComponent(r.id)}`}>
          <span className="data">{r.id}</span>
        </Link>{" "}
        {r.label}
        {(r.model ?? null) !== null && <span className="tag data">{r.model}</span>}
        <div className="mute small-text data">{r.createdAt}</div>
      </td>
      <td className="data">
        {r.setVersion}
        {r.split != null && <span className="tag">{r.split}</span>}
      </td>
      <td className="data">{r.rubricSha === null ? "none" : r.rubricSha.slice(0, 10)}</td>
      <td>
        <Recall t={r.aggregate.overall} />
        <Interval i={r.recallInterval?.overall} />
      </td>
      <td className="small-text">
        {extras.valid} of {extras.total}
      </td>
      <td className="small-text">{progressText(r.progress)}</td>
    </tr>
  );
}

function TallyTable({
  title,
  rows,
  k,
}: {
  title: string;
  rows: EvalTally[];
  k: "category" | "severity";
}) {
  if (rows.length === 0) return null;
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th scope="col">{title}</th>
            <th scope="col">Recall</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((t) => (
            <tr key={t[k]}>
              <td>{t[k]}</td>
              <td>
                <Recall t={t} />
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function AggregateView({
  a,
  intervals,
}: {
  a: EvalAggregate;
  intervals: EvalRecallInterval | undefined;
}) {
  const e = a.extras;
  const x = a.excluded;
  return (
    <>
      <dl className="facts">
        <dt>Recall of substantive comments</dt>
        <dd>
          <Recall t={a.substantive} />
          <Interval i={intervals?.substantive} />{" "}
          <span className="mute small-text">
            the comments the pre-filter reads as substantive, fixed when the version was frozen
          </span>
        </dd>
        <dt>Recall of all comments</dt>
        <dd>
          <Recall t={a.overall} />
          <Interval i={intervals?.overall} />
        </dd>
        {x !== undefined && x.count > 0 && (
          <>
            <dt>Comments that do not count</dt>
            <dd>
              {x.count} disputed, wrong or out of scope: {x.caught} caught, {x.partial} partly,{" "}
              {x.missed} missed; {x.agentComments} of the agent's comments made such a point alone
            </dd>
          </>
        )}
        <dt>Agent comments that caught something</dt>
        <dd>{shareText(a.agentMatched, a.agentComments - (x?.agentComments ?? 0))}</dd>
        <dt>Other agent comments valid</dt>
        <dd>{shareText(e.valid, e.total)}</dd>
        <dt>Samples judged</dt>
        <dd className="data">{a.samples}</dd>
        <dt>Agent comments</dt>
        <dd>
          {a.agentComments}, of which {a.agentMatched} caught something of the person's; of the
          rest, {e.valid} valid, {e.doubtful} doubtful, {e.wrong} wrong
        </dd>
      </dl>
      <TallyTable title="Category of the person's comment" rows={a.byCategory} k="category" />
      <TallyTable title="Severity of the person's comment" rows={a.bySeverity} k="severity" />
    </>
  );
}

export function EvalRunPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "", id = "" } = useParams();
  const [suspect, setSuspect] = useState(true);
  const fetch = useCallback(
    () => api.evalRun(owner, name, id, suspect),
    [owner, name, id, suspect],
  );
  const { data: run, error, reload } = useLoad(fetch, onUnauthorized);
  const live =
    run !== null && run.progress.judged + run.progress.failed < run.progress.samples;
  usePoll(reload, live);
  return (
    <>
      <EvalCrumbs owner={owner} name={name} here="Run" />
      <h1>
        Eval run <span className="data">{id}</span> {run?.label}{" "}
        {(run?.model ?? null) !== null && <span className="mute">{modelText(run?.model)}</span>}
      </h1>
      {error !== null && <p className="error">{error}</p>}
      {run === null ? (
        error === null && <p className="mute">Loading…</p>
      ) : (
        <>
          <dl className="facts">
            <dt>Version</dt>
            <dd className="data">{run.setVersion}</dd>
            <dt>Rubric</dt>
            <dd className="data">{run.rubricSha ?? "none"}</dd>
            <dt>Model</dt>
            <dd>
              {(run.model ?? null) === null ? (
                <span className="mute">the default</span>
              ) : (
                <>
                  <span className="data">{run.model}</span>{" "}
                  <span className="mute small-text">for its reviews; judges on the default</span>
                </>
              )}
            </dd>
            <dt>Samples</dt>
            <dd>{run.split == null ? run.progress.samples : `the ${run.split} split`}</dd>
            <dt>Started</dt>
            <dd className="data">{run.createdAt}</dd>
            <dt>Progress</dt>
            <dd>{progressText(run.progress)}</dd>
            <dt>Agent runs</dt>
            <dd className="data">{run.agentRuns}</dd>
          </dl>
          {run.progress.suspect > 0 && (
            <p className="notice warn-notice small-text" role="status">
              The leak check found the person's words in {run.progress.suspect} review(s): eight or
              more in a row, not in the diff. The agent may have read the person's review; those
              samples are {suspect ? "counted" : "left out of the aggregate"}.
            </p>
          )}
          {run.progress.leakUnknown > 0 && (
            <p className="notice warn-notice small-text" role="status">
              {run.progress.leakUnknown} review(s) were judged without their diff, so the leak
              check could not tell the person's words from the code's: whether they leaked is not
              known. They are counted.
            </p>
          )}
          <label className="check">
            <input
              type="checkbox"
              checked={suspect}
              onChange={(e) => setSuspect(e.target.checked)}
            />{" "}
            Count the samples the leak check flagged
          </label>
          <h2>By what the comments say</h2>
          <AggregateView a={run.aggregate} intervals={run.recallInterval} />
          <h2>By where the comments are</h2>
          <p className="mute small-text">
            Calibration's scores of the same reviews, by place only, kept beside the judge's.
          </p>
          {run.byPlace !== null ? (
            <AggregateFigures a={run.byPlace} />
          ) : (
            <p className="mute">None yet.</p>
          )}
          <h2>Per sample</h2>
          <Results results={run.results ?? []} />
        </>
      )}
    </>
  );
}

/** The share of the agent's comments that caught something, of those not left out by a label. */
function caughtText(a: EvalAggregate): string {
  return shareText(a.agentMatched, a.agentComments - (a.excluded?.agentComments ?? 0));
}

/** Each sample's result, those of the test split apart, behind a note. */
export function Results({ results }: { results: EvalResult[] }) {
  const held = results.filter((r) => r.split === "test");
  const view = (r: EvalResult) => <ResultView key={r.sampleId} r={r} />;
  return (
    <>
      {results.filter((r) => r.split !== "test").map(view)}
      {held.length > 0 && <HeldOut>{held.map(view)}</HeldOut>}
    </>
  );
}

function ResultView({ r }: { r: EvalResult }) {
  const t = r.aggregate?.overall;
  return (
    <details className="result-pairs">
      <summary>
        #{r.prNumber} <span className="data">{r.reviewer}</span> {r.title}{" "}
        {t !== undefined ? <Recall t={t} /> : <span className="mute small-text">not judged</span>}
        {r.suspect && <span className="tag flag-stale">leak?</span>}
        {r.leakUnknown && <span className="tag">not leak-checked</span>}
      </summary>
      <p className="small-text">
        Review{" "}
        {r.reviewJob !== null ? (
          <Link to={`/jobs/${encodeURIComponent(r.reviewJob.id)}`}>
            <span className={`status s-${r.reviewJob.status}`}>{r.reviewJob.status}</span>
          </Link>
        ) : (
          "gone"
        )}
        {r.judgeJob !== null && (
          <>
            {" "}
            · judge{" "}
            <Link to={`/jobs/${encodeURIComponent(r.judgeJob.id)}`}>
              <span className={`status s-${r.judgeJob.status}`}>{r.judgeJob.status}</span>
            </Link>
          </>
        )}
        {r.error !== null && <span className="error body"> {r.error}</span>}
      </p>
      {r.summary && <p className="body">{r.summary}</p>}
      <h3>The person's comments</h3>
      <ul>
        {(r.human ?? []).map((c) => (
          <li key={c.id}>
            <span className={verdictClass(c.verdict)}>{c.verdict ?? "not judged"}</span>{" "}
            <span className="data small-text">
              {c.path}:{c.line}
            </span>
            {c.category !== null && <span className="tag cat">{c.category}</span>}
            {c.severity !== null && <span className="tag">{c.severity}</span>}
            <LabelTag label={c.label} of={c.of} reason={c.labelReason} />
            <Body text={c.body} path={c.path} className="body small-text" as="div" />
            {c.note !== null && (
              <div className="mute small-text">
                {c.note}
                {c.agentIds.length > 0 && <> (agent {c.agentIds.join(", ")})</>}
              </div>
            )}
          </li>
        ))}
      </ul>
      <h3>The agent's comments</h3>
      <ul>
        {(r.agent ?? []).map((c, i) => (
          <li key={c.id ?? i}>
            <span className="data small-text">{c.id}</span>{" "}
            {c.extra !== null ? (
              <span className={verdictClass(c.extra)}>{c.extra}</span>
            ) : (
              <span className="agree small-text">made a point of the person's</span>
            )}{" "}
            <span className="data small-text">{c.file}</span>
            <Body text={c.body} path={c.file} className="body small-text" as="div" />
            {c.note !== null && <div className="mute small-text">{c.note}</div>}
          </li>
        ))}
      </ul>
      {r.leaks.length > 0 && (
        <p className="warn small-text">
          Words of the person's in the agent's:{" "}
          {r.leaks.map((l) => `“${l.words}”`).join("; ")}
        </p>
      )}
    </details>
  );
}

/** How many flips went up and how many down, in words. */
function FlipCount({ flips }: { flips: EvalFlip[] }) {
  const up = flips.filter((f) => f.direction === "up").length;
  return (
    <p className="small-text">
      <span className="agree">{up} better</span> in B,{" "}
      <span className="disagree">{flips.length - up} worse</span>, of the person's comments both
      runs judged.
    </p>
  );
}

/**
 * The comments whose verdict differs between the runs, by sample; those of samples held out, and how
 * many they are, apart behind a note.
 */
export function Flips({ c }: { c: EvalCompare }) {
  const heldOut = (sid: string) => c.samples.find((x) => x.sampleId === sid)?.split === "test";
  const all = flipsBySample(c);
  const open = all.filter(([sid]) => !heldOut(sid));
  const held = all.filter(([sid]) => heldOut(sid));
  const flip = ([sid, fs]: [string, EvalFlip[]]) => {
    const s = c.samples.find((x) => x.sampleId === sid);
    return (
      <div key={sid}>
        <h3>
          #{s?.prNumber} {s?.title}{" "}
          <span className="small-text">
            {deltaText(recallDelta(s?.recallA ?? null, s?.recallB ?? null))} points
          </span>
        </h3>
        <ul>
          {fs.map((f) => (
            <li key={f.commentId}>
              comment <span className="data">{f.commentId}</span>:{" "}
              <span className={f.direction === "up" ? "agree" : "disagree"}>
                {flipText(f)}
              </span>
            </li>
          ))}
        </ul>
      </div>
    );
  };
  return (
    <>
      <h2>Flips</h2>
      <FlipCount flips={open.flatMap(([, fs]) => fs)} />
      {held.length > 0 && (
        <p className="mute small-text">Samples held out are not counted here, but below.</p>
      )}
      {open.map(flip)}
      {held.length > 0 && (
        <HeldOut>
          <FlipCount flips={held.flatMap(([, fs]) => fs)} />
          {held.map(flip)}
        </HeldOut>
      )}
    </>
  );
}

export function EvalComparePage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "" } = useParams();
  const [params] = useSearchParams();
  const a = params.get("a") ?? "";
  const b = params.get("b") ?? "";
  const force = params.get("force") === "true";
  const [suspect, setSuspect] = useState(true);
  // The one 409 of a comparison: runs of two versions, which may be compared anyway.
  const [mismatch, setMismatch] = useState(false);
  const fetch = useCallback(
    () =>
      api.evalCompare(owner, name, a, b, suspect, force).then(
        (c) => {
          setMismatch(false);
          return c;
        },
        (err: unknown) => {
          setMismatch(err instanceof ApiError && err.status === 409);
          throw err;
        },
      ),
    [owner, name, a, b, suspect, force],
  );
  const { data: c, error } = useLoad(fetch, onUnauthorized);
  const forced = `?a=${encodeURIComponent(a)}&b=${encodeURIComponent(b)}&force=true`;
  return (
    <>
      <EvalCrumbs owner={owner} name={name} here="Compare" />
      <h1>Two eval runs compared</h1>
      {error !== null && (
        <p className="error">
          {error}
          {mismatch && !force && (
            <>
              {" "}
              <Link to={forced}>Compare them anyway</Link>, over the samples both have.
            </>
          )}
        </p>
      )}
      <label className="check">
        <input
          type="checkbox"
          checked={suspect}
          onChange={(e) => setSuspect(e.target.checked)}
        />{" "}
        Count the samples the leak check flagged in either run
      </label>
      {c !== null && (
        <>
          {!c.sameVersion && (
            <p className="notice warn-notice small-text">
              The runs are of different versions of the set: only the samples both have are
              compared, in the aggregates as comment by comment.
              {c.labelsVersion !== undefined &&
                ` Both are scored by the labels of version ${c.labelsVersion}, the newer one, over the comments both versions have, so their own pages may say otherwise.`}
            </p>
          )}
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th scope="col" />
                  <th scope="col">
                    A <span className="data">{c.a.id}</span> {c.a.label}
                  </th>
                  <th scope="col">
                    B <span className="data">{c.b.id}</span> {c.b.label}
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr>
                  <th scope="row">Rubric</th>
                  <td className="data">{c.a.rubricSha ?? "none"}</td>
                  <td className="data">{c.b.rubricSha ?? "none"}</td>
                </tr>
                <tr>
                  <th scope="row">Reviews' model</th>
                  <td className="data">{c.a.model ?? "default"}</td>
                  <td className="data">{c.b.model ?? "default"}</td>
                </tr>
                <tr>
                  <th scope="row">Recall of substantive comments</th>
                  <td>
                    <Recall t={c.a.aggregate.substantive} />
                    <Interval i={c.a.recallInterval?.substantive} />
                  </td>
                  <td>
                    <Recall t={c.b.aggregate.substantive} />
                    <Interval i={c.b.recallInterval?.substantive} />{" "}
                    <span className="small-text">
                      {deltaText(
                        recallDelta(
                          c.a.aggregate.substantive.recall,
                          c.b.aggregate.substantive.recall,
                        ),
                      )}{" "}
                      points {differenceText(c.difference?.substantive)}
                    </span>
                  </td>
                </tr>
                <tr>
                  <th scope="row">Recall of all comments</th>
                  <td>
                    <Recall t={c.a.aggregate.overall} />
                    <Interval i={c.a.recallInterval?.overall} />
                  </td>
                  <td>
                    <Recall t={c.b.aggregate.overall} />
                    <Interval i={c.b.recallInterval?.overall} />{" "}
                    <span className="small-text">
                      {deltaText(
                        recallDelta(c.a.aggregate.overall.recall, c.b.aggregate.overall.recall),
                      )}{" "}
                      points {differenceText(c.difference?.overall)}
                    </span>
                  </td>
                </tr>
                <tr>
                  <th scope="row">Agent comments that caught something</th>
                  <td>{caughtText(c.a.aggregate)}</td>
                  <td>{caughtText(c.b.aggregate)}</td>
                </tr>
                <tr>
                  <th scope="row">Other agent comments valid</th>
                  <td>{shareText(c.a.aggregate.extras.valid, c.a.aggregate.extras.total)}</td>
                  <td>{shareText(c.b.aggregate.extras.valid, c.b.aggregate.extras.total)}</td>
                </tr>
              </tbody>
            </table>
          </div>
          <Flips c={c} />
          {(c.onlyA.length > 0 || c.onlyB.length > 0) && (
            <p className="mute small-text">
              Only in A: {c.onlyA.length}; only in B: {c.onlyB.length}.
            </p>
          )}
        </>
      )}
    </>
  );
}