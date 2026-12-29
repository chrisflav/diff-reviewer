import { describe, expect, it } from "vitest";
import { inboxNav } from "./pages/Inbox";
import { placeIn, pullKey, pullOfRef, reviewPath, typing } from "./reviewNav";
import type { InboxItem } from "./api";

describe("a pull request's reference", () => {
  it("is read from its URL, a page of it, or owner/repo#n", () => {
    const pr = { owner: "leanprover-community", name: "mathlib4", number: 123 };
    for (const ref of [
      "https://github.com/leanprover-community/mathlib4/pull/123",
      "https://github.com/leanprover-community/mathlib4/pull/123/files",
      "https://github.com/leanprover-community/mathlib4/pull/123/commits/abc",
      "https://github.com/leanprover-community/mathlib4/pull/123#issuecomment-1",
      "https://github.com/leanprover-community/mathlib4/pull/123/",
      " github.com/Leanprover-Community/Mathlib4/pull/123?w=1 ",
      "https://www.github.com/leanprover-community/mathlib4/pull/123",
      "leanprover-community/mathlib4#123",
    ])
      expect(pullOfRef(ref)).toEqual(pr);
  });

  it("is none for what is not a pull request", () => {
    for (const ref of [
      "",
      "https://github.com/o/r/issues/1",
      "https://github.com/o/r",
      "https://example.com/o/r/pull/1",
      "o/r#0",
      "o/r",
    ])
      expect(pullOfRef(ref)).toBeNull();
  });
});

describe("the list a review is opened from", () => {
  const item = (number: number) =>
    ({ owner: "O", name: "R", number, title: `PR ${number}` }) as InboxItem;
  const ctx = inboxNav("Waiting for me", "/?tab=waiting&agent=blocker", [1, 2, 3].map(item));

  it("leads back to the inbox with its filters, and opens each review", () => {
    expect(ctx.label).toBe("Inbox: Waiting for me");
    expect(ctx.back).toBe("/?tab=waiting&agent=blocker");
    expect(ctx.items[0]?.to).toBe(reviewPath("O", "R", 1));
  });

  it("knows the previous and next of a review", () => {
    const p = placeIn(ctx, [pullKey("o", "r", 2)]);
    expect(p?.index).toBe(1);
    expect(p?.prev?.key).toBe(pullKey("O", "R", 1));
    expect(p?.next?.key).toBe(pullKey("O", "R", 3));
    expect(placeIn(ctx, [pullKey("O", "R", 1)])?.prev).toBeNull();
    expect(placeIn(ctx, [pullKey("O", "R", 9)])).toBeNull();
  });

  it("leaves a key typed into a field alone", () => {
    const at = (tagName: string) => ({
      target: { tagName } as unknown as EventTarget,
      ctrlKey: false,
      metaKey: false,
      altKey: false,
    });
    expect(typing(at("TEXTAREA"))).toBe(true);
    expect(typing(at("INPUT"))).toBe(true);
    expect(typing(at("BUTTON"))).toBe(false);
    expect(typing({ ...at("BUTTON"), ctrlKey: true })).toBe(true);
    expect(typing({ ...at("BUTTON"), metaKey: true })).toBe(true);
    expect(typing({ ...at("BUTTON"), altKey: true })).toBe(true);
  });
});