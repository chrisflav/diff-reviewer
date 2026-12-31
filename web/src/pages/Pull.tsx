import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import {
  Link,
  Navigate,
  useLocation,
  useNavigate,
  useParams,
  useSearchParams,
} from "react-router-dom";
import {
  api,
  ApiError,
  githubLink,
  UnauthorizedError,
  type InboxJob,
  type InboxPull,
  type Job,
  type PullChanges,
  type TimelineEvent,
  statusText,
} from "../api";
import { AgentVerdict } from "../components/AgentVerdict";
import { DiffView } from "../components/DiffView";
import { PullHeader } from "../components/PullHeader";
import { ReviewNavBar, useReviewNav } from "../components/ReviewNav";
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
  eventText,
  threadStatusText,
  threadsByReview,
  type ReviewGroup,
} from "../inbox";
import { pullUrl } from "../pull";
import { pullKey, typing } from "../reviewNav";
import { JobView, type PullTab } from "./Job";
import { pullPath } from "./Inbox";
import { placeComments } from "../review";
import { useLoad } from "../useLoad";
import { Body } from "../components/CodeBlock";

/** A review of the pull request as its page lists it, newest first. */
type ListedJob = InboxJob;

/** The reviews of the pull request a person posts: its agent runs are part of them. */
function reviewsOf(jobs: InboxJob[]): ListedJob[] {
  return jobs
    .filter((j) => j.kind === "review" && (j.runFor ?? null) === null)
    .sort((x, y) => y.createdAt.localeCompare(x.createdAt));
}

/** The tabs of a pull request's page: the end of each one's path, and its key. */
const tabs: { tab: PullTab; path: string; key: string }[] = [
  { tab: "review", path: "", key: "1" },
  { tab: "conversation", path: "/conversation", key: "2" },
  { tab: "reviews", path: "/reviews", key: "3" },
];

function tabOf(param: string | undefined): PullTab | null {
  if (param === undefined) return "review";
  return param === "conversation" || param === "reviews" ? param : null;
}

/**
 * `/pulls/:owner/:name/:number[/conversation|/reviews]`: the pull request's page, and the one
 * page of its review, in three tabs under one header, each its own address. *Review*: the current
 * review — the review of its head that stands (`POST /api/v1/open`, an empty draft when there is
 * none) — edited and posted here; `?job=<id>` shows another of its reviews in its place, saying
 * so. *Conversation*: what the inbox read of it on GitHub (why it is in the inbox, the operator's
 * comments, the changes since their last review, the timeline). *Reviews*: its other reviews,
 * and the revisions of the one shown. The review stays mounted on the other tabs, its edits with
 * it; each tab keeps its scroll position; `1`, `2` and `3` switch.
 */
export function PullPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "", number = "" } = useParams();
  // Keyed by the pull request: nothing one pull request's page holds may reach another's.
  return (
    <PullTabs key={`${owner}/${name}#${number}`} onUnauthorized={onUnauthorized} />
  );
}

