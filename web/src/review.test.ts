import { describe, expect, it } from "vitest";
import type { InlineComment, Review, SuggestionWarning } from "./api";
import { parseDiff } from "./diff";
import {
  align,
  canKeepBoth,
  commentExcerpt,
  commentProblem,
  freeze,
  fromJson,
  KEY,
  MAX_COMMENTS,
  mergeComment,
  parseReview,
  placeComments,
  rebase,
  rangeLabel,
  resolve,
  samePlace,
  sameReview,
  suggestionLines,
  suggestionWarningFor,
  thaw,
  toLocal,
  toReview,
  type LocalComment,
  type LocalReview,
} from "./review";

const diff = parseDiff(`diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -1,3 +1,3 @@
 one
-two
+TWO
 three
@@ -20,2 +20,3 @@
 twenty
+new
 twenty-one
diff --git a/gone.ts b/gone.ts
deleted file mode 100644
--- a/gone.ts
+++ /dev/null
@@ -1 +0,0 @@
-x
`);

const comment = (file: string, start_line: number, end_line: number) => ({
  file,
  start_line,
  end_line,
  body: `${file}:${start_line}-${end_line}`,
});

describe("placeComments", () => {
  const local = toLocal({
    decision: "comment",
    body: "",
    comments: [
      comment("a.ts", 2, 2),
      comment("a.ts", 1, 3),
      comment("a.ts", 2, 21),
      comment("a.ts", 5, 5),
      comment("b.ts", 1, 1),
      comment("gone.ts", 1, 1),
      comment("a.ts", 3, 3),
    ],
  });
  const p = placeComments(diff, local.comments);

  it("puts a comment under the new-side line it ends on", () => {
    const byLine = p.anchored.get("a.ts");
    expect(byLine?.get(2)?.map((c) => c[KEY])).toEqual([0]);
    expect(byLine?.get(3)?.map((c) => c[KEY])).toEqual([1, 6]);
    expect(byLine?.get(21)?.map((c) => c[KEY])).toEqual([2]);
  });

  it("keeps every comment the diff cannot place, in order", () => {
    // Line 5 is not shown, b.ts is not in the diff, and gone.ts has no new side.
    expect(p.outside.map((c) => c[KEY])).toEqual([3, 4, 5]);
    const placed = [...(p.anchored.get("a.ts")?.values() ?? [])].flat().length;
    expect(placed + p.outside.length).toBe(local.comments.length);
  });

  it("flags a range that starts in another hunk than it ends", () => {
    expect([...p.split]).toEqual([2]);
  });

  it("marks the shown lines a comment covers", () => {
    expect([...(p.covered.get("a.ts") ?? [])].sort((a, b) => a - b)).toEqual([1, 2, 3, 20, 21]);
  });
});

describe("toReview", () => {
  it("drops the keys and writes no suggestion key when there is none", () => {
    const r = toReview(
      toLocal({
        decision: "approve",
        body: "b",
        comments: [comment("a.ts", 1, 1), { ...comment("a.ts", 2, 2), suggestion: "x" }],
      }),
    );
    expect(JSON.stringify(r)).toBe(
      JSON.stringify({
        decision: "approve",
        body: "b",
        comments: [
          { file: "a.ts", start_line: 1, end_line: 1, body: "a.ts:1-1" },
          { file: "a.ts", start_line: 2, end_line: 2, body: "a.ts:2-2", suggestion: "x" },
        ],
      }),
    );
  });
});

describe("commentProblem", () => {
  it("mirrors Review.validate", () => {
    expect(commentProblem(comment("a.ts", 1, 2))).toBeNull();
    expect(commentProblem(comment(" ", 1, 1))).not.toBeNull();
    expect(commentProblem(comment("a.ts", 0, 1))).not.toBeNull();
    expect(commentProblem(comment("a.ts", 3, 2))).not.toBeNull();
    expect(commentProblem({ ...comment("a.ts", 1, 1), body: " " })).not.toBeNull();
    // A suggestion alone says something, even an empty one: it deletes the lines.
    expect(commentProblem({ ...comment("a.ts", 1, 1), body: "", suggestion: "" })).toBeNull();
  });
});

