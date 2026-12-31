import { describe, expect, it } from "vitest";
import {
  accept,
  agentSummaryOf,
  anchorLabel,
  canTakeOver,
  endedRunIds,
  isProposed,
  liveRun,
  noteFate,
  noteFree,
  noteProblem,
  notesByLine,
  openNoteCount,
  proposalCount,
  runBlocker,
  takeOverLatest,
  withoutSummary,
} from "./agentRuns";
import type { AgentNote, AgentRun, InlineComment, Job } from "./api";
import { ApiError, jobMoves } from "./api";

const job: Job = {
  id: "j",
  owner: "o",
  name: "n",
  prNumber: 1,
  headSha: "aaaa",
  status: "draft",
  queueEntry: null,
  review: null,
  reviewError: null,
  version: 3,
  createdAt: "",
  updatedAt: "",
  baseSha: null,
  title: null,
  prBody: null,
  error: null,
  prType: null,
  attempts: 0,
  postStartedAt: null,
  postedUrl: null,
  postNote: null,
  postedReview: null,
  rubricSha: null,
  rubricVersion: null,
  directPosts: 0,
  postDirect: false,
  kind: "review",
  agentRuns: [],
};

const run = (status: string, id = "r"): AgentRun => ({
  id,
  status,
  headSha: "aaaa",
  error: null,
  attempts: 0,
  queueEntry: null,
  createdAt: "",
  updatedAt: "",
});

const note = (more: Partial<AgentNote> = {}): AgentNote => ({
  id: "n",
  owner: "o",
  name: "n",
  prNumber: 1,
  jobId: "j",
  headSha: "aaaa",
  scope: "all",
  body: "Look here.",
  anchor: null,
  runJob: null,
  createdAt: "2026-01-01T00:00:00Z",
  deletedAt: null,
  ...more,
});

const comment = (more: Partial<InlineComment> = {}): InlineComment => ({
  file: "A.lean",
  start_line: 2,
  end_line: 2,
  body: "Why?",
  ...more,
});

describe("agent runs", () => {
  it("runs the agent on a draft with nothing under way", () => {
    expect(runBlocker(job, false)).toBeNull();
    expect(runBlocker(job, true)).toMatch(/save or discard/);
    expect(runBlocker({ ...job, status: "approved" }, false)).toMatch(/on a draft/);
    expect(runBlocker({ ...job, runFor: "p" }, false)).toMatch(/is an agent run/);
    expect(runBlocker({ ...job, kind: "calibration" }, false)).toMatch(/only a review/);
    expect(runBlocker({ ...job, postStartedAt: "t" }, false)).toMatch(/reached GitHub/);
  });

  it("one run at a time, and again once it ended", () => {
    const busy = { ...job, agentRuns: [run("queued", "r2"), run("failed", "r1")] };
    expect(liveRun(busy)?.id).toBe("r2");
    expect(runBlocker(busy, false)).toMatch(/under way \(queued\)/);
    const done = { ...job, agentRuns: [run("merged", "r2"), run("failed", "r1")] };
    expect(liveRun(done)).toBeNull();
    expect(runBlocker(done, false)).toBeNull();
    // A run whose review waits to go in is under way too.
    expect(liveRun({ ...job, agentRuns: [run("draft")] })?.status).toBe("draft");
  });

  it("a run is never moved by a person", () => {
    expect(jobMoves({ kind: "review", status: "draft", runFor: "p" })).toEqual([]);
    // A draft is posted, not approved (API 1.33.0).
    expect(jobMoves({ kind: "review", status: "draft" })).not.toContain("approved");
    expect(jobMoves({ kind: "review", status: "draft" })).toContain("rejected");
  });
});

describe("the agent's proposals", () => {
  it("are marked until accepted", () => {
    const mine = comment();
    const theirs = comment({ origin: "agent", id: "a1" });
    expect(isProposed(mine)).toBe(false);
    expect(isProposed(theirs)).toBe(true);
    expect(isProposed(accept(theirs))).toBe(false);
    expect(accept(theirs).id).toBe("a1");
    expect(accept(mine)).toBe(mine);
    expect(proposalCount({ comments: [mine, theirs, theirs] })).toBe(2);
  });

  it("the agent's summary is read, and set aside", () => {
    const r = {
      decision: "request_changes",
      body: "Mine.",
      comments: [],
      agentSummary: {
        run: "r1",
        decision: "approve",
        body: "Theirs.",
        added: 2,
        repeats: 1,
        dropped: 0,
      },
    };
    expect(agentSummaryOf(r)).toEqual({
      readable: true,
      run: "r1",
      decision: "approve",
      body: "Theirs.",
      added: 2,
      repeats: 1,
      dropped: 0,
    });
    // As the server counts it: an offer that does not read is still one, to be set aside.
    expect(agentSummaryOf({ agentSummary: { body: 1 } })?.readable).toBe(false);
    expect(agentSummaryOf({ agentSummary: { body: "x", decision: "merge" } })).toMatchObject({
      readable: false,
      decision: "comment",
      body: "",
    });
    expect(agentSummaryOf({ agentSummary: null })?.readable).toBe(false);
    expect(agentSummaryOf({ agentSummary: "Theirs." })?.readable).toBe(false);
    expect(agentSummaryOf({})).toBeNull();
    expect("agentSummary" in withoutSummary(r)).toBe(false);
    expect(withoutSummary(r).body).toBe("Mine.");
  });
});

