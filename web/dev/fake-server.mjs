/**
 * A stand-in for `diff-reviewer serve`, to work on the front-end without the backend:
 *
 *     npm run fake                                      # listens on 127.0.0.1:8091
 *     DIFF_REVIEWER_URL=http://127.0.0.1:8091 npm run dev
 *
 * It holds a few jobs in memory (a draft, a failed run, a review whose post failed) and answers the
 * routes the pages call, with the versions, 409s and status moves the real server makes. Any
 * password signs in. Nothing is written to disk.
 *
 * Two switches, for trying what the page does when things go wrong:
 *
 *     curl -X POST 127.0.0.1:8091/__fake/expire          # the session ends: 401 until sign-in
 *     curl -X POST '127.0.0.1:8091/__fake/delay?ms=3000' # writes answer after a pause
 *     curl -X POST '127.0.0.1:8091/__fake/post?outcome=hang' # next post: ok, refuse or hang
 *
 * The diff's files can be expanded: `docs/Long.lean` has 1500 lines and is renamed, `web/big.json`
 * is refused as too large. How often a file was asked for:
 *
 *     curl 127.0.0.1:8091/__fake/file-reads
 *
 * A claim (a post that may have reached GitHub) is settled by "Check GitHub" as found, posted.
 *
 * Rubrics live in a fake rubrics repository (`chrisflav/review-rubrics`), as the real server reads
 * them from GitHub: `chrisflav/diff-reviewer` has three commits (the first exported from the old
 * version 1), and the head of `chrisflav/unreadable` does not parse, so its last good commit is in
 * use. Every write of a job's review is kept in its history. To change the rubrics:
 *
 *     curl -X POST 127.0.0.1:8091/__fake/rubric-bump    # someone else commits a change
 *     curl -X POST 127.0.0.1:8091/__fake/rubric-break   # a commit that does not parse
 *     curl -X POST 127.0.0.1:8091/__fake/notes-bump     # someone else changes style.md
 *     curl -X POST '127.0.0.1:8091/__fake/rubrics-repo?configured=0' # no rubrics repository
 *
 * The repository settings are versioned too, and `chrisflav/diff-reviewer` has calibration data:
 * samples (one deleted, one whose score is stale), an import that went through, and runs over a
 * month, the last still going. A new import moves on as it is read, and pauses once, for half a
 * minute, as one under `--github-reserve` does; one by reviewer (the default) passes over the
 * pull requests earlier imports read, and pauses first for the search's own limit; a trusted
 * reviewer named `ghost…` is one GitHub's search refuses.
 *
 *     curl -X POST 127.0.0.1:8091/__fake/repo-bump       # someone else changes the settings
 *     curl -X POST '127.0.0.1:8091/__fake/calibration-cap?charged=20' # the daily cap is reached
 *
 * Every sample is `eval` or `pool`; commit c2 was merged from a proposal, so the scores of its
 * pull requests under it are derived. Rubric proposals are pull requests on the rubrics
 * repository: one merged, one closed and one open. Asking for another is a 409 while one is
 * pending; past two a day, a 429. A job asked for is written, and its pull request moved, by:
 *
 *     curl -X POST 127.0.0.1:8091/__fake/proposal-write  # the job submits; its PR fails to open
 *     curl -X POST '127.0.0.1:8091/__fake/proposal-pr?state=open'   # or merged, or closed
 */

import { createServer } from "node:http";
import { createHash, randomBytes } from "node:crypto";

const port = Number(process.env.PORT ?? 8091);
let signedIn = true;
let delay = 0;
const now = () => new Date().toISOString();
/** A commit id of the fake rubrics repository: 40 hex digits, fixed by `seed`. */
const fakeSha = (seed) => createHash("sha1").update(String(seed)).digest("hex");

const big = Array.from({ length: 450 }, (_, i) => `+export const n${i} = ${i};`).join("\n");

/** Lines `from` to `to` of a made-up Lean file: `f(n)` each. */
const lines = (from, to, f) => Array.from({ length: to - from + 1 }, (_, i) => f(from + i));

/**
 * `docs/Long.lean`, 1500 lines before and after: a comment that opens at line 700, far above the
 * hunk inside it, and three changes.
 */
const longOld = lines(1, 1500, (n) =>
  n === 700
    ? "/- A comment that opens here,"
    : n > 700 && n < 760
      ? `   its line ${n}, with a theorem and a def that are not code`
      : n === 760
        ? "   and closes. -/"
        : `theorem long_${n} (a b : Nat) : a + b + ${n} = b + a + ${n} := by omega`,
);
const longNew = longOld.with(29, "theorem renamed (n : Nat) : n + 0 = n := rfl");
longNew[739] = "   its line 740, reworded: still a comment, not a theorem";
longNew[1489] = "theorem last_change : True := trivial";
const hunk = (at, fn) =>
  [
    `@@ -${at - 3},7 +${at - 3},7 @@ ${fn}`,
    ...longOld.slice(at - 4, at - 1).map((l) => ` ${l}`),
    `-${longOld[at - 1]}`,
    `+${longNew[at - 1]}`,
    ...longOld.slice(at, at + 3).map((l) => ` ${l}`),
  ].join("\n");
const longDiff = `diff --git a/docs/Short.lean b/docs/Long.lean
similarity index 99%
rename from docs/Short.lean
rename to docs/Long.lean
index 8888888..9999999 100644
--- a/docs/Short.lean
+++ b/docs/Long.lean
${hunk(30, "theorem long_26 (a b : Nat) :")}
${hunk(740, "theorem long_699 (a b : Nat) :")}
${hunk(1490, "theorem long_1486 (a b : Nat) :")}
`;

const diff = `diff --git a/DiffReviewer/Types.lean b/DiffReviewer/Types.lean
index 1111111..2222222 100644
--- a/DiffReviewer/Types.lean
+++ b/DiffReviewer/Types.lean
@@ -1,9 +1,10 @@
 import Lean.Data.Json

 namespace DiffReviewer

 inductive Decision where
   | comment
   | approve
   | requestChanges
+  | dismiss
   deriving Repr, BEq
@@ -40,8 +41,9 @@ def LineRange.ofJson (j : Lean.Json) : Except String LineRange := do
 def InlineComment.toJson (c : InlineComment) : Lean.Json :=
   let fields : List (String × Lean.Json) := [
-    ("file",       c.file),
+    ("file",       c.file),  -- the path on the new side of the diff, which is the one GitHub wants for a RIGHT-side comment and which the agent must therefore never take from the old side
     ("start_line", c.range.startLine),
-    ("end_line",   c.range.endLine)
+    ("end_line",   c.range.endLine),
+    ("body",       c.body)
   ]
   .mkObj fields

diff --git a/README.md b/README.md
index 3333333..4444444 100644
--- a/README.md
+++ b/README.md
@@ -1,3 +1,4 @@
 # diff-reviewer
-
+<script>alert("not run")</script>
+
 Review pull requests with an agent.
\\ No newline at end of file
diff --git a/docs/old name.md b/docs/new name.md
similarity index 100%
rename from docs/old name.md
rename to docs/new name.md
diff --git a/web/src/generated.ts b/web/src/generated.ts
new file mode 100644
index 0000000..5555555
--- /dev/null
+++ b/web/src/generated.ts
@@ -0,0 +1,450 @@
${big}
diff --git a/web/public/logo.png b/web/public/logo.png
index 6666666..7777777 100644
Binary files a/web/public/logo.png and b/web/public/logo.png differ
diff --git a/web/big.json b/web/big.json
index aaaaaaa..bbbbbbb 100644
--- a/web/big.json
+++ b/web/big.json
@@ -50,3 +50,4 @@
 [50],
 [51],
+[51.5],
 [52],
diff --git a/web/old.ts b/web/old.ts
deleted file mode 100644
index ccccccc..0000000
--- a/web/old.ts
+++ /dev/null
@@ -1,2 +0,0 @@
-export const gone = true;
-export const old = 1;
${longDiff}`;

/** The new side of the diff's hunks of `path`, by line number. */
function shownOf(path) {
  const at = diff.indexOf(`+++ b/${path}\n`);
  const out = new Map();
  let n = 0;
  for (const l of diff.slice(at).split("\n").slice(1)) {
    if (l.startsWith("diff --git ")) break;
    const m = /^@@ -\S+ \+(\d+)/.exec(l);
    if (m !== null) n = Number(m[1]);
    else if (n > 0 && (l === "" || l.startsWith("+") || l.startsWith(" "))) out.set(n++, l.slice(1));
  }
  return out;
}

/** The files the page may expand, whole, at the jobs' head: the hunks' lines and made-up others. */
const headFiles = new Map([
  [
    "DiffReviewer/Types.lean",
    (() => {
      const shown = shownOf("DiffReviewer/Types.lean");
      return lines(1, 130, (n) => {
        if (shown.has(n)) return shown.get(n);
        if (n === 14) return "/-- What a comment is on. The hunk below is far from where this opens:";
        if (n > 14 && n < 24) return `line ${n} of a docstring, where def and theorem are words.`;
        if (n === 24) return "-/";
        return n % 4 === 0 ? "" : `def field${n} (c : InlineComment) : Nat := c.range.startLine + ${n}`;
      })
        .map((l) => `${l}\n`)
        .join("");
    })(),
  ],
  ["README.md", [...shownOf("README.md").values()].join("\n")],
  ["docs/Long.lean", longNew.map((l) => `${l}\n`).join("")],
]);
/** How often the page asked for a file: `GET /__fake/file-reads`. */
let fileReads = 0;

const review = {
  rubric: { name: "default", version: 2 },
  decision: "request_changes",
  body: "Two things before this goes in.\n\nThe new decision is not handled by `Decision.ofJson`.\n<b>This is not bold.</b>\n\n```lean\n#eval Decision.ofJson \"dismiss\"\n```",
  comments: [
    {
      file: "DiffReviewer/Types.lean",
      start_line: 9,
      end_line: 9,
      body:
        '`Decision.ofJson` does not read "dismiss" yet. Something like:\n\n```lean\n| "dismiss" => .ok .dismiss -- the new one\n| s => .error s!"unknown decision {s}"\n```\n\nand without a language, in the file\'s:\n\n```\ntheorem dismiss_ofJson : Decision.ofJson "dismiss" = .ok .dismiss := rfl\n```',
      id: "c0ffee01",
      category: "correctness",
      severity: "major",
      // A field a newer build writes, which this front-end must pass through untouched.
      confidence: 0.8,
    },
    {
      file: "DiffReviewer/Types.lean",
      start_line: 44,
      end_line: 46,
      body: "The trailing comma moved; keep the list aligned.",
      id: "c0ffee02",
      category: "style",
      severity: "nit",
      suggestion:
        '    ("start_line", c.range.startLine),\n    ("end_line",   c.range.endLine),\n    ("body",       c.body)',
    },
    {
      file: "DiffReviewer/Types.lean",
      start_line: 2,
      end_line: 43,
      body: "This range starts in the first hunk and ends in the second.",
      id: "c0ffee03",
      severity: "blocker",
      category: "<b>correctness</b>",
    },
    {
      file: "DiffReviewer/Types.lean",
      start_line: 44,
      end_line: 44,
      side: "LEFT",
      body: "Why is this line without its comma gone? Nothing else said it was the last.",
      id: "c0ffee07",
      category: "correctness",
      severity: "minor",
    },
    {
      file: "DiffReviewer/Platform.lean",
      start_line: 120,
      end_line: 121,
      body: "This file is not in the diff, so this comment is listed apart.",
      id: "c0ffee04",
      severity: "minor",
    },
    {
      file: "DiffReviewer/Types.lean",
      start_line: 41,
      end_line: 44,
      body: "Untested.",
      id: "c0ffee06",
      category: "style",
      severity: "nit",
      // Fewer lines than the range: the page shows the job's suggestion warning beside it.
      suggestion:
        'def InlineComment.toJson (c : InlineComment) : Lean.Json :=\n  .mkObj [("file", c.file)]',
    },
  ],
};

/**
 * `job` with `suggestionWarnings` computed from its review whenever it is sent, as the server
 * computes them (`Review.suggestionWarnings`): never stored.
 */
function track(job) {
  Object.defineProperty(job, "suggestionWarnings", {
    enumerable: true,
    get() {
      return (job.review?.comments ?? []).flatMap((c, i) => {
        if (c.suggestion === undefined || c.suggestion === "") return [];
        const lines = c.suggestion.split("\n").length;
        if (lines >= c.end_line + 1 - c.start_line) return [];
        const plural = lines === 1 ? "" : "s";
        const message = `replaces lines ${c.start_line}–${c.end_line} with ${lines} line${plural}`;
        return [
          {
            comment: i + 1,
            id: c.id ?? null,
            file: c.file,
            startLine: c.start_line,
            endLine: c.end_line,
            lines,
            message,
          },
        ];
      });
    },
  });
  return job;
}

// mathlib4's seed of triage presets (`PostActions.mathlibPresets`), as an example.
const seedPresets = [
  {
    id: "awaiting-author",
    name: "Awaiting author",
    message:
      "Thanks for the PR! I left some comments. Please address them, and remove the `awaiting-author` label once you are done.",
    addLabels: ["awaiting-author"],
    removeLabels: [],
    close: false,
  },
  {
    id: "split",
    name: "Please split this PR",
    message:
      "This PR does several things at once. Please split it into smaller PRs that each do one thing, so that they can be reviewed separately.",
    addLabels: ["awaiting-author"],
    removeLabels: [],
    close: false,
  },
  {
    id: "description",
    name: "Please add a PR description",
    message:
      "Please add a description to this PR: what it does and why, following the commit conventions at https://leanprover-community.github.io/contribute/commit.html.",
    addLabels: ["awaiting-author"],
    removeLabels: [],
    close: false,
  },
  {
    id: "zulip",
    name: "Needs a Zulip discussion",
    message:
      "This change should be discussed on Zulip before it is reviewed further. Please start a thread in the #mathlib4 channel and link it here.",
    addLabels: ["awaiting-zulip"],
    removeLabels: [],
    close: false,
  },
  {
    id: "duplicate",
    name: "Close as duplicate or superseded",
    message:
      "Closing this PR: it duplicates, or is superseded by, another one. Thanks for the contribution!",
    addLabels: [],
    removeLabels: [],
    close: true,
  },
  {
    id: "stale",
    name: "Close as stale",
    message:
      "Closing this PR as it has been inactive for a long time. Feel free to reopen it when you pick it up again.",
    addLabels: [],
    removeLabels: [],
    close: true,
  },
  {
    id: "maintainer-merge",
    name: "Maintainer merge",
    message: "Thanks!\nmaintainer merge",
    addLabels: [],
    removeLabels: [],
    close: false,
  },
  {
    id: "maintainer-delegate",
    name: "Maintainer delegate",
    message: "Thanks!\nmaintainer delegate",
    addLabels: [],
    removeLabels: [],
    close: false,
  },
];

