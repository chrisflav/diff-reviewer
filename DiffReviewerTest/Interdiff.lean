import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.FakeGit
import DiffReviewerTest.Inbox

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewer.Interdiff
open DiffReviewerTest.Server

/-!
# What the author changed since a review

Diffs of lines, read back and undone; the three-way carry; and the interdiff against a fake
GitHub whose repository is a graph of commits: a plain push, the base branch merged into the pull
request, a rebase, and a file the base and the author both changed — apart, and on the same
lines.
-/

namespace DiffReviewerTest.Interdiff

/-- `a` with `chunks a b` applied. -/
def applyChunks (a b : Array String) : Array String := Id.run do
  let mut out := #[]
  let mut i := 0
  for c in chunks a b do
    out := out ++ a.extract i c.a0 ++ b.extract c.b0 c.b1
    i := c.a1
  return out ++ a.extract i a.size

def ls (s : String) : Array String := (s.splitOn " ").toArray.filter (· != "")

/-- Pairs of line lists, each line a word. -/
def samples : List (String × String) :=
  [("", ""), ("a", ""), ("", "a"), ("a b c", "a b c"), ("a b c", "a x c"),
   ("a b c d e f", "a c d f g"), ("x a b", "a b x"), ("a a a b", "a b b b"),
   ("a b c a b b a", "c b a b a c"), ("1 2 3 4 5 6 7 8 9", "1 2 x 4 5 6 7 y 9 10"),
   ("p q r s t u v w", "w v u t s r q p")]

/-- Every diff turns its old side into its new, and is as short as it should be. -/
def chunksAreDiffs : Test := do
  let mut out := #[]
  for (a, b) in samples do
    out := out ++ checkEq (applyChunks (ls a) (ls b)) (ls b) s!"{a} → {b}"
  -- Myers' script is shortest: one line changed is one chunk of one line each way.
  out := out ++ checkEq (chunks (ls "a b c d") (ls "a x c d")).toList
      [{ a0 := 1, a1 := 2, b0 := 1, b1 := 2 }] "one line"
    ++ checkEq ((chunks (ls "a b c a b b a") (ls "c b a b a c")).foldl
        (fun n c => n + (c.a1 - c.a0) + (c.b1 - c.b0)) 0) 5 "the paper's example, in five edits"
  return out

/-- A rendered diff reads back, and undoing it on its new side gives its old side, a last line
    without a newline included. -/
def diffsReadBack : Test := do
  let mut out := #[]
  let texts := ["", "one\n", "one\ntwo\n", "one\ntwo", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n",
    "a\nB\nc\nd\ne\nf\ng\nh\nI\nj\nk\nl\nm", "x\n"]
  for a in texts do
    for b in texts do
      let d := fileDiff "F.lean" (some (linesOf a)) (some (linesOf b))
      let ps := parse d
      let back := ps[0]?.bind fun p => unapply p.hunks (linesOf b)
      out := out ++ checkEq (back.map Lines.text) (some a) s!"{repr a} → {repr b}"
  out := out ++ checkEq ((linesOf "one\ntwo").map id) #["one", "two\x00"] "no newline, marked"
    ++ check (((fileDiff "F" (some (linesOf "a\n")) (some (linesOf "a"))).splitOn
        "\\ No newline at end of file").length == 2) "and said"
  return out

/-- GitHub's diff, as it writes one: the `index` line's blobs, a new file, a deleted one, a
    rename, a binary file and a line of a hunk that looks like a header. -/
def githubDiffsAreRead : Test := do
  let d := "diff --git a/Mathlib.lean b/Mathlib.lean
index e0b798f3b76ec9..c2971e7410e7c2 100644
--- a/Mathlib.lean
+++ b/Mathlib.lean
@@ -1,3 +1,3 @@
 import A
--- import B
+++ import B
 import C
