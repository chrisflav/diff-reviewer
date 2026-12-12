import { describe, expect, it } from "vitest";
import type { PullChanges } from "./api";
import {
  baseMovedText,
  changesSummary,
  compareUrl,
  notesByKind,
  nothingChanged,
} from "./changes";

const since = "55840df94de5adb9eaadd2181cf4f3da50923775";
const head = "48c63e9ca642dd4813423c2fc8521c214dfa314d";

function changes(over: Partial<PullChanges> = {}): PullChanges {
  return {
    since,
    head,
    status: "ahead",
    commits: [{ sha: head, message: "Golf" }],
    diff: "",
    ...over,
  };
}

describe("compareUrl", () => {
  it("is GitHub's comparison of the two commits", () => {
    expect(compareUrl("leanprover-community", "mathlib4", since, head)).toBe(
      `https://github.com/leanprover-community/mathlib4/compare/${since}...${head}`,
    );
  });

  it("is none for a name or a commit that is not one", () => {
    expect(compareUrl("acme", "../x", since, head)).toBeNull();
    expect(compareUrl("acme", "widgets", "main", head)).toBeNull();
    expect(compareUrl("acme", "widgets", since, "javascript:alert(1)")).toBeNull();
  });
});

describe("changesSummary", () => {
  it("counts the pull request's commits, and says how the base moved", () => {
    expect(changesSummary(changes())).toBe("1 commit of the pull request");
    expect(changesSummary(changes({ baseMoved: "merged", commits: [] }))).toBe(
      "0 commits of the pull request, and the base branch merged in",
    );
    expect(changesSummary(changes({ status: "diverged", baseMoved: "rebased" }))).toBe(
      "rebased onto a newer base; 1 commit of the pull request",
    );
    expect(changesSummary(changes({ status: "diverged" }))).toBe(
      "force-pushed; 1 commit of the pull request",
    );
    expect(changesSummary(changes({ status: "identical", commits: [] }))).toBe("no change");
  });
});

describe("baseMovedText", () => {
  it("says the base's changes are left out when it was merged in or rebased onto", () => {
    expect(baseMovedText(changes({ baseMoved: "merged" }))).toMatch(/merged into the pull request/);
    expect(baseMovedText(changes({ baseMoved: "rebased" }))).toMatch(/rebased onto a newer base/);
    expect(baseMovedText(changes({ baseMoved: "merged" }))).toMatch(/left out/);
  });

  it("says nothing when the base did not move, or an older server does not say", () => {
    expect(baseMovedText(changes({ baseMoved: null }))).toBeNull();
    expect(baseMovedText(changes())).toBeNull();
  });
});

describe("notesByKind", () => {
  it("parts the files shown with a note from those not shown", () => {
    const c = changes({
      files: [
        { path: "A.lean", kind: "baseToo", detail: "" },
        { path: "B.lean", kind: "conflict", detail: "" },
        { path: "logo.png", kind: "binary", detail: "" },
        { path: "run.sh", kind: "mode", detail: "" },
      ],
    });
    const { shown, hidden } = notesByKind(c);
    expect(shown.map((f) => f.path)).toEqual(["A.lean", "run.sh"]);
    expect(hidden.map((f) => f.path)).toEqual(["B.lean", "logo.png"]);
    expect(notesByKind(changes()).hidden).toEqual([]);
  });
});

describe("nothingChanged", () => {
  it("is true only with no diff, no file named and nothing too large", () => {
    expect(nothingChanged(changes())).toBe(true);
    expect(nothingChanged(changes({ diff: "diff --git a/A b/A\n" }))).toBe(false);
    expect(nothingChanged(changes({ tooLarge: "too large" }))).toBe(false);
    expect(
      nothingChanged(changes({ files: [{ path: "A", kind: "conflict", detail: "" }] })),
    ).toBe(false);
  });
});
