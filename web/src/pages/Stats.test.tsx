import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { StatsEntry, StatsWindow } from "../api";
import { DailyChart, YearMap } from "../components/StatsCharts";
import { Leaderboard } from "./Stats";

const entry = (rank: number, login: string, reviews: number): StatsEntry => ({
  rank,
  login,
  reviews,
  pulls: reviews - 1,
  reviewShare: reviews / 200,
  pullShare: (reviews - 1) / 100,
});

const top = Array.from({ length: 10 }, (_, i) => entry(i + 1, `r${i}`, 30 - i));

const window: StatsWindow = {
  id: "7d",
  days: 7,
  since: "2026-12-07T00:00:00Z",
  mine: { reviews: 4, pulls: 3 },
  total: { reviews: 200, pulls: 100, reviewers: 25 },
  byReviews: { top, me: entry(14, "chrisflav", 4) },
  byPulls: { top: [entry(1, "chrisflav", 4)], me: entry(1, "chrisflav", 4) },
};

describe("the leaderboard", () => {
  it("shows the first ten, then the operator, marked, with their share", () => {
    const html = renderToStaticMarkup(<Leaderboard window={window} login="chrisflav" by="reviews" />);
    expect(html).toContain("Reviewers, 7 days, by reviews");
    expect(html.match(/<tr/g)).toHaveLength(13);
    expect(html).toContain('<tr class="mine gap">');
    expect(html).toContain("chrisflav<span class=\"tag\">you</span>");
    expect(html).toContain("2.0%");
    expect(html).toContain("Everybody (25 reviewers)");
  });

  it("ranks by pull requests when asked", () => {
    const html = renderToStaticMarkup(<Leaderboard window={window} login="chrisflav" by="pulls" />);
    expect(html).toContain("by pull requests");
    expect(html).toContain('<tr class="mine">');
    expect(html).not.toContain("gap");
  });
});

describe("the charts", () => {
  const daily = [{ date: "2026-12-12", reviews: 3, pulls: 2, allReviews: 9, allPulls: 5 }];

  it("draws a bar for each day with reviews, and the days as a table", () => {
    const html = renderToStaticMarkup(<DailyChart daily={daily} today="2026-12-13" />);
    expect(html.match(/class="bar"/g)).toHaveLength(1);
    expect(html.match(/<tr>/g)).toHaveLength(31);
    expect(html).toContain("2026-11-14");
  });

  it("draws a square for each day of the year", () => {
    const html = renderToStaticMarkup(<YearMap daily={daily} today="2026-12-13" />);
    expect(html.match(/class="day l/g)).toHaveLength(365);
    expect(html).toContain("3 reviews in the last 365 days, on 1 day; the busiest, 2026-12-12");
    expect(html).toContain("The days with reviews as a table");
  });
});