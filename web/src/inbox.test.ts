import { describe, expect, it } from "vitest";
import type { AgentReview, InboxItem, ReviewThread, TimelineEvent } from "./api";
import {
  addressedText,
  age,
  agentComments,
  agentVerdict,
  ciOf,
  eventText,
  itemsOf,
  leftOutOf,
  shortReason,
  sinceDraftText,
  tabCounts,
  tabOf,
  threadsByReview,
  underAgentFilter,
} from "./inbox";

const item = (number: number, over: Partial<InboxItem> = {}): InboxItem => ({
  owner: "acme",
  name: "widgets",
  number,
  title: `#${number}`,
  author: "alice",
  prState: "open",
  draft: false,
  url: `https://github.com/acme/widgets/pull/${number}`,
  headSha: null,
  labels: [],
  ci: null,
  openedAt: null,
  updatedAt: null,
  closedAt: null,
  state: "waitingOnAuthor",
  since: null,
  reasons: [],
  requested: null,
  assigned: false,
  lastReview: null,
  threads: { open: 0, replied: 0, outdated: 0, resolved: 0 },
  involvement: [],
  latestJob: null,
  found: null,
  size: null,
  syncedAt: null,
  dirty: false,
  error: null,
  ...over,
});

const agent = (over: Partial<AgentReview> = {}): AgentReview => ({
  state: "current",
  approves: false,
  jobId: "j",
  runFor: null,
  status: "draft",
  headSha: "aaaa",
  decision: "approve",
  comments: 0,
  severities: {},
  incrementalSince: null,
  outcome: null,
  before: null,
  others: [],
  newestRejected: false,
  partial: false,
  mayBeOutdated: false,
  ...over,
});

describe("the agent's review", () => {
  const text = (over: Partial<AgentReview>) => agentVerdict(agent(over))?.text;

  it("says the agent's verdict, and what it was posted as when that differs", () => {
    expect(text({})).toBe("agent: approve");
    expect(text({ outcome: { decision: "approve", status: "posted" } })).toBe(
      "agent: approve, posted",
    );
    expect(text({ outcome: { decision: null, status: "draft" } })).toBe("agent: approve, draft");
    expect(
      text({ decision: "request_changes", outcome: { decision: "comment", status: "posted" } }),
    ).toBe("agent: request changes, posted: comment");
    expect(text({ outcome: { decision: "comment", status: "approved" } })).toBe(
      "agent: approve, draft: comment",
    );
  });

  it("says what limits the verdict, and does not colour it as an approval", () => {
    const since = { incrementalSince: "0123456789abcdef" };
    const before = { jobId: "p", decision: "request_changes" as const };
    expect(agentVerdict(agent({ ...since, before }))).toEqual({
      text: "agent: approve the changes since 0123456, before: request changes",
      tone: "comment",
    });
    expect(text({ ...since, decision: "request_changes" })).toBe(
      "agent: request changes to the changes since 0123456",
    );
    expect(agentVerdict(agent({ mayBeOutdated: true }))).toEqual({
      text: "agent: approve, of a version that may be out of date",
      tone: "older",
    });
    expect(agentVerdict(agent({ decision: "comment", partial: true }))?.text).toBe(
      "agent: comment, a part not reviewed",
    );
    expect(text({ decision: "request_changes", others: ["approve", null] })).toBe(
      "agent: request changes, another run: approve, another run: not readable",
    );
    expect(agentVerdict(agent({ newestRejected: true }))).toEqual({
      text: "agent: approve (an earlier run; the newest was rejected)",
      tone: "comment",
    });
    // The colour is the server's word alone, not worked out from the rest.
    expect(agentVerdict(agent())?.tone).toBe("comment");
    expect(agentVerdict(agent({ approves: true }))?.tone).toBe("approve");
    expect(agentVerdict(agent({ decision: "request_changes", anotherUnderWay: true }))).toEqual({
      text: "agent: request changes, another agent review of this version is under way",
      tone: "plain",
    });
  });

  it("gives no verdict of an older version or a review under way", () => {
    const none = { decision: null, comments: null, severities: null };
    expect(text({ state: "older", ...none })).toBe("agent reviewed an older version");
    expect(text({ state: "inProgress", ...none })).toBe("agent review in progress");
    expect(agentVerdict(agent({ state: "later" }))).toBeNull();
  });

  it("counts the comments, and those to be fixed", () => {
    expect(agentComments(agent({ comments: 1 }))).toBe("1 comment");
    expect(agentComments(agent({ comments: 4, severities: { nit: 2, blocker: 1 } }))).toBe(
      "4 comments: 1 blocker",
    );
    expect(agentComments(agent({ comments: null }))).toBe("");
  });

  it("narrows the inbox", () => {
    const items = [
      item(1, { agentReview: agent({ approves: true }) }),
      item(2, { agentReview: agent({ state: "older", decision: null }) }),
      item(3, { agentReview: agent({ state: "inProgress", decision: null }) }),
      item(4, { agentReview: null }),
      // An older server says nothing.
      item(5),
      item(6, { agentReview: agent({ mayBeOutdated: true }) }),
      item(7, { agentReview: agent({ incrementalSince: "aaaa" }) }),
      item(8, { agentReview: agent({ partial: true }) }),
      item(9, { agentReview: agent({ incrementalSince: "aaaa", others: [null] }) }),
    ];
    const under = (f: string) => items.filter((i) => underAgentFilter(i, f)).map((i) => i.number);
    expect(under("approve")).toEqual([1]);
    expect(under("request_changes")).toEqual([]);
    expect(under("inProgress")).toEqual([3]);
    expect(under("approveSince")).toEqual([7]);
    expect(under("none")).toEqual([2, 4, 5, 6]);
    expect(under("")).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9]);
  });
});

