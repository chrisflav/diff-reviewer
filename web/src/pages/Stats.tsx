import { useCallback } from "react";
import { useSearchParams } from "react-router-dom";
import { api, type StatsRepo, type StatsWindow, type StatsWindowId } from "../api";
import { DailyChart, YearMap } from "../components/StatsCharts";
import {
  boardRows,
  counted,
  formatShare,
  rankText,
  statsWindows,
  syncText,
  windowOf,
} from "../stats";
import { useLoad } from "../useLoad";

type RankBy = "reviews" | "pulls";

export function StatsPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const [params, setParams] = useSearchParams();
  const win = windowOfParam(params.get("window"));
  const by: RankBy = params.get("by") === "pulls" ? "pulls" : "reviews";
  const fetchStats = useCallback(() => api.stats(), []);
  const { data, error, reload } = useLoad(fetchStats, onUnauthorized);

  const set = (k: string, v: string | null) =>
    setParams(
      (p) => {
        const n = new URLSearchParams(p);
        if (v === null) n.delete(k);
        else n.set(k, v);
        return n;
      },
      { replace: true },
    );

  return (
    <>
      <h1>Statistics</h1>
      <p className="mute small-text">
        Pull request reviews on GitHub, whatever wrote them, by day in UTC. A review counts when it
        was submitted on someone else's pull request by a person; replies in threads alone, and
        bots, do not. Pull requests are counted once however many times they were reviewed.
      </p>
      {error !== null && <p className="error">{error}</p>}
      {data?.note !== undefined && <p className="notice warn-notice">{data.note}</p>}
      {data === null ? (
        <p className="mute">Loading…</p>
      ) : data.repos.length === 0 ? (
        <p className="mute">No repository is registered.</p>
      ) : (
        <>
          <div className="tabs" role="tablist" aria-label="Leaderboard window">
            {statsWindows.map((w) => (
              <button
                key={w.id}
                type="button"
                role="tab"
                aria-selected={win === w.id}
                className={win === w.id ? "tab active" : "tab"}
                onClick={() => set("window", w.id === "30d" ? null : w.id)}
              >
                {w.label}
              </button>
            ))}
            <label className="rank-by small-text">
              Rank by{" "}
              <select value={by} onChange={(e) => set("by", e.target.value === "pulls" ? "pulls" : null)}>
                <option value="reviews">reviews</option>
                <option value="pulls">pull requests</option>
              </select>
            </label>
            <button type="button" className="ghost small" onClick={reload}>
              Reload
            </button>
          </div>
          {data.repos.map((r) => (
            <RepoStats
              key={`${r.owner}/${r.name}`}
              repo={r}
              login={data.login}
              today={data.today}
              win={win}
              by={by}
            />
          ))}
        </>
      )}
    </>
  );
}

function RepoStats({
  repo,
  login,
  today,
  win,
  by,
}: {
  repo: StatsRepo;
  login: string | null;
  today: string;
  win: StatsWindowId;
  by: RankBy;
}) {
  const sync = syncText(repo.sync);
  const w = windowOf(repo.windows, win);
  return (
    <section className="stats-repo">
      <h2>
        {repo.owner}/{repo.name}
      </h2>
      <p className={sync.warn ? "notice warn-notice small-text" : "mute small-text"}>{sync.text}</p>
      <dl className="stats-tiles">
        {statsWindows.map(({ id, label }) => {
          const x = windowOf(repo.windows, id);
          if (x === null) return null;
          return (
            <div key={id} className={id === win ? "tile active" : "tile"}>
              <dt>{label}</dt>
              <dd className="big">{counted(x.mine.reviews, "review", "reviews")}</dd>
              <dd>on {counted(x.mine.pulls, "pull request", "pull requests")}</dd>
              <dd className="mute small-text">
                {x.byReviews.me === null
                  ? `of ${counted(x.total.reviews, "review", "reviews")}`
                  : `${rankText(x.byReviews.me, x.total.reviewers)} · of ${counted(x.total.reviews, "review", "reviews")}`}
              </dd>
            </div>
          );
        })}
      </dl>
      <h3>Your last 30 days</h3>
      <DailyChart daily={repo.daily} today={today} />
      <h3>Your year</h3>
      <YearMap daily={repo.daily} today={today} />
      {w !== null && <Leaderboard window={w} login={login} by={by} />}
    </section>
  );
}

export function Leaderboard({
  window: w,
  login,
  by,
}: {
  window: StatsWindow;
  login: string | null;
  by: RankBy;
}) {
  const board = by === "pulls" ? w.byPulls : w.byReviews;
  const rows = boardRows(board, login);
  const label = statsWindows.find((x) => x.id === w.id)?.label ?? w.id;
  return (
    <>
      <h3>
        Reviewers, {label.toLowerCase()}, by {by === "pulls" ? "pull requests" : "reviews"}
      </h3>
      {rows.length === 0 ? (
        <p className="mute">Nobody reviewed in this window.</p>
      ) : (
        <div className="table-scroll">
          <table className="stats leaderboard">
            <thead>
              <tr>
                <th scope="col">Rank</th>
                <th scope="col">Reviewer</th>
                <th scope="col">Reviews</th>
                <th scope="col">Share</th>
                <th scope="col">Pull requests</th>
                <th scope="col">Share</th>
              </tr>
            </thead>
            <tbody>
              {rows.map(({ entry: e, mine, gap }) => (
                <tr key={e.login} className={[mine ? "mine" : "", gap ? "gap" : ""].join(" ").trim() || undefined}>
                  <td className="data">{e.rank}</td>
                  <th scope="row" className="data">
                    {e.login}
                    {mine && <span className="tag">you</span>}
                  </th>
                  <td className="data">{e.reviews}</td>
                  <td className="data mute">{formatShare(e.reviewShare)}</td>
                  <td className="data">{e.pulls}</td>
                  <td className="data mute">{formatShare(e.pullShare)}</td>
                </tr>
              ))}
            </tbody>
            <tfoot>
              <tr>
                <td />
                <th scope="row">Everybody ({counted(w.total.reviewers, "reviewer", "reviewers")})</th>
                <td className="data">{w.total.reviews}</td>
                <td />
                <td className="data">{w.total.pulls}</td>
                <td />
              </tr>
            </tfoot>
          </table>
        </div>
      )}
    </>
  );
}

function windowOfParam(w: string | null): StatsWindowId {
  return statsWindows.some((x) => x.id === w) ? (w as StatsWindowId) : "30d";
}