function PullTabs({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "", number = "", tab: tabParam } = useParams();
  const n = Number(number);
  const tab = tabOf(tabParam);
  const location = useLocation();
  const navigate = useNavigate();
  const [params, setParams] = useSearchParams();
  const asked = params.get("job");
  const fetchPull = useCallback(() => api.pull(owner, name, n), [owner, name, n]);
  const {
    data: pull,
    error: pullError,
    setError: setPullError,
    setData: setPull,
    reload: reloadPull,
  } = useLoad(fetchPull, onUnauthorized);
  // The current review: undefined while it is asked for, null when there is none.
  const [current, setCurrent] = useState<Job | null | undefined>(undefined);
  const [currentError, setCurrentError] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    setCurrent(undefined);
    setCurrentError(null);
    api
      .open(`${owner}/${name}#${n}`)
      .then((j) => {
        if (live) setCurrent(j);
      })
      .catch((e: unknown) => {
        if (!live) return;
        if (e instanceof UnauthorizedError) return onUnauthorized();
        setCurrent(null);
        setCurrentError(e instanceof ApiError ? e.message : String(e));
      });
    return () => {
      live = false;
    };
  }, [owner, name, n, onUnauthorized]);
  // The review shown taken over: the person's draft is the current review, shown in its place, and
  // the agent's job is its run, no longer one of the pull request's reviews.
  const tookOver = useCallback(
    (draft: Job) => {
      setCurrent(draft);
      setParams(
        (p) => {
          p.delete("job");
          return p;
        },
        { replace: true },
      );
      reloadPull();
    },
    [setParams, reloadPull],
  );
  // The current review named: the page's own address is the plain one.
  useEffect(() => {
    if (asked !== null && current != null && asked === current.id)
      setParams((p) => {
        p.delete("job");
        return p;
      }, { replace: true });
  }, [asked, current, setParams]);

  const here = pullPath(owner, name, n);
  const tabPath = tabs.find((t) => t.tab === tab)?.path ?? "";
  const shownId = asked ?? (current === undefined ? null : (current?.id ?? null));
  const nav = useReviewNav(
    [pullKey(owner, name, n), ...(shownId === null ? [] : [`job:${shownId}`])],
    tabPath,
  );
  const crumbs = nav !== null ? <ReviewNavBar nav={nav} /> : <Link to="/">Inbox</Link>;

  // `1`, `2`, `3`: the tabs, as `j` and `k` move on, never while typing.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (typing(e) || e.shiftKey || e.ctrlKey || e.metaKey || e.altKey) return;
      const to = tabs.find((t) => t.key === e.key);
      if (to === undefined || to.tab === tab) return;
      e.preventDefault();
      navigate(`${here}${to.path}${location.search}`);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [tab, here, location.search, navigate]);

  // Each tab's scroll position, taken back to when the tab is.
  const scrolls = useRef<Partial<Record<PullTab, number>>>({});
  const shownTab = useRef(tab);
  useEffect(() => {
    const onScroll = () => {
      if (shownTab.current !== null) scrolls.current[shownTab.current] = window.scrollY;
    };
    window.addEventListener("scroll", onScroll, { passive: true });
    return () => window.removeEventListener("scroll", onScroll);
  }, []);
  useLayoutEffect(() => {
    if (shownTab.current === tab || tab === null) return;
    shownTab.current = tab;
    window.scrollTo(0, scrolls.current[tab] ?? 0);
  }, [tab]);

  // Where the review shown, a page of its own, says what it is in the header, and its revisions.
  const [statusSlot, setStatusSlot] = useState<HTMLElement | null>(null);
  const [historySlot, setHistorySlot] = useState<HTMLElement | null>(null);

  if (tab === null) return <Navigate replace to={`${here}${location.search}`} />;

  const now = Date.now();
  const reviews = reviewsOf(pull?.jobs ?? []);
  const currentId = current?.id ?? null;
  const isCurrent = shownId !== null && shownId === currentId;
  const others = reviews.filter((j) => j.id !== currentId);
  // The operator's comments: their threads, and those the author answered and they did not.
  const threads = (pull?.threads ?? []).filter((t) => t.mine);
  const replied = threads.filter((t) => t.status === "replied").length;

  const refresh = (done: () => void) =>
    api
      .refreshPull(owner, name, n)
      .then(setPull)
      .catch((e: unknown) => {
        if (e instanceof UnauthorizedError) onUnauthorized();
        else setPullError(e instanceof Error ? e.message : String(e));
      })
      .finally(done);

  const label = (t: PullTab): ReactNode =>
    t === "review" ? (
      "Review"
    ) : t === "conversation" ? (
      <>
        Conversation
        {pull !== null && threads.length > 0 && (
          <span className="tab-count">
            {" "}
            ({threads.length}
            {replied > 0 && (
              <>
                {" · "}
                {replied}
                <span className="tab-long"> unanswered</span>
              </>
            )}
            )
          </span>
        )}
      </>
    ) : (
      <>
        Reviews
        {pull !== null && <span className="tab-count"> ({others.length})</span>}
      </>
    );
  const tabTitle: Record<PullTab, string> = {
    review: "The review shown, and the diff (1)",
    conversation: `On GitHub: why it is yours, your comments${replied > 0 ? ` (${replied} the author replied to, unanswered)` : ""}, the changes since your last review, the timeline (2)`,
    reviews: "The pull request's other reviews, and the revisions of the one shown (3)",
  };
  const tabBar = (
    <nav className="pull-tabs" aria-label="The pull request's page">
      {tabs.map((t) => (
        <Link
          key={t.tab}
          to={`${here}${t.path}${location.search}`}
          aria-current={t.tab === tab ? "page" : undefined}
          title={tabTitle[t.tab]}
        >
          {label(t.tab)}
        </Link>
      ))}
    </nav>
  );

  return (
    <>
      <PullHeader
        pull={{
          owner,
          name,
          number: n,
          title: pull?.title ?? current?.title ?? null,
          labels: pull?.labels ?? current?.labels ?? null,
          prBody: current?.prBody ?? null,
          headSha: pull?.headSha ?? current?.headSha ?? null,
        }}
        gh={pull}
        crumbs={crumbs}
        review={
          shownId !== null ? (
            <span ref={setStatusSlot} />
          ) : current === undefined ? (
            <span className="mute">Opening the review…</span>
          ) : (
            <>
              Current review: <span className="mute">none</span>
            </>
          )
        }
        tabs={tabBar}
      />
      <div className="pull-tab" hidden={tab !== "review"}>
        {currentError !== null && <p className="notice warn-notice">{currentError}</p>}
        {shownId !== null && (
          <JobView
            key={shownId}
            id={shownId}
            onUnauthorized={onUnauthorized}
            inPull={{
              shownAs: current === undefined || isCurrent ? "Current review" : "This review",
              tab,
              statusSlot,
              historySlot,
              top: (job: Job) =>
                current !== undefined &&
                !isCurrent && (
                  <OtherReviewBanner
                    job={job}
                    current={current}
                    head={pull?.headSha ?? null}
                    here={here}
                  />
                ),
              onTakenOver: tookOver,
            }}
          />
        )}
      </div>
      <div className="pull-tab" hidden={tab !== "conversation"}>
        <PullHistory pull={pull} error={pullError} refresh={refresh} now={now} />
      </div>
      <div className="pull-tab" hidden={tab !== "reviews"}>
        <EarlierReviews
          reviews={others}
          shownId={shownId}
          head={pull?.headSha ?? current?.headSha ?? null}
          here={here}
          known={pull !== null}
          now={now}
        />
        <div ref={setHistorySlot} />
      </div>
    </>
  );
}

