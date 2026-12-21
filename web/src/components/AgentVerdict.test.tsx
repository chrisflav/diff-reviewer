import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import type { AgentReview } from "../api";
import { AgentVerdict } from "./AgentVerdict";

const review: AgentReview = {
  state: "current",
  approves: false,
  jobId: "r1",
  runFor: null,
  status: "draft",
  headSha: "aaaa",
  decision: "request_changes",
  comments: 2,
  severities: { major: 1, nit: 1 },
  incrementalSince: null,
  outcome: null,
  before: null,
  others: [],
  newestRejected: false,
  partial: false,
  mayBeOutdated: false,
};

const html = (r: AgentReview | null | undefined) =>
  renderToStaticMarkup(
    <MemoryRouter>
      <AgentVerdict review={r} />
    </MemoryRouter>,
  );

describe("AgentVerdict", () => {
  it("says the verdict in words and links to the job", () => {
    const out = html(review);
    expect(out).toContain("agent: request changes");
    expect(out).toContain("2 comments: 1 major");
    expect(out).toContain('href="/jobs/r1"');
    expect(out).toContain("v-request_changes");
  });

  it("links an agent run to the job it ran for", () => {
    expect(html({ ...review, runFor: "j1" })).toContain('href="/jobs/j1"');
  });

  it("is nothing without an agent review", () => {
    expect(html(null)).toBe("");
    expect(html(undefined)).toBe("");
  });
});