import { useCallback, useMemo, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import {
  api,
  githubLink,
  UnauthorizedError,
  type PullChanges,
  type TimelineEvent,
  statusText,
} from "../api";
import { AgentVerdict } from "../components/AgentVerdict";
import { DiffView } from "../components/DiffView";
import { LabelChips } from "../components/PullRef";
import {
  baseMovedText,
  changesSummary,
  compareUrl,
  notesByKind,
  nothingChanged,
} from "../changes";
import { parseDiff } from "../diff";
import {
  addressedText,
  age,
  ciOf,
  eventText,
  threadStatusText,
  threadsByReview,
  type ReviewGroup,
} from "../inbox";
import { ownReviews, pullUrl } from "../pull";
import { placeComments } from "../review";
import { useLoad } from "../useLoad";

const stateText: Record<string, string> = {
  waitingForMe: "Waiting for you",
  requested: "Your review is requested",
  assigned: "Assigned to you",
  mentioned: "You were mentioned",
  waitingOnAuthor: "Waiting on the author",
  approved: "You approved it",
  merged: "Merged",
  closed: "Closed",
  none: "Not yours to act on",
};

export function PullPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "", number = "" } = useParams();
  const n = Number(number);
  const navigate = useNavigate();
  const fetchPull = useCallback(
    () => api.pull(owner, name, n),
    [owner, name, n],
  );
  const {
    data: pull,
    error,
    setError,
    setData,
  } = useLoad(fetchPull, onUnauthorized);
  const [busy, setBusy] = useState<"refresh" | "review" | null>(null);
  const [changes, setChanges] = useState<PullChanges | null>(null);
  const [changesError, setChangesError] = useState<string | null>(null);
  const [loadingChanges, setLoadingChanges] = useState(false);
  const now = Date.now();

  const fail = (err: unknown, set: (m: string) => void) => {
    if (err instanceof UnauthorizedError) onUnauthorized();
    else set(err instanceof Error ? err.message : String(err));
  };

  const refresh = () => {
    setBusy("refresh");
    api
      .refreshPull(owner, name, n)
      .then(setData)
      .catch((e: unknown) => fail(e, setError))
      .finally(() => setBusy(null));
  };

  const review = () => {
    if (pull === null) return;
    setBusy("review");
    api
      // A person's review, with nothing queued: the agent is run from the job's page.
      .createJob(owner, name, n, pull.headSha, false)
      .then((j) => navigate(`/jobs/${encodeURIComponent(j.id)}`))
      .catch((e: unknown) => {
        // The pull request moved on, or was closed: the server says so.
        fail(e, setError);
        setBusy(null);
      });
  };

  const loadChanges = () => {
    setLoadingChanges(true);
    setChangesError(null);
    api
      .pullChanges(owner, name, n)
      .then(setChanges)
      .catch((e: unknown) => fail(e, setChangesError))
      .finally(() => setLoadingChanges(false));
  };

  const groups = useMemo(
    () => (pull === null ? [] : threadsByReview(pull.threads, pull.events)),
    [pull],
  );

  if (pull === null)
    return (
      <>
        <p className="crumbs">
          <Link to="/">Inbox</Link>
        </p>
        {error !== null ? (
          <>
            <p className="error">{error}</p>
            {error.includes("not in the inbox") && (
              <button type="button" onClick={refresh} disabled={busy !== null}>
                Read it from GitHub
              </button>
            )}
          </>
        ) : (
          <p className="mute">Loading…</p>
        )}
      </>
    );

  const ci = ciOf(pull.ci);
  const own = ownReviews(pull.jobs, pull.headSha);
  const liveJob = own.current ?? undefined;

  return (
    <>
      <p className="crumbs">
        <Link to="/">Inbox</Link> / {pull.owner}/{pull.name}#{pull.number}
      </p>
      <h1>
        {pull.title}{" "}
        {githubLink(pull.url) !== null && (
          <a
            className="external-mark"
            href={githubLink(pull.url) ?? undefined}
            target="_blank"
            rel="noopener noreferrer"
            title="On GitHub"
            aria-label="On GitHub (opens in a new tab)"
          >
            ↗
          </a>
        )}
      </h1>
      {error !== null && <p className="error">{error}</p>}

      <dl className="facts">
        <dt>State</dt>
        <dd>
          <span className={`inbox-state st-${pull.state}`}>
            {stateText[pull.state] ?? pull.state}
          </span>
          {pull.reasons.length > 0 && (
            <ul className="reasons">
              {pull.reasons.map((r, i) => (
                <li key={i}>
                  {githubLink(r.url) !== null ? (
                    <a
                      href={githubLink(r.url) ?? undefined}
                      target="_blank"
                      rel="noopener noreferrer"
                    >
                      {r.text}
                    </a>
                  ) : (
                    r.text
                  )}{" "}
                  {r.at !== null && (
                    <span className="mute data" title={r.at}>
                      {age(r.at, now)} ago
                    </span>
                  )}
                </li>
              ))}
            </ul>
          )}
        </dd>
        <dt>Author</dt>
        <dd className="data">{pull.author}</dd>
        <dt>GitHub</dt>
        <dd>
          {pull.prState}
          {pull.draft && ", draft"} · checks{" "}
          <span className={`ci ci-${ci.tone}`}>{ci.text}</span>
          {pull.headSha !== null && (
            <>
              {" "}
              · head <span className="data">{pull.headSha.slice(0, 10)}</span>
            </>
          )}
        </dd>
        {pull.agentReview != null && (
          <>
            <dt>Agent</dt>
            <dd>
              <AgentVerdict review={pull.agentReview} pullUrlOf={pull.url} />
            </dd>
          </>
        )}
        <dt>Labels</dt>
        <dd>
          {pull.labels.length === 0 ? <span className="mute">none</span> : null}
          <LabelChips labels={pull.labels} />
        </dd>
        <dt>Triggers</dt>
        <dd>
          <span className="data">
            {pull.reReviewTriggers.join(", ") || "none"}
          </span>{" "}
          <Link className="small-text" to={`/repos/${pull.owner}/${pull.name}`}>
            settings
          </Link>
        </dd>
        <dt>Read</dt>
        <dd className="mute">
          <span className="data" title={pull.syncedAt ?? undefined}>
            {pull.syncedAt === null
              ? "never"
              : `${age(pull.syncedAt, now)} ago`}
          </span>
          {pull.dirty &&
            " (changed on GitHub since; read again on the next pass)"}
          {pull.error !== null && <span className="error"> {pull.error}</span>}
        </dd>
      </dl>

      <p className="actions">
        {liveJob !== undefined ? (
          <Link
            className="button"
            to={`/jobs/${encodeURIComponent(liveJob.id)}`}
          >
            Review: {liveJob.status}
          </Link>
        ) : (
          <button
            type="button"
            onClick={review}
            disabled={
              busy !== null || pull.prState !== "open" || pull.headSha === null
            }
          >
            {busy === "review" ? "Opening…" : "Review"}
          </button>
        )}
        <button
          type="button"
          className="ghost"
          onClick={refresh}
          disabled={busy !== null}
        >
          {busy === "refresh" ? "Reading…" : "Read from GitHub now"}
        </button>
      </p>
      {own.earlier.length > 0 && (
        <p className="mute small-text">
          Earlier review{own.earlier.length === 1 ? "" : "s"}, of a head the pull request has
          left:{" "}
          {own.earlier.map((j, i) => (
            <span key={j.id}>
              {i > 0 && ", "}
              <Link to={`/jobs/${encodeURIComponent(j.id)}`}>
                {statusText(j)} at{" "}
                <span className="data">{(j.headSha ?? "?").slice(0, 10)}</span>
              </Link>
            </span>
          ))}
        </p>
      )}

      <h2 id="threads-h">Your comments</h2>
      {groups.length === 0 ? (
        <p className="mute">You started no review thread here.</p>
      ) : (
        groups.map((g, i) => (
          <ThreadGroup key={g.review?.id ?? `loose-${i}`} group={g} now={now} />
        ))
      )}

      <h2 id="changes-h">Changes since your last review</h2>
      {pull.lastReview === null ? (
        <p className="mute">You have not reviewed it.</p>
      ) : changes === null ? (
        <>
          <p className="mute small-text">
            Your last review was of{" "}
            <span className="data">
              {pull.lastReview.commit?.slice(0, 10) ?? "an unknown commit"}
            </span>
            , {age(pull.lastReview.at, now)} ago.
          </p>
          <button type="button" onClick={loadChanges} disabled={loadingChanges}>
            {loadingChanges ? "Loading…" : "Show the diff"}
          </button>
          {changesError !== null && <p className="error">{changesError}</p>}
        </>
      ) : (
        <Changes
          changes={changes}
          owner={pull.owner}
          name={pull.name}
          number={pull.number}
        />
      )}

      <h2 id="timeline-h">Timeline</h2>
      {pull.truncated && (
        <p className="mute small-text">
          GitHub has more than was read: the timeline shows the last 100 events.
        </p>
      )}
      <ol className="timeline" aria-labelledby="timeline-h">
        {pull.events.map((e, i) => (
          <Event key={i} event={e} now={now} />
        ))}
      </ol>

      {pull.jobs.length > 0 && (
        <>
          <h2>Reviews</h2>
          <ul className="plain">
            {pull.jobs.map((j) => (
              <li key={j.id}>
                <Link to={`/jobs/${encodeURIComponent(j.id)}`}>{j.id}</Link>{" "}
                <span className={`status s-${j.status}`}>{statusText(j)}</span>{" "}
                <span className="data mute">
                  {j.headSha?.slice(0, 10) ?? ""}
                </span>{" "}
                <span className="mute">{age(j.updatedAt, now)} ago</span>
              </li>
            ))}
          </ul>
        </>
      )}
    </>
  );
}

