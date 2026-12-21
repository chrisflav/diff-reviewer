import { describe, expect, it } from "vitest";
import type { InboxJob } from "./api";
import { blobUrl, labelColor, labelStyle, labelTextColor, ownReviews, pullUrl } from "./pull";

describe("blobUrl", () => {
  const sha = "0123456789abcdef0123456789abcdef01234567";

  it("is the file at the commit, its name encoded", () => {
    expect(blobUrl("acme", "widgets", sha, "docs/a b#1.md")).toBe(
      `https://github.com/acme/widgets/blob/${sha}/docs/a%20b%231.md`,
    );
  });

  it("is none for a path that would name another, or no commit", () => {
    expect(blobUrl("acme", "widgets", sha, "../x")).toBeNull();
    expect(blobUrl("acme", "widgets", "main", "x")).toBeNull();
  });
});

describe("pullUrl", () => {
  it("is the pull request on github.com", () => {
    expect(pullUrl("leanprover-community", "mathlib4", 45399)).toBe(
      "https://github.com/leanprover-community/mathlib4/pull/45399",
    );
  });

  it("is none for a name that is not GitHub's, or a number that is not one", () => {
    expect(pullUrl("acme", "../x", 1)).toBeNull();
    expect(pullUrl("ac/me", "widgets", 1)).toBeNull();
    expect(pullUrl("acme", "javascript:alert(1)", 1)).toBeNull();
    expect(pullUrl("acme", "widgets", 0)).toBeNull();
    expect(pullUrl("acme", "widgets", 1.5)).toBeNull();
  });
});

describe("label colours", () => {
  it("takes six hexadecimal digits and nothing else", () => {
    expect(labelColor("D4C5F9")).toBe("d4c5f9");
    expect(labelColor("#d4c5f9")).toBeNull();
    expect(labelColor("fff")).toBeNull();
    expect(labelColor("red")).toBeNull();
    expect(labelColor("ff0000; background: url(x)")).toBeNull();
    expect(labelColor(null)).toBeNull();
  });

  it("writes black on a light label and white on a dark one", () => {
    expect(labelTextColor("ffffff")).toBe("#000000");
    expect(labelTextColor("d4c5f9")).toBe("#000000");
    expect(labelTextColor("fbca04")).toBe("#000000");
    expect(labelTextColor("000000")).toBe("#ffffff");
    expect(labelTextColor("0e8a16")).toBe("#ffffff");
    expect(labelTextColor("b60205")).toBe("#ffffff");
  });

  it("styles a label with a colour, and leaves one without unstyled", () => {
    expect(labelStyle({ color: "0e8a16" })).toEqual({
      backgroundColor: "#0e8a16",
      color: "#ffffff",
    });
    expect(labelStyle({ color: null })).toBeUndefined();
    expect(labelStyle({ color: "url(x)" })).toBeUndefined();
  });
});

describe("ownReviews", () => {
  const job = (id: string, over: Partial<InboxJob>): InboxJob => ({
    id,
    status: "draft",
    kind: "review",
    headSha: "a",
    createdAt: "2026-12-12T00:00:00Z",
    updatedAt: "2026-12-12T00:00:00Z",
    postedUrl: null,
    startedBy: "person",
    runFor: null,
    ...over,
  });

  it("is the person's live review of the current head, and theirs of earlier heads", () => {
    const jobs = [
      job("agent", { headSha: "b", startedBy: null, status: "queued" }),
      job("run", { headSha: "b", runFor: "mine-b", status: "running" }),
      job("posted", { headSha: "b", status: "posted" }),
      job("mine-a", { headSha: "a" }),
    ];
    expect(ownReviews(jobs, "b")).toEqual({ current: null, earlier: [jobs[3]] });
    const withB = [job("mine-b", { headSha: "b" }), ...jobs];
    expect(ownReviews(withB, "b").current?.id).toBe("mine-b");
    expect(ownReviews(withB, "a").current?.id).toBe("mine-a");
    expect(ownReviews(withB, "a").earlier.map((j) => j.id)).toEqual(["mine-b"]);
  });

  it("offers nothing as current when the head is not known", () => {
    expect(ownReviews([job("mine-a", {})], null).current).toBeNull();
  });
});