/** Says that the review shown is not the pull request's current one, and leads back to it. */
function OtherReviewBanner({
  job,
  current,
  head,
  here,
}: {
  job: Job;
  current: Job | null;
  head: string | null;
  here: string;
}) {
  const now = head ?? current?.headSha ?? null;
  const ofEarlierHead = now !== null && job.headSha !== null && job.headSha !== now;
  return (
    <div className="notice warn-notice other-review" role="note">
      <p>
        <strong>Not the current review.</strong>{" "}
        {ofEarlierHead ? (
          <>
            An earlier review, of head{" "}
            <span className="data">{(job.headSha ?? "").slice(0, 10)}</span>; the pull request is at{" "}
            <span className="data">{(now ?? "").slice(0, 10)}</span> now.
          </>
        ) : (
          <>Another review of the pull request's head, {statusText(job)}.</>
        )}{" "}
        {job.status === "posted"
          ? "It was posted; it is kept here as it was."
          : "What it holds is not posted unless you post it from here."}
      </p>
      <p>
        {current !== null ? (
          <Link to={here}>
            ← The current review ({statusText(current)}, of head{" "}
            <span className="data">{(current.headSha ?? "").slice(0, 10)}</span>)
          </Link>
        ) : (
          <Link to={here}>← The pull request</Link>
        )}
      </p>
    </div>
  );
}

/** The pull request's reviews but the current one, each opening in its place. */
function EarlierReviews({
  reviews,
  shownId,
  head,
  here,
  known,
  now,
}: {
  reviews: ListedJob[];
  shownId: string | null;
  head: string | null;
  here: string;
  known: boolean;
  now: number;
}) {
  if (!known) return <p className="mute">Loading…</p>;
  if (reviews.length === 0)
    return (
      <section className="earlier-reviews" aria-labelledby="earlier-h">
        <h2 id="earlier-h" className="small-heading">
          Earlier reviews
        </h2>
        <p className="mute">None: the current review is the pull request's only one.</p>
      </section>
    );
  return (
    <section className="earlier-reviews" aria-labelledby="earlier-h">
      <h2 id="earlier-h" className="small-heading">
        Earlier reviews <span className="mute">({reviews.length})</span>
      </h2>
      <ul className="plain">
        {reviews.map((j) => {
          const shown = j.id === shownId;
          return (
            <li key={j.id} className={shown ? "shown" : undefined}>
              <span className={`status s-${j.status}`}>{statusText(j)}</span>{" "}
              <Link
                to={`${here}?job=${encodeURIComponent(j.id)}`}
                aria-current={shown ? "page" : undefined}
              >
                {head !== null && j.headSha === head ? "of this head" : "of an earlier head"}{" "}
                <span className="data">{(j.headSha ?? "?").slice(0, 10)}</span>
              </Link>{" "}
              <span className="mute small-text">{age(j.createdAt, now)} ago</span>
              {shown && <span className="tag">shown</span>}
            </li>
          );
        })}
      </ul>
    </section>
  );
}