// What the GitHub proxy lets through, as castor's list does today and as the server reads it
// without an allowlist file, from the repository's post-review actions of before: the
// awaiting-author label added and the two maintainer comments.
const allowlist = {
  addLabels: ["awaiting-author"],
  removeLabels: [],
  comments: ["Thanks!\nmaintainer merge", "Thanks!\nmaintainer delegate"],
  close: false,
};

/** `PostActions.Preset.actions` in Lean: in the order they run. */
function presetActions(p) {
  const of = (kind, what, more) => ({
    id: p.id,
    name: `${p.name}: ${what}`,
    kind,
    label: null,
    body: null,
    trigger: null,
    preset: p.id,
    ...more,
  });
  return [
    ...(p.message.trim() === "" ? [] : [of("comment", "comment", { body: p.message })]),
    ...p.removeLabels.map((l) => of("removeLabel", `remove ${l}`, { label: l })),
    ...p.addLabels.map((l) => of("addLabel", `add ${l}`, { label: l })),
    ...(p.close ? [of("close", "close", {})] : []),
  ];
}

/** `PostActions.refusal` in Lean, against the fake's list. */
function refusal(a) {
  if (a.kind === "addLabel" && !allowlist.addLabels.includes(a.label))
    return `the GitHub proxy does not let the label '${a.label}' be added`;
  if (a.kind === "removeLabel" && !allowlist.removeLabels.includes(a.label))
    return `the GitHub proxy does not let the label '${a.label}' be removed`;
  if (a.kind === "comment" && !allowlist.comments.includes(a.body))
    return "the GitHub proxy does not list this comment's text";
  if (a.kind === "close" && !allowlist.close) return "the GitHub proxy does not let the PR be closed";
  return null;
}

const withRefusals = (presets) =>
  presets.map((p) => ({
    ...p,
    notAllowed: [...new Set(presetActions(p).map(refusal).filter((x) => x !== null))],
  }));

const rank = { comment: 0, removeLabel: 1, addLabel: 2, close: 3 };

/** `PostActions.plan` in Lean: each entry a preset whole or one of its actions. */
function plan(presets, wanted) {
  const out = [];
  for (const w of wanted) {
    const p = presets.find((x) => x.id === w.preset);
    if (p === undefined) return [null, `no preset '${w.preset}' in the repository's list`];
    const as = presetActions(p);
    const picked =
      w.kind === undefined
        ? as
        : as.filter(
            (a) => a.kind === w.kind && (a.label ?? null) === (w.label ?? null) &&
              (a.body ?? null) === (w.body ?? null),
          );
    if (picked.length === 0) return [null, `preset '${w.preset}' does not do that`];
    for (const a of picked)
      if (!out.some((b) => b.kind === a.kind && b.label === a.label && b.body === a.body))
        out.push(a);
  }
  out.sort((a, b) => rank[a.kind] - rank[b.kind]);
  return [
    out.map((a) => ({ ...a, state: "pending", error: null, startedAt: null, doneAt: null, url: null })),
    null,
  ];
}

const jobs = new Map();
const revisions = new Map();
for (const [id, status, prNumber, r] of [
  ["j-draft", "draft", 12, review],
  ["j-failed", "failed", 13, null],
  [
    "j-approved",
    "approved",
    14,
    { ...review, decision: "comment", comments: review.comments.slice(0, 2) },
  ],
  [
    "j-posted",
    "posted",
    15,
    {
      ...review,
      decision: "comment",
      body: "Two things before this goes in.\n\nThe new decision is not read yet.",
      comments: [
        { ...review.comments[0], severity: "blocker", body: "Not read by `Decision.ofJson`." },
        {
          file: "README.md",
          start_line: 2,
          end_line: 2,
          body: "A script tag in the README.",
          id: "c0ffee05",
          category: "docs",
          severity: "minor",
        },
      ],
    },
  ],
]) {
  jobs.set(id, track({
    id,
    owner: "chrisflav",
    name: "diff-reviewer",
    prNumber,
    headSha: "0123456789abcdef0123456789abcdef01234567",
    status,
    queueEntry: null,
    review: r,
    reviewError: null,
    version: 1,
    createdAt: now(),
    updatedAt: now(),
    baseSha: "89abcdef0123456789abcdef0123456789abcdef",
    title: `Add the dismiss decision (#${prNumber})`,
    prBody: "Adds `dismiss`.\n\n<script>alert('a PR body is text')</script>",
    error: status === "failed" ? "the run ended without a submission" : null,
    prType: status === "failed" ? null : "feature",
    // The posted job is from before the rubrics repository: a legacy version, no commit.
    rubricSha:
      status === "failed" || status === "posted"
        ? null
        : fakeSha(status === "draft" ? "c3" : "c2"),
    rubricVersion: status === "posted" ? 1 : null,
    notesVersion: status === "posted" ? 1 : null,
    directPosts: 0,
    postDirect: false,
    attempts: status === "failed" ? 2 : 1,
    postStartedAt: null,
    postedUrl: null,
    postNote: null,
    postedReview: null,
    // What the draft does after its post: the operator picked "Maintainer merge" for it.
    postActions:
      status === "draft" ? plan(seedPresets, [{ preset: "maintainer-merge" }])[0] : [],
    invalidPostActions: [],
    // The pull request's labels, as the platform keeps them: a pale one, a dark one, one without a
    // colour, and a name that is markup only as text. The failed job's were never read.
    labels: status === "failed" ? null : labelsOf(prNumber),
  }));
  const job = jobs.get(id);
  // The agent's draft, and for the posted job the edits and what GitHub holds.
  const revs = [];
  if (r !== null) revs.push(revision(job, 1, "agent", status === "posted" ? review : r));
  if (status === "posted") {
    revs.push(
      revision(job, 2, "person", {
        ...r,
        comments: [r.comments[0], ...review.comments.slice(1, 3)],
      }),
    );
    revs.push(revision(job, 3, "person", r));
    revs.push(revision(job, 4, "github", { ...r, body: `${r.body}` }));
    Object.assign(job, {
      version: 4,
      postedUrl: `https://github.com/chrisflav/diff-reviewer/pull/${prNumber}#pullrequestreview-2`,
    });
  }
  revisions.set(id, revs);
}

// The draft is of a fan-out: three sub-runs and the editor, which dropped a major among others.
{
  const job = jobs.get("j-draft");
  const sub = (key, category, comments, status = "submitted") => ({
    key,
    category,
    status,
    queueEntry: null,
    attempts: 1,
    error: null,
    comments,
    updatedAt: now(),
  });
  job.subRuns = [
    sub("default", null, 3),
    sub("correctness", "correctness", 4),
    sub("style", "style", null, "failed"),
    sub("editor", null, review.comments.length),
  ];
  const comment = (id, line, severity, category, body, more = {}) => ({
    file: "DiffReviewer/Types.lean",
    start_line: line,
    end_line: line,
    body,
    id,
    category,
    severity,
    ...more,
  });
  job.edited = {
    dropped: [
      {
        action: "drop",
        reason: "`Decision.ofJson` refuses an unknown string already, two lines below.",
        subRun: "correctness",
        comment: comment("ed000001", 10, "major", "correctness", "An unknown decision is accepted."),
      },
      {
        action: "drop",
        reason: "It names nothing the author could act on.",
        subRun: "default",
        comment: comment("ed000002", 44, "nit", "style", "<b>Hmm.</b>"),
      },
    ],
    merged: [
      {
        action: "merge",
        into: "c0ffee01",
        reason: "The same missing case.",
        subRun: "default",
        comment: comment("ed000003", 9, "minor", "correctness", "`dismiss` is not handled here.", {
          suggestion: '  | "dismiss" => .ok .dismiss',
        }),
      },
    ],
    cut: [],
    error: null,
  };
}

// The operator's notes on the draft, one with a conversation, and its replies, unread at first.
const reply = (id, author, body, more = {}) => ({
  id,
  author,
  body,
  runJob: null,
  part: null,
  createdAt: "2026-12-21T09:40:00Z",
  unread: false,
  ...more,
});
const noteOf = (id, body, more = {}) => ({
  id,
  owner: "chrisflav",
  name: "diff-reviewer",
  prNumber: 12,
  jobId: "j-draft",
  headSha: "0123456789abcdef0123456789abcdef01234567",
  scope: "run",
  body,
  anchor: null,
  runJob: null,
  createdAt: "2026-12-21T09:00:00Z",
  deletedAt: null,
  reopened: false,
  replies: [],
  ...more,
});
const notes = [
  noteOf("n1", "Does `ofJson` still refuse an unknown decision?", {
    runJob: "r-notes",
    anchor: {
      file: "DiffReviewer/Types.lean",
      side: "RIGHT",
      startLine: 9,
      endLine: 9,
      code: '  | "dismiss" => .dismiss',
      outdated: false,
    },
    replies: [
      reply("000000aa", "agent", "It does: the last arm throws on every other string, and no caller catches it.", {
        runJob: "r-notes",
        part: "correctness",
        unread: true,
      }),
    ],
  }),
  noteOf("n2", "Check that every use of the old name is gone.", {
    scope: "all",
    replies: [
      reply("000001aa", "agent", "I searched the checkout: two uses are left, in `Main.lean`. I made a comment of the first.", {
        runJob: "r-notes",
        part: "general",
      }),
      reply("000002aa", "operator", "And in the tests?", { createdAt: "2026-12-21T10:05:00Z" }),
      reply("000003aa", "agent", "None: the tests name the new one only. <b>This is not bold.</b>", {
        runJob: "r-notes-2",
        part: "general",
        createdAt: "2026-12-21T10:30:00Z",
        unread: true,
      }),
    ],
  }),
  // The agent's own notes for the operator (API 1.31.0): unread at first.
  noteOf("n3", "Not built: Mathlib's cache was not reachable from the sandbox, so the new `Decision.dismiss` arm is checked by reading only. `lake build DiffReviewer.Types` would settle it.", {
    scope: "all",
    author: "agent",
    authorRun: "r-notes-2",
    part: "general",
    unread: true,
  }),
  noteOf("n4", "An idea beyond this pull request, unsure: `Decision` could derive `ToJson` and drop the hand-written arms; a follow-up could do it for `Side` too.", {
    scope: "all",
    author: "agent",
    authorRun: "r-notes-2",
    part: "correctness",
    unread: true,
    anchor: {
      file: "DiffReviewer/Types.lean",
      side: "RIGHT",
      startLine: 8,
      endLine: 9,
      code: "  | requestChanges\n  | dismiss",
      outdated: false,
    },
  }),
];
const countReplies = () => {
  jobs.get("j-draft").unreadReplies =
    notes.flatMap((n) => n.replies).filter((r) => r.unread).length +
    notes.filter((n) => n.unread === true).length;
};
countReplies();

function notesRoute(req, res, job, noteId, noteAction, body) {
  const items = notes.filter((n) => n.jobId === job.id);
  if (noteId === undefined && req.method === "GET") return send(res, 200, { items });
  const note = items.find((n) => n.id === noteId);
  if (req.method === "DELETE") {
    note.deletedAt = now();
    return send(res, 200, note);
  }
  if (noteId === "seen") {
    for (const r of items.flatMap((n) => n.replies)) if (body.replies.includes(r.id)) r.unread = false;
    for (const n of items) if ((body.notes ?? []).includes(n.id)) n.unread = false;
    countReplies();
    return send(res, 200, { seen: body.replies.length + (body.notes ?? []).length });
  }
  if (noteAction === "promote") {
    // As a person's edit of the draft: a comment on its lines, or a paragraph of the summary.
    if (body.version !== job.version) return send(res, 409, { error: `job ${job.id} has changed since it was read; reload it` });
    const r = job.review;
    const a = note.anchor;
    const toComment = body.to === undefined ? a !== null : body.to === "comment";
    if (toComment && a !== null)
      r.comments = [
        ...r.comments,
        { id: randomBytes(4).toString("hex"), file: a.file, start_line: a.startLine, end_line: a.endLine, side: a.side, body: note.body, suggestion: null },
      ];
    else r.body = r.body.trim() === "" ? note.body : `${r.body}\n\n${note.body}`;
    note.deletedAt = now();
    note.unread = false;
    countReplies();
    job.version += 1;
    job.updatedAt = now();
    return send(res, 200, job);
  }
  if (noteAction === "replies") {
    note.replies.push(reply(randomBytes(4).toString("hex"), "operator", body.body, { createdAt: now() }));
    if (body.scope === "all") note.scope = "all";
    else note.reopened = note.scope === "run" && note.runJob !== null;
    return send(res, 201, note);
  }
  const made = noteOf(randomBytes(4).toString("hex"), body.body, { scope: body.scope, createdAt: now() });
  notes.push(made);
  return send(res, 201, made);
}

function labelsOf(prNumber) {
  const all = [
    { name: "t-algebra", color: "d4c5f9", description: "Algebra (groups, rings, fields, …)" },
    { name: "awaiting-author", color: "0e8a16", description: "A reviewer asked for changes" },
    { name: "WIP", color: null, description: null },
    { name: "<b>not bold</b>", color: "1d2939", description: "<img src=x onerror=alert(1)>" },
  ];
  return prNumber === 12 ? all : all.slice(0, 2);
}

function revision(job, version, author, r) {
  return {
    jobId: job.id,
    version,
    author,
    review: structuredClone(r),
    reviewError: null,
    createdAt: new Date(Date.now() - (10 - version) * 60000).toISOString(),
  };
}

// The rubrics repository: one GitHub repository, a directory `<owner>/<name>` per repository
// (`rubric.md`, `types/<type>.md`, `style.md`). Its commits, oldest first, each touching one
// directory: a document, or `doc: null` with the `error` it does not parse with.
const featureType = {
  name: "feature",
  description: "Adds new definitions or theorems.",
  rubric:
    "Check the names against the naming convention, and that every new definition has a docstring.\n\n<script>alert('a rubric is text')</script>",
  categories: [
    { name: "correctness", description: "Wrong, or proves the wrong thing." },
    { name: "naming", description: "Against the naming convention." },
    { name: "style", description: "Formatting and layout." },
  ],
  // Front matter a newer build reads: shown as it is.
  colour: "green",
};
const union = (a, b) => [...new Set([...a, ...b])];
const day = 86400000;
const rubricsRepo = "chrisflav/review-rubrics";
// `/__fake/rubrics-repo?configured=0` turns the rubrics repository off.
let rubricsConfigured = true;
let rubricsCheckedAt = now();
const rubricCommits = [];
const emptyDoc = { defaultRubric: "", prTypes: [], fanout: false, styleNotes: "" };

/** The commit of `dir` that is newest at global index `i` (inclusive), or undefined. */
function dirAt(dir, i) {
  for (let k = Math.min(i, rubricCommits.length - 1); k >= 0; k--)
    if (rubricCommits[k].dir === dir) return rubricCommits[k];
  return undefined;
}