describe("parseReview", () => {
  it("reads a review and refuses what is not one", () => {
    const ok = parseReview(
      '{"decision":"comment","body":"s","comments":[{"file":"a","start_line":1,"end_line":1,"body":"x","suggestion":null}]}',
    );
    expect(ok).toEqual({
      decision: "comment",
      body: "s",
      comments: [{ file: "a", start_line: 1, end_line: 1, body: "x" }],
    });
    expect(typeof parseReview("{")).toBe("string");
    expect(typeof parseReview('{"decision":"maybe","body":"","comments":[]}')).toBe("string");
    expect(typeof parseReview('{"decision":"comment","body":"","comments":[{}]}')).toBe("string");
    expect(
      typeof parseReview(
        '{"decision":"comment","body":"","comments":[{"file":"a","start_line":2,"end_line":1,"body":"x"}]}',
      ),
    ).toBe("string");
  });

  it("mirrors Review.validate's rules for the whole review", () => {
    const comment = { file: "a", start_line: 1, end_line: 1, body: "x" };
    const review = (decision: string, body: string, n: number) =>
      JSON.stringify({ decision, body, comments: Array.from({ length: n }, () => comment) });
    // An empty summary is refused only on a review with nothing else to say, and never on an
    // approval.
    expect(parseReview(review("comment", " ", 0))).toMatch(/summary is empty/);
    expect(parseReview(review("request_changes", "", 0))).toMatch(/summary is empty/);
    expect(typeof parseReview(review("comment", "", 1))).toBe("object");
    expect(typeof parseReview(review("request_changes", " ", 2))).toBe("object");
    expect(typeof parseReview(review("approve", "", 0))).toBe("object");
    expect(typeof parseReview(review("comment", "s", MAX_COMMENTS))).toBe("object");
    expect(parseReview(review("comment", "s", MAX_COMMENTS + 1))).toMatch(/at most 200/);
  });
});

const c0: InlineComment = {
  file: "a.ts",
  start_line: 1,
  end_line: 1,
  body: "one",
  category: "style",
  severity: "minor",
};
const c1: InlineComment = {
  file: "a.ts",
  start_line: 5,
  end_line: 6,
  body: "two",
  suggestion: "x",
  severity: "major",
};
const c2: InlineComment = { file: "b.ts", start_line: 3, end_line: 3, body: "three" };
const extra: Review = {
  decision: "comment",
  body: "summary",
  rubric: { name: "default", version: 2 },
  comments: [c0, c1, c2],
};

describe("fields this page does not know", () => {
  it("survive toLocal and toReview, with no key left behind", () => {
    const back = toReview(toLocal(extra));
    expect(back).toEqual(extra);
    expect(JSON.parse(JSON.stringify(back))).toEqual(extra);
  });

  it("survive editing one comment, and a suggestion turned off goes", () => {
    const [, two] = toLocal(extra).comments;
    if (two === undefined) throw new Error("fixture");
    const edited = mergeComment(two, { file: "a.ts", start_line: 5, end_line: 7, body: "TWO" });
    expect(toReview({ ...toLocal(extra), comments: [edited] }).comments[0]).toEqual({
      file: "a.ts",
      start_line: 5,
      end_line: 7,
      body: "TWO",
      severity: "major",
    });
    expect(edited[KEY]).toBe(two[KEY]);
  });

  it("survive Edit as JSON", () => {
    const parsed = parseReview(JSON.stringify(extra));
    expect(parsed).toEqual(extra);
  });

  it("survive storage, keys and all", () => {
    const local = toLocal(extra, [7, 3, 9]);
    const back = thaw(JSON.parse(JSON.stringify(freeze(local))));
    expect(back === null ? null : toReview(back)).toEqual(extra);
    expect(back?.comments.map((c) => c[KEY])).toEqual([7, 3, 9]);
    expect(thaw({ review: extra, keys: [1] })).toBeNull();
    expect(thaw("nonsense")).toBeNull();
  });

  it("survive a rebase on either side", () => {
    const base = toLocal(extra);
    const mine: LocalReview = { ...base, body: "mine" };
    const theirs = { ...extra, severityScale: "v2" };
    const r = rebase(base, mine, theirs);
    expect(r.conflicts).toEqual([]);
    expect(toReview(r.review)).toEqual({ ...extra, body: "mine", severityScale: "v2" });
  });
});