describe("notes for the agent", () => {
  it("are checked before they are sent", () => {
    expect(noteProblem("  ")).toMatch(/says something/);
    expect(noteProblem("x".repeat(4001))).toMatch(/at most 4000/);
    expect(noteProblem("Look at the proofs.")).toBeNull();
  });

  it("say what becomes of them", () => {
    expect(noteFate(note())).toMatch(/every agent run/);
    expect(noteFate(note({ scope: "run" }))).toBe("for the next agent run you start");
    expect(noteFate(note({ scope: "run", runJob: "r1" }))).toBe("given to run r1");
    expect(noteFate(note({ deletedAt: "t" }))).toBe("deleted t");
  });

  it("are drawn at the line their anchor ends on, unless outdated", () => {
    const anchor = (startLine: number, endLine: number, more = {}) => ({
      file: "A.lean",
      side: "RIGHT" as const,
      startLine,
      endLine,
      code: "",
      outdated: false,
      ...more,
    });
    const notes = [
      note({ id: "a", anchor: anchor(2, 3) }),
      note({ id: "b", anchor: anchor(1, 3) }),
      note({ id: "c", anchor: anchor(4, 4, { outdated: true }) }),
      note({ id: "d", anchor: anchor(5, 5, { side: "LEFT" }) }),
      note({ id: "e", anchor: anchor(6, 6), deletedAt: "t" }),
      note({ id: "f" }),
    ];
    const byLine = notesByLine(notes);
    expect(byLine.get("A.lean")?.get(3)?.map((n) => n.id)).toEqual(["a", "b"]);
    // The removed line 5 apart from the head's.
    expect([...(byLine.get("A.lean")?.keys() ?? [])]).toEqual([3, -5]);
    expect(anchorLabel(notes[0]!)).toBe("A.lean, lines 2–3");
    expect(anchorLabel(notes[3]!)).toBe("A.lean, line 5 of the old version");
    expect(anchorLabel(notes[5]!)).toBeNull();
    expect(openNoteCount(notes)).toBe(5);
    expect(openNoteCount([note({ scope: "run", runJob: "r" })])).toBe(0);
  });
});

describe("notes of runs that ended", () => {
  it("are free again, and deletable", () => {
    const ended = endedRunIds([
      { id: "a", status: "failed" },
      { id: "b", status: "stale" },
      { id: "c", status: "merged" },
      { id: "d", status: "running" },
    ]);
    expect(ended).toEqual(["a", "b"]);
    expect(noteFree(note({ scope: "run", runJob: "a" }), ended)).toBe(true);
    expect(noteFree(note({ scope: "run", runJob: "c" }), ended)).toBe(false);
    expect(noteFree(note({ scope: "run" }), ended)).toBe(true);
  });
});

describe("taking over the agent's review", () => {
  const agents = (status: string, more: Partial<Job> = {}): Job => ({
    ...job,
    status,
    startedBy: null,
    runFor: null,
    ...more,
  });

  it("is offered while the platform's review is under way", () => {
    for (const s of ["pending", "queued", "running"]) expect(canTakeOver(agents(s))).toBe(true);
  });

  it("is not offered once the review is in, nor on another's", () => {
    for (const s of ["draft", "approved", "posted", "rejected", "stale", "failed", "merged"])
      expect(canTakeOver(agents(s))).toBe(false);
    expect(canTakeOver(agents("queued", { startedBy: "person" }))).toBe(false);
    expect(canTakeOver(agents("queued", { runFor: "d" }))).toBe(false);
    expect(canTakeOver(agents("queued", { kind: "calibration" }))).toBe(false);
    expect(canTakeOver(agents("queued", { evalRun: true }))).toBe(false);
  });

  it("takes the job over as it was read", async () => {
    const asked: [string, number][] = [];
    const draft = { ...job, id: "d", startedBy: "person" };
    const got = await takeOverLatest(
      agents("queued"),
      (id, v) => {
        asked.push([id, v]);
        return Promise.resolve(draft);
      },
      () => Promise.reject(new Error("not read")),
    );
    expect(got).toBe(draft);
    expect(asked).toEqual([["j", 3]]);
  });

  it("takes it over again as it is now when it moved on meanwhile", async () => {
    const asked: number[] = [];
    const draft = { ...job, id: "d", startedBy: "person" };
    const got = await takeOverLatest(
      agents("queued"),
      (_, v) => {
        asked.push(v);
        return v === 3 ? Promise.reject(new ApiError(409, "changed")) : Promise.resolve(draft);
      },
      () => Promise.resolve(agents("running", { version: 4 })),
    );
    expect(got).toBe(draft);
    expect(asked).toEqual([3, 4]);
  });

  it("leaves any other refusal to the caller", async () => {
    const refused = new ApiError(409, "the agent's review is in");
    let takes = 0;
    const take = () => {
      takes++;
      return Promise.reject(refused);
    };
    const done = () => Promise.resolve(agents("draft", { version: 4 }));
    await expect(takeOverLatest(agents("queued"), take, done)).rejects.toBe(refused);
    await expect(
      takeOverLatest(agents("queued"), take, () => Promise.resolve(agents("queued"))),
    ).rejects.toBe(refused);
    const gone = new ApiError(404, "not found");
    await expect(
      takeOverLatest(agents("queued"), () => Promise.reject(gone), () => Promise.resolve(job)),
    ).rejects.toBe(gone);
    expect(takes).toBe(2);
  });
});