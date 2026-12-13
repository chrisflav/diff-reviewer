import { useId, useState } from "react";
import type { StatsDay } from "../api";
import { counted, lastDays, yearSummary, yearWeeks } from "../stats";

const W = 720;
const H = 160;
const PAD = { left: 32, right: 8, top: 10, bottom: 24 };

/**
 * The operator's reviews per day over the last `days` days, a bar a day, today the last: inline
 * SVG, as the calibration chart is. Point at a bar for its figures; the table under it says the
 * same.
 */
export function DailyChart({
  daily,
  today,
  days = 30,
}: {
  daily: StatsDay[];
  today: string;
  days?: number;
}) {
  const pts = lastDays(daily, today, days);
  const titleId = useId();
  const [hover, setHover] = useState<number | null>(null);
  const top = Math.max(1, ...pts.map((p) => p.reviews));
  // A round step for the axis: 1, 2, 5, 10, 20, …
  const step = [1, 2, 5].flatMap((m) => [m, m * 10, m * 100]).sort((a, b) => a - b)
    .find((s) => top / s <= 4) ?? Math.ceil(top / 4);
  const max = Math.ceil(top / step) * step;
  const iw = W - PAD.left - PAD.right;
  const ih = H - PAD.top - PAD.bottom;
  const slot = iw / pts.length;
  const y = (v: number) => PAD.top + ih - (v / max) * ih;
  const h = hover === null ? null : (pts[hover] ?? null);
  const ticks: number[] = [];
  for (let t = 0; t <= max; t += step) ticks.push(t);

  return (
    <figure className="stats-chart">
      <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img" aria-labelledby={titleId}
        onMouseLeave={() => setHover(null)}>
        <title id={titleId}>{`Your reviews per day over the last ${days} days, today last`}</title>
        {ticks.map((t) => (
          <g key={t}>
            <line x1={PAD.left} x2={W - PAD.right} y1={y(t)} y2={y(t)} className="grid" />
            <text x={PAD.left - 6} y={y(t) + 4} className="axis" textAnchor="end">
              {t}
            </text>
          </g>
        ))}
        {pts.map((p, i) => (
          <g key={p.date}>
            {p.reviews > 0 && (
              <rect x={PAD.left + i * slot + slot * 0.15} y={y(p.reviews)} width={slot * 0.7}
                height={y(0) - y(p.reviews)} className={hover === i ? "bar active" : "bar"} />
            )}
            <rect x={PAD.left + i * slot} y={PAD.top} width={slot} height={ih} className="hit"
              onMouseEnter={() => setHover(i)} />
          </g>
        ))}
        <text x={PAD.left} y={H - 6} className="axis">
          {pts[0]?.date}
        </text>
        <text x={W - PAD.right} y={H - 6} className="axis" textAnchor="end">
          today
        </text>
      </svg>
      <p className="chart-tip small-text" aria-live="polite">
        {h === null ? (
          <span className="mute">Point at a day for its figures.</span>
        ) : (
          <>
            <span className="data">{h.date}</span>: {counted(h.reviews, "review", "reviews")} on{" "}
            {counted(h.pulls, "pull request", "pull requests")}; everybody's{" "}
            {counted(h.allReviews, "review", "reviews")} on{" "}
            {counted(h.allPulls, "pull request", "pull requests")}
          </>
        )}
      </p>
      <details className="chart-table">
        <summary>The chart as a table</summary>
        <div className="table-scroll">
          <table className="stats">
            <thead>
              <tr>
                <th scope="col">Day</th>
                <th scope="col">Your reviews</th>
                <th scope="col">Your pull requests</th>
                <th scope="col">Everybody's reviews</th>
                <th scope="col">Pull requests reviewed</th>
              </tr>
            </thead>
            <tbody>
              {pts.map((p) => (
                <tr key={p.date}>
                  <th scope="row" className="data">{p.date}</th>
                  <td className="data">{p.reviews}</td>
                  <td className="data">{p.pulls}</td>
                  <td className="data">{p.allReviews}</td>
                  <td className="data">{p.allPulls}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </details>
    </figure>
  );
}

const CELL = 11;
const GAP = 2;

/** The operator's year, a square a day as GitHub draws one: darker, more reviews that day. */
export function YearMap({ daily, today }: { daily: StatsDay[]; today: string }) {
  const weeks = yearWeeks(daily, today);
  const busy = lastDays(daily, today, 365).filter((d) => d.reviews > 0);
  const summary = yearSummary(daily, today);
  const titleId = useId();
  const descId = useId();
  const [hover, setHover] = useState<{ date: string; reviews: number } | null>(null);
  const w = weeks.length * (CELL + GAP);
  const h = 7 * (CELL + GAP);
  return (
    <figure className="stats-year">
      <div className="table-scroll">
        <svg viewBox={`0 0 ${w} ${h}`} width={w} height={h} className="year-map" role="img"
          aria-labelledby={titleId} aria-describedby={descId} onMouseLeave={() => setHover(null)}>
          <title id={titleId}>Your reviews per day over the last 365 days, a column a week</title>
          <desc id={descId}>{summary}</desc>
          {weeks.map((week, x) =>
            week.map((d, yi) =>
              d === null ? null : (
                <rect key={d.date} x={x * (CELL + GAP)} y={yi * (CELL + GAP)} width={CELL}
                  height={CELL} rx={2} className={`day l${d.level}`}
                  onMouseEnter={() => setHover(d)} />
              ),
            ),
          )}
        </svg>
      </div>
      <p className="chart-tip small-text" aria-live="polite">
        {hover === null ? (
          <span className="mute">A square a day, Sunday at the top; darker, more of your reviews.</span>
        ) : (
          <>
            <span className="data">{hover.date}</span>: {counted(hover.reviews, "review", "reviews")}
          </>
        )}
      </p>
      <p className="small-text">{summary}</p>
      {busy.length > 0 && (
        <details className="chart-table">
          <summary>The days with reviews as a table</summary>
          <div className="table-scroll">
            <table className="stats">
              <thead>
                <tr>
                  <th scope="col">Day</th>
                  <th scope="col">Your reviews</th>
                  <th scope="col">Your pull requests</th>
                </tr>
              </thead>
              <tbody>
                {busy.map((d) => (
                  <tr key={d.date}>
                    <th scope="row" className="data">{d.date}</th>
                    <td className="data">{d.reviews}</td>
                    <td className="data">{d.pulls}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}
    </figure>
  );
}