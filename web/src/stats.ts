import type {
  StatsBoard,
  StatsDay,
  StatsEntry,
  StatsSync,
  StatsWindow,
  StatsWindowId,
} from "./api";

/** The windows, as the page names them. */
export const statsWindows: { id: StatsWindowId; label: string }[] = [
  { id: "today", label: "Today" },
  { id: "7d", label: "7 days" },
  { id: "30d", label: "30 days" },
  { id: "365d", label: "365 days" },
];

export function windowOf(windows: StatsWindow[], id: StatsWindowId): StatsWindow | null {
  return windows.find((w) => w.id === id) ?? null;
}

/** A share as a percentage, to one place: `12.5%`; `—` for none. */
export function formatShare(share: number | null): string {
  if (share === null) return "—";
  return `${(Math.round(share * 1000) / 10).toFixed(1)}%`;
}

/** `n` with its noun, singular for one: `1 review`, `3 reviews`. */
export function counted(n: number, one: string, many: string): string {
  return `${n} ${n === 1 ? one : many}`;
}

/** A row of the leaderboard: the entry, whether it is the operator's, and whether places are
 *  skipped before it (the operator's, outside the first ten). */
export interface BoardRow {
  entry: StatsEntry;
  mine: boolean;
  gap: boolean;
}

/** The board's rows: the first ten, the operator's marked, and theirs after them when they are
 *  not among them. */
export function boardRows(board: StatsBoard, login: string | null): BoardRow[] {
  const rows = board.top.map((entry) => ({
    entry,
    mine: login !== null && entry.login === login,
    gap: false,
  }));
  const me = board.me;
  if (me !== null && !rows.some((r) => r.mine)) {
    const last = board.top[board.top.length - 1];
    rows.push({ entry: me, mine: true, gap: last === undefined || me.rank > last.rank + 1 });
  }
  return rows;
}

const DAY_MS = 86_400_000;

/** The date `days` days before `date` (`YYYY-MM-DD`), in UTC. */
export function daysBefore(date: string, days: number): string {
  return new Date(Date.parse(`${date}T00:00:00Z`) - days * DAY_MS).toISOString().slice(0, 10);
}

/** The last `n` days up to `today`, oldest first, each with its counts: 0 for a day with none. */
export function lastDays(daily: StatsDay[], today: string, n: number): StatsDay[] {
  const byDate = new Map(daily.map((d) => [d.date, d]));
  const out: StatsDay[] = [];
  for (let i = n - 1; i >= 0; i--) {
    const date = daysBefore(today, i);
    out.push(byDate.get(date) ?? { date, reviews: 0, pulls: 0, allReviews: 0, allPulls: 0 });
  }
  return out;
}

/** A day of the year's map: its reviews, and how dark it is drawn, 0 (none) to 4. */
export interface MapDay {
  date: string;
  reviews: number;
  level: 0 | 1 | 2 | 3 | 4;
}

/**
 * The year's days up to `today` in weeks, as GitHub draws a year: a column a week, Sunday at the
 * top, the first week padded with `null` before the year starts. A day with reviews is shaded by
 * where its count stands among the counts the year's days have, in quarters, so that one busy day
 * does not wash out the rest.
 */
export function yearWeeks(daily: StatsDay[], today: string, n = 365): (MapDay | null)[][] {
  const days = lastDays(daily, today, n);
  const counts = [...new Set(days.map((d) => d.reviews).filter((r) => r > 0))].sort(
    (a, b) => a - b,
  );
  const level = (r: number): MapDay["level"] => {
    if (r === 0) return 0;
    if (counts.length < 2) return 4;
    const at = counts.indexOf(r) / (counts.length - 1);
    return (1 + Math.min(3, Math.floor(at * 4))) as MapDay["level"];
  };
  const first = days[0];
  const pad = first === undefined ? 0 : new Date(`${first.date}T00:00:00Z`).getUTCDay();
  const cells: (MapDay | null)[] = Array.from({ length: pad }, () => null);
  for (const d of days) cells.push({ date: d.date, reviews: d.reviews, level: level(d.reviews) });
  const weeks: (MapDay | null)[][] = [];
  for (let i = 0; i < cells.length; i += 7) weeks.push(cells.slice(i, i + 7));
  return weeks;
}