describe("fromJson", () => {
  it("keeps the keys of the comments it keeps, and gives new ones fresh keys", () => {
    const base = toLocal(extra, [0, 1, 2]);
    // Comment one moved to another file, three deleted, two edited, a new one added.
    const text = JSON.stringify({
      ...extra,
      comments: [
        { ...c0, file: "moved.ts", body: "one, moved" },
        { ...c1, body: "two, edited" },
        { file: "c.ts", start_line: 1, end_line: 1, body: "new" },
      ],
    });
    // Two is found by its place; one and the new comment pair up with what is left, in order,
    // as an edit in place of the same list would: one is one, the new comment takes three's.
    const r = fromJson(text, base, base);
    if (typeof r === "string") throw new Error(r);
    expect(r.comments.map((c) => c[KEY])).toEqual([0, 1, 2]);
    const longer = fromJson(
      JSON.stringify({ ...extra, comments: [...extra.comments, { ...c2, body: "4" }] }),
      base,
      base,
    );
    if (typeof longer === "string") throw new Error(longer);
    expect(longer.comments.map((c) => c[KEY])).toEqual([0, 1, 2, 3]);
    expect(typeof fromJson("{", base, base)).toBe("string");
  });

  it("does not hand out a key the base used for a comment the edits deleted", () => {
    const base = toLocal(extra, [0, 1, 2]);
    const current: LocalReview = { ...base, comments: base.comments.slice(0, 2) };
    const text = JSON.stringify({
      ...extra,
      comments: [
        ...extra.comments.slice(0, 2),
        { file: "z", start_line: 1, end_line: 1, body: "z" },
      ],
    });
    const r = fromJson(text, current, base);
    if (typeof r === "string") throw new Error(r);
    expect(r.comments.map((c) => c[KEY])).toEqual([0, 1, 3]);
  });
});

describe("align", () => {
  it("matches same comments, then comments at the same place, and nothing by position", () => {
    const known = toLocal(extra).comments;
    let next = 10;
    const out = align(
      known,
      [
        { file: "b.ts", start_line: 3, end_line: 3, body: "three, edited" },
        c0,
        { file: "q.ts", start_line: 1, end_line: 1, body: "new" },
      ],
      false,
      () => next++,
    );
    expect(out.map((c) => c[KEY])).toEqual([2, 0, 10]);
  });
});

