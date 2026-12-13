import { Link } from "react-router-dom";
import type { Job, PickerCandidate, PickerPick } from "../api";
import { outcomeText } from "../rules";

/**
 * A discovery rule's picker job (API 1.15.0): what it was given, what it picked and why, and the
 * review jobs its picks became. Never posted, and moved by no person.
 */
export function PickerView({
  job,
  error,
  reload,
}: {
  job: Job;
  error: string | null;
  reload: () => void;
}) {
  const p = job.picker;
  const byNumber = new Map((p?.candidates ?? []).map((c) => [c.number, c]));
  const pull = (n: number) => `https://github.com/${job.owner}/${job.name}/pull/${n}`;
  return (
    <>
      <p className="crumbs">
        <Link to="/jobs?kind=picker">Picker jobs</Link>
      </p>
      <h1>
        {job.owner}/{job.name}: picker{" "}
        <span className={`status s-${job.status}`}>{job.status}</span>
      </h1>
      {error !== null && <p className="error">{error}</p>}
      <div className="notice calibration-notice">
        <p>
          <strong>A discovery rule's picker: never posted.</strong> An agent was given the open pull
          requests its rule matched and picks the few to review now, each with a reason; the
          platform then makes a review job of each pick, within the rule's daily cap and the
          platform's. A picker that fails makes nothing: run its rule again for another.
        </p>
      </div>
      <dl className="facts">
        <dt>Job</dt>
        <dd className="data">{job.id}</dd>
        <dt>Rule</dt>
        <dd>
          {p?.ruleId == null ? (
            <span className="mute">—</span>
          ) : (
            <Link
              to={`/repos/${encodeURIComponent(job.owner)}/${encodeURIComponent(job.name)}`}
            >
              {p.ruleName ?? `a deleted rule (${p.ruleId})`}
            </Link>
          )}
        </dd>
        <dt>Picks at most</dt>
        <dd className="data">{p?.n ?? "—"}</dd>
        <dt>Criteria</dt>
        <dd>
          {p?.criteria == null || p.criteria === "" ? (
            <span className="mute">none</span>
          ) : (
            <span className="body">{p.criteria}</span>
          )}
        </dd>
        <dt>Queue entry</dt>
        <dd className="data">{job.queueEntry ?? "—"}</dd>
        <dt>Updated</dt>
        <dd className="data">{job.updatedAt}</dd>
        {p?.settledAt != null && (
          <>
            <dt>Picks made into jobs</dt>
            <dd className="data">{p.settledAt}</dd>
          </>
        )}
      </dl>
      {job.error !== null && <p className="warn">{job.error}</p>}
      <p className="actions">
        <button type="button" className="ghost small" onClick={reload}>
          Reload
        </button>
      </p>

      <h2>Picks</h2>
      {p === undefined ? (
        <p className="mute">The server did not answer the picker's details.</p>
      ) : p.picks.length === 0 ? (
        <p className="mute">
          {job.status === "draft" || p.settledAt !== null
            ? "It picked none."
            : "None yet: the agent has not submitted."}
        </p>
      ) : (
        <ol className="picks">
          {p.picks.map((k) => (
            <PickItem key={k.number} pick={k} cand={byNumber.get(k.number)} href={pull(k.number)} />
          ))}
        </ol>
      )}
      {p?.summary != null && p.summary !== "" && (
        <p>
          <span className="mute">Its rationale: </span>
          <span className="body">{p.summary}</span>
        </p>
      )}

      <h2>Candidates ({p?.candidates.length ?? 0})</h2>
      <details>
        <summary className="small-text">What it was given, as it was given</summary>
        <ul className="candidates">
          {(p?.candidates ?? []).map((c) => (
            <CandidateItem key={c.number} cand={c} href={pull(c.number)} />
          ))}
        </ul>
      </details>
      {p?.reviewing != null && p.reviewing.length > 0 && (
        <>
          <h2>Under review when it was made</h2>
          <ul className="small-text">
            {p.reviewing.map((r) => (
              <li key={r.jobId}>
                <Link to={`/jobs/${encodeURIComponent(r.jobId)}`}>#{r.number}</Link>{" "}
                {r.title ?? ""} <span className={`status s-${r.status}`}>{r.status}</span>
              </li>
            ))}
          </ul>
        </>
      )}
    </>
  );
}

function PickItem({
  pick,
  cand,
  href,
}: {
  pick: PickerPick;
  cand: PickerCandidate | undefined;
  href: string;
}) {
  return (
    <li>
      <a href={href} target="_blank" rel="noreferrer">
        #{pick.number}
      </a>{" "}
      {cand?.title ?? ""} <span className="body">— {pick.reason}</span>
      <div className="small-text">
        {pick.outcome === null ? (
          <span className="mute">Not made into a review job yet.</span>
        ) : (
          <>
            {outcomeText(pick.outcome)}
            {pick.jobId !== null && (
              <>
                {" "}
                <Link to={`/jobs/${encodeURIComponent(pick.jobId)}`}>its review job</Link>
              </>
            )}
            {pick.note !== null && <span className="mute"> ({pick.note})</span>}
          </>
        )}
      </div>
    </li>
  );
}

function CandidateItem({ cand, href }: { cand: PickerCandidate; href: string }) {
  const c = cand;
  return (
    <li>
      <a href={href} target="_blank" rel="noreferrer">
        #{c.number}
      </a>{" "}
      {c.title} <span className="mute">by {c.author}</span>
      {c.labels.map((l) => (
        <span key={l} className="tag">
          {l}
        </span>
      ))}
      <div className="mute small-text">
        {c.additions === null ? "size unknown" : `+${c.additions} −${c.deletions ?? 0}`},{" "}
        {c.changedFiles ?? "?"} files; opened {c.createdAt}, updated {c.updatedAt}
        {c.inbox !== null && `; in your inbox: ${c.inbox}`}
      </div>
      {c.description !== "" && (
        <details>
          <summary className="small-text">Description</summary>
          <p className="body small-text">{c.description}</p>
        </details>
      )}
    </li>
  );
}