/** Add a commit touching `dir`; its provenance is the last one's and `more`. */
function commitRubric(dir, doc, meta, more = { samples: [], prs: [] }, error = null) {
  const last = dirAt(dir, rubricCommits.length - 1);
  const c = {
    sha: fakeSha(meta.id ?? `${dir}:${rubricCommits.length}:${Date.now()}`),
    dir,
    message: meta.message,
    author: meta.author ?? "Kim",
    authorLogin: meta.authorLogin === undefined ? "kim" : meta.authorLogin,
    date: meta.date ?? now(),
    legacyVersion: meta.legacyVersion ?? null,
    doc,
    error,
    derivedFrom: union(last?.derivedFrom ?? [], more.samples),
    derivedFromPulls: union(last?.derivedFromPulls ?? [], more.prs),
  };
  rubricCommits.push(c);
  rubricsCheckedAt = now();
  return c;
}

const ago = (days) => new Date(Date.now() - days * day).toISOString();
const v1Doc = {
  defaultRubric: "Proofs must not use `sorry`.",
  prTypes: [featureType],
  fanout: false,
  styleNotes: "One sentence a comment.\nNo praise.",
};
commitRubric(
  "chrisflav/unreadable",
  { ...emptyDoc, defaultRubric: "Nothing special." },
  { id: "u1", message: "Add a rubric for chrisflav/unreadable", date: ago(8) },
);
commitRubric("chrisflav/diff-reviewer", v1Doc, {
  id: "c1",
  message: "Export rubric version 1 of chrisflav/diff-reviewer\n\nFrom the platform's database.",
  author: "diff-reviewer",
  authorLogin: null,
  date: ago(7),
  legacyVersion: 1,
});
commitRubric(
  "chrisflav/diff-reviewer",
  {
    ...v1Doc,
    defaultRubric: "Proofs must not use `sorry`.\nPrefer `simp only` in the middle of a proof.",
    prTypes: [
      {
        ...featureType,
        categories: [
          ...featureType.categories,
          { name: "docs", description: "Missing documentation." },
        ],
      },
      {
        name: "refactor",
        description: "Moves or renames without changing what is proved.",
        rubric: "Check that nothing is lost and that deprecations are added.",
        categories: [],
      },
    ],
    reviewers: ["kim"],
  },
  { id: "c2", message: "Add a docs category (#3)\n\nProposal p-accepted.", date: ago(4) },
  {
    samples: ["s-04", "s-05"],
    prs: ["chrisflav/diff-reviewer#104", "chrisflav/diff-reviewer#105"],
  },
);
commitRubric(
  "chrisflav/unreadable",
  null,
  { id: "u2", message: "Weigh the categories", date: ago(2) },
  undefined,
  {
    file: "chrisflav/unreadable/types/feature.md",
    line: 4,
    message: "'categories' must map each name to a description, not to a number",
  },
);
{
  const c2 = rubricCommits.find((c) => c.sha === fakeSha("c2"));
  const doc = structuredClone(c2.doc);
  doc.styleNotes += "\nSuggest a fix, do not ask a question.";
  doc.prTypes[1].fanout = true;
  commitRubric("chrisflav/diff-reviewer", doc, {
    id: "c3",
    message: "Suggest, don't ask; fan refactors out",
    author: "Alice",
    authorLogin: "alice",
    date: ago(1),
  });
}

const commitIndex = (sha) => rubricCommits.findIndex((c) => c.sha === sha);

/**
 * The commit a repository's rubric is in use at: the newest at which its directory parses, and
 * why the head is not that commit (its directory does not parse there).
 */
function rubricInUse(dir) {
  const head = rubricCommits.length - 1;
  const last = dirAt(dir, head);
  if (last === undefined || last.doc !== null) return { index: head, error: null };
  // The head's directory does not parse: the commit before the one that broke it.
  let k = commitIndex(last.sha) - 1;
  while (k >= 0 && dirAt(dir, k) !== undefined && dirAt(dir, k).doc === null)
    k = commitIndex(dirAt(dir, k).sha) - 1;
  return { index: k, error: last.error };
}

/** `RubricView`: the rubric of `owner/name` at global commit `i`, read as the server reads it. */
function rubricView(owner, name, i, extra = {}) {
  const dir = `${owner}/${name}`;
  const out = {
    owner,
    name,
    repository: rubricsConfigured ? rubricsRepo : null,
    branch: "main",
    directory: dir,
    sha: null,
    headSha: null,
    checkedAt: rubricsConfigured ? rubricsCheckedAt : null,
    error: null,
    exists: false,
    ...emptyDoc,
    files: [],
    treeUrl: null,
    legacyVersion: null,
    derivedFrom: [],
    derivedFromPulls: [],
    ...extra,
  };
  if (!rubricsConfigured)
    return {
      ...out,
      error: { file: null, line: null, message: "no rubrics repository is configured" },
    };
  if (i < 0) return out;
  const at = rubricCommits[i];
  const c = dirAt(dir, i);
  const gh = `https://github.com/${rubricsRepo}`;
  const atHead = dirAt(dir, rubricCommits.length - 1);
  out.sha = at.sha;
  out.treeUrl = atHead === undefined ? null : `${gh}/tree/main/${dir}`;
  if (c === undefined) return out;
  out.exists = true;
  out.legacyVersion = c.legacyVersion;
  out.derivedFrom = c.derivedFrom;
  out.derivedFromPulls = c.derivedFromPulls;
  if (c.doc === null) return { ...out, error: out.error ?? c.error };
  const paths = [
    "rubric.md",
    ...c.doc.prTypes.map((t) => `types/${t.name}.md`),
    ...(c.doc.styleNotes === "" ? [] : ["style.md"]),
  ];
  return {
    ...out,
    ...structuredClone(c.doc),
    files: paths.map((p) => ({
      path: `${dir}/${p}`,
      url: `${gh}/blob/${at.sha}/${dir}/${p}`,
      editUrl: `${gh}/edit/main/${dir}/${p}`,
    })),
  };
}

/** `GET …/rubrics`: the rubric in use, and why the head is not it. */
function currentRubric(owner, name) {
  if (!rubricsConfigured) return rubricView(owner, name, -1);
  if (rubricCommits.length === 0)
    return rubricView(owner, name, -1, {
      error: { file: null, line: null, message: `${rubricsRepo} has no branch main` },
    });
  const { index, error } = rubricInUse(`${owner}/${name}`);
  return rubricView(owner, name, index, {
    headSha: rubricCommits[rubricCommits.length - 1].sha,
    error,
  });
}

/** The document of `dir` at `sha` (empty where there is none); null when it does not parse. */
function docAt(dir, sha) {
  const i = commitIndex(sha);
  const c = i < 0 ? undefined : dirAt(dir, i);
  if (c === undefined) return emptyDoc;
  return c.doc;
}

/** The commit a job was reviewed against: its own, or for one from before, the one in use. */
function jobRubricDoc(job) {
  const dir = `${job.owner}/${job.name}`;
  if (typeof job.rubricSha === "string") return docAt(dir, job.rubricSha);
  if (job.rubricVersion === 0) return null;
  const { index } = rubricInUse(dir);
  return index < 0 ? null : (dirAt(dir, index)?.doc ?? null);
}

/** `categoriesFor` of the rubric the job was reviewed against: empty is free text. */
function allowedCategories(job) {
  const d = jobRubricDoc(job);
  if (d === null) return [];
  const t = d.prTypes.find((x) => x.name === job.prType);
  if (t !== undefined) return (t.categories ?? []).map((c) => c.name);
  return [...new Set(d.prTypes.flatMap((x) => (x.categories ?? []).map((c) => c.name)))];
}

/** What the rubric at `sha` of a repository was derived from. */
function derivedOf(owner, name, sha) {
  const i = sha === null ? -1 : commitIndex(sha);
  const c = i < 0 ? undefined : dirAt(`${owner}/${name}`, i);
  return { samples: c?.derivedFrom ?? [], prs: c?.derivedFromPulls ?? [] };
}



function page(items, url) {
  const limit = Number(url.searchParams.get("limit") ?? 50);
  const offset = Number(url.searchParams.get("offset") ?? 0);
  const slice = items.slice(offset, offset + limit);
  return { items: slice, nextOffset: offset + limit < items.length ? offset + limit : null };
}

const repos = new Map([
  [
    "chrisflav/diff-reviewer",
    {
      owner: "chrisflav",
      name: "diff-reviewer",
      mode: "staged",
      autoReview: false,
      trustedReviewers: ["alice", "bob"],
      evalShare: 50,
      checkSuggestions: false,
      reReviewTriggers: ["mention", "reRequest"],
      presets: withRefusals(seedPresets),
      invalidPresets: [],
      postAllowlist: false,
      allowedFrom: "legacyActions",
      version: 3,
      createdAt: now(),
    },
  ],
  [
    "chrisflav/unreadable",
    {
      owner: "chrisflav",
      name: "unreadable",
      mode: "staged",
      autoReview: false,
      trustedReviewers: [],
      evalShare: 50,
      checkSuggestions: false,
      reReviewTriggers: ["mention", "reRequest"],
      version: 1,
      createdAt: now(),
    },
  ],
]);

/** `validLogin` in Lean. */
const validLogin = (s) =>
  s.length > 0 &&
  s.length <= 39 &&
  !s.startsWith("-") &&
  !s.endsWith("-") &&
  !s.includes("--") &&
  /^[A-Za-z0-9-]+$/.test(s);

/** `putRepo` in Lean: versioned, `trustedReviewers` kept when left out. */
function putRepo(owner, name, body) {
  const key = `${owner}/${name}`.toLowerCase();
  const old = repos.get(key);
  const current = old?.version ?? 0;
  for (const f of ["styleNotes", "fromProposal"])
    if (body[f] !== undefined)
      return [
        400,
        {
          error: `'${f}' is not a setting: the style notes live in the rubrics repository, as ${key}/style.md`,
        },
      ];
  if (body.mode !== undefined && body.mode !== null && !["staged", "direct"].includes(body.mode))
    return [400, { error: `'mode' must be 'staged' or 'direct', not '${body.mode}'` }];
  let trusted = old?.trustedReviewers ?? [];
  if (body.trustedReviewers !== undefined && body.trustedReviewers !== null) {
    const t = body.trustedReviewers;
    if (!Array.isArray(t) || !t.every((l) => typeof l === "string"))
      return [400, { error: "'trustedReviewers' must be an array of GitHub logins" }];
    const bad = t.find((l) => !validLogin(l));
    if (bad !== undefined) return [400, { error: `'${bad}' is not a GitHub login` }];
    if (t.length > 50)
      return [400, { error: `'trustedReviewers' names ${t.length} logins; at most 50` }];
    trusted = [...new Set(t.map((l) => l.toLowerCase()))];
  }
  let evalShare = old?.evalShare ?? 50;
  if (body.evalShare !== undefined && body.evalShare !== null) {
    if (!Number.isInteger(body.evalShare))
      return [400, { error: "'evalShare' must be a whole number of percent" }];
    if (body.evalShare < 0 || body.evalShare > 100)
      return [400, { error: "'evalShare' must be between 0 and 100" }];
    evalShare = body.evalShare;
  }
  let checkSuggestions = old?.checkSuggestions ?? false;
  if (body.checkSuggestions !== undefined && body.checkSuggestions !== null) {
    if (typeof body.checkSuggestions !== "boolean")
      return [400, { error: "'checkSuggestions' must be true or false" }];
    checkSuggestions = body.checkSuggestions;
  }
  let reReviewTriggers = old?.reReviewTriggers ?? ["mention", "reRequest"];
  if (body.reReviewTriggers !== undefined && body.reReviewTriggers !== null) {
    const ok = (t) =>
      ["mention", "reRequest", "newCommits"].includes(t) ||
      (typeof t === "string" && /^labelRemoved:\S/.test(t));
    if (!Array.isArray(body.reReviewTriggers) || !body.reReviewTriggers.every(ok))
      return [400, { error: "'reReviewTriggers' must name known triggers" }];
    reReviewTriggers = [...new Set(body.reReviewTriggers)];
  }
  if (body.postActions !== undefined)
    return [400, { error: "'postActions' is replaced by 'presets' (API 1.33.0)" }];
  let presets = (old?.presets ?? []).map(({ notAllowed: _, ...p }) => p);
  if (body.presets !== undefined && body.presets !== null) {
    if (!Array.isArray(body.presets)) return [400, { error: "'presets' must be an array" }];
    presets = body.presets;
  }
  if (body.version !== undefined && body.version !== null && body.version !== current)
    return [
      409,
      {
        error: `the settings of ${key} have changed since they were read (version ${body.version}, now ${current}); reload them`,
      },
    ];
  const repo = {
    owner: owner.toLowerCase(),
    name: name.toLowerCase(),
    mode: body.mode ?? "staged",
    autoReview: body.autoReview ?? false,
    trustedReviewers: trusted,
    evalShare,
    checkSuggestions,
    reReviewTriggers,
    presets: withRefusals(presets),
    invalidPresets: [],
    postAllowlist: false,
    allowedFrom: "legacyActions",
    version: current + 1,
    createdAt: old?.createdAt ?? now(),
  };
  repos.set(key, repo);
  return [old === undefined ? 201 : 200, repo];
}

// The inbox (API 1.5.0): a few pull requests of chrisflav/diff-reviewer the operator is in.
const hoursAgo = (h) =>
  new Date(Date.now() - h * 3600 * 1000).toISOString().replace(/\.\d+Z$/, "Z");
const fakeHead = "4f1c2b9e8d7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c";
const fakeBase = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567";
function inboxPull(number, over) {
  return {
    owner: "chrisflav",
    name: "diff-reviewer",
    number,
    title: `Pull request ${number}`,
    author: "alice",
    prState: "open",
    draft: false,
    url: `https://github.com/chrisflav/diff-reviewer/pull/${number}`,
    headSha: fakeHead,
    labels: [],
    ci: "SUCCESS",
    openedAt: hoursAgo(200),
    updatedAt: hoursAgo(3),
    closedAt: null,
    state: "waitingOnAuthor",
    since: hoursAgo(48),
    reasons: [],
    requested: null,
    assigned: false,
    lastReview: null,
    threads: { open: 0, replied: 0, outdated: 0, resolved: 0 },
    involvement: ["reviewed"],
    latestJob: null,
    agentReview: null,
    found: null,
    size: null,
    syncedAt: hoursAgo(0.1),
    dirty: false,
    error: null,
    ...over,
  };
}
const myReview = { at: hoursAgo(48), state: "CHANGES_REQUESTED", commit: fakeBase, url: null };
// The agent's review of each (API 1.26.0): 43 has none.
const agentReview = (over) => ({
  state: "current",
  jobId: "j-draft",
  runFor: null,
  status: "draft",
  headSha: fakeHead,
  decision: null,
  comments: null,
  severities: null,
  approves: false,
  incrementalSince: null,
  outcome: null,
  before: null,
  others: [],
  newestRejected: false,
  partial: false,
  mayBeOutdated: false,
  ...over,
});
// Pull request 41 has a history of its own: a review posted at the head before the author's
// last push, one left stale at that head, and the draft of the head now.
for (const [id, status, head, hours] of [
  ["j-41-posted", "posted", fakeBase, 48],
  ["j-41-stale", "stale", fakeBase, 30],
  ["j-41", "draft", fakeHead, 2],
]) {
  const template = jobs.get(status === "posted" ? "j-posted" : "j-draft");
  jobs.set(id, track({
    ...structuredClone({ ...template, suggestionWarnings: undefined }),
    id,
    prNumber: 41,
    headSha: head,
    status,
    title: "Read the timeline through GraphQL",
    createdAt: hoursAgo(hours),
    updatedAt: hoursAgo(hours),
    postedUrl:
      status === "posted"
        ? "https://github.com/chrisflav/diff-reviewer/pull/41#pullrequestreview-1"
        : null,
    postActions: status === "draft" ? template.postActions : [],
  }));
  revisions.set(id, structuredClone(revisions.get(template.id) ?? []));
}