describe("rebase", () => {
  const base = toLocal(extra);
  const [one, two, three] = base.comments as [
    (typeof base.comments)[0],
    (typeof base.comments)[0],
    (typeof base.comments)[0],
  ];

  it("takes each side's changes where the other did not touch the thing", () => {
    // Mine: the summary, comment one's body, a new comment. Theirs: the decision, comment
    // two's body, comment three deleted, a new comment of their own.
    const mine: LocalReview = {
      ...base,
      body: "my summary",
      comments: [
        { ...one, body: "one, mine" },
        two,
        three,
        { file: "m.ts", start_line: 1, end_line: 1, body: "my new", [KEY]: 3 },
      ],
    };
    const theirs: Review = {
      ...extra,
      decision: "request_changes",
      comments: [
        c0,
        { ...c1, body: "two, theirs" },
        { file: "t.ts", start_line: 1, end_line: 1, body: "their new" },
      ],
    };
    const r = rebase(base, mine, theirs);
    expect(r.conflicts).toEqual([]);
    const out = toReview(r.review);
    expect(out.decision).toBe("request_changes");
    expect(out.body).toBe("my summary");
    expect(out.rubric).toEqual(extra.rubric);
    expect(out.comments.map((c) => c.body)).toEqual([
      "one, mine",
      "two, theirs",
      "their new",
      "my new",
    ]);
    // The kept fields of the edited comments.
    expect(out.comments[0]?.category).toBe("style");
    expect(out.comments[1]?.severity).toBe("major");
    // My new comment and theirs do not share a key.
    const keys = r.review.comments.map((c) => c[KEY]);
    expect(new Set(keys).size).toBe(keys.length);
  });

  it("flags what both changed differently, leaves theirs until a side is picked", () => {
    const mine: LocalReview = {
      ...base,
      body: "mine",
      comments: [{ ...one, body: "one, mine" }, { ...two, body: "two, mine" }, three],
    };
    const theirs = {
      ...extra,
      body: "theirs",
      // One edited by them too, two deleted by them.
      comments: [{ ...c0, body: "one, theirs" }, c2],
    };
    const r = rebase(base, mine, theirs);
    expect(r.conflicts.map((c) => (c.kind === "field" ? c.name : c.key))).toEqual(["body", 0, 1]);
    expect(toReview(r.review)).toEqual(theirs);

    let out = r.review;
    for (const c of r.conflicts) out = resolve(out, c, "mine");
    expect(toReview(out).body).toBe("mine");
    expect(toReview(out).comments.map((c) => c.body)).toEqual(["one, mine", "three", "two, mine"]);
    // Picking again goes back.
    for (const c of r.conflicts) out = resolve(out, c, "theirs");
    expect(toReview(out)).toEqual(theirs);
  });

  it("sees the same change on both sides as no conflict", () => {
    const mine: LocalReview = { ...base, comments: [one, { ...two, body: "same" }] };
    const theirs = { ...extra, comments: [c0, { ...c1, body: "same" }] };
    const r = rebase(base, mine, theirs);
    expect(r.conflicts).toEqual([]);
    expect(toReview(r.review)).toEqual(theirs);
  });

  it("keeps edits made while a save was on its way", () => {
    // What was sent became the saved review; the edits since are changes to it.
    const sent: LocalReview = { ...base, body: "sent" };
    const now: LocalReview = { ...sent, comments: [one, two] };
    const r = rebase(sent, now, toReview(sent));
    expect(r.conflicts).toEqual([]);
    expect(toReview(r.review)).toEqual(toReview(now));
  });
  // Regressions: the other side may hold this person's own changes, or move what they edited.
  const cmt = (file: string, s0: number, e0: number, body: string): InlineComment => ({
    file,
    start_line: s0,
    end_line: e0,
    body,
  });
  const trio = toLocal({
    decision: "comment",
    body: "S",
    comments: [cmt("a", 1, 1, "one"), cmt("a", 5, 5, "two"), cmt("a", 9, 9, "three")],
  });
  const lines = (r: LocalReview) =>
    toReview(r).comments.map((x) => `${x.file}:${x.start_line}-${x.end_line} ${x.body}`);

  it("takes theirs equal to mine as nothing to merge, not as a second copy", () => {
    // A save of these edits that landed though its answer was lost.
    const mine: LocalReview = {
      ...trio,
      comments: [
        ...trio.comments.map((x) => (x[KEY] === 1 ? { ...x, start_line: 4, body: "two!" } : x)),
        { ...cmt("b", 2, 2, "new"), [KEY]: 3 },
      ],
    };
    const r = rebase(trio, mine, toReview(mine));
    expect(r.conflicts).toEqual([]);
    expect(lines(r.review)).toEqual(lines(mine));
    expect(sameReview(r.review, r.base)).toBe(true);
  });

  it("keeps a comment they moved and I reworded as one comment, with both changes", () => {
    const theirs = toReview({
      ...trio,
      comments: trio.comments.map((x) => (x[KEY] === 1 ? { ...x, start_line: 4 } : x)),
    });
    const mine: LocalReview = {
      ...trio,
      comments: trio.comments.map((x) => (x[KEY] === 1 ? { ...x, body: "two edited" } : x)),
    };
    const r = rebase(trio, mine, theirs);
    expect(r.conflicts).toEqual([]);
    expect(lines(r.review)).toEqual(["a:1-1 one", "a:4-5 two edited", "a:9-9 three"]);
  });

  it("shows a comment they replaced in its file as changed, and a pick leaves one", () => {
    const theirs: Review = {
      ...toReview(trio),
      comments: [cmt("a", 6, 6, "other"), cmt("a", 1, 1, "one")],
    };
    const mine: LocalReview = {
      ...trio,
      comments: trio.comments.map((x) => (x[KEY] === 1 ? { ...x, body: "two edited" } : x)),
    };
    const r = rebase(trio, mine, theirs);
    const c = r.conflicts.find((x) => x.kind === "comment");
    if (c === undefined || c.kind !== "comment") throw new Error("no conflict");
    expect([c.mine?.body, c.theirs?.body]).toEqual(["two edited", "other"]);
    const picked = resolve(r.review, c, "mine");
    expect(lines(picked).filter((x) => x.startsWith("a:5") || x.includes("other"))).toEqual([
      "a:5-5 two edited",
    ]);
    expect(lines(resolve(picked, c, "theirs"))).toEqual(lines(r.review));
  });

  it("lands their deletion of one of two identical comments on the copy I did not edit", () => {
    const dup = toLocal({
      decision: "comment",
      body: "S",
      comments: [cmt("a", 1, 1, "dup"), cmt("a", 1, 1, "dup")],
    });
    const edited: LocalReview = {
      ...dup,
      comments: [
        dup.comments[0] as LocalComment,
        { ...(dup.comments[1] as LocalComment), body: "dup edited" },
      ],
    };
    const r = rebase(dup, edited, { ...toReview(dup), comments: [cmt("a", 1, 1, "dup")] });
    expect(r.conflicts).toEqual([]);
    expect(lines(r.review)).toEqual(["a:1-1 dup edited"]);
    // Both deleting a copy leaves one, not none.
    const deleted: LocalReview = { ...dup, comments: [dup.comments[1] as LocalComment] };
    const d = rebase(dup, deleted, { ...toReview(dup), comments: [cmt("a", 1, 1, "dup")] });
    expect(lines(d.review)).toEqual(["a:1-1 dup"]);
  });

  it("matches by id where both sides carry one, and guesses nothing for them", () => {
    const withIds = toLocal({
      decision: "comment",
      body: "S",
      comments: [
        { ...cmt("a", 1, 1, "same text"), id: "c1" },
        { ...cmt("a", 1, 1, "same text"), id: "c2" },
      ],
    });
    // They moved and reworded c2 and deleted c1; I edited c1. Without ids nothing ties the
    // reworded comment to c2; with them it is c2, and c1's deletion meets my edit.
    const mine: LocalReview = {
      ...withIds,
      comments: withIds.comments.map((x) => (x.id === "c1" ? { ...x, body: "mine" } : x)),
    };
    const theirs: Review = {
      ...toReview(withIds),
      comments: [{ ...cmt("b", 7, 7, "theirs, moved"), id: "c2" }],
    };
    const r = rebase(withIds, mine, theirs);
    expect(r.base.comments.map((x) => x[KEY])).toEqual([1]);
    expect(r.conflicts.map((x) => (x.kind === "comment" ? [x.key, x.theirs] : null))).toEqual([
      [0, null],
    ]);
    // A new comment with an id is new, however much it looks like an old one.
    const added = rebase(withIds, withIds, {
      ...toReview(withIds),
      comments: [...toReview(withIds).comments, { ...cmt("a", 1, 1, "same text"), id: "c3" }],
    });
    expect(added.base.comments.map((x) => x[KEY])).toEqual([0, 1, 2]);
    // And Edit as JSON keys by id too.
    const j = fromJson(JSON.stringify(theirs), withIds, withIds);
    if (typeof j === "string") throw new Error(j);
    expect(j.comments.map((x) => x[KEY])).toEqual([1]);
  });

  // Second re-review: merges that mixed two places, or two comments, without a word.
  const single = (c: InlineComment) => toLocal({ decision: "comment", body: "S", comments: [c] });
  const edit = (r: LocalReview, k: number, f: (c: LocalComment) => LocalComment): LocalReview => ({
    ...r,
    comments: r.comments.map((x) => (x[KEY] === k ? f(x) : x)),
  });

  it("takes a comment's lines, file and suggestion as one: both changing them is a conflict", () => {
    const b = single({ ...cmt("a", 5, 5, "use const"), suggestion: "const x = 1;" });
    const widen = edit(b, 0, (x) => ({ ...x, start_line: 4 }));
    const suggest = edit(b, 0, (x) => ({ ...x, suggestion: "const x = 2;" }));
    const moveFile = edit(b, 0, (x) => ({ ...x, file: "b" }));
    for (const [mine, theirs] of [
      [widen, suggest],
      [suggest, widen],
      [moveFile, widen],
    ] as const) {
      const r = rebase(b, mine, toReview(theirs));
      expect(r.conflicts).toHaveLength(1);
      expect(toReview(r.review)).toEqual(toReview(theirs));
    }
    // A body change still merges with a change of place.
    const reword = edit(b, 0, (x) => ({ ...x, body: "prefer const" }));
    const r = rebase(b, reword, toReview(widen));
    expect(r.conflicts).toEqual([]);
    expect(toReview(r.review).comments[0]).toEqual({
      ...cmt("a", 4, 5, "prefer const"),
      suggestion: "const x = 1;",
    });
  });

  it("does not guess which of two comments saying the same was moved", () => {
    const b = toLocal({
      decision: "comment",
      body: "S",
      comments: [cmt("a", 5, 5, "nit: naming"), cmt("a", 9, 9, "nit: naming")],
    });
    // They delete X and move Y to 10; I edit X. My edit must not land on line 10.
    const mine = edit(b, 0, (x) => ({ ...x, body: "nit: call it count" }));
    const r = rebase(b, mine, { ...toReview(b), comments: [cmt("a", 10, 10, "nit: naming")] });
    const placed = lines(r.review);
    expect(placed).not.toContain("a:10-10 nit: call it count");
    const c = r.conflicts.find((x) => x.kind === "comment");
    if (c === undefined || c.kind !== "comment") throw new Error("no conflict");
    expect(c.mine === null ? null : lines({ ...b, comments: [c.mine] })).toEqual([
      "a:5-5 nit: call it count",
    ]);
    expect(lines(resolve(r.review, c, "mine"))).toContain("a:5-5 nit: call it count");
  });

  it("pairs a deleted comment only with a new one by its lines, and offers keeping both", () => {
    const b = single(cmt("a", 5, 5, "x"));
    const mine = edit(b, 0, (x) => ({ ...x, body: "x!" }));
    // Far away: another comment, not this one changed. Keeping mine keeps theirs too.
    const far = rebase(b, mine, { ...toReview(b), comments: [cmt("a", 40, 40, "unrelated")] });
    const fc = far.conflicts[0];
    if (fc === undefined) throw new Error("no conflict");
    expect(canKeepBoth(fc)).toBe(false);
    expect(lines(resolve(far.review, fc, "mine"))).toEqual(["a:40-40 unrelated", "a:5-5 x!"]);
    // Nearby: offered as the same comment changed, with "both" as a choice.
    const near = rebase(b, mine, { ...toReview(b), comments: [cmt("a", 6, 7, "y")] });
    const nc = near.conflicts[0];
    if (nc === undefined) throw new Error("no conflict");
    expect(canKeepBoth(nc)).toBe(true);
    expect(lines(resolve(near.review, nc, "mine"))).toEqual(["a:5-5 x!"]);
    expect(lines(resolve(near.review, nc, "both"))).toEqual(["a:6-7 y", "a:5-5 x!"]);
    expect(lines(resolve(resolve(near.review, nc, "both"), nc, "theirs"))).toEqual(["a:6-7 y"]);
  });

  it("does not guess which of two comments at one place they changed", () => {
    const b = toLocal({
      decision: "comment",
      body: "S",
      comments: [cmt("a", 5, 5, "A"), cmt("a", 5, 5, "B")],
    });
    // They reword both and swap them; I reword A. No pick may lose their B.
    const mine = edit(b, 0, (x) => ({ ...x, body: "A mine" }));
    const r = rebase(b, mine, {
      ...toReview(b),
      comments: [cmt("a", 5, 5, "B theirs"), cmt("a", 5, 5, "A theirs")],
    });
    const c = r.conflicts[0];
    if (c === undefined) throw new Error("no conflict");
    for (const pick of ["mine", "theirs", "both"] as const) {
      const out = lines(resolve(r.review, c, pick));
      expect(out).toContain("a:5-5 B theirs");
      expect(out).toContain("a:5-5 A theirs");
    }
    expect(lines(resolve(r.review, c, "mine"))).toContain("a:5-5 A mine");
  });
});