/** What the sync of a repository says, in a line, and whether it is a warning; `syncOn` whether
 *  the workers keep the statistics at all. */
export function syncText(sync: StatsSync, syncOn = true): { text: string; warn: boolean } {
  const kept = counted(sync.reviewsKept, "review", "reviews");
  const skipped = sync.skipped ?? [];
  const steppedPast =
    skipped.length === 0
      ? ""
      : ` GitHub would not answer for ${counted(skipped.length, "pull request", "pull requests")}, stepped past without their reviews: ${skipped.map((p) => `#${p.number}`).join(", ")}.`;
  if (!syncOn)
    return {
      text: `The sync is off (no GitHub token, or --stats-pages-per-pass 0): the numbers are those of ${kept} read before.`,
      warn: true,
    };
  if (sync.error !== null) {
    if (sync.refused)
      return {
        text: `The sync is refused, and the numbers are those of ${kept} read before: ${sync.error}`,
        warn: true,
      };
    if (sync.resetAt !== null)
      return {
        // The reserve's pause says until when itself.
        text: sync.error.startsWith("paused until")
          ? `P${sync.error.slice(1)}`
          : `Paused until ${sync.resetAt}: ${sync.error}`,
        warn: true,
      };
    return {
      text: `The last read failed${sync.retryAt === null ? "" : `, tried again at ${sync.retryAt}`}: ${sync.error}`,
      warn: true,
    };
  }
  if (!sync.backfilled) {
    if (sync.backfilledThrough === null)
      return { text: "Not read from GitHub yet: the last year is read a few pages a minute.", warn: false };
    return {
      text: `Reading the last year from GitHub: back to ${sync.backfilledThrough.slice(0, 10)} so far, ${kept}. Until it is done, the longer windows count less than there was.${steppedPast}`,
      warn: false,
    };
  }
  return {
    text: `From GitHub, ${kept}, up to date as of ${sync.syncedAt ?? "—"}${sync.walking ? "; reading what changed since" : ""}.${steppedPast}`,
    warn: skipped.length > 0,
  };
}

/** The operator's place in a window: `#3 of 41`, or `—` when they reviewed nothing in it. */
export function rankText(me: StatsEntry | null, reviewers: number): string {
  return me === null ? "—" : `#${me.rank} of ${reviewers}`;
}

/** The tile's last line: the operator's place by what the leaderboard ranks by, and everybody's
 *  count of it. */
export function tileRank(w: StatsWindow, by: "reviews" | "pulls"): string {
  const me = by === "pulls" ? w.byPulls.me : w.byReviews.me;
  const all =
    by === "pulls"
      ? counted(w.total.pulls, "pull request", "pull requests")
      : counted(w.total.reviews, "review", "reviews");
  return me === null ? `of ${all}` : `${rankText(me, w.total.reviewers)} · of ${all}`;
}

/** The year in a sentence, for those who do not see its squares: the reviews, on how many days,
 *  and the busiest day. */
export function yearSummary(daily: StatsDay[], today: string, n = 365): string {
  const days = lastDays(daily, today, n).filter((d) => d.reviews > 0);
  if (days.length === 0) return `No reviews of yours in the last ${n} days.`;
  const total = days.reduce((a, d) => a + d.reviews, 0);
  const busiest = days.reduce((a, d) => (d.reviews > a.reviews ? d : a));
  return `${counted(total, "review", "reviews")} in the last ${n} days, on ${counted(days.length, "day", "days")}; the busiest, ${busiest.date}, with ${busiest.reviews}.`;
}