describe("found for you", () => {
  const found = (n: number, approves: boolean, lines: number | null, at: string) =>
    item(n, {
      state: "found",
      found: { jobId: `j${n}`, ruleId: "r", rule: "quick", pickReason: null, at },
      size: lines === null ? null : { additions: lines, deletions: 0, changedFiles: 1 },
      agentReview: agent({ approves }),
    });

  it("has a tab of its own, quickest to act on first", () => {
    const items = [
      found(1, false, 5, "2026-12-01"),
      found(2, true, 300, "2026-12-01"),
      found(3, false, null, "2026-12-03"),
      found(4, true, 20, "2026-12-01"),
      found(5, false, 5, "2026-12-02"),
      item(6, { state: "waitingForMe" }),
    ];
    expect(tabOf("found")).toBe("found");
    expect(tabCounts(items).found).toBe(5);
    expect(itemsOf(items, "found").map((i) => i.number)).toEqual([4, 2, 5, 1, 3]);
  });

  it("keeps apart what no longer matches its rule", () => {
    const left = found(7, true, 5, "2026-12-01");
    left.found = { ...left.found!, noLongerMatches: "labelled `WIP`" };
    const items = [found(1, false, 5, "2026-12-01"), left];
    expect(itemsOf(items, "found").map((i) => i.number)).toEqual([1]);
    expect(leftOutOf(items).map((i) => i.number)).toEqual([7]);
    expect(tabCounts(items).found).toBe(1);
  });

  it("says what happened since the draft", () => {
    const e = (kind: string, actor: string, label: string | null = null, state: string | null = null) =>
      ({ kind, actor, at: "", label, state, url: null });
    expect(
      sinceDraftText([
        e("labeled", "snirbroshi", "awaiting-author"),
        e("comment", "snirbroshi"),
        e("comment", "snirbroshi"),
        e("review", "alice", null, "CHANGES_REQUESTED"),
        e("closed", "bob"),
      ]),
    ).toBe(
      "“awaiting-author” added by snirbroshi; a request for changes by alice; closed by bob; 2 comments by snirbroshi",
    );
    expect(sinceDraftText([])).toBeNull();
    expect(agentVerdict(agent({ approves: false, sinceDraft: [e("comment", "x")] }))?.text).toBe(
      "agent: approve, not the latest word",
    );
  });

  it("cuts a picker's reason for the row", () => {
    expect(shortReason("Small.\n  And tested.")).toEqual({
      short: "Small. And tested.",
      cut: false,
    });
    const long = shortReason("x".repeat(200), 50);
    expect(long.cut).toBe(true);
    expect(long.short).toHaveLength(50);
  });
});