describe("suggestionWarningFor", () => {
  const c: InlineComment = {
    file: "A.lean",
    start_line: 56,
    end_line: 59,
    body: "",
    suggestion: "a\nb",
    id: "k",
  };
  const w: SuggestionWarning = {
    comment: 1,
    id: "k",
    file: "A.lean",
    startLine: 56,
    endLine: 59,
    lines: 2,
    message: "replaces lines 56–59 with 2 lines",
  };

  it("finds the warning of the comment it was computed for", () => {
    expect(suggestionWarningFor([w], c)).toBe("replaces lines 56–59 with 2 lines");
    expect(suggestionWarningFor(undefined, c)).toBeNull();
    expect(suggestionWarningFor([], c)).toBeNull();
    const { id: _, ...unnamed } = c;
    expect(suggestionWarningFor([{ ...w, id: null }], unnamed)).toBe(w.message);
  });

  it("leaves it out once the comment is another", () => {
    expect(suggestionWarningFor([w], { ...c, id: "other" })).toBeNull();
    expect(suggestionWarningFor([w], { ...c, file: "B.lean" })).toBeNull();
    expect(suggestionWarningFor([w], { ...c, end_line: 58 })).toBeNull();
    expect(suggestionWarningFor([w], { ...c, suggestion: "a\nb\nc\nd" })).toBeNull();
    const { suggestion: _, ...plain } = c;
    expect(suggestionWarningFor([w], plain)).toBeNull();
  });
});