diff --git a/New.lean b/New.lean
new file mode 100644
index 00000000000000..eeb5afa4cfbeb2
--- /dev/null
+++ b/New.lean
@@ -0,0 +1 @@
+def x := 1
\\ No newline at end of file
diff --git a/Old.lean b/Old.lean
deleted file mode 100644
index 1234567..0000000
--- a/Old.lean
+++ /dev/null
@@ -1 +0,0 @@
-gone
diff --git a/From.lean b/To.lean
similarity index 100%
rename from From.lean
rename to To.lean
diff --git a/logo.png b/logo.png
index 1111111..2222222 100644
Binary files a/logo.png and b/logo.png differ
"
  let ps := parse d
  let p (i : Nat) : FilePatch := ps[i]!
  return checkEq ps.size 5 "five files"
    ++ checkEq ((p 0).oldBlob, (p 0).newBlob) (some "e0b798f3b76ec9", some "c2971e7410e7c2")
        "the blobs"
    ++ checkEq ((p 0).hunks[0]!.lines.map (·.1)).toList [' ', '-', '+', ' '] "header-like lines"
    ++ checkEq (unapply (p 0).hunks #["import A", "++ import B", "import C"])
        (some #["import A", "-- import B", "import C"]) "undone"
    ++ checkEq ((p 1).oldPath, (p 1).newPath, (p 1).oldBlob) (none, some "New.lean", none)
        "a new file"
    ++ checkEq (unapply (p 1).hunks #["def x := 1\x00"]) (some #[]) "undone to nothing"
    ++ checkEq ((p 2).oldPath, (p 2).newPath) (some "Old.lean", none) "a deleted file"
    ++ checkEq (unapply (p 2).hunks #[]) (some #["gone"]) "undone to what it was"
    ++ checkEq ((p 3).oldPath, (p 3).newPath) (some "From.lean", some "To.lean") "a rename"
    ++ check (p 4).binary "a binary file"
    ++ checkEq (unapply (p 0).hunks #["import A", "import X", "import C"]) none
        "a new side that is not the diff's"

/-- The author's change is carried onto a base that changed elsewhere; one that meets the base's,
    or the base deleting the file, is not; the same change on both sides is taken once. -/
def changesAreCarried : Test := do
  let b0 := ls "1 2 3 4 5 6 7 8 9 10 11 12"
  let ours := ls "1 2 X 4 5 6 7 8 9 10 11 12"
  let theirs := ls "1 2 3 4 5 6 7 8 9 Y 11 12"
  let near := ls "1 2 3 Z 5 6 7 8 9 10 11 12"
  return checkEq (merge3 b0 ours theirs) (some (ls "1 2 X 4 5 6 7 8 9 Y 11 12")) "apart"
    ++ checkEq (merge3 b0 ours near) none "adjoining"
    ++ checkEq (merge3 b0 ours ours) (some ours) "the same change"
    ++ checkEq (carry (some b0) (some ours) (some b0)) (some (some ours)) "the base unchanged"
    ++ checkEq (carry (some b0) (some b0) (some theirs)) (some (some theirs))
        "the author's unchanged"
    ++ checkEq (carry (some b0) (some ours) none) none "deleted by the base"
    ++ checkEq (carry none (some ours) none) (some (some ours)) "added by the author"

/-! ## Against a fake GitHub -/

/-- A repository as a graph of commits, each its parents, message and files. -/
structure Repo where
  commits : IO.Ref (List (String × Array String × String × List (String × String)))
  counter : IO.Ref Nat
  /-- Every request, as `METHOD path`. -/
  calls : IO.Ref (Array String)
  /-- Whether the diffs show a move as a rename, as GitHub does when the file is alike enough,
      or as a deletion and an addition. -/
  renames : IO.Ref Bool
  /-- The most commits a comparison lists, the newest; GitHub's is 100. -/
  listed : IO.Ref Nat
  /-- A base whose comparisons fail. -/
  failFrom : IO.Ref (Option String)
  /-- Paths whose reading throws, as a file that is not UTF-8 text does. -/
  throwOn : IO.Ref (List String)
  /-- Paths whose reading fails. -/
  failOn : IO.Ref (List String)

def Repo.new : IO Repo :=
  return { commits := ← IO.mkRef [], counter := ← IO.mkRef 0, calls := ← IO.mkRef #[]
         , renames := ← IO.mkRef true, listed := ← IO.mkRef 100, failFrom := ← IO.mkRef none
         , throwOn := ← IO.mkRef [], failOn := ← IO.mkRef [] }

def Repo.commit (r : Repo) (parents : Array String) (message : String)
    (files : List (String × String)) : IO String := do
  let n ← r.counter.modifyGet fun n => (n + 1, n + 1)
  let sha := FakeGit.shaOf s!"commit {n} {message}"
  r.commits.modify ((sha, parents, message, files) :: ·)
  return sha

def Repo.files (r : Repo) (sha : String) : IO (List (String × String)) := do
  return (((← r.commits.get).lookup sha).map (·.2.2)).getD []

/-- `sha`'s files with `changes`, a path and its new text or `none` to remove it. -/
def Repo.change (r : Repo) (sha : String) (changes : List (String × Option String))
    (message := "change") : IO String := do
  let files ← r.files sha
  let files := changes.foldl (init := files) fun acc (p, c) =>
    let rest := acc.filter (·.1 != p)
    match c with
    | some t => rest ++ [(p, t)]
    | none => rest
  r.commit #[sha] message files

/-- Every commit `sha` descends from, itself first, nearer before farther. -/
partial def Repo.ancestors (r : Repo) (sha : String) : IO (List String) := do
  let rec go (todo : List String) (seen : List String) : IO (List String) := do
    match todo with
    | [] => return seen
    | c :: rest =>
      if seen.contains c then go rest seen else
      let ps := (((← r.commits.get).lookup c).map (·.1.toList)).getD []
      go (rest ++ ps) (seen ++ [c])
  go [sha] []

def Repo.mergeBase (r : Repo) (a b : String) : IO String := do
  let ofA ← r.ancestors a
  let common := (← r.ancestors b).filter ofA.contains
  for c in common do
    let mut below := false
    for c' in common do
      if c' != c && (← r.ancestors c').contains c then below := true
    if !below then return c
  return ""

def blob (s : String) : String := (FakeGit.shaOf s!"blob {s}").take 14 |>.toString

/-- git's rename score, near enough: the lines two texts share over the lines of the longer. -/
def gitScore (a b : Lines) : Float :=
  if a.isEmpty && b.isEmpty then 1 else
  let changed := (chunks a b).foldl (fun n c => n + (c.a1 - c.a0)) 0
  (a.size - changed).toFloat / (max a.size b.size).toFloat

/-- The diff of `base...head`, as GitHub writes it, with its `index` lines; with `renames`, a
    file new and the gone file most like it, by git's score of at least a half, as a rename. -/
def Repo.diff (r : Repo) (base head : String) : IO String := do
  let mb ← r.mergeBase base head
  let old ← r.files mb
  let new ← r.files head
  let paths := ((old ++ new).map (·.1)).eraseDups.toArray.qsort (· < ·)
  let gone := paths.filter fun p => (old.lookup p).isSome && (new.lookup p).isNone
  let added := paths.filter fun p => (old.lookup p).isNone && (new.lookup p).isSome
  let score (x y : String) :=
    gitScore (linesOf ((old.lookup x).getD "")) (linesOf ((new.lookup y).getD ""))
  let moves : Array (String × String) ← if !(← r.renames.get) then pure #[] else
    pure <| added.filterMap fun y =>
      let best := gone.foldl (init := (none : Option (String × Float))) fun b x =>
        let s := score x y
        if s ≥ 0.5 && b.all (·.2 < s) then some (x, s) else b
      best.map fun (x, _) => (x, y)
  let zero := "00000000000000"
  let mut out := ""
  for p in paths do
    if moves.any (·.1 == p) then continue
    let b := new.lookup p
    if let some (x, _) := moves.find? (·.2 == p) then
      let a := old.lookup x
      let body := hunks ((a.map linesOf).getD #[]) ((b.map linesOf).getD #[])
      let idx := if a == b then "" else s!"index {(a.map blob).getD zero}..{(b.map blob).getD zero}\
 100644\n"
      out := out ++ s!"diff --git a/{x} b/{p}\nsimilarity index 90%\nrename from {x}\n\
rename to {p}\n{idx}" ++ (if body.isEmpty then "" else s!"--- a/{x}\n+++ b/{p}\n{body}")
      continue
    let a := old.lookup p
    if a == b then continue
    let full := fileDiff p (a.map linesOf) (b.map linesOf)
    -- `index` after the header lines git puts before it.
    let lines := full.splitOn "\n"
    let (head_, rest) := lines.span fun l => !l.startsWith "---"
    let idx := s!"index {(a.map blob).getD zero}..{(b.map blob).getD zero}"
    out := out ++ "\n".intercalate (head_ ++ [idx] ++ rest)
  return out

def Repo.client (r : Repo) : GitHub.Client :=
  let log (s : String) : IO Unit := r.calls.modify (·.push s)
  { listOpenPulls := fun _ _ => return .ok #[]
    getPull := fun _ _ _ => return .error (.definite "GitHub answered 404: Not Found")
    listReviews := fun _ _ _ => return .ok #[]
    postReview := fun _ _ _ _ _ _ => return .error (.definite "GitHub answered 422")
    diff := fun _ _ b h => do
      log s!"GET compare/{b}...{h}.diff"
      return .ok (← r.diff b h)
    compare := fun _ _ b h => do
      log s!"GET compare/{b}...{h}"
      if (← r.failFrom.get) == some b then return .error (.indefinite "GitHub answered 502")
      let ofHead ← r.ancestors h
      let ofBase ← r.ancestors b
      let status := if b == h then "identical" else if ofHead.contains b then "ahead"
        else if ofBase.contains h then "behind" else "diverged"
      let between := (ofHead.filter (!ofBase.contains ·)).reverse
      let msgs ← between.mapM fun c => do
        return (c, (((← r.commits.get).lookup c).map (·.2.1)).getD "")
      let n ← r.listed.get
      return .ok { status, commits := (msgs.drop (msgs.length - n)).toArray
                 , totalCommits := msgs.length }
    mergeBase := fun _ _ b h => do
      log s!"GET compare/{b}...{h}?per_page=1"
      return .ok (← r.mergeBase b h)
    fileAt := fun _ _ path ref => do
      log s!"GET contents/{path}?ref={ref}"
      if (← r.throwOn.get).contains path then throw (IO.userError "invalid UTF-8 string")
      if (← r.failOn.get).contains path then return .error (.indefinite "GitHub answered 502")
      return .ok ((← r.files ref).lookup path) }

/-- Twenty lines, `l1` to `l20`, with line `i` as `edits` say. -/
def twenty (edits : List (Nat × String) := []) : String :=
  String.join ((List.range 20).map fun i =>
    s!"{((edits.lookup (i + 1)).getD s!"l{i + 1}")}\n")

/-- A repository whose base is `m0` (`A.lean` and `C.lean`), and a pull request whose commit
    `p1` changes line 5 of `A.lean` and adds `B.lean`: the commit reviewed. -/
def setup : IO (Repo × Workers.Services × String × String) := do
  let r ← Repo.new
  let m0 ← r.commit #[] "base" [("A.lean", twenty), ("C.lean", "c\n")]
  let p1 ← r.change m0 [("A.lean", some (twenty [(5, "mine5")])), ("B.lean", some "b\n")]
    "the pull request"
  let s ← Workers.Services.new (some r.client) none (fun _ => pure ())
  return (r, s, m0, p1)

def changeLines (diff : String) : List String :=
  (diff.splitOn "\n").filter fun l =>
    (l.startsWith "+" || l.startsWith "-") && !l.startsWith "+++" && !l.startsWith "---"

def notesOf (r : Result) : List (String × String) := r.notes.toList.map fun n => (n.path, n.kind)

/-- A push on the pull request's branch: its diff since is the interdiff, and nothing moved. -/
def aPlainPush : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let p2 ← r.change p1 [("A.lean", some (twenty [(5, "mine5"), (15, "mine15")]))] "more"
  let .ok res ← changes s "acme" "widgets" m0 p1 p2 | return #["no answer"]
  return checkEq res.baseMoved none "the base did not move"
    ++ checkEq res.status "ahead" "a push"
    ++ checkEq (res.commits.map (·.2)).toList ["more"] "the commit"
    ++ checkEq (changeLines res.diff) ["-l15", "+mine15"] "only the new change"
    ++ checkEq (notesOf res) [] "nothing to say"

/-- The base branch merged into the pull request, which then changes a file of its own: the
    base's changes — a file of its own, a new file, and a line of `A.lean` away from the author's
    — are not his, and neither are its commits. -/
def aMergeOfTheBase : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let m1 ← r.change m0 [("C.lean", some "c changed\n"), ("D.lean", some "d\n"),
    ("A.lean", some (twenty [(18, "base18")]))] "on the base"
  let merged ← r.commit #[p1, m1] "Merge master" [("A.lean", twenty [(5, "mine5"), (18, "base18")]),
    ("B.lean", "b\n"), ("C.lean", "c changed\n"), ("D.lean", "d\n")]
  let p3 ← r.change merged [("B.lean", some "b2\n")] "mine again"
  let callsBefore := (← r.calls.get).size
  let .ok res ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  let calls := (← r.calls.get).extract callsBefore (← r.calls.get).size
  let reads := calls.filter (·.startsWith "GET contents/")
  return checkEq res.baseMoved (some "merged") "the base merged in"
    ++ checkEq (res.commits.map (·.2)).toList ["Merge master", "mine again"]
        "the base's commit left out"
    ++ checkEq (changeLines res.diff) ["-b", "+b2"] "only the author's change"
    ++ checkEq (notesOf res) [] "A.lean's change the same, carried"
    ++ checkEq res.bases (some (m0, m1)) "the merge bases"
    ++ check (reads.all fun c =>
        (c.splitOn "C.lean").length == 1 && (c.splitOn "D.lean").length == 1)
        s!"the base's own files never read: {reads}"

/-- The pull request rebased onto a newer base, and changed again: the change is shown against
    the new base, with the file the base changed too named. -/
def aRebase : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let m1 ← r.change m0 [("C.lean", some "c changed\n"),
    ("A.lean", some (twenty [(18, "base18")]))] "on the base"
  let q1 ← r.change m1 [("A.lean", some (twenty [(5, "mine5"), (18, "base18")])),
    ("B.lean", some "b\n")] "the pull request, rebased"
  let q2 ← r.change q1 [("A.lean", some (twenty [(5, "mine5"), (12, "mine12"), (18, "base18")]))]
    "more"
  let .ok res ← changes s "acme" "widgets" m1 p1 q2 | return #["no answer"]
  return checkEq res.baseMoved (some "rebased") "rebased"
    ++ checkEq res.status "diverged" "GitHub's word"
    ++ checkEq (changeLines res.diff) ["-l12", "+mine12"] "only the author's new change"
    ++ checkEq (notesOf res) [("A.lean", "baseToo")] "A.lean named"

/-- The base changed the line the author had changed, and he took the base's into his: the file
    is named, and nothing of it shown as his. -/
def bothOnTheSameLines : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let m1 ← r.change m0 [("A.lean", some (twenty [(5, "base5")]))] "on the base"
  let merged ← r.commit #[p1, m1] "Merge master" [("A.lean", twenty [(5, "both5")]),
    ("B.lean", "b\n"), ("C.lean", "c\n")]
  let .ok res ← changes s "acme" "widgets" m1 p1 merged | return #["no answer"]
  return checkEq res.baseMoved (some "merged") "merged"
    ++ checkEq res.diff "" "nothing shown"
    ++ checkEq (notesOf res) [("A.lean", "conflict")] "A.lean named"

/-- Through the API: the answer's shape, and a second asking answered from the cache without a
    request to GitHub. -/
def theChangesThroughTheApi : Test := withTempDb do
  let (r, s0, m0, p1) ← setup
  let p2 ← r.change p1 [("A.lean", some (twenty [(5, "mine5"), (15, "mine15")]))] "more"
  let me := DiffReviewerTest.Inbox.me
  let s : Workers.Services := { s0 with limits := { s0.limits with githubLogin := some me } }
  let st ← State.new cfg s
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{}")
  let review := DiffReviewerTest.Inbox.reviewNode 1 DiffReviewerTest.Inbox.tReview me
    "CHANGES_REQUESTED" (commit := p1)
  let node := DiffReviewerTest.Inbox.prNode 7 (head := p2) (timeline := [review])
  let some t := (DiffReviewerTest.Inbox.tracked node).toOption
    | return #["the pull request did not read"]
  DiffReviewer.Inbox.save { t with baseSha := some m0, involvement := ["reviewed"]
                                   dirty := false }
  let first ← route st (req .get "/api/v1/pulls/acme/widgets/7/changes")
  let n := (← r.calls.get).size
  let second ← route st (req .get "/api/v1/pulls/acme/widgets/7/changes")
  let j := bodyJson first
  return checkStatus first 200 "the changes"
    ++ checkEq (j.getObjValAs? String "since" |>.toOption) (some p1) "since"
    ++ checkEq (j.getObjValD "baseMoved") Json.null "no move"
    ++ checkEq (j.getObjValD "tooLarge") Json.null "not too large"
    ++ check (((j.getObjValAs? String "diff").toOption.getD "").splitOn "+mine15" |>.length
        |> (· == 2)) "the interdiff"
    ++ checkStatus second 200 "again"
    ++ checkEq (← r.calls.get).size n "from the cache"
    ++ checkEq (bodyJson second) j "the same"

/-- A pull request diff past the limit is no error: the commits, and why nothing is shown. -/
def tooLargeIsNoError : Test := withTempDb do
  let (r, s0, m0, p1) ← setup
  let p2 ← r.change p1 [("A.lean", some (twenty [(5, "mine5"), (15, "mine15")]))] "more"
  let s := { s0 with limits := { s0.limits with maxDiffBytes := 10 } }
  let .ok res ← changes s "acme" "widgets" m0 p1 p2 | return #["no answer"]
  return check res.tooLarge.isSome "too large"
    ++ check (res.tooLarge.any fun w => (w.splitOn "the platform reviews").length == 1)
        "not said as reviewing"
    ++ checkEq (res.commits.map (·.2)).toList ["more"] "the commits still"
    ++ checkEq res.diff "" "no diff"

/-- A file moved by the pull request, `X.lean` to `Y.lean`, and changed on the base after the
    review; the base merged in carries the change into `Y.lean`, and the author changes it once
    more. As a rename, only that last change is his, and `X.lean` is no file of its own. Shown as
    a deletion and an addition in both diffs, which git's rename detection would not do here, it
    is named, never shown: what of `Y.lean` is the base's cannot be known. -/
def movesAreFollowed : Test := do
  let mut out := #[]
  for renames in [true, false] do
    out := out ++ (← withTempDb do
      let r ← Repo.new
      r.renames.set renames
      let m0 ← r.commit #[] "base" [("X.lean", twenty), ("C.lean", "c\n")]
      let p1 ← r.change m0 [("X.lean", none), ("Y.lean", some (twenty [(5, "mine5")]))] "move"
      let m1 ← r.change m0 [("X.lean", some (twenty [(18, "base18")]))] "on the base"
      let merged ← r.commit #[p1, m1] "Merge master"
        [("Y.lean", twenty [(5, "mine5"), (18, "base18")]), ("C.lean", "c\n")]
      let p3 ← r.change merged [("Y.lean", some (twenty [(5, "mine5"), (12, "mine12"),
        (18, "base18")]))] "mine again"
      let s ← Workers.Services.new (some r.client) none (fun _ => pure ())
      let .ok res ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
      let .ok same ← changes s "acme" "widgets" m1 p1 merged | return #["no answer"]
      if !renames then
        return checkEq res.diff "" "a deletion and an addition: nothing shown"
          ++ checkEq (notesOf res) [("Y.lean", "conflict")] "but Y.lean named"
          ++ check (res.notes.any fun n => (n.detail.splitOn "X.lean").length == 2)
              "with X.lean"
      return checkEq (changeLines res.diff) ["-l12", "+mine12"] "only his change"
        ++ checkEq (notesOf res) [("Y.lean", "baseToo")] "Y.lean named, X.lean not"
        ++ check (res.notes.any fun n => (n.detail.splitOn "moved from X.lean").length == 2)
            "as moved"
        ++ checkEq same.diff "" "the merge alone is nothing of his"
        ++ checkEq (notesOf same) [] "and says nothing")
  return out

/-- A hundred lines, `{p} line 1` to `{p} line 100`. -/
def hundred (p : String) (n := 100) (edits : List (Nat × String) := []) : String :=
  String.join ((List.range n).map fun i =>
    s!"{((edits.lookup (i + 1)).getD s!"{p} line {i + 1}")}\n")

/-- The review's case A: `x` deleted, and `p` added as `x` and 150 lines more, which git takes for
    no rename (40 %), so its merge does not carry the base's change to `x` into `p`; the author
    merges the base and deletes `x` once more. Nothing of `p` is his since, nothing is shown; once
    he changes `p`, it is named, not shown. -/
def unlikeMovesAreNotGuessed : Test := withTempDb do
  let r ← Repo.new
  let m0 ← r.commit #[] "base" [("x", hundred "x"), ("c", "c\n")]
  let pText := hundred "x" ++ hundred "pextra" 150
  let p1 ← r.change m0 [("x", none), ("p", some pText)] "pr"
  let m1 ← r.change m0 [("x", some (hundred "x" (edits := [(50, "BASE CHANGE 50")])))] "m1"
  let merged ← r.commit #[p1, m1] "merge" [("p", pText), ("c", "c\n")]
  let p3 ← r.change merged [("p", some (pText ++ "mine\n"))] "mine"
  let s ← Workers.Services.new (some r.client) none (fun _ => pure ())
  let .ok res ← changes s "acme" "widgets" m1 p1 merged | return #["no answer"]
  let .ok more ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  return checkEq res.diff "" "nothing shown"
    ++ checkEq (notesOf res) [] "nothing said"
    ++ checkEq more.diff "" "his change not shown either"
    ++ checkEq (notesOf more) [("p", "conflict")] "but p named"

/-- The review's case C2: `Y.lean` moved from `X.lean` at the review; the base turns the deleted
    `W.lean` into a closer match, so that now it is moved from `W.lean`. That is a conflict, not
    a change of the author's. -/
def otherSourcesConflict : Test := withTempDb do
  let r ← Repo.new
  let m0 ← r.commit #[] "base"
    [("X.lean", hundred "x" 40 ++ hundred "xextra" 5), ("W.lean", hundred "w" 20), ("c", "c\n")]
  let yText := hundred "x" 40 ++ "mine\n"
  let p1 ← r.change m0 [("X.lean", none), ("W.lean", none), ("Y.lean", some yText)] "pr"
  let m1 ← r.change m0
    [("W.lean", some (hundred "x" 40 (edits := [(10, "BASE CHANGE 10")]) ++ "mine\n"))] "m1"
  let merged ← r.commit #[p1, m1] "merge" [("Y.lean", yText), ("c", "c\n")]
  let s ← Workers.Services.new (some r.client) none (fun _ => pure ())
  let .ok res ← changes s "acme" "widgets" m1 p1 merged | return #["no answer"]
  return checkEq res.diff "" "nothing shown"
    ++ checkEq (notesOf res) [("Y.lean", "conflict")] "Y.lean named"
    ++ check (res.notes.any fun n => (n.detail.splitOn "from W.lean now").length == 2)
        "with both sources"

/-- A file the pull request deletes at the review and still now, which the base changed: nothing
    the author changed. -/
def stillDeletedIsNothing : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let q1 ← r.change p1 [("C.lean", none)] "delete C"
  let m1 ← r.change m0 [("C.lean", some "c changed\n")] "on the base"
  let merged ← r.commit #[q1, m1] "Merge master"
    [("A.lean", twenty [(5, "mine5")]), ("B.lean", "b\n")]
  let .ok res ← changes s "acme" "widgets" m1 q1 merged | return #["no answer"]
  return checkEq res.diff "" "nothing shown"
    ++ checkEq (notesOf res) [] "no conflict"

/-- A file named to forge lines of the diff is written quoted, as git quotes it: its name reads
    back, and no line of its own is made. -/
def namesCannotForgeLines : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let evil := "x\n@@ -1 +1 @@\n+forged"
  let p2 ← r.change p1 [(evil, some "ok\n")] "a name"
  let .ok res ← changes s "acme" "widgets" m0 p1 p2 | return #["no answer"]
  let lines := res.diff.splitOn "\n"
  return check (!lines.contains "+forged") "no forged line"
    ++ checkEq (changeLines res.diff) ["+ok"] "the file's one line"
    ++ checkEq ((parse res.diff).map (·.newPath)).toList [some evil] "its name read back"
    ++ check (lines.contains "+++ \"b/x\\n@@ -1 +1 @@\\n+forged\"") "quoted"

/-- With the base merged in: GitHub listing only the newest commits is said; a comparison of the
    pull request's own commits that failed leaves the list unfiltered, and the answer uncached; a
    file that is not UTF-8 text is a note, not a failure, and kept; a read that failed is a note,
    not kept. -/
def partialAnswersAreSaid : Test := withTempDb do
  let (r, s, m0, p1) ← setup
  let m1 ← r.change m0 [("C.lean", some "c changed\n")] "on the base"
  let merged ← r.commit #[p1, m1] "Merge master"
    [("A.lean", twenty [(5, "mine5")]), ("B.lean", "b\n"), ("C.lean", "c changed\n")]
  let p3 ← r.change merged [("B.lean", some "b2\n")] "mine again"
  r.listed.set 1
  let .ok cut ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  r.listed.set 100
  r.failFrom.set (some m1)
  let .ok unfiltered ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  r.failFrom.set none
  r.throwOn.set ["B.lean"]
  let .ok unread ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  r.throwOn.set []
  r.failOn.set ["B.lean"]
  let .ok failed ← changes s "acme" "widgets" m1 p1 p3 | return #["no answer"]
  return check cut.commitsCut "some commits not listed"
    ++ check cut.keep "and still kept"
    ++ checkEq (unfiltered.commits.map (·.2)).toList ["on the base", "Merge master", "mine again"]
        "unfiltered"
    ++ check (!unfiltered.keep) "not cached"
    ++ checkEq (notesOf unread) [("B.lean", "unread")] "a note"
    ++ check unread.keep "kept: it will not be text when read again"
    ++ checkEq (notesOf failed) [("B.lean", "unread")] "a read that failed, a note"
    ++ check (!failed.keep) "not cached"

/-- A quoted name of an empty file added, and a change of mode alone, are read and said. -/
def emptyFilesAndModes : Test := do
  let d1 := "diff --git \"a/caf\\303\\251.lean\" \"b/caf\\303\\251.lean\"
new file mode 100644
index 0000000..e69de29
diff --git a/run.sh b/run.sh
old mode 100644
new mode 100755
"
  let ps := parse d1
  let fileAt (commit path : String) : IO (Except String (Option String)) :=
    return .ok (if path == "run.sh" then some "echo\n"
      else if commit == "head" && path == "café.lean" then some "" else none)
  let .ok (diff, notes) ← interdiff fileAt "since" "head" "" d1 | return #["no answer"]
  return checkEq (ps.map fun p => (p.oldPath, p.newPath, p.newMode)).toList
      [(none, some "café.lean", some "100644"), (some "run.sh", some "run.sh", some "100755")]
      "read"
    ++ check ((diff.splitOn "+++ b/café.lean").length == 2) "the empty file shown"
    ++ checkEq (notes.map fun n => (n.path, n.kind)).toList [("run.sh", "mode")] "the mode said"

/-- A path with a `.` or `..` segment is not asked for. -/
def dotSegmentsAreRefused : Test := do
  let gh := GitHub.Client.curl "token" "http://127.0.0.1:9"
  let r ← gh.fileAt "acme" "widgets" "a/../b.lean" "0123456"
  let s ← gh.fileAt "acme" "widgets" "./b.lean" "0123456"
  return check (r matches .error (.definite _)) "`..` refused"
    ++ check (s matches .error (.definite _)) "`.` refused"

def all : List (String × Test) :=
  [("chunksAreDiffs", chunksAreDiffs),
   ("movesAreFollowed", movesAreFollowed),
   ("unlikeMovesAreNotGuessed", unlikeMovesAreNotGuessed),
   ("otherSourcesConflict", otherSourcesConflict),
   ("stillDeletedIsNothing", stillDeletedIsNothing),
   ("namesCannotForgeLines", namesCannotForgeLines),
   ("partialAnswersAreSaid", partialAnswersAreSaid),
   ("emptyFilesAndModes", emptyFilesAndModes),
   ("dotSegmentsAreRefused", dotSegmentsAreRefused),
   ("diffsReadBack", diffsReadBack),
   ("githubDiffsAreRead", githubDiffsAreRead),
   ("changesAreCarried", changesAreCarried),
   ("aPlainPush", aPlainPush),
   ("aMergeOfTheBase", aMergeOfTheBase),
   ("aRebase", aRebase),
   ("bothOnTheSameLines", bothOnTheSameLines),
   ("theChangesThroughTheApi", theChangesThroughTheApi),
   ("tooLargeIsNoError", tooLargeIsNoError)]

end DiffReviewerTest.Interdiff
