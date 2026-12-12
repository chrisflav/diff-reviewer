import { describe, expect, it } from "vitest";
import type { InboxItem, ReviewThread, TimelineEvent } from "./api";
import {
  addressedText,
  age,
  ciOf,
  eventText,
  itemsOf,
  tabCounts,
  tabOf,
  threadsByReview,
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
  syncedAt: null,
  dirty: false,
  error: null,
  ...over,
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
      requested: 2,
      assigned: 0,
      author: 0,
      closed: 2,
    });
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