describe("commentExcerpt", () => {
  it("gives a comment's first words on one line", () => {
    expect(commentExcerpt({ file: "a", start_line: 1, end_line: 1, body: "Two\n  lines." })).toBe(
      "Two lines.",
    );
    const long = "é".repeat(100);
    expect(commentExcerpt({ file: "a", start_line: 1, end_line: 1, body: long })).toBe(
      `${"é".repeat(80)}…`,
    );
  });

  it("names a bare suggestion", () => {
    const c = { file: "a", start_line: 1, end_line: 1, body: " " };
    expect(commentExcerpt({ ...c, suggestion: "x" })).toBe("Suggested change");
    expect(commentExcerpt(c)).toBe("");
  });
});

describe("suggestionLines", () => {
  it("puts the replaced lines, by their numbers in the head, before the new ones", () => {
    const lines = suggestionLines("a\nb", "c\nd\ne", 10);
    expect(lines.map((l) => [l.kind, l.line, l.text])).toEqual([
      ["del", 10, "a"],
      ["del", 11, "b"],
      ["add", 10, "c"],
      ["add", 11, "d"],
      ["add", 12, "e"],
    ]);
    // Not as many lines come as go: no pairs, no marks.
    expect(lines.some((l) => l.changed !== undefined)).toBe(false);
  });

  it("shows an empty suggestion as a deletion, and only new lines when the old are not known", () => {
    expect(suggestionLines("a\nb", "", 3).map((l) => l.kind)).toEqual(["del", "del"]);
    expect(suggestionLines(null, "x", 3)).toEqual([{ kind: "add", line: 3, text: "x" }]);
  });

  it("marks the words that changed in a pair of lines", () => {
    const [del, add] = suggestionLines("open A LinearMap Module", "open A Module", 26);
    expect(del?.changed).toEqual({ from: 7, to: 17 });
    expect(add?.changed).toEqual({ from: 7, to: 7 });
    // Whole words: `mem` and `_` differ, not a part of a word.
    const [d2, a2] = suggestionLines("intro l (rs, mem, len)", "intro l (rs, _, len)", 1);
    expect(d2?.changed).toEqual({ from: 13, to: 16 });
    expect(a2?.changed).toEqual({ from: 13, to: 14 });
    const [d3] = suggestionLines("Depth over rings", "Depth of rings", 1);
    expect(d3?.changed).toEqual({ from: 6, to: 10 });
  });

  it("marks nothing in lines that are the same, or have nothing in common", () => {
    const lines = suggestionLines("same\nabc", "same\nxyz", 1);
    expect(lines.every((l) => l.changed === undefined)).toBe(true);
  });
});