const event = (over: Partial<TimelineEvent>): TimelineEvent => ({
  kind: "comment",
  at: "2026-12-01T00:00:00Z",
  actor: "alice",
  id: null,
  state: null,
  commit: null,
  label: null,
  subject: null,
  team: false,
  body: null,
  url: null,
  place: null,
  jobId: null,
  mine: false,
  ...over,
});

const thread = (
  id: string,
  reviewId: number | null,
  mine = true,
): ReviewThread => ({
  id,
  path: "A.lean",
  line: 3,
  originalLine: 3,
  resolved: false,
  outdated: false,
  resolvedBy: null,
  comments: [{ id: 1, author: "me", body: "x", at: "", url: "", reviewId }],
  truncated: false,
  mine,
  status: mine ? "open" : null,
  repliedBy: null,
  assessment: null,
});

describe("tabOf", () => {
  it("puts each state under its tab", () => {
    expect(tabOf("waitingForMe")).toBe("waiting");
    expect(tabOf("requested")).toBe("requested");
    expect(tabOf("mentioned")).toBe("requested");
    expect(tabOf("assigned")).toBe("assigned");
    expect(tabOf("waitingOnAuthor")).toBe("author");
    expect(tabOf("approved")).toBe("author");
    expect(tabOf("merged")).toBe("closed");
    expect(tabOf("closed")).toBe("closed");
    expect(tabOf("mine")).toBe("mine");
  });
  it("puts what it does not know under none", () => {
    expect(tabOf("none")).toBeNull();
    expect(tabOf("somethingNewer")).toBeNull();
  });
});

describe("itemsOf", () => {
  const items = [
    item(1, { state: "waitingForMe", since: "2026-12-03T00:00:00Z" }),
    item(2, { state: "waitingForMe", since: "2026-12-01T00:00:00Z" }),
    item(3, { state: "requested", updatedAt: "2026-12-01T00:00:00Z" }),
    item(4, { state: "requested", updatedAt: "2026-12-05T00:00:00Z" }),
    item(5, { state: "merged", closedAt: "2026-12-02T00:00:00Z" }),
    item(6, { state: "closed", closedAt: "2026-12-04T00:00:00Z" }),
    item(7, { state: "none" }),
  ];
  it("puts the longest waiting first", () => {
    expect(itemsOf(items, "waiting").map((i) => i.number)).toEqual([2, 1]);
  });
  it("puts the most recently updated first", () => {
    expect(itemsOf(items, "requested").map((i) => i.number)).toEqual([4, 3]);
  });
  it("puts the most recently closed first", () => {
    expect(itemsOf(items, "closed").map((i) => i.number)).toEqual([6, 5]);
  });
  it("counts each tab, leaving out what is under none", () => {
    expect(tabCounts(items)).toEqual({
      waiting: 2,
      mine: 0,
      found: 0,
      requested: 2,
      assigned: 0,
      author: 0,
      closed: 2,
    });
  });
});

describe("my pull requests", () => {
  const mine = (n: number, rank: number, updatedAt: string): InboxItem =>
    item(n, {
      state: "mine",
      author: "chrisflav",
      updatedAt,
      own: { rank, needsMe: rank < 4 },
    });
  const items = [
    mine(1, 4, "2026-12-05T00:00:00Z"),
    mine(2, 3, "2026-12-01T00:00:00Z"),
    mine(3, 0, "2026-12-01T00:00:00Z"),
    mine(4, 4, "2026-12-06T00:00:00Z"),
    mine(5, 0, "2026-12-02T00:00:00Z"),
    mine(6, 1, "2026-12-01T00:00:00Z"),
    item(7, { state: "merged", author: "chrisflav", closedAt: "2026-12-02T00:00:00Z" }),
  ];
  it("puts what is the operator's move first, then what waits on others", () => {
    expect(itemsOf(items, "mine").map((i) => i.number)).toEqual([5, 3, 6, 2, 4, 1]);
  });
  it("counts them in their tab alone; merged, they are closed", () => {
    const counts = tabCounts(items);
    expect(counts.mine).toBe(6);
    expect(counts.closed).toBe(1);
    expect(counts.requested + counts.author + counts.waiting).toBe(0);
  });
});