/** What the inbox read of the pull request on GitHub, below its review. */
function PullHistory({
  pull,
  error,
  refresh,
  now,
}: {
  pull: InboxPull | null;
  error: string | null;
  refresh: (done: () => void) => void;
  now: number;
}) {
  const [busy, setBusy] = useState(false);
  const [changes, setChanges] = useState<PullChanges | null>(null);
  const [changesError, setChangesError] = useState<string | null>(null);
  const [loadingChanges, setLoadingChanges] = useState(false);
  const groups = useMemo(
    () => (pull === null ? [] : threadsByReview(pull.threads, pull.events)),
    [pull],
  );
  const read = () => {
    setBusy(true);
    refresh(() => setBusy(false));
  };
  const loadChanges = () => {
    if (pull === null) return;
    setLoadingChanges(true);
    setChangesError(null);
    api
      .pullChanges(pull.owner, pull.name, pull.number)
      .then(setChanges)
      .catch((e: unknown) => setChangesError(e instanceof Error ? e.message : String(e)))
      .finally(() => setLoadingChanges(false));
  };
  const readButton = (
    <button type="button" className="ghost" onClick={read} disabled={busy}>
      {busy ? "Reading…" : "Read from GitHub now"}
    </button>
  );
  return (
    <section className="pull-github" aria-labelledby="github-h">
      <h2 id="github-h">On GitHub</h2>
      {pull === null ? (
        error !== null ? (
          <>
            <p className="mute">{error}</p>
            {readButton}
          </>
        ) : (
          <p className="mute">Loading…</p>
        )
      ) : (
        <>
          <dl className="facts">
            {pull.reasons.length > 0 && (
              <>
                <dt>Why</dt>
                <dd>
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
                </dd>
              </>
            )}
            {pull.agentReview != null && (
              <>
                <dt>Agent</dt>
                <dd>
                  <AgentVerdict review={pull.agentReview} pullUrlOf={pull.url} />
                </dd>
              </>
            )}
            <dt>Triggers</dt>
            <dd>
              <span className="data">{pull.reReviewTriggers.join(", ") || "none"}</span>{" "}
              <Link className="small-text" to={`/repos/${pull.owner}/${pull.name}`}>
                settings
              </Link>
            </dd>
            <dt>Read</dt>
            <dd className="mute">
              <span className="data" title={pull.syncedAt ?? undefined}>
                {pull.syncedAt === null ? "never" : `${age(pull.syncedAt, now)} ago`}
              </span>
              {pull.dirty && " (changed on GitHub since; read again on the next pass)"}
              {pull.error !== null && <span className="error"> {pull.error}</span>}{" "}
              {readButton}
            </dd>
          </dl>
          {error !== null && <p className="error">{error}</p>}

          <h3 id="threads-h">Your comments</h3>
          {groups.length === 0 ? (
            <p className="mute">You started no review thread here.</p>
          ) : (
            groups.map((g, i) => (
              <ThreadGroup key={g.review?.id ?? `loose-${i}`} group={g} now={now} />
            ))
          )}

          <h3 id="changes-h">Changes since your last review</h3>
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
            <Changes changes={changes} owner={pull.owner} name={pull.name} number={pull.number} />
          )}

          <h3 id="timeline-h">Timeline</h3>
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
        </>
      )}
    </section>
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
              {first !== undefined && <Body text={first.body} path={t.path} />}
              {rest.length > 0 && (
                <ul className="replies">
                  {rest.map((c) => (
                    <li key={c.id}>
                      <span className="data">{c.author}</span>{" "}
                      <span className="mute">{age(c.at, now)} ago</span>
                      <Body text={c.body} path={t.path} />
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