const inboxItems = [
  inboxPull(41, {
    title: "Read the timeline through GraphQL",
    state: "waitingForMe",
    since: hoursAgo(5),
    labels: [{ name: "awaiting-review", color: "0e8a16", description: null }],
    reasons: [
      {
        kind: "labelRemoved",
        at: hoursAgo(5),
        actor: "alice",
        text: "label awaiting-author removed by alice",
        url: null,
      },
    ],
    lastReview: myReview,
    threads: { open: 1, replied: 1, outdated: 0, resolved: 1 },
    agentReview: agentReview({
      jobId: "j-posted",
      status: "posted",
      decision: "request_changes",
      comments: 4,
      severities: { nit: 1, minor: 0, major: 2, blocker: 1 },
      outcome: { decision: "comment", status: "posted" },
    }),
  }),
  inboxPull(44, {
    title: "Cache the diff of a merge commit",
    state: "waitingForMe",
    since: hoursAgo(4),
    lastReview: myReview,
    agentReview: agentReview({
      approves: true,
      decision: "approve",
      comments: 1,
      severities: { nit: 1, minor: 0, major: 0, blocker: 0 },
      outcome: { decision: "approve", status: "draft" },
    }),
  }),
  inboxPull(45, {
    title: "Say which rule found a review",
    state: "waitingForMe",
    since: hoursAgo(3),
    lastReview: myReview,
    agentReview: agentReview({ state: "older", status: "stale", headSha: fakeBase }),
  }),
  inboxPull(46, {
    title: "Read the labels again on a push",
    state: "waitingForMe",
    since: hoursAgo(2),
    ci: "PENDING",
    lastReview: myReview,
    agentReview: agentReview({ state: "inProgress", status: "running" }),
  }),
  inboxPull(48, {
    title: "Follow a force-push",
    state: "waitingForMe",
    since: hoursAgo(1.6),
    lastReview: myReview,
    agentReview: agentReview({
      decision: "approve",
      comments: 0,
      severities: { nit: 0, minor: 0, major: 0, blocker: 0 },
      incrementalSince: fakeBase,
      before: { jobId: "j-posted", decision: "request_changes" },
      outcome: { decision: "approve", status: "draft" },
    }),
  }),
  inboxPull(49, {
    title: "Retry a refused search",
    state: "waitingForMe",
    since: hoursAgo(1.3),
    lastReview: myReview,
    error: "GitHub answered 502",
    agentReview: agentReview({
      decision: "approve",
      comments: 0,
      severities: { nit: 0, minor: 0, major: 0, blocker: 0 },
      mayBeOutdated: true,
      outcome: { decision: "approve", status: "posted" },
    }),
  }),
  inboxPull(50, {
    title: "Name the sub-runs",
    state: "waitingForMe",
    since: hoursAgo(1.2),
    lastReview: myReview,
    agentReview: agentReview({
      decision: "request_changes",
      comments: 2,
      severities: { nit: 1, minor: 0, major: 0, blocker: 1 },
      others: ["approve"],
      outcome: { decision: "request_changes", status: "draft" },
    }),
  }),
  inboxPull(51, {
    title: "Sort the rules",
    state: "waitingForMe",
    since: hoursAgo(1.1),
    lastReview: myReview,
    agentReview: agentReview({
      decision: "approve",
      comments: 0,
      severities: { nit: 0, minor: 0, major: 0, blocker: 0 },
      newestRejected: true,
      outcome: { decision: "approve", status: "draft" },
    }),
  }),
  inboxPull(60, {
    reasons: [{ kind: "found", at: hoursAgo(9), actor: "", text: "found by quick approvals", url: null }],
    title: "Spell the rubric's headings alike",
    author: "dana",
    state: "found",
    since: hoursAgo(9),
    involvement: [],
    labels: [{ name: "easy", color: "c2e0c6", description: null }],
    size: { additions: 6, deletions: 4, changedFiles: 1 },
    found: { jobId: "j-draft", ruleId: "r-quick", rule: "quick approvals", pickReason: null, at: hoursAgo(9) },
    agentReview: agentReview({
      approves: true,
      decision: "approve",
      comments: 0,
      severities: { nit: 0, minor: 0, major: 0, blocker: 0 },
      outcome: { decision: "approve", status: "draft" },
    }),
  }),
  inboxPull(61, {
    unreadNotes: 2,
    reasons: [{ kind: "found", at: hoursAgo(8), actor: "", text: "found by small fixes, picked", url: null }],
    title: "Count a picker's candidates once",
    author: "erin",
    state: "found",
    since: hoursAgo(8),
    involvement: [],
    ci: "PENDING",
    size: { additions: 40, deletions: 12, changedFiles: 3 },
    found: {
      jobId: "j-draft",
      ruleId: "r-picked",
      rule: "small fixes, picked",
      pickReason:
        "A small, self-contained fix to how candidates are counted: the change is in one function, it comes with a test, and the author answered the earlier review quickly. It touches nothing the other open pull requests change.",
      at: hoursAgo(8),
    },
    agentReview: agentReview({
      decision: "request_changes",
      comments: 2,
      severities: { nit: 1, minor: 0, major: 1, blocker: 0 },
      outcome: { decision: "request_changes", status: "draft" },
    }),
  }),
  inboxPull(63, {
    title: "Generalise the lemma to monoids",
    author: "frank",
    state: "found",
    since: hoursAgo(6),
    involvement: [],
    reasons: [{ kind: "found", at: hoursAgo(6), actor: "", text: "found by quick approvals", url: null }],
    labels: [{ name: "awaiting-author", color: "e99695", description: null }],
    size: { additions: 12, deletions: 2, changedFiles: 1 },
    found: {
      jobId: "j-draft",
      ruleId: "r-quick",
      rule: "quick approvals",
      pickReason: null,
      at: hoursAgo(6),
      noLongerMatches: "labelled `awaiting-author`, which rule 'quick approvals' leaves out",
    },
    agentReview: agentReview({
      decision: "approve",
      comments: 0,
      severities: { nit: 0, minor: 0, major: 0, blocker: 0 },
      outcome: { decision: "approve", status: "draft" },
      sinceDraft: [
        { kind: "labeled", actor: "snirbroshi", at: hoursAgo(3), label: "awaiting-author", state: null, url: null },
        { kind: "comment", actor: "snirbroshi", at: hoursAgo(3), label: null, state: null, url: "https://github.com/chrisflav/diff-reviewer/pull/63#issuecomment-1" },
      ],
    }),
  }),
  inboxPull(62, {
    reasons: [{ kind: "found", at: hoursAgo(7), actor: "", text: "found by quick approvals", url: null }],
    title: "Keep the order of the labels",
    author: "dana",
    state: "found",
    since: hoursAgo(7),
    involvement: [],
    size: { additions: 3, deletions: 1, changedFiles: 1 },
    found: { jobId: "j-draft", ruleId: "r-quick", rule: "quick approvals", pickReason: null, at: hoursAgo(7) },
    agentReview: agentReview({ state: "inProgress", status: "running" }),
  }),
  inboxPull(47, {
    title: "Tidy the README",
    state: "waitingForMe",
    since: hoursAgo(1),
    lastReview: myReview,
  }),
  inboxPull(42, {
    title: "Count open threads",
    author: "bob",
    state: "requested",
    since: hoursAgo(20),
    ci: "PENDING",
    reasons: [
      {
        kind: "requested",
        at: hoursAgo(20),
        actor: "bob",
        text: "review requested by bob",
        url: null,
      },
    ],
    requested: { login: "chrisflav" },
    involvement: ["requested"],
  }),
  inboxPull(43, {
    title: "Tidy the settings page",
    state: "waitingOnAuthor",
    lastReview: myReview,
    ci: "FAILURE",
    reasons: [
      {
        kind: "reviewed",
        at: hoursAgo(48),
        actor: "chrisflav",
        text: "you requested changes",
        url: null,
      },
    ],
    threads: { open: 2, replied: 0, outdated: 0, resolved: 0 },
  }),
  inboxPull(40, {
    title: "Fix the merge of reviews",
    prState: "merged",
    state: "merged",
    closedAt: hoursAgo(30),
    reasons: [{ kind: "merged", at: hoursAgo(30), actor: "bob", text: "merged by bob", url: null }],
  }),
  // The operator's own (API 1.28.0): what each waits on, their move first.
  ...[
    [70, "Inbox: a tab of my own pull requests", 0, 5, [
      ["changesRequested", "changes requested by alice", "alice"],
      ["newComments", "2 new comments by alice, bob since your last push or comment", "alice"],
      ["reviewRequested", "review requested from bob", ""],
    ], []],
    [71, "Discovery: leave out the operator's own", 1, 2, [
      ["ciFailing", "CI failing", ""],
      ["approved", "approved by carol", "carol"],
      ["maintainer-merge", "maintainer-merge", "carol"],
    ], ["maintainer-merge"]],
    [72, "Store: keep whether a pull request merges", 2, 30, [
      ["conflict", "merge conflict", ""],
      ["reviewRequested", "review requested from chrisflav/reviewers", ""],
    ], ["merge-conflict"]],
    [73, "Docs: the inbox's tabs", 4, 8, [
      ["approved", "approved by alice, bob", "bob"],
      ["ready-to-merge", "ready-to-merge", "bob"],
    ], ["ready-to-merge"]],
    [74, "Web: sort the rules by name", 4, 20, [
      ["reviewRequested", "review requested from alice", ""],
    ], []],
  ].map(([n, title, rank, h, waits, labels]) =>
    inboxPull(n, {
      title,
      author: "chrisflav",
      state: "mine",
      since: hoursAgo(h),
      updatedAt: hoursAgo(h),
      ci: rank === 1 ? "FAILURE" : "SUCCESS",
      labels: labels.map((name) => ({ name, color: "ededed" })),
      involvement: ["authored"],
      reasons: waits.map(([kind, text, actor]) => ({
        kind,
        at: hoursAgo(h),
        actor,
        text,
        url: null,
      })),
      own: { rank, needsMe: rank < 4 },
    }),
  ),
];
function thread(id, status, comments, extra = {}) {
  return {
    id,
    path: "DiffReviewer/Inbox.lean",
    line: status === "outdated" ? null : 120,
    originalLine: 118,
    resolved: status === "resolved",
    outdated: status === "outdated",
    resolvedBy: status === "resolved" ? "alice" : null,
    comments,
    truncated: false,
    mine: true,
    status,
    repliedBy: status === "replied" ? "alice" : null,
    assessment: null,
    ...extra,
  };
}
const c = (id, author, body, h) => ({
  id,
  author,
  body,
  at: hoursAgo(h),
  url: `https://github.com/chrisflav/diff-reviewer/pull/41#discussion_r${id}`,
  reviewId: 900,
});
function inboxPullPage(item) {
  const reviewed = item.lastReview !== null;
  const events = [
    { kind: "commit", at: hoursAgo(60), actor: item.author, commit: fakeBase, body: "First go" },
    ...(reviewed
      ? [
          {
            kind: "review",
            at: hoursAgo(48),
            actor: "chrisflav",
            id: 900,
            state: "CHANGES_REQUESTED",
            body: "A few things.",
            mine: true,
          },
          {
            kind: "review",
            at: hoursAgo(47),
            actor: "chrisflav",
            id: 901,
            state: "COMMENTED",
            body: "The agent's review.",
            jobId: [...jobs.keys()][0] ?? null,
            mine: true,
          },
        ]
      : []),
    {
      kind: "commit",
      at: hoursAgo(10),
      actor: item.author,
      commit: fakeHead,
      body: "Address review",
    },
    { kind: "unlabeled", at: hoursAgo(5), actor: item.author, label: "awaiting-author" },
    { kind: "comment", at: hoursAgo(4), actor: "bob", body: "Looks better now, @chrisflav?" },
    { kind: "mention", at: hoursAgo(4), actor: "bob", place: "comment" },
  ].map((e) => ({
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
    ...e,
  }));
  const threads = reviewed
    ? [
        thread("t1", "replied", [
          c(1, "chrisflav", "This should read the reviews apart.", 48),
          c(2, "alice", "Done, see the new query.", 6),
        ], {
          assessment: {
            id: 1,
            addressed: "partial",
            note: "The query reads them, but the merge still drops the oldest.",
            jobId: [...jobs.keys()][0] ?? "job",
          },
        }),
        thread("t2", "open", [c(3, "chrisflav", "Name this after what it counts.", 48)]),
        thread("t3", "resolved", [c(4, "chrisflav", "Typo.", 48)]),
      ]
    : [];
  return {
    ...item,
    events,
    threads,
    jobs: [...jobs.values()]
      .filter((j) => j.owner === item.owner && j.name === item.name && j.prNumber === item.number)
      .map((j) => ({
        id: j.id,
        status: j.status,
        kind: j.kind ?? "review",
        headSha: j.headSha,
        createdAt: j.createdAt,
        updatedAt: j.updatedAt,
        postedUrl: j.postedUrl,
        startedBy: j.startedBy ?? null,
        runFor: j.runFor ?? null,
        ruleId: j.ruleId ?? null,
      })),
    truncated: false,
    login: "chrisflav",
    reReviewTriggers: repos.get("chrisflav/diff-reviewer")?.reReviewTriggers ?? [],
  };
}
// Review statistics (API 1.19.0): a made-up year of reviews, the same for every repository.
function statsReply() {
  const now = new Date();
  const today = now.toISOString().slice(0, 10);
  const day = (i) => new Date(Date.parse(`${today}T00:00:00Z`) - i * 86_400_000);
  const daily = [];
  for (let i = 364; i >= 0; i--) {
    const reviews = (i * 7) % 5 === 0 ? 0 : ((i * 13) % 9) + (i % 6 === 0 ? 6 : 0);
    daily.push({
      date: day(i).toISOString().slice(0, 10),
      reviews,
      pulls: Math.ceil(reviews / 2),
      allReviews: reviews * 9 + 40,
      allPulls: 30 + (i % 11),
    });
  }
  const others = ["kim-em", "eric-wieser", "YaelDillies", "jcommelin", "urkud", "j-loreaux",
    "adomani", "grunweg", "riccardobrasca", "sgouezel", "PatrickMassot", "dagurtomas"];
  const window = (id, days) => {
    const ds = daily.slice(-days);
    const mine = ds.reduce((a, d) => a + d.reviews, 0);
    const minePulls = ds.reduce((a, d) => a + d.pulls, 0);
    const total = ds.reduce((a, d) => a + d.allReviews, 0);
    const pulls = ds.reduce((a, d) => a + d.allPulls, 0);
    const people = others.map((login, i) => ({
      login,
      reviews: Math.round((total * (12 - i)) / 160),
      pulls: Math.round((pulls * (12 - i)) / 140),
    }));
    people.push({ login: "chrisflav", reviews: mine, pulls: minePulls });
    const rank = (key) => {
      const sorted = [...people].sort((a, b) => b[key] - a[key] || a.login.localeCompare(b.login));
      const entries = sorted.map((p) => ({
        rank: 1 + sorted.filter((q) => q[key] > p[key]).length,
        login: p.login,
        reviews: p.reviews,
        pulls: p.pulls,
        reviewShare: total === 0 ? null : Math.round((p.reviews / total) * 10000) / 10000,
        pullShare: pulls === 0 ? null : Math.round((p.pulls / pulls) * 10000) / 10000,
      }));
      return {
        top: entries.slice(0, 10),
        me: mine === 0 ? null : (entries.find((e) => e.login === "chrisflav") ?? null),
      };
    };
    return {
      id,
      days,
      since: `${day(days - 1).toISOString().slice(0, 10)}T00:00:00Z`,
      mine: { reviews: mine, pulls: minePulls },
      total: { reviews: total, pulls, reviewers: people.length + 30 },
      byReviews: rank("reviews"),
      byPulls: rank("pulls"),
    };
  };
  return {
    login: "chrisflav",
    now: now.toISOString().replace(/\.\d+Z$/, "Z"),
    timeZone: "UTC",
    today,
    syncOn: true,
    repos: [...repos.values()].map((r, i) => ({
      owner: r.owner,
      name: r.name,
      windows: [window("today", 1), window("7d", 7), window("30d", 30), window("365d", 365)],
      daily: daily.filter((d) => d.allReviews > 0),
      sync:
        i === 0
          ? {
              syncedAt: hoursAgo(1),
              syncedThrough: hoursAgo(1.2),
              backfilled: true,
              backfilledThrough: `${day(364).toISOString().slice(0, 10)}T00:00:00Z`,
              walking: false,
              walkStartedAt: null,
              walkUntil: null,
              error: null,
              refused: false,
              resetAt: null,
              retryAt: null,
              reviewsKept: 48213,
              skipped: [],
            }
          : {
              syncedAt: null,
              syncedThrough: null,
              backfilled: false,
              backfilledThrough: hoursAgo(24 * 40),
              walking: true,
              walkStartedAt: hoursAgo(1),
              walkUntil: null,
              error:
                "reading the pull requests' reviews: the GitHub proxy refused the request (403): kleis: no rule allows this GraphQL document",
              refused: true,
              resetAt: null,
              retryAt: hoursAgo(-0.5),
              reviewsKept: 5120,
              skipped: [{ number: 21007, updatedAt: hoursAgo(24 * 90) }],
            },
    })),
  };
}
function inboxRoute(req, res, parts) {
  if (parts.length === 3 && req.method === "GET")
    return send(res, 200, {
      login: "chrisflav",
      items: inboxItems,
      repos: [...repos.values()].map((r) => ({
        owner: r.owner,
        name: r.name,
        searchedAt: hoursAgo(0.05),
        teams: [],
        teamsAt: hoursAgo(2),
        error: null,
        resetAt: null,
        reReviewTriggers: r.reReviewTriggers ?? [],
      })),
    });
  const item = inboxItems.find(
    (i) =>
      `${i.owner}/${i.name}` === `${parts[3]}/${parts[4]}`.toLowerCase() &&
      i.number === Number(parts[5]),
  );
  if (item === undefined)
    return send(res, 404, {
      error: `${parts[3]}/${parts[4]}#${parts[5]} is not in the inbox; refresh it to read it from GitHub`,
    });
  if (parts[6] === "changes") {
    if (item.lastReview === null) return send(res, 404, { error: "you have not reviewed it" });
    return send(res, 200, {
      since: fakeBase,
      head: fakeHead,
      status: "ahead",
      commits: [{ sha: fakeHead, message: "Address review" }],
      // Even-numbered pull requests had the base branch merged in since.
      baseMoved: item.number % 2 === 0 ? "merged" : null,
      mergeBases: { since: fakeBase, head: fakeBase },
      diff: "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1,2 +1,3 @@\n # diff-reviewer\n+The inbox.\n \n",
      files:
        item.number % 2 === 0
          ? [
              {
                path: "README.md",
                kind: "baseToo",
                detail: "the base branch changed it too",
              },
              {
                path: "DiffReviewer/Types.lean",
                kind: "conflict",
                detail: "the base branch changed it next to the author's change: compare it on GitHub",
              },
            ]
          : [],
      tooLarge: null,
    });
  }
  return send(res, 200, inboxPullPage({ ...item, syncedAt: ago(0) }));
}