function Event({ event: e, now }: { event: TimelineEvent; now: number }) {
  const cls = ["event", `ev-${e.kind}`];
  if (e.mine) cls.push("mine");
  if (e.jobId !== null) cls.push("agent");
  return (
    <li className={cls.join(" ")}>
      <span className="when data mute" title={e.at}>
        {age(e.at, now)}
      </span>
      <span className="what">
        <span className="data">{e.actor || "someone"}</span> {eventText(e)}
        {e.mine && <span className="tag">you</span>}
        {e.jobId !== null && (
          <>
            {" "}
            <Link
              className="tag agent-tag"
              to={`/jobs/${encodeURIComponent(e.jobId)}`}
            >
              agent review
            </Link>
          </>
        )}
        {githubLink(e.url) !== null && (
          <a
            className="external-mark"
            href={githubLink(e.url) ?? undefined}
            target="_blank"
            rel="noopener noreferrer"
            aria-label="On GitHub (opens in a new tab)"
          >
            ↗
          </a>
        )}
        {e.body !== null && e.body !== "" && e.kind !== "commit" && (
          <span className="event-body body">{e.body}</span>
        )}
      </span>
    </li>
  );
}

function ThreadGroup({ group: g, now }: { group: ReviewGroup; now: number }) {
  return (
    <section className="thread-group">
      <h3>
        {g.review === null ? (
          "Threads of an earlier review"
        ) : (
          <>
            Review {age(g.review.at, now)} ago{" "}
            <span className="mute">({eventText(g.review)})</span>
            {g.review.jobId !== null && (
              <Link
                className="tag agent-tag"
                to={`/jobs/${encodeURIComponent(g.review.jobId)}`}
              >
                agent review
              </Link>
            )}
          </>
        )}
      </h3>
      <ul className="threads">
        {g.threads.map((t) => {
          const first = t.comments[0];
          const rest = t.comments.slice(1);
          return (
            <li key={t.id} className={`thread th-${t.status ?? "none"}`}>
              <div className="thread-head">
                <span className={`thread-status ts-${t.status ?? "none"}`}>
                  {t.status === null ? "—" : threadStatusText[t.status]}
                  {t.status === "replied" &&
                    t.repliedBy !== null &&
                    ` (${t.repliedBy})`}
                  {t.status === "resolved" &&
                    t.resolvedBy !== null &&
                    ` by ${t.resolvedBy}`}
                </span>{" "}
                <span className="data">
                  {t.path}:{t.line ?? t.originalLine ?? "?"}
                </span>
                {first !== undefined && githubLink(first.url) !== null && (
                  <a
                    className="external-mark"
                    href={githubLink(first.url) ?? undefined}
                    target="_blank"
                    rel="noopener noreferrer"
                    aria-label="On GitHub (opens in a new tab)"
                  >
                    ↗
                  </a>
                )}
              </div>
              {first !== undefined && <p className="body">{first.body}</p>}
              {rest.length > 0 && (
                <ul className="replies">
                  {rest.map((c) => (
                    <li key={c.id}>
                      <span className="data">{c.author}</span>{" "}
                      <span className="mute">{age(c.at, now)} ago</span>
                      <p className="body">{c.body}</p>
                    </li>
                  ))}
                </ul>
              )}
              {t.truncated && (
                <p className="mute small-text">
                  Replies between the first and the latest are on GitHub only.
                </p>
              )}
              {t.assessment !== null && (
                <p
                  className={`assessment as-${String(t.assessment.addressed)}`}
                >
                  Agent: <strong>{addressedText(t.assessment)}</strong>
                  {t.assessment.note !== "" && <> — {t.assessment.note}</>}{" "}
                  <Link
                    className="small-text"
                    to={`/jobs/${encodeURIComponent(t.assessment.jobId)}`}
                  >
                    job
                  </Link>
                </p>
              )}
            </li>
          );
        })}
      </ul>
    </section>
  );
}