describe("comments on removed lines", () => {
  const at = (side: "LEFT" | undefined, line: number, more: Partial<InlineComment> = {}) => {
    const c: InlineComment = { file: "a.ts", start_line: line, end_line: line, body: "b", ...more };
    if (side !== undefined) c.side = side;
    return c;
  };
  const review = (...comments: InlineComment[]): Review => ({ decision: "comment", body: "", comments });

  it("are placed by the old numbers, apart from the head's of the same number", () => {
    const local = toLocal(
      review(at("LEFT", 2), at(undefined, 2), at("LEFT", 21), at("LEFT", 22), {
        ...at("LEFT", 1),
        end_line: 20,
      }),
    );
    const p = placeComments(diff, local.comments);
    const byLine = p.anchored.get("a.ts");
    expect(byLine?.get(-2)?.map((c) => c[KEY])).toEqual([0]);
    expect(byLine?.get(2)?.map((c) => c[KEY])).toEqual([1]);
    expect(byLine?.get(-21)?.map((c) => c[KEY])).toEqual([2]);
    // Old line 22 is not shown, though the head's is; a range over two hunks is split.
    expect(p.outside.map((c) => c[KEY])).toEqual([3]);
    expect([...p.split]).toEqual([4]);
    expect(p.covered.get("a.ts")?.has(-20)).toBe(true);
    expect(p.covered.get("a.ts")?.has(20)).toBe(false);
  });

  it("are placed on a deleted file", () => {
    const local = toLocal(review(at("LEFT", 1, { file: "gone.ts" }), at(undefined, 1, { file: "gone.ts" })));
    const p = placeComments(diff, local.comments);
    expect(p.anchored.get("gone.ts")?.get(-1)).toHaveLength(1);
    // The head has no such file.
    expect(p.outside).toHaveLength(1);
  });

  it("are read and written with their side, and the head's without one", () => {
    const text = JSON.stringify(review(at("LEFT", 2), { ...at(undefined, 2), side: "RIGHT" }));
    const r = parseReview(text);
    if (typeof r === "string") throw new Error(r);
    expect(r.comments[0]?.side).toBe("LEFT");
    expect(r.comments[1]).not.toHaveProperty("side");
    expect(parseReview(text.replace("LEFT", "left"))).toMatch(/"side" must be/);
    expect(commentProblem(at("LEFT", 2, { suggestion: "x" }))).toMatch(/cannot suggest/);
    expect(commentProblem(at("LEFT", 2))).toBeNull();
  });

  it("are another place, and say so", () => {
    expect(samePlace(at("LEFT", 2), at(undefined, 2))).toBe(false);
    expect(samePlace(at(undefined, 2), { ...at(undefined, 2), side: "RIGHT" })).toBe(true);
    expect(rangeLabel(at("LEFT", 2))).toBe("line 2 of the old version");
    expect(rangeLabel(at(undefined, 2))).toBe("line 2");
  });

  it("keep their side through an edit, and move with it in a merge", () => {
    const base = toLocal(review(at("LEFT", 2, { id: "x" })));
    const old = base.comments[0]!;
    expect(mergeComment(old, at("LEFT", 3)).side).toBe("LEFT");
    // One side moved it to the head's line, the other changed its words: both hold.
    const mine = { ...base, comments: [{ ...old, body: "reworded" }] };
    const theirs = review(at(undefined, 3, { id: "x" }));
    const r = rebase(base, mine, theirs);
    expect(r.conflicts).toEqual([]);
    expect(r.review.comments[0]).toMatchObject({ start_line: 3, body: "reworded" });
    expect(r.review.comments[0]).not.toHaveProperty("side");
  });

  it("take the side an edit gives them, either way", () => {
    const [old, now] = toLocal(review(at("LEFT", 2), at(undefined, 2))).comments;
    expect(mergeComment(old!, at(undefined, 2))).not.toHaveProperty("side");
    expect(mergeComment(now!, at("LEFT", 2)).side).toBe("LEFT");
  });

  it("are not moved to one side by one writer and to other lines by another", () => {
    const base = toLocal(review(at(undefined, 2, { id: "x" })));
    const c = base.comments[0]!;
    const mine = { ...base, comments: [{ ...c, side: "LEFT" as const }] };
    const r = rebase(base, mine, review(at(undefined, 9, { id: "x" })));
    // Line 9 of the old side is nobody's choice.
    expect(r.conflicts).toHaveLength(1);
    expect(r.review.comments[0]).toMatchObject({ start_line: 9 });
    expect(r.review.comments[0]).not.toHaveProperty("side");
  });

  it("do not stand in for a deleted comment by the same lines of the other side", () => {
    const base = toLocal(review(at(undefined, 2)));
    const mine = { ...base, comments: [{ ...base.comments[0]!, body: "reworded" }] };
    const standIn = (c: InlineComment) => {
      const [conflict] = rebase(base, mine, review(c)).conflicts;
      return conflict?.kind === "comment" ? conflict.theirs : undefined;
    };
    expect(standIn(at(undefined, 4, { body: "new" }))?.body).toBe("new");
    expect(standIn(at("LEFT", 4, { body: "new" }))).toBeNull();
  });
});