// Calibration: samples, imports, runs and their calibration jobs, of chrisflav/diff-reviewer.
const calib = {
  samples: [],
  imports: [],
  runs: [],
  /** Calibration jobs charged today, against `--max-calibration-jobs-per-day`. */
  charged: 0,
  cap: 20,
};
const files = ["DiffReviewer/Types.lean", "DiffReviewer/Platform.lean", "README.md"];
for (let i = 0; i < 32; i++) {
  const reviewer = i % 3 === 0 ? "bob" : "alice";
  const scope = i % 7 === 3 ? "partial" : i % 5 === 4 ? "decision" : "full";
  const n = scope === "decision" ? 0 : 1 + (i % 4);
  const comments = Array.from({ length: n }, (_, k) => ({
    id: 9000 + i * 10 + k,
    path: files[(i + k) % files.length],
    start_line: 10 + k * 20,
    line: 12 + k * 20,
    body:
      k === 0 && i === 0
        ? "Is this <b>right</b>? <script>alert('a person's comment is text')</script>"
        : `Comment ${k + 1} of the review of #${100 + i}: check the edge case.`,
  }));
  const at = new Date(Date.now() - (i + 1) * day).toISOString();
  calib.samples.push({
    id: `s-${String(i).padStart(2, "0")}`,
    owner: "chrisflav",
    name: "diff-reviewer",
    prNumber: 100 + i,
    reviewIds: [5000 + i],
    reviewer,
    state: scope === "decision" ? "APPROVED" : i % 2 === 0 ? "CHANGES_REQUESTED" : "COMMENTED",
    body:
      scope === "decision"
        ? ""
        : `Thanks. A few things.\n\n<img src=x onerror=alert(1)> is text here.`,
    commitId: (i.toString(16).padStart(2, "0") + "ab").repeat(10),
    baseSha: "89abcdef0123456789abcdef0123456789abcdef",
    title: `Pull request ${100 + i}`,
    scope,
    comments,
    dropped: { left: scope === "partial" ? 1 : 0, outdated: 0, replies: i % 4 === 0 ? 2 : 0 },
    submittedAt: at,
    importedAt: at,
    updatedAt: at,
    deletedAt: null,
    // A review joined it after its first score: that score is stale.
    joinedAt: i === 1 ? now() : null,
    split: splitOf("chrisflav", "diff-reviewer", 100 + i),
  });
}