function Changes({
  changes,
  owner,
  name,
  number,
}: {
  changes: PullChanges;
  owner: string;
  name: string;
  number: number;
}) {
  const pull = pullUrl(owner, name, number);
  const files_ = pull === null ? null : `${pull}/files`;
  const files = useMemo(() => parseDiff(changes.diff), [changes.diff]);
  const placement = useMemo(() => placeComments(files, []), [files]);
  const noop = () => {};
  const moved = baseMovedText(changes);
  const { shown, hidden } = notesByKind(changes);
  const compare = compareUrl(owner, name, changes.since, changes.head);
  const onGitHub =
    compare === null ? null : (
      <a href={compare} target="_blank" rel="noopener noreferrer">
        open the comparison on GitHub
      </a>
    );
  return (
    <>
      <p className="mute small-text">
        <span className="data">{changes.since.slice(0, 10)}</span> →{" "}
        <span className="data">{changes.head.slice(0, 10)}</span>:{" "}
        {changesSummary(changes)}
      </p>
      {moved !== null && <p className="notice">{moved}</p>}
      {(changes.tooLarge ?? null) !== null && (
        <p className="notice warn-notice">
          Too large to show here: {changes.tooLarge}.{" "}
          {files_ !== null && (
            <a href={files_} target="_blank" rel="noopener noreferrer">
              Open the pull request's changes on GitHub
            </a>
          )}
        </p>
      )}
      {hidden.length > 0 && (
        <div className="notice warn-notice">
          <p>
            Not shown here{onGitHub !== null && <> ({onGitHub})</>}:
          </p>
          <ul className="plain">
            {hidden.map((f) => (
              <li key={f.path}>
                <span className="data">{f.path}</span>: {f.detail}
              </li>
            ))}
          </ul>
        </div>
      )}
      {shown.length > 0 && (
        <ul className="plain mute small-text">
          {shown.map((f) => (
            <li key={`${f.kind}:${f.path}`}>
              <span className="data">{f.path}</span>: {f.detail}
            </li>
          ))}
        </ul>
      )}
      {nothingChanged(changes) && changes.status !== "identical" && (
        <p className="mute">The author changed nothing of the pull request's own since.</p>
      )}
      {changes.commits.length > 0 && (
        <ul className="plain commits">
          {changes.commits.map((c) => (
            <li key={c.sha}>
              <span className="data">{c.sha.slice(0, 7)}</span> {c.message}
            </li>
          ))}
        </ul>
      )}
      {changes.commitsCut === true && (
        <p className="mute small-text">
          GitHub lists only the newest commits: some of the pull request's are not listed here.
        </p>
      )}
      {files.length > 0 && (
        <DiffView
          files={files}
          placement={placement}
          editable={false}
          canAdd={false}
          selection={null}
          onSelect={noop}
          onRangeChange={noop}
          actions={{
            update: noop,
            remove: noop,
            add: noop,
            cancelSelection: noop,
          }}
          suggestionSeed={() => null}
        />
      )}
    </>
  );
}