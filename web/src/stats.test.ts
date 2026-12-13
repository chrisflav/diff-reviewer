import { describe, expect, it } from "vitest";
import type { StatsBoard, StatsEntry, StatsSync } from "./api";
import {
  boardRows,
  daysBefore,
  formatShare,
  lastDays,
  rankText,
  syncText,
  yearWeeks,
} from "./stats";

const entry = (rank: number, login: string, reviews = 10): StatsEntry => ({
  rank,
  login,
  reviews,
  pulls: reviews,
  reviewShare: 0.1,
  pullShare: 0.2,
});

const sync = (over: Partial<StatsSync> = {}): StatsSync => ({
  syncedAt: "2026-12-13T10:00:00Z",
  syncedThrough: "2026-12-13T09:00:00Z",
  backfilled: true,
  backfilledThrough: "2025-12-14T00:00:00Z",
  walking: false,
  walkStartedAt: null,
  walkUntil: null,
  error: null,
  refused: false,
  resetAt: null,
  retryAt: null,
  reviewsKept: 1234,
  ...over,
});

describe("the leaderboard", () => {
  const top = Array.from({ length: 10 }, (_, i) => entry(i + 1, `r${i}`));

  it("marks the operator among the first ten", () => {
    const board: StatsBoard = { top, me: top[3]! };
    const rows = boardRows(board, "r3");
    expect(rows).toHaveLength(10);
    expect(rows.filter((r) => r.mine).map((r) => r.entry.login)).toEqual(["r3"]);
  });

  it("adds the operator outside them, after a gap", () => {
    const rows = boardRows({ top, me: entry(14, "chrisflav", 2) }, "chrisflav");
    expect(rows).toHaveLength(11);
    expect(rows[10]).toMatchObject({ mine: true, gap: true, entry: { rank: 14 } });
  });

  it("has no gap for the next place", () => {
    const rows = boardRows({ top, me: entry(11, "chrisflav", 2) }, "chrisflav");
    expect(rows[10]?.gap).toBe(false);
  });

  it("shows nobody extra when the operator did not review", () => {
    expect(boardRows({ top, me: null }, "chrisflav")).toHaveLength(10);
    expect(boardRows({ top, me: null }, null).some((r) => r.mine)).toBe(false);
  });

  it("says the place and the share", () => {
    expect(rankText(entry(3, "chrisflav"), 41)).toBe("#3 of 41");
    expect(rankText(null, 41)).toBe("—");
    expect(formatShare(0.1234)).toBe("12.3%");
    expect(formatShare(1)).toBe("100.0%");
    expect(formatShare(null)).toBe("—");
  });
});

describe("the days", () => {
  it("counts back in UTC, across a month and a year", () => {
    expect(daysBefore("2026-03-01", 1)).toBe("2026-02-28");
    expect(daysBefore("2026-01-01", 1)).toBe("2025-12-31");
  });

  it("fills the days without reviews", () => {
    const days = lastDays(
      [{ date: "2026-12-12", reviews: 3, pulls: 2, allReviews: 9, allPulls: 5 }],
      "2026-12-13",
      3,
    );
    expect(days.map((d) => [d.date, d.reviews])).toEqual([
      ["2026-12-11", 0],
      ["2026-12-12", 3],
      ["2026-12-13", 0],
    ]);
  });

  it("draws the year a week a column, Sunday first, shaded by quarters", () => {
    const daily = [
      { date: "2026-12-13", reviews: 40, pulls: 4, allReviews: 40, allPulls: 4 },
      { date: "2026-12-12", reviews: 1, pulls: 1, allReviews: 1, allPulls: 1 },
    ];
    const weeks = yearWeeks(daily, "2026-12-13");
    const cells = weeks.flat();
    expect(cells.filter((c) => c !== null)).toHaveLength(365);
    // 2026-12-13 is a Sunday: the last week starts with it.
    expect(weeks[weeks.length - 1]?.[0]?.date).toBe("2026-12-13");
    expect(cells.find((c) => c?.date === "2026-12-13")?.level).toBe(4);
    expect(cells.find((c) => c?.date === "2026-12-12")?.level).toBe(1);
    expect(cells.find((c) => c?.date === "2026-12-11")?.level).toBe(0);
    expect(weeks.every((w) => w.length <= 7)).toBe(true);
  });
});

describe("the sync", () => {
  it("says a refusal, with why", () => {
    const s = syncText(sync({ error: "the GitHub proxy refused the request (403)", refused: true }));
    expect(s.warn).toBe(true);
    expect(s.text).toContain("refused");
    expect(s.text).toContain("1234 reviews");
  });

  it("says a pause until GitHub's reset", () => {
    const s = syncText(sync({ error: "paused", resetAt: "2026-12-13T11:00:00Z" }));
    expect(s.text).toBe("Paused until 2026-12-13T11:00:00Z: paused");
  });

  it("says how far the backfill has got", () => {
    const s = syncText(sync({ backfilled: false, walking: true, backfilledThrough: "2026-06-01T12:00:00Z" }));
    expect(s.warn).toBe(false);
    expect(s.text).toContain("back to 2026-06-01");
  });

  it("says it is up to date", () => {
    expect(syncText(sync()).text).toContain("up to date as of 2026-12-13T10:00:00Z");
    expect(syncText(sync({ backfilled: false, backfilledThrough: null })).text).toContain(
      "Not read from GitHub yet",
    );
  });
});