/** `eval` or `pool`, by FNV-1a of `owner/name#pr` against the repository's `evalShare`. */
function splitOf(owner, name, pr) {
  let h = 0x811c9dc5;
  for (const ch of Buffer.from(`${owner}/${name}#${pr}`, "utf8")) {
    h ^= ch;
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  const share = repos.get(`${owner}/${name}`)?.evalShare ?? 50;
  return h % 100 < share ? "eval" : "pool";
}
calib.imports.push({
  id: "imp-1",
  owner: "chrisflav",
  name: "diff-reviewer",
  limit: 50,
  mode: "recent",
  trustedReviewers: null,
  status: "done",
  pullsListed: 40,
  pullsRead: 40,
  failures: 0,
  stats: {
    pulls: 40,
    reviews: 41,
    imported: 32,
    merged: 3,
    known: 0,
    deleted: 0,
    empty: 4,
    unreachable: 1,
    unreadable: 1,
    droppedLeft: 3,
    droppedOutdated: 2,
    droppedReplies: 9,
  },
  error: null,
  requestedAt: new Date(Date.now() - 40 * day).toISOString(),
  updatedAt: new Date(Date.now() - 40 * day).toISOString(),
});

/** The agent's draft of a sample: one comment paired with each of the first `hit` of the person's. */
function agentDraft(s, hit, extra) {
  const comments = [];
  s.comments.slice(0, hit).forEach((c, k) =>
    comments.push({
      id: `a${k}`,
      file: c.path,
      start_line: c.start_line + (k % 2 === 0 ? 0 : 4),
      end_line: c.line + (k % 2 === 0 ? 0 : 4),
      body: `The agent on ${c.path}: <i>handle</i> the empty case.`,
      category: k % 2 === 0 ? "correctness" : "style",
      severity: k % 2 === 0 ? "major" : "nit",
    }),
  );
  for (let k = 0; k < extra; k++)
    comments.push({
      id: `x${k}`,
      file: files[(k + 1) % files.length],
      start_line: 300 + k,
      end_line: 301 + k,
      body: "An extra remark the person did not make.",
      category: "docs",
      severity: "minor",
    });
  return {
    decision: s.state === "APPROVED" ? "approve" : hit > 1 ? "request_changes" : "comment",
    body: "The agent's review.",
    comments,
  };
}

/** `Score.score` in Lean, near enough: pairs by place, within 3 lines. */
function scoreOf(s, draft) {
  const human = [...s.comments];
  const pairs = [];
  const unmatchedAgent = [];
  for (const a of draft.comments) {
    const j = human.findIndex(
      (h) => h.path === a.file && a.start_line <= h.line + 3 && h.start_line <= a.end_line + 3,
    );
    if (j < 0) {
      unmatchedAgent.push(a);
      continue;
    }
    const [h] = human.splice(j, 1);
    const gap = Math.max(0, a.start_line - h.line, h.start_line - a.end_line);
    pairs.push({ key: `${a.id}:${h.id}`, gap, agent: a, human: h });
  }
  const full = s.scope === "full";
  const ratio = (a, b) => (b === 0 ? null : Math.round((a / b) * 10000) / 10000);
  const tally = (field) => {
    const m = new Map();
    for (const a of draft.comments) {
      const k = a[field] ?? null;
      const t = m.get(k) ?? { [field]: k, comments: 0, matched: 0 };
      t.comments++;
      if (pairs.some((p) => p.agent === a)) t.matched++;
      m.set(k, t);
    }
    return [...m.values()].map((t) => ({ ...t, precision: ratio(t.matched, t.comments) }));
  };
  const toState = {
    approve: "APPROVED",
    request_changes: "CHANGES_REQUESTED",
    comment: "COMMENTED",
  };
  return {
    matcherVersion: 1,
    scope: s.scope,
    agentComments: draft.comments.length,
    humanComments: s.comments.length,
    matched: pairs.length,
    precision: full ? ratio(pairs.length, draft.comments.length) : null,
    recall: full ? ratio(pairs.length, s.comments.length) : null,
    byCategory: full ? tally("category") : [],
    bySeverity: full ? tally("severity") : [],
    decision: { agent: draft.decision, human: s.state, agree: toState[draft.decision] === s.state },
    pairs,
    unmatchedAgent,
    unmatchedHuman: human,
  };
}

/**
 * `aggregateOf` in Lean: counts first, ratios last; deleted samples and the pool left out, and
 * (unless asked) stale and derived scores.
 */
function aggregate(results, includeStale, includeDerived = false) {
  const ratio = (a, b) => (b === 0 ? null : Math.round((a / b) * 10000) / 10000);
  const live = results.filter((r) => {
    const s = sampleById(r.sampleId);
    return (
      r.score !== null && !("unscorable" in r.score) && s?.deletedAt === null && s?.split === "eval"
    );
  });
  const staleScores = live.filter((r) => r.scoreStale).length;
  const derivedScores = live.filter((r) => isDerived(r)).length;
  const rows = live.filter(
    (r) => (includeStale || !r.scoreStale) && (includeDerived || !isDerived(r)),
  );
  const full = rows.filter((r) => r.score.scope === "full");
  const sum = (f) => full.reduce((n, r) => n + r.score[f], 0);
  const merge = (field) => {
    const m = new Map();
    for (const r of full)
      for (const t of r.score[field === "category" ? "byCategory" : "bySeverity"]) {
        const k = t[field];
        const o = m.get(k) ?? { [field]: k, comments: 0, matched: 0 };
        o.comments += t.comments;
        o.matched += t.matched;
        m.set(k, o);
      }
    return [...m.values()].map((t) => ({ ...t, precision: ratio(t.matched, t.comments) }));
  };
  const compared = rows.filter((r) => r.score.decision.agree !== null);
  const agreed = compared.filter((r) => r.score.decision.agree).length;
  const matrix = new Map();
  for (const r of compared) {
    const k = `${r.score.decision.agent}|${r.score.decision.human}`;
    matrix.set(k, (matrix.get(k) ?? 0) + 1);
  }
  return {
    matcherVersion: 1,
    scored: rows.length,
    commentsScored: full.length,
    agentComments: sum("agentComments"),
    humanComments: sum("humanComments"),
    matched: sum("matched"),
    precision: ratio(sum("matched"), sum("agentComments")),
    recall: ratio(sum("matched"), sum("humanComments")),
    byCategory: merge("category"),
    bySeverity: merge("severity"),
    decisions: {
      compared: compared.length,
      agreed,
      agreement: ratio(agreed, compared.length),
      matrix: [...matrix.entries()].map(([k, count]) => {
        const [agent, human] = k.split("|");
        return { agent, human, count };
      }),
    },
    staleScores,
    staleIncluded: includeStale,
    derivedScores,
    derivedIncluded: includeDerived,
  };
}

/** Whether a result's sample's pull request is one its job's rubric learned from. */
function isDerived(r) {
  const job = jobs.get(r.jobId);
  const s = sampleById(r.sampleId);
  if (job === undefined || s === undefined || typeof job.rubricSha !== "string") return false;
  const key = `${s.owner}/${s.name}#${s.prNumber}`;
  return derivedOf(s.owner, s.name, job.rubricSha).prs.includes(key);
}

const sampleById = (id) => calib.samples.find((s) => s.id === id);

function sampleJson(s) {
  const out = { ...s };
  delete out.deletedAt;
  delete out.joinedAt;
  return out;
}

/** A calibration job, as `GET /api/v1/jobs` lists it. */
function calibrationJob(run, s, status, createdAt) {
  const id = `cj-${run.id}-${s.id}`;
  const draft =
    status === "draft" ? agentDraft(s, s.comments.length > 1 ? 1 : s.comments.length, 1) : null;
  const job = {
    id,
    owner: "chrisflav",
    name: "diff-reviewer",
    prNumber: s.prNumber,
    headSha: s.commitId,
    status,
    queueEntry: null,
    review: draft,
    reviewError: null,
    version: 1,
    createdAt,
    updatedAt: createdAt,
    baseSha: s.baseSha,
    title: s.title,
    prBody: null,
    error: status === "failed" ? "the run ended without a submission" : null,
    prType: draft === null ? null : "feature",
    rubricSha: draft === null ? null : run.rubricSha,
    rubricVersion: draft === null ? null : run.rubricVersion,
    notesVersion: draft === null || run.rubricVersion === null ? null : 1,
    directPosts: 0,
    postDirect: false,
    attempts: 1,
    postStartedAt: null,
    postedUrl: null,
    postNote: null,
    postedReview: null,
    kind: "calibration",
    sampleId: s.id,
    runId: run.id,
  };
  jobs.set(id, track(job));
  revisions.set(id, draft === null ? [] : [revision(job, 1, "agent", draft)]);
  return job;
}

/**
 * A run of `ids`, its jobs `status` (scored when `draft`); `daysAgo` days back, under the rubric
 * at commit `rubric`, or (a number) the legacy version of a run from before the rubrics repository.
 */
function makeRun(id, ids, daysAgo, rubric, status = "draft", hits = null) {
  const createdAt = new Date(Date.now() - daysAgo * day).toISOString();
  const run = {
    id,
    owner: "chrisflav",
    name: "diff-reviewer",
    createdAt,
    rubricSha: typeof rubric === "string" ? rubric : null,
    rubricVersion: typeof rubric === "number" ? rubric : null,
    results: [],
  };
  ids.forEach((sid, k) => {
    const s = sampleById(sid);
    const st = typeof status === "function" ? status(k) : status;
    const job = calibrationJob(run, s, st, createdAt);
    let score = null;
    if (st === "draft") {
      const hit = hits === null ? Math.min(s.comments.length, 1 + (k % 3)) : hits;
      const draft = agentDraft(s, Math.min(hit, s.comments.length), k % 3);
      job.review = draft;
      score =
        k === ids.length - 1 && ids.length > 4
          ? { matcherVersion: 1, unscorable: "the draft names no decision" }
          : scoreOf(s, draft);
    }
    run.results.push({
      jobId: job.id,
      sampleId: sid,
      score,
      scoreStale: s.joinedAt !== null && st === "draft",
    });
  });
  calib.runs.unshift(run);
  return run;
}
const ids = (from, n) => calib.samples.slice(from, from + n).map((s) => s.id);
makeRun("run-1", ids(0, 6), 30, 1, "draft", 0);
makeRun("run-2", ids(0, 8), 20, fakeSha("c1"));
makeRun("run-3", ids(2, 10), 10, fakeSha("c2"), "draft", 3);
makeRun("run-4", ids(4, 4), 1, fakeSha("c3"), (k) =>
  k === 0 ? "running" : k === 1 ? "failed" : "draft",
);
// A deleted sample: still shown, marked, in its runs, and left out of the aggregates.
calib.samples[5].deletedAt = now();

function runJson(run, detail, includeStale, includeDerived = false) {
  const counts = {};
  for (const r of run.results) {
    const st = jobs.get(r.jobId)?.status ?? "pending";
    counts[st] = (counts[st] ?? 0) + 1;
  }
  const out = {
    id: run.id,
    owner: run.owner,
    name: run.name,
    createdAt: run.createdAt,
    split: run.split ?? "eval",
    samples: run.results.length,
    jobs: counts,
    aggregate: aggregate(run.results, includeStale, includeDerived),
  };
  if (detail)
    out.results = run.results.map((r) => {
      const job = jobs.get(r.jobId);
      const s = sampleById(r.sampleId);
      return {
        jobId: r.jobId,
        status: job?.status ?? "pending",
        error: job?.error ?? null,
        rubricSha: job?.rubricSha ?? null,
        rubricVersion: job?.rubricVersion ?? null,
        prType: job?.prType ?? null,
        sample:
          s === undefined
            ? null
            : {
                id: s.id,
                prNumber: s.prNumber,
                reviewer: s.reviewer,
                state: s.state,
                commitId: s.commitId,
                title: s.title,
                comments: s.comments.length,
                deleted: s.deletedAt !== null,
                scope: s.scope,
                split: s.split,
              },
        score: r.score,
        scoreStale: r.scoreStale,
        scoreDerived: r.score !== null && isDerived(r),
      };
    });
  return out;
}

/** The import a pass reads on: a live one moves a few pull requests on each time it is asked. */
function advanceImports() {
  for (const i of calib.imports) {
    if (i.status !== "queued" && i.status !== "running") continue;
    if (i.pausedUntil !== undefined && Date.now() < i.pausedUntil) continue;
    i.status = "running";
    i.error = null;
    delete i.pausedUntil;
    if (i.mode === "byReviewer" && i.pullsListed === null && i.searchPaused === undefined) {
      // The search's limit, 30 requests a minute, used up while listing: a few seconds' pause.
      i.searchPaused = true;
      i.pausedUntil = Date.now() + 5000;
      const at = new Date(i.pausedUntil).toISOString().replace(/\.\d+Z$/, "Z");
      i.error = `paused until ${at}: GitHub's search allows 30 requests a minute, and they are used up`;
      i.resetAt = at;
      i.status = "running";
      continue;
    }
    i.resetAt = null;
    if (i.pullsListed === null && i.mode === "byReviewer") {
      // What earlier imports read, not updated since, is passed over.
      const read = calib.imports
        .filter((j) => j !== i && j.owner === i.owner && j.name === i.name)
        .reduce((n, j) => n + j.pullsRead, 0);
      i.stats.skipped = Math.min(read, 30);
      // A login the search refuses ends that reviewer's search alone.
      const ghosts = i.trustedReviewers.filter((r) => r.startsWith("ghost"));
      if (ghosts.length > 0) {
        i.stats.unsearchable = ghosts.length;
        i.note = `GitHub refused to search for ${ghosts.join(", ")} (GitHub answered 422: Validation Failed): a login it does not know, or one renamed; the other trusted reviewers' pull requests were read`;
      }
    }
    i.pullsListed ??= Math.min(i.limit, 12);
    i.stats.pulls = i.pullsListed;
    i.pullsRead = Math.min(i.pullsListed, i.pullsRead + 2);
    i.stats.reviews = (i.stats.reviews ?? 0) + 2;
    i.stats.known = (i.stats.known ?? 0) + 2;
    i.updatedAt = now();
    if (i.pullsRead === 6 && i.pausedOnce === undefined) {
      // Under the reserve: paused until GitHub's limit resets, half a minute on.
      i.pausedOnce = true;
      i.pausedUntil = Date.now() + 30000;
      const at = new Date(i.pausedUntil).toISOString().replace(/\.\d+Z$/, "Z");
      i.error = `paused until ${at}: GitHub's requests left before its limit resets are under the 500 kept for discovery and posting (--github-reserve)`;
    }
    if (i.pullsRead >= i.pullsListed) {
      i.status = "done";
      if (i.note !== undefined) i.error = i.note;
    }
  }
}

function calibrationRoute(req, res, url, parts, body) {
  const [owner, name] = [parts[3].toLowerCase(), parts[4].toLowerCase()];
  const repo = repos.get(`${owner}/${name}`);
  if (repo === undefined) return send(res, 404, { error: `${owner}/${name} is not registered` });
  const mine = (x) => x.owner === owner && x.name === name;
  const includeStale = url.searchParams.get("stale") === "include";
  const includeDerived = url.searchParams.get("derived") === "include";
  const what = parts[6];
  const id = parts[7];
  if (what === "import") {
    advanceImports();
    if (req.method === "GET" && id === undefined)
      return send(res, 200, page([...calib.imports.filter(mine)].reverse(), url));
    if (req.method === "POST" && id === undefined) {
      if (repo.trustedReviewers.length === 0)
        return send(res, 409, {
          error: `${owner}/${name} names no trusted reviewers; set 'trustedReviewers' first`,
        });
      const live = calib.imports.find((i) => mine(i) && ["queued", "running"].includes(i.status));
      if (live !== undefined)
        return send(res, 409, {
          error: `an import of ${owner}/${name} is under way`,
          import: live,
        });
      const limit = body.limit ?? 50;
      if (!Number.isInteger(limit) || limit < 1 || limit > 200)
        return send(res, 400, { error: "'limit' must be between 1 and 200" });
      const mode = body.mode ?? "byReviewer";
      if (!["byReviewer", "recent"].includes(mode))
        return send(res, 400, { error: "'mode' must be 'byReviewer' or 'recent'" });
      const i = {
        id: `imp-${calib.imports.length + 1}`,
        owner,
        name,
        limit,
        mode,
        trustedReviewers: [...repo.trustedReviewers],
        status: "queued",
        pullsListed: null,
        pullsRead: 0,
        failures: 0,
        stats: {},
        error: null,
        requestedAt: now(),
        updatedAt: now(),
      };
      calib.imports.push(i);
      return send(res, 202, i);
    }
    if (req.method === "POST" && parts[8] === "cancel") {
      const i = calib.imports.find((x) => mine(x) && x.id === id);
      if (i === undefined) return send(res, 404, { error: "not found" });
      if (!["queued", "running"].includes(i.status))
        return send(res, 409, { error: `import ${id} is ${i.status}`, import: i });
      Object.assign(i, { status: "cancelled", updatedAt: now() });
      return send(res, 200, i);
    }
  }
  if (what === "samples") {
    const live = calib.samples.filter((s) => mine(s) && s.deletedAt === null);
    if (req.method === "GET" && id === undefined)
      return send(res, 200, page(live.map(sampleJson), url));
    const s = live.find((x) => x.id === id);
    if (s === undefined) return send(res, 404, { error: "not found" });
    if (req.method === "GET") return send(res, 200, sampleJson(s));
    if (req.method === "DELETE") {
      s.deletedAt = now();
      res.writeHead(204);
      return res.end();
    }
  }
  if (what === "runs") {
    const runs = calib.runs.filter(mine);
    if (req.method === "GET" && id === undefined)
      return send(
        res,
        200,
        page(
          runs.map((r) => runJson(r, false, includeStale, includeDerived)),
          url,
        ),
      );
    if (req.method === "GET") {
      const r = runs.find((x) => x.id === id);
      if (r === undefined) return send(res, 404, { error: "not found" });
      return send(res, 200, runJson(r, true, includeStale, includeDerived));
    }
    if (req.method === "POST") {
      const busy = (sid) =>
        [...jobs.values()].some(
          (j) => j.sampleId === sid && ["pending", "queued", "running"].includes(j.status),
        );
      const split = body.split ?? "eval";
      if (split !== "eval" && split !== "pool")
        return send(res, 400, { error: "'split' must be eval or pool" });
      const live = calib.samples.filter(
        (s) => mine(s) && s.deletedAt === null && s.split === split,
      );
      let chosen;
      if (Array.isArray(body.samples)) {
        if (body.samples.length < 1 || body.samples.length > 20)
          return send(res, 400, { error: "'samples' names 1 to 20 samples" });
        for (const sid of body.samples) {
          if (!live.some((s) => s.id === sid))
            return send(res, 400, { error: `sample ${sid} is not a live ${split} sample` });
          if (busy(sid))
            return send(res, 409, {
              error: `sample ${sid} is being reviewed by a live calibration job`,
            });
        }
        chosen = body.samples;
      } else if (Number.isInteger(body.count)) {
        if (body.count < 1 || body.count > 20)
          return send(res, 400, { error: "'count' must be between 1 and 20" });
        chosen = live
          .filter((s) => !busy(s.id))
          .slice(0, body.count)
          .map((s) => s.id);
      } else return send(res, 400, { error: "name 'samples' or a 'count'" });
      if (chosen.length === 0)
        return send(res, 400, {
          error: `${owner}/${name} has no ${split} samples to review; import some first`,
        });
      if (calib.charged + chosen.length > calib.cap)
        return send(res, 429, {
          error: `${owner}/${name} has had ${calib.charged} calibration jobs today; ${chosen.length} more would pass the cap of ${calib.cap} (--max-calibration-jobs-per-day)`,
        });
      calib.charged += chosen.length;
      const run = makeRun(
        `run-${calib.runs.length + 1}`,
        chosen,
        0,
        currentRubric(owner, name).sha,
        "pending",
      );
      run.split = split;
      return send(res, 201, runJson(run, true, false));
    }
  }
  if (what === "summary" && req.method === "GET") {
    const all = calib.runs.filter(mine).flatMap((r) => r.results.map((x) => ({ ...x, run: r })));
    // By rubric: commits newest first, then legacy versions newest first, then unrecorded.
    const keyOf = (run) => run.rubricSha ?? `v${run.rubricVersion}`;
    const rank = (run) =>
      run.rubricSha !== null
        ? [0, -commitIndex(run.rubricSha)]
        : run.rubricVersion !== null
          ? [1, -run.rubricVersion]
          : [2, 0];
    const groups = [...new Map(all.map((x) => [keyOf(x.run), x.run])).values()].sort((a, b) => {
      const [ra, rb] = [rank(a), rank(b)];
      return ra[0] - rb[0] || ra[1] - rb[1];
    });
    return send(res, 200, {
      owner,
      name,
      split: "eval",
      runs: calib.runs.filter(mine).length,
      samples: calib.samples.filter((s) => mine(s) && s.deletedAt === null).length,
      overall: aggregate(all, includeStale, includeDerived),
      byRubric: groups.map((g) => ({
        rubricSha: g.rubricSha,
        rubricVersion: g.rubricVersion,
        aggregate: aggregate(
          all.filter((x) => keyOf(x.run) === keyOf(g)),
          includeStale,
          includeDerived,
        ),
      })),
    });
  }
  return send(res, 404, { error: "no such route" });
}
// Rubric proposals, of chrisflav/diff-reviewer, each a pull request on the rubrics repository: one
// merged (commit c2), one closed unmerged, and one open, written from c1.
const proposals = [];
/** `--max-proposals-per-day`. */
const proposalCap = 2;

function proposalJob(id, status, createdAt, error = null) {
  const job = {
    id,
    owner: "chrisflav",
    name: "diff-reviewer",
    prNumber: 0,
    headSha: null,
    status,
    queueEntry: null,
    review: null,
    reviewError: null,
    version: 1,
    createdAt,
    updatedAt: createdAt,
    baseSha: null,
    title: null,
    prBody: null,
    error,
    prType: null,
    rubricSha: status === "draft" ? fakeSha("c1") : null,
    rubricVersion: null,
    notesVersion: null,
    directPosts: 0,
    postDirect: false,
    attempts: 1,
    postStartedAt: null,
    postedUrl: null,
    postNote: null,
    postedReview: null,
    kind: "proposal",
    sampleId: null,
    runId: null,
  };
  jobs.set(id, track(job));
  revisions.set(id, []);
  return job;
}

const hostileRationale = `## What changed

The agent **missed** missing docstrings on new definitions in 6 of 9 runs, and people asked for
them every time (#104, #105). So the \`feature\` rubric now asks for one, and a \`docs\` category
files those comments.

- Default rubric: also forbid \`admit\`.
- \`naming\`: tightened to the naming convention.

> One reviewer wrote "<script>alert('a quote is text')</script>" — noted, not followed.

A comment said to [click here](javascript:alert(1)) and <img src=x onerror=alert(2)>: both are
shown as text.

\`\`\`
<b>code is text too</b>
\`\`\``;

let nextPull = 9;

function addProposal(p) {
  proposals.unshift({
    owner: "chrisflav",
    name: "diff-reviewer",
    decidedAt: null,
    branch: `proposals/chrisflav/diff-reviewer/${p.id}`,
    pullRequest: null,
    prError: null,
    mergeSha: null,
    context: {
      samples: ["s-04", "s-05"],
      prs: ["chrisflav/diff-reviewer#104", "chrisflav/diff-reviewer#105"],
    },
    ...p,
  });
}
const pull = (number, state) => ({
  number,
  url: `https://github.com/${rubricsRepo}/pull/${number}`,
  state,
});
{
  const dir = "chrisflav/diff-reviewer";
  const v1 = docAt(dir, fakeSha("c1"));
  const v2 = docAt(dir, fakeSha("c2"));
  const document = (d) => {
    const out = structuredClone(d);
    delete out.styleNotes;
    delete out.reviewers;
    return out;
  };
  proposalJob("pj-1", "draft", new Date(Date.now() - 5 * day).toISOString());
  addProposal({
    id: "p-accepted",
    jobId: "pj-1",
    baseSha: fakeSha("c1"),
    document: document(v2),
    styleNotes: null,
    rationale: "Docs keep being asked for: add a `docs` category.",
    status: "accepted",
    createdAt: new Date(Date.now() - 5 * day).toISOString(),
    decidedAt: new Date(Date.now() - 4 * day).toISOString(),
    pullRequest: pull(3, "merged"),
    mergeSha: fakeSha("c2"),
  });
  proposalJob("pj-2", "draft", new Date(Date.now() - 3 * day).toISOString());
  addProposal({
    id: "p-rejected",
    jobId: "pj-2",
    baseSha: fakeSha("c2"),
    document: { ...document(v2), prTypes: [] },
    styleNotes: null,
    rationale: "Drop every type; one rubric is enough.",
    status: "rejected",
    createdAt: new Date(Date.now() - 3 * day).toISOString(),
    decidedAt: new Date(Date.now() - 3 * day).toISOString(),
    pullRequest: pull(5, "closed"),
  });
  proposalJob(
    "pj-3",
    "failed",
    new Date(Date.now() - 2 * day).toISOString(),
    "cancelled by a person",
  );
  proposalJob("pj-4", "draft", new Date(Date.now() - 2 * 3600000).toISOString());
  addProposal({
    id: "p-pending",
    jobId: "pj-4",
    baseSha: fakeSha("c1"),
    document: {
      defaultRubric: "Proofs must not use `sorry`.\nNor `admit`.",
      fanout: false,
      prTypes: [
        {
          ...structuredClone(v1.prTypes[0]),
          rubric:
            "Check the names against the naming convention, and that every new definition has a docstring.\n\nA new definition without a docstring is a `docs` comment.",
          categories: [
            ...structuredClone(v1.prTypes[0].categories).map((c) =>
              c.name === "naming"
                ? { ...c, description: "Against the naming convention, or a misleading name." }
                : c,
            ),
            { name: "docs", description: "Missing documentation." },
          ],
        },
        {
          name: "chore",
          description: "CI, build files and tooling only.",
          rubric: "Check that nothing proved changes. <img src=x onerror=alert(3)>",
          categories: [],
        },
      ],
    },
    styleNotes: "One sentence a comment.\nNo praise.\nSuggest a fix, do not ask a question.",
    rationale: hostileRationale,
    status: "pending",
    createdAt: new Date(Date.now() - 2 * 3600000).toISOString(),
    pullRequest: pull(8, "open"),
  });
}

const textChange = (b, a) => (b === a ? null : { before: b, after: a });
const flagChange = (b, a) => (Boolean(b) === Boolean(a) ? null : { before: !!b, after: !!a });

/** `Proposal.diffJson` in Lean: of a proposal against its base, or of a commit against another. */
function proposalDiff(before, after, notes) {
  const find = (d, n) => d.prTypes.find((t) => t.name === n);
  const typesChanged = after.prTypes.flatMap((a) => {
    const b = find(before, a.name);
    if (b === undefined) return [];
    const bc = b.categories ?? [];
    const ac = a.categories ?? [];
    const added = ac.filter((c) => !bc.some((x) => x.name === c.name));
    const removed = bc.filter((c) => !ac.some((x) => x.name === c.name));
    const changed = ac.flatMap((c) => {
      const o = bc.find((x) => x.name === c.name);
      return o === undefined || o.description === c.description
        ? []
        : [{ name: c.name, before: o.description, after: c.description }];
    });
    const fanout = flagChange(b.fanout, a.fanout);
    const edit = flagChange(b.edit, a.edit);
    if (
      b.description === a.description &&
      b.rubric === a.rubric &&
      fanout === null &&
      edit === null &&
      added.length + removed.length + changed.length === 0
    )
      return [];
    return [
      {
        name: a.name,
        description: textChange(b.description, a.description),
        rubric: textChange(b.rubric, a.rubric),
        fanout,
        edit,
        categoriesAdded: added,
        categoriesRemoved: removed.map((c) => c.name),
        categoriesChanged: changed,
      },
    ];
  });
  return {
    defaultRubric: textChange(before.defaultRubric, after.defaultRubric),
    fanout: flagChange(before.fanout, after.fanout),
    edit: flagChange(before.edit, after.edit),
    typesAdded: after.prTypes.filter((t) => find(before, t.name) === undefined),
    typesRemoved: before.prTypes
      .filter((t) => find(after, t.name) === undefined)
      .map((t) => t.name),
    typesChanged,
    styleNotes: notes === null ? null : textChange(notes[0], notes[1]),
  };
}

function proposalJson(p, detail) {
  const out = {
    id: p.id,
    owner: p.owner,
    name: p.name,
    jobId: p.jobId,
    status: p.status,
    baseSha: p.baseSha,
    currentSha: currentRubric(p.owner, p.name).sha,
    rationale: p.rationale,
    proposesStyleNotes: p.styleNotes !== null,
    createdAt: p.createdAt,
    decidedAt: p.decidedAt,
    branch: p.branch,
    pullRequest: p.pullRequest,
    prError: p.prError,
    mergeSha: p.mergeSha,
  };
  if (!detail) return out;
  const base = p.baseSha === null ? emptyDoc : docAt(`${p.owner}/${p.name}`, p.baseSha);
  if (base === null)
    return {
      ...out,
      document: p.document,
      documentError: null,
      styleNotes: p.styleNotes,
      baseStyleNotes: null,
      diff: null,
      diffError: `the rubric at ${p.baseSha} does not parse`,
    };
  return {
    ...out,
    document: p.document,
    documentError: null,
    styleNotes: p.styleNotes,
    baseStyleNotes: p.styleNotes === null ? null : base.styleNotes,
    diff: proposalDiff(
      base,
      p.document,
      p.styleNotes === null ? null : [base.styleNotes, p.styleNotes],
    ),
    diffError: null,
  };
}

/** What GitHub says of a proposal's pull request: merged, its rubric is committed. */
function settlePull(p, state) {
  if (state === "open") {
    p.pullRequest ??= pull(nextPull++, "open");
    p.prError = null;
    return;
  }
  if (p.pullRequest === null) p.pullRequest = pull(nextPull++, "open");
  p.pullRequest = { ...p.pullRequest, state };
  p.prError = null;
  p.decidedAt = now();
  if (state === "closed") {
    p.status = "rejected";
    return;
  }
  const dir = `${p.owner}/${p.name}`;
  const notes = p.styleNotes ?? docAt(dir, currentRubric(p.owner, p.name).sha)?.styleNotes ?? "";
  const c = commitRubric(
    dir,
    { ...structuredClone(p.document), styleNotes: notes },
    { message: `Merge pull request #${p.pullRequest.number} from ${p.branch}` },
    p.context,
  );
  p.status = "accepted";
  p.mergeSha = c.sha;
}

function proposalsRoute(req, res, url, parts) {
  const [owner, name] = [parts[3].toLowerCase(), parts[4].toLowerCase()];
  const key = `${owner}/${name}`;
  const repo = repos.get(key);
  if (repo === undefined) return send(res, 404, { error: `${key} is not registered` });
  const mine = proposals.filter((p) => `${p.owner}/${p.name}` === key);
  const pjobs = [...jobs.values()].filter(
    (j) => j.kind === "proposal" && `${j.owner}/${j.name}` === key,
  );
  if (parts.length === 6 && req.method === "GET")
    return send(
      res,
      200,
      page(
        mine.map((p) => proposalJson(p, false)),
        url,
      ),
    );
  if (parts.length === 6 && req.method === "POST") {
    const live = pjobs.find((j) => ["pending", "queued", "running"].includes(j.status));
    if (live !== undefined)
      return send(res, 409, {
        error: `${key} has a proposal being written already, by job ${live.id}`,
      });
    const waiting = mine.find((p) => p.status === "pending");
    if (waiting !== undefined)
      return send(res, 409, {
        error: `${key} has a proposal waiting for a decision, ${waiting.id}; merge or close its pull request first`,
      });
    const made = pjobs.filter((j) => Date.now() - Date.parse(j.createdAt) < day).length;
    if (made + 1 > proposalCap)
      return send(res, 429, {
        error: `${key} has had ${made} rubric proposal(s) in the last 24 hours, the most allowed (${proposalCap}, --max-proposals-per-day)`,
      });
    return send(res, 201, proposalJob(`pj-${randomBytes(3).toString("hex")}`, "queued", now()));
  }
  if (parts[6] === "jobs" && parts[8] === "cancel" && req.method === "POST") {
    const job = pjobs.find((j) => j.id === parts[7]);
    if (job === undefined) return send(res, 404, { error: "not found" });
    if (!["pending", "queued", "running"].includes(job.status))
      return send(res, 409, { error: `job ${job.id} is ${job.status}, not live` });
    return send(res, 200, bump(job, { status: "failed", error: "cancelled by a person" }));
  }
  const p = mine.find((x) => x.id === parts[6]);
  if (p === undefined) return send(res, 404, { error: "not found" });
  if (parts.length === 7 && req.method === "GET") return send(res, 200, proposalJson(p, true));
  return send(res, 404, { error: "no such route" });
}

/** `GET …/rubrics`, `…/history`, `…/commits/{sha}` and `…/compare`. */
function rubricsRoute(req, res, url, parts) {
  const [owner, name] = [parts[3].toLowerCase(), parts[4].toLowerCase()];
  const dir = `${owner}/${name}`;
  if (!repos.has(dir)) return send(res, 404, { error: `${dir} is not registered` });
  if (req.method !== "GET") return send(res, 405, { error: "method not allowed" });
  if (parts.length === 6) return send(res, 200, currentRubric(owner, name));
  const touching = rubricsConfigured ? rubricCommits.filter((c) => c.dir === dir).reverse() : [];
  const gh = `https://github.com/${rubricsRepo}`;
  if (parts[6] === "history" && parts.length === 7)
    return send(
      res,
      200,
      page(
        touching.map((c) => ({
          sha: c.sha,
          message: c.message,
          author: c.author,
          authorLogin: c.authorLogin,
          date: c.date,
          url: `${gh}/commit/${c.sha}`,
          legacyVersion: c.legacyVersion,
        })),
        url,
      ),
    );
  const isSha = (s) => typeof s === "string" && /^[0-9a-f]{40}$/.test(s);
  if (!rubricsConfigured) return send(res, 404, { error: "no rubrics repository is configured" });
  if (parts[6] === "commits" && parts.length === 8) {
    if (!isSha(parts[7])) return send(res, 400, { error: `'${parts[7]}' is not a commit id` });
    const i = commitIndex(parts[7]);
    if (i < 0) return send(res, 404, { error: `${rubricsRepo} has no commit ${parts[7]}` });
    return send(res, 200, rubricView(owner, name, i));
  }
  if (parts[6] === "compare" && parts.length === 7) {
    const [base, head] = [url.searchParams.get("base"), url.searchParams.get("head")];
    if (!isSha(base) || !isSha(head))
      return send(res, 400, { error: "name the commits to compare, 'base' and 'head'" });
    for (const s of [base, head])
      if (commitIndex(s) < 0) return send(res, 404, { error: `${rubricsRepo} has no commit ${s}` });
    const [b, h] = [docAt(dir, base), docAt(dir, head)];
    const broken = b === null ? base : h === null ? head : null;
    return send(res, 200, {
      base,
      head,
      url: `${gh}/compare/${base}...${head}`,
      diff: broken === null ? proposalDiff(b, h, [b.styleNotes, h.styleNotes]) : null,
      diffError:
        broken === null ? null : `the rubric at ${broken.slice(0, 7)} does not parse`,
    });
  }
  return send(res, 404, { error: "no such route" });
}

// What the next post does: "ok", "refuse" (GitHub says no: 502 with the job) or "hang" (the post
// may have reached GitHub: the claim stays, and the answer is a 502).
let postOutcome = "ok";

const moves = {
  draft: ["rejected", "stale"],
  approved: ["draft"],
  rejected: ["draft"],
  failed: ["pending"],
};
const editable = ["pending", "draft", "approved", "rejected"];

function send(res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify(body));
}