describe("age", () => {
  const now = Date.parse("2026-12-10T12:00:00Z");
  it("says how long ago, in the largest unit", () => {
    expect(age("2026-12-10T11:59:30Z", now)).toBe("30s");
    expect(age("2026-12-10T11:00:00Z", now)).toBe("1h");
    expect(age("2026-12-10T11:48:00Z", now)).toBe("12m");
    expect(age("2026-12-07T12:00:00Z", now)).toBe("3d");
    expect(age("2026-10-29T12:00:00Z", now)).toBe("6w");
  });
  it("says nothing of what it cannot read", () => {
    expect(age(null, now)).toBe("—");
    expect(age("", now)).toBe("—");
    expect(age("yesterday", now)).toBe("—");
  });
  it("does not go negative for a clock behind GitHub's", () => {
    expect(age("2026-12-10T12:00:05Z", now)).toBe("0s");
  });
});

describe("ciOf", () => {
  it("names the rolled-up checks", () => {
    expect(ciOf("SUCCESS").tone).toBe("ok");
    expect(ciOf("FAILURE").tone).toBe("bad");
    expect(ciOf("ERROR").tone).toBe("bad");
    expect(ciOf("PENDING").tone).toBe("wait");
    expect(ciOf(null).text).toBe("—");
  });
});

describe("eventText", () => {
  it("says what happened", () => {
    expect(eventText(event({ kind: "review", state: "APPROVED" }))).toBe(
      "approved",
    );
    expect(
      eventText(event({ kind: "review", state: "COMMENTED", reply: true })),
    ).toBe("replied in a thread");
    expect(
      eventText(event({ kind: "unlabeled", label: "awaiting-author" })),
    ).toBe("removed the label awaiting-author");
    expect(
      eventText(
        event({
          kind: "reviewRequested",
          subject: "acme/reviewers",
          team: true,
        }),
      ),
    ).toBe("requested a review from team acme/reviewers");
    expect(eventText(event({ kind: "mention", place: "description" }))).toBe(
      "mentioned you in the description",
    );
    expect(
      eventText(event({ kind: "commit", commit: "abcdef1234", body: "Fix" })),
    ).toBe("pushed abcdef1: Fix");
    expect(eventText(event({ kind: "somethingNewer" }))).toBe("somethingNewer");
  });
});

describe("threadsByReview", () => {
  const events = [
    event({ kind: "review", id: 10, mine: true, at: "2026-12-01T00:00:00Z" }),
    event({ kind: "review", id: 20, mine: false }),
    event({ kind: "review", id: 30, mine: true, at: "2026-12-03T00:00:00Z" }),
  ];
  it("groups the operator's threads under their reviews, oldest first", () => {
    const groups = threadsByReview(
      [
        thread("a", 30),
        thread("b", 10),
        thread("c", 30),
        thread("d", 20, false),
      ],
      events,
    );
    expect(
      groups.map((g) => [g.review?.id ?? null, g.threads.map((t) => t.id)]),
    ).toEqual([
      [10, ["b"]],
      [30, ["a", "c"]],
    ]);
  });
  it("puts a thread whose review the timeline lacks last, under none", () => {
    const groups = threadsByReview([thread("a", 99), thread("b", 10)], events);
    expect(
      groups.map((g) => [g.review?.id ?? null, g.threads.map((t) => t.id)]),
    ).toEqual([
      [10, ["b"]],
      [null, ["a"]],
    ]);
  });
  it("leaves out a review with no thread", () => {
    expect(threadsByReview([], events)).toEqual([]);
  });
});

describe("addressedText", () => {
  it("says what the agent said", () => {
    expect(addressedText({ addressed: true })).toBe("addressed");
    expect(addressedText({ addressed: false })).toBe("not addressed");
    expect(addressedText({ addressed: "partial" })).toBe("partly");
  });
});