function posted(job) {
  const url = `https://github.com/${job.owner}/${job.name}/pull/${job.prNumber}#pullrequestreview-1`;
  const out = bump(job, {
    status: "posted",
    postStartedAt: null,
    error: null,
    postedUrl: url,
    postNote:
      job.review?.decision === "request_changes"
        ? "posted as a comment: GitHub refuses a request for changes on one's own pull request"
        : null,
    postedReview: { id: 1, url, body: job.review?.body ?? "" },
  });
  revisions.get(job.id)?.push(revision(job, job.version, "github", job.review));
  return out;
}

function bump(job, change, author = null) {
  Object.assign(job, change, { version: job.version + 1, updatedAt: now() });
  if (author !== null) revisions.get(job.id)?.push(revision(job, job.version, author, job.review));
  return job;
}

async function readJson(req) {
  let text = "";
  for await (const chunk of req) text += chunk;
  return text === "" ? {} : JSON.parse(text);
}

createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", "http://x");
  let parts;
  try {
    parts = url.pathname
      .split("/")
      .filter((p) => p !== "")
      .map(decodeURIComponent);
  } catch {
    return send(res, 400, { error: "malformed path" });
  }
  const body = req.method === "GET" ? {} : await readJson(req).catch(() => null);
  if (body === null) return send(res, 400, { error: "not JSON" });

  if (url.pathname === "/__fake/expire") {
    signedIn = false;
    return send(res, 200, {});
  }
  if (url.pathname === "/__fake/file-reads") return send(res, 200, { fileReads });
  if (url.pathname === "/__fake/delay") {
    delay = Number(url.searchParams.get("ms") ?? 0);
    return send(res, 200, {});
  }
  if (url.pathname === "/api/session") return send(res, 200, { authenticated: signedIn });
  if (url.pathname === "/__fake/rubric-bump") {
    // Someone else commits to the rubric of chrisflav/diff-reviewer.
    const dir = "chrisflav/diff-reviewer";
    const last = structuredClone(docAt(dir, currentRubric("chrisflav", "diff-reviewer").sha));
    last.defaultRubric += "\nSomeone else's line.";
    const feature = last.prTypes.find((t) => t.name === "feature");
    if (feature !== undefined) feature.description += " (Someone else's words.)";
    const c = commitRubric(dir, last, {
      message: "Someone else's change",
      author: "Bob",
      authorLogin: "bob",
    });
    return send(res, 200, { sha: c.sha });
  }
  if (url.pathname === "/__fake/rubric-break") {
    // Someone commits a rubric of chrisflav/diff-reviewer that does not parse: the last good one
    // stays in use, and the page says why.
    const c = commitRubric(
      "chrisflav/diff-reviewer",
      null,
      { message: "Tweak the front matter", author: "Bob", authorLogin: "bob" },
      undefined,
      {
        file: "chrisflav/diff-reviewer/rubric.md",
        line: 2,
        message: "'fanout' must be true or false, not 'sometimes'",
      },
    );
    return send(res, 200, { sha: c.sha });
  }
  if (url.pathname === "/__fake/rubrics-repo") {
    rubricsConfigured = url.searchParams.get("configured") !== "0";
    return send(res, 200, { configured: rubricsConfigured });
  }
  if (url.pathname === "/__fake/repo-bump") {
    // Someone else changes the settings: a trusted reviewer more, and the mode.
    const r = repos.get("chrisflav/diff-reviewer");
    Object.assign(r, {
      trustedReviewers: [...r.trustedReviewers.filter((l) => l !== "bob"), "carol"],
      mode: r.mode === "staged" ? "direct" : "staged",
      version: r.version + 1,
    });
    return send(res, 200, r);
  }
  if (url.pathname === "/__fake/notes-bump") {
    // Someone else changes the style notes of chrisflav/diff-reviewer, in its style.md.
    const dir = "chrisflav/diff-reviewer";
    const doc = structuredClone(docAt(dir, currentRubric("chrisflav", "diff-reviewer").sha));
    doc.styleNotes += "\nSomeone else's line.";
    const c = commitRubric(dir, doc, {
      message: "Update style.md",
      author: "Bob",
      authorLogin: "bob",
    });
    return send(res, 200, { sha: c.sha });
  }
  if (url.pathname === "/__fake/proposal-write") {
    // The live proposal job of chrisflav/diff-reviewer submits, at the rubric it was pinned to;
    // opening its pull request fails at first (`proposal-pr?state=open` opens it).
    const job = [...jobs.values()].find(
      (j) => j.kind === "proposal" && ["pending", "queued", "running"].includes(j.status),
    );
    if (job === undefined) return send(res, 409, { error: "no proposal job is live" });
    const dir = "chrisflav/diff-reviewer";
    const sha = currentRubric("chrisflav", "diff-reviewer").sha;
    const doc = structuredClone(docAt(dir, sha));
    const notes = doc.styleNotes;
    delete doc.styleNotes;
    delete doc.reviewers;
    doc.defaultRubric += "\nNo `admit` either.";
    addProposal({
      id: `p-${randomBytes(3).toString("hex")}`,
      jobId: job.id,
      baseSha: sha,
      document: doc,
      styleNotes: `${notes}\nSuggest, don't ask.`,
      rationale: "People asked for `admit` to go too, in #106 and #107.",
      status: "pending",
      createdAt: now(),
      prError: "GitHub answered 502 Bad Gateway while the pull request was opened",
      context: { samples: ["s-06"], prs: ["chrisflav/diff-reviewer#106"] },
    });
    bump(job, { status: "draft", rubricSha: sha });
    return send(res, 200, proposalJson(proposals[0], false));
  }
  if (url.pathname === "/__fake/proposal-pr") {
    // GitHub moves the newest pending proposal's pull request: open, merged or closed.
    const p = proposals.find((x) => x.status === "pending");
    if (p === undefined) return send(res, 409, { error: "no proposal is pending" });
    const state = url.searchParams.get("state") ?? "merged";
    if (!["open", "merged", "closed"].includes(state))
      return send(res, 400, { error: "'state' is open, merged or closed" });
    settlePull(p, state);
    return send(res, 200, proposalJson(p, false));
  }
  if (url.pathname === "/__fake/calibration-cap") {
    calib.charged = Number(url.searchParams.get("charged") ?? calib.cap);
    return send(res, 200, {});
  }
  if (url.pathname === "/__fake/post") {
    postOutcome = url.searchParams.get("outcome") ?? "ok";
    return send(res, 200, {});
  }
  if (url.pathname === "/api/login") {
    if (typeof body.token === "string" && body.token !== "token")
      return send(res, 401, { error: "unauthorized" });
    signedIn = true;
    return send(res, 200, { authenticated: true });
  }
  if (url.pathname === "/api/logout") {
    signedIn = false;
    return send(res, 200, { authenticated: false });
  }
  if (!signedIn) return send(res, 401, { error: "unauthorized" });
  if (req.method !== "GET" && delay > 0) await new Promise((r) => setTimeout(r, delay));
  if (url.pathname === "/api/v1/repos") return send(res, 200, { items: [...repos.values()] });
  if (parts[2] === "inbox" || parts[2] === "pulls") return inboxRoute(req, res, parts);
  if (url.pathname === "/api/v1/stats" && req.method === "GET") return send(res, 200, statsReply());
  if (parts[2] === "repos" && parts.length === 5 && req.method === "GET") {
    const r = repos.get(`${parts[3]}/${parts[4]}`.toLowerCase());
    return r === undefined ? send(res, 404, { error: "not found" }) : send(res, 200, r);
  }
  if (parts[2] === "repos" && parts[5] === "proposals")
    return proposalsRoute(req, res, url, parts);
  if (parts[2] === "repos" && parts[5] === "rubrics") return rubricsRoute(req, res, url, parts);
  if (parts[2] === "repos" && parts.length === 5 && req.method === "PUT") {
    const [status, out] = putRepo(parts[3], parts[4], body);
    return send(res, status, out);
  }
  if (parts[2] === "repos" && parts.length === 5 && req.method === "DELETE") {
    repos.delete(`${parts[3]}/${parts[4]}`.toLowerCase());
    res.writeHead(204);
    return res.end();
  }
  if (parts[2] === "repos" && parts[5] === "calibration")
    return calibrationRoute(req, res, url, parts, body);
  if (url.pathname === "/api/v1/jobs" && req.method === "GET") {
    const kind = url.searchParams.get("kind") ?? "review";
    if (!["review", "calibration", "proposal", "all"].includes(kind))
      return send(res, 400, { error: "'kind' must be review, calibration, proposal or all" });
    const all = [...jobs.values()];
    return send(res, 200, {
      items: kind === "all" ? all : all.filter((j) => (j.kind ?? "review") === kind),
    });
  }

  if (url.pathname === "/api/v1/open" && req.method === "POST") {
    // `Server.pullOfRef` and `openRef` in Lean, as far as the fake has pull requests.
    const ref = String(body.ref ?? "").trim();
    const m =
      /^([^/\s#]+)\/([^/\s#]+)#(\d+)$/.exec(ref) ??
      /^(?:https?:\/\/)?(?:www\.)?github\.com\/([^/]+)\/([^/]+)\/pull\/(\d+)(?:[/?#].*)?$/.exec(ref);
    if (m === null || Number(m[3]) < 1)
      return send(res, 400, {
        error: `'${ref}' is not a pull request: give its GitHub URL, or owner/repo#n`,
      });
    const [owner, name, n] = [m[1].toLowerCase(), m[2].toLowerCase(), Number(m[3])];
    if (!repos.has(`${owner}/${name}`))
      return send(res, 404, {
        error: `${owner}/${name} is not registered on the platform; register it under Repositories first`,
      });
    const standing = ["pending", "queued", "running", "draft", "approved", "posted", "rejected"];
    const found = [...jobs.values()]
      .filter(
        (j) =>
          (j.kind ?? "review") === "review" && !j.runFor && j.owner === owner &&
          j.name === name && j.prNumber === n && standing.includes(j.status),
      )
      .at(-1);
    if (found !== undefined) return send(res, 200, found);
    const template = jobs.get("j-draft");
    const id = `j-${randomBytes(3).toString("hex")}`;
    jobs.set(id, track({
      ...structuredClone({ ...template, suggestionWarnings: undefined }),
      id,
      owner,
      name,
      prNumber: n,
      status: "draft",
      review: null,
      version: 1,
      agentRuns: [],
      postActions: [],
      subRuns: [],
      startedBy: "person",
      title: `Pull request ${n}`,
      prBody: "",
      createdAt: now(),
      updatedAt: now(),
    }));
    revisions.set(id, []);
    return send(res, 201, jobs.get(id));
  }

  if (parts[0] === "api" && parts[1] === "v1" && parts[2] === "jobs" && parts[3] !== undefined) {
    const job = jobs.get(parts[3]);
    if (job === undefined) return send(res, 404, { error: `no job ${parts[3]}` });
    const action = parts[4];
    if (action === undefined) return send(res, 200, job);
    if (action === "actions" && req.method === "PUT") {
      // Written without a new version (API 1.33.0).
      if (!editable.includes(job.status) || job.postStartedAt !== null)
        return send(res, 409, { error: `job ${job.id} is ${job.status}; its actions are not set now` });
      const repo = repos.get(`${job.owner}/${job.name}`);
      const [planned, why] = plan(repo?.presets ?? [], body.actions ?? []);
      if (why !== null) return send(res, 400, { error: why });
      const held = job.postActions ?? [];
      const refused = planned
        .filter((a) => !held.some((b) => b.kind === a.kind && b.label === a.label && b.body === a.body))
        .map((a) => [a, refusal(a)])
        .filter(([, w]) => w !== null)
        .map(([a, w]) => `${a.name}: ${w}`);
      if (refused.length > 0)
        return send(res, 400, { error: `not allowed yet — ${refused.join("; ")}` });
      const last = job.postActionsSeq;
      if (typeof body.seq === "number" && typeof last === "number" && body.seq <= last)
        return send(res, 409, { error: `job ${job.id}'s actions were written by a newer change` });
      if (typeof body.seq === "number") job.postActionsSeq = body.seq;
      job.postActions = planned;
      job.updatedAt = now();
      return send(res, 200, job);
    }
    if (action === "diff") return send(res, 200, { headSha: job.headSha, diff });
    if (action === "file") {
      const path = url.searchParams.get("path");
      if (path === null) return send(res, 400, { error: "name the file: ?path=…" });
      fileReads++;
      if (path === "web/big.json")
        return send(res, 413, {
          error: `${path} is larger than 1048576 bytes, the most the platform shows`,
        });
      const text = headFiles.get(path);
      if (text === undefined)
        return send(res, 404, { error: `the diff of job ${job.id} does not name ${path}` });
      return send(res, 200, { headSha: job.headSha, path, text });
    }
    if (action === "notes") return notesRoute(req, res, job, parts[5], parts[6], body);
    if (action === "revisions") return send(res, 200, page(revisions.get(job.id) ?? [], url));
    if (body.version !== job.version)
      return send(res, 409, { error: `job ${job.id} is at version ${job.version}` });
    if ((job.kind ?? "review") !== "review") {
      if (action === "status" && body.status === "pending" && job.status === "failed") {
        if (calib.charged + 1 > calib.cap)
          return send(res, 429, {
            error: `${job.owner}/${job.name} has had ${calib.charged} calibration jobs today; the cap is ${calib.cap} (--max-calibration-jobs-per-day)`,
          });
        calib.charged++;
        return send(res, 200, bump(job, { status: "pending", error: null }));
      }
      return send(res, 409, {
        error: `job ${job.id} is a ${job.kind} job; it is never approved or posted`,
      });
    }
    if (job.postStartedAt !== null && (action === "review" || action === "status"))
      return send(res, 409, {
        error: `a post of job ${job.id} (begun ${job.postStartedAt}) may have reached GitHub; it is being checked`,
      });
    if (action === "review" && req.method === "PUT") {
      if (!editable.includes(job.status))
        return send(res, 409, {
          error: `job ${job.id} is ${job.status}; its review is not edited now`,
        });
      const stored = job.review?.comments ?? [];
      const allowed = allowedCategories(job);
      for (const [i, c] of (body.review?.comments ?? []).entries()) {
        const was = stored.find((x) => x.id !== undefined && x.id === c.id);
        if (c.category === undefined || (was !== undefined && was.category === c.category))
          continue;
        if (allowed.length > 0 && !allowed.includes(c.category))
          return send(res, 400, {
            error: `'review': comment ${i + 1}: '${c.category}' is not a category of the rubric; it is one of ${allowed.join(", ")}`,
          });
      }
      for (const c of body.review?.comments ?? []) c.id ??= randomBytes(4).toString("hex");
      return send(res, 200, bump(job, { review: body.review, status: "draft" }, "person"));
    }
    if (action === "status" && req.method === "POST") {
      if (!(moves[job.status] ?? []).includes(body.status))
        return send(res, 409, {
          error: `job ${job.id} is ${job.status} and cannot be made ${body.status}`,
        });
      return send(res, 200, bump(job, { status: body.status }));
    }
    if (action === "post" && req.method === "POST") {
      if (job.status !== "draft" && job.status !== "approved")
        return send(res, 409, { error: `job ${job.id} is ${job.status}, not a draft` });
      if (body.actions === undefined && (job.postActions ?? []).length > 0)
        return send(res, 400, {
          error: `job ${job.id}'s review holds post-review actions: name those shown in 'actions'`,
        });
      const refused = (job.postActions ?? []).map(refusal).filter((x) => x !== null);
      if (refused.length > 0)
        return send(res, 409, {
          error: `the GitHub proxy would refuse what job ${job.id} does after the post — ${refused.join("; ")}`,
        });
      bump(job, { status: "approved" });
      if (job.postStartedAt !== null)
        return send(res, 409, {
          error: `posting job ${job.id} began at ${job.postStartedAt} and may still be under way`,
        });
      if (postOutcome === "refuse") {
        bump(job, { error: "posting failed: 422 Unprocessable Entity" });
        return send(res, 502, { error: "GitHub refused the review: 422", job });
      }
      if (postOutcome === "hang") {
        bump(job, { postStartedAt: now() });
        return send(res, 502, {
          error: "GitHub did not answer; the post may have reached it",
          job,
        });
      }
      const out = posted(job);
      out.postActions = (out.postActions ?? []).map((a) => ({
        ...a,
        state: "done",
        doneAt: now(),
        url: a.kind === "comment" ? `https://github.com/${job.owner}/${job.name}/pull/${job.prNumber}#issuecomment-1` : null,
      }));
      return send(res, 200, out);
    }
    if (action === "reconcile" && req.method === "POST") {
      if (job.postStartedAt === null)
        return send(res, 409, { error: `job ${job.id} has no post to settle` });
      return send(res, 200, posted(job));
    }
  }
  send(res, 404, { error: "no such route" });
}).listen(port, "127.0.0.1", () => console.log(`fake diff-reviewer on http://127.0.0.1:${port}`));