import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers

/-!
# Comments on removed lines

A comment on the old side of the diff (`side` `LEFT`): read and written, checked against the diff,
posted, and told apart from one at the same lines of the new side wherever comments are compared.
-/

namespace DiffReviewerTest.Side

/-- `A.lean` with old lines 10 to 13 made 10 to 12, `Old.lean` renamed and changed, `Gone.lean`
    deleted. -/
def diff : String :=
  "diff --git a/A.lean b/A.lean
--- a/A.lean
+++ b/A.lean
@@ -10,4 +10,3 @@
 lemma a
-lemma gone
-lemma old
+lemma new
 lemma z
diff --git a/Old.lean b/New.lean
similarity index 90%
rename from Old.lean
rename to New.lean
--- a/Old.lean
+++ b/New.lean
@@ -5,2 +5 @@
-x
 y
diff --git a/Gone.lean b/Gone.lean
deleted file mode 100644
--- a/Gone.lean
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
"

private def on (side : DiffReviewer.Side) (file : String) (a b : Nat) (body := "Why?") :
    InlineComment :=
  { file, range := { startLine := a, endLine := b }, side, body, suggestion := none }

private def reviewOf (cs : List InlineComment) : Review :=
  { decision := .comment, body := "", comments := cs }

private def accepts (r : Except String Unit) : Bool := r matches .ok ()

private def refusal (r : Except String Unit) : String :=
  match r with
  | .ok () => ""
  | .error e => e

private def has (s part : String) : Bool := (s.splitOn part).length > 1

/-- A comment without a side is the head's and is written back without one; `LEFT` is kept; another
    value is an error, as is a suggestion on the old side. -/
def sidesAreReadAndWritten : Test := do
  let json (side : String) := s!"\{\"file\": \"A.lean\", \"start_line\": 1, \"end_line\": 2, \
\"body\": \"x\"{side}}"
  let read (side : String) := Json.parse (json side) >>= InlineComment.ofJson
  let absent := read ""
  let left := read ", \"side\": \"LEFT\""
  let suggested := { on .left "A.lean" 1 2 with suggestion := some "x" }
  let submission (extra : String) := Agent.parseSubmission s!"\{\"headSha\": \"{headA}\", \
\"review\": \{\"decision\": \"comment\", \"body\": \"\", \"comments\": [{json extra}]}}"
  return checkEq (absent.toOption.map (·.side)) (some .right) "no side: the head's"
    ++ checkEq (absent.toOption.map (·.toJson)) (Json.parse (json "")).toOption
      "written back as it was"
    ++ checkEq ((read ", \"side\": null").toOption.map (·.side)) (some .right) "null: the head's"
    ++ checkEq ((read ", \"side\": \"RIGHT\"").toOption.map (·.side)) (some .right) "RIGHT"
    ++ checkEq (left.toOption.map (·.side)) (some .left) "LEFT"
    ++ checkEq (left.toOption.map (·.toJson)) (Json.parse (json ", \"side\": \"LEFT\"")).toOption
      "written back"
    ++ check (left.toOption.any (·.extra.isEmpty)) "a field of its own"
    ++ check (read ", \"side\": \"left\"").toOption.isNone "another value: an error"
    ++ check (read ", \"side\": 1").toOption.isNone "no string: an error"
    ++ check (has (refusal (reviewOf [suggested]).validate) "suggestion")
      "a suggestion on the old side is refused"
    ++ check (accepts (reviewOf [on .left "A.lean" 1 2]).validate) "a comment there is not"
    ++ checkEq ((submission ", \"side\": \"LEFT\"").toOption.bind fun j =>
        ((j.getObjVal? "review").toOption.bind fun r => (Review.ofJson r).toOption).map
          (·.comments.map (·.side))) (some [.left]) "the agent CLI sends it on"
    ++ check (submission ", \"side\": \"LEFT\", \"suggestion\": \"y\"").toOption.isNone
      "and refuses the suggestion before it asks"

/-- Lines on the old side must be shown there, in one hunk; a renamed file goes by its new name, a
    deleted one by the name it had. -/
def linesAreCheckedOnTheirSide : Test := do
  let ok (c : InlineComment) := Diff.check (reviewOf [c]) diff
  return check (accepts (ok (on .left "A.lean" 11 12))) "removed lines"
    ++ check (accepts (ok (on .left "A.lean" 10 13))) "with context: old line 13 is shown"
    ++ check (!accepts (ok (on .right "A.lean" 10 13))) "the new side has no line 13"
    ++ check (has (refusal (ok (on .left "A.lean" 13 14))) "old side; its hunks there are lines \
10-13") "past the hunk, and which there are"
    ++ check (accepts (ok (on .left "New.lean" 5 5))) "a renamed file, by its new name"
    ++ check (!accepts (ok (on .left "Old.lean" 5 5))) "and not by its old one"
    ++ check (accepts (ok (on .left "Gone.lean" 1 2))) "a deleted file"
    ++ check (has (refusal (ok (on .right "Gone.lean" 1 1))) "LEFT")
      "the new side of a deleted file: says to use the old"
    ++ check (!accepts (ok (on .left "B.lean" 1 1))) "a file the diff does not change"

/-- An incremental review's comment on the old side is one of the changes' when they remove the same
    lines, though their numbers there are another commit's. -/
def theChangesAreCheckedByText : Test := do
  let since := "diff --git a/A.lean b/A.lean
--- a/A.lean
+++ b/A.lean
@@ -110,3 +110,2 @@
 lemma a
-lemma gone
 lemma mid
"
  let ok (c : InlineComment) := Diff.checkSince (reviewOf [c]) diff since
  return check (accepts (ok (on .left "A.lean" 11 11))) "a line the changes remove"
    ++ check (!accepts (ok (on .left "A.lean" 12 12))) "one removed before"
    ++ check (!accepts (ok (on .left "A.lean" 11 12))) "a range partly removed before"
    ++ check (!accepts (ok (on .left "A.lean" 10 10))) "a line they only show"
    ++ check (!accepts (Diff.checkSince (reviewOf [on .left "A.lean" 11 11]) diff
        (since.replace "-lemma gone" " lemma gone"))) "nor one of the same text still there"
    ++ check (!accepts (ok (on .left "Gone.lean" 1 1))) "a file they leave alone"
    ++ check (!accepts (ok (on .left "A.lean" 111 111))) "the numbers are the whole diff's"
    ++ check (accepts (ok (on .right "A.lean" 110 111))) "the new side is as before"
    ++ check (!accepts (ok (on .right "A.lean" 11 11))) "and as strict"

/-- Each comment is posted with its side, a range with its `start_side` too. -/
def sidesArePosted : Test := do
  let r := reviewOf [on .left "A.lean" 11 12, on .left "Gone.lean" 1 1, on .right "A.lean" 10 11]
  let body := GitHub.reviewRequestBody r (some headA) (some .comment)
  let cs := ((body.getObjVal? "comments").toOption.bind (·.getArr?.toOption)).getD #[]
  let line (c : Json) : List String :=
    ["path", "start_line", "start_side", "line", "side"].map fun k =>
      ((c.getObjVal? k).toOption.map (·.compress)).getD "-"
  return checkEq (cs.toList.map line)
      [["\"A.lean\"", "11", "\"LEFT\"", "12", "\"LEFT\""],
       ["\"Gone.lean\"", "-", "-", "1", "\"LEFT\""],
       ["\"A.lean\"", "10", "\"RIGHT\"", "11", "\"RIGHT\""]] "as GitHub takes them"

/-- Two comments at the same line numbers of the two sides are at two places: neither one comment
    in a merge, nor a pair in a score. -/
def sidesAreTwoPlaces : Test := do
  let l := on .left "A.lean" 11 11 "The lemma is used downstream."
  let r := { l with side := .right }
  let human (id : Nat) (side : DiffReviewer.Side) : Score.HumanComment :=
    { id, path := "A.lean", startLine := 11, line := 11, body := "Used.", side }
  let score := Score.score (reviewOf [l, r]) "COMMENTED" [human 1 .right, human 2 .left]
  let sides := (score.toJson.getObjVal? "pairs").toOption.bind (·.getArr?.toOption) |>.map
    (·.toList.map fun p => ["agent", "human"].map fun k =>
      ((p.getObjVal? k).toOption.bind fun c => (c.getObjValAs? String "side").toOption))
  let old : Score.HumanComment := human 3 .right
  return check (Fanout.duplicate l l) "the same comment"
    ++ check (!Fanout.duplicate l r) "on the other side: another"
    ++ checkEq (Fanout.dedupe [l, r, l]).2 1 "a merge keeps both sides"
    ++ checkEq (score.pairs.map fun (a, h, _) => (a.side, h.side))
      [(.left, .left), (.right, .right)] "paired side by side"
    ++ checkEq sides (some [[some "LEFT", some "LEFT"], [none, none]]) "and the score says which"
    ++ check (!Checks.sameSuggestion { l with suggestion := some "x" }
        { r with suggestion := some "x" }) "a suggestion of one side is not the other's"
    ++ checkEq old.toJson.compress
      "{\"body\":\"Used.\",\"id\":3,\"line\":11,\"path\":\"A.lean\",\"start_line\":11}"
      "a person's comment on the new side is kept as before"
    ++ checkEq ((Score.HumanComment.ofJson (human 2 .left).toJson).toOption.map (·.side))
      (some .left) "one on the old side with it"

/-- An import keeps a comment on the old side with its side, and of a range from one side to the
    other the line it ends on. -/
def importsKeepBothSides : Test := do
  let review : GitHub.PostedReview := { id := 1, body := "", url := "", commitId := headA }
  let c (id : Nat) (side start : Option String) (line : Nat) (from_ : Option Nat) :
      GitHub.ReviewComment :=
    { id, reviewId := some 1, path := "A.lean", side, startSide := start, originalLine := some line
    , originalStartLine := from_, originalCommitId := headA }
  let part := Calibration.partOf review #[c 1 (some "LEFT") none 4 none,
    c 2 (some "LEFT") (some "LEFT") 9 (some 7), c 3 (some "RIGHT") (some "LEFT") 30 (some 12),
    c 4 none none 3 none]
  return checkEq (part.kept.toList.map fun h => (h.id, h.side, h.startLine, h.line))
      [(1, .left, 4, 4), (2, .left, 7, 9), (3, .right, 30, 30)] "kept, each on its side"
    ++ checkEq part.outdated 1 "a comment on the whole file is still dropped"

/-- A review with a comment on a removed line, from the agent to GitHub. -/
def aReviewOfRemovedLinesIsPosted : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  gh.diffText.set diff
  let orch ← FakeOrchestra.new
  let svc ← services gh orch (← IO.mkRef #[])
  let st ← State.new cfg svc
  let job ← newJob st
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let shown ← routeAgent st (agentReq .get "")
  let review (file : String) (line : Nat) (extra : String := "") : String :=
    s!"\{\"decision\": \"comment\", \"body\": \"\", \"comments\": [\{\"file\": \"{file}\", \
\"start_line\": {line}, \"end_line\": {line}, \"side\": \"LEFT\", \"body\": \"Used.\"{extra}}]}"
  let send (r : String) : IO Reply :=
    routeAgent st (agentReq .post "/review" (submission jobHead r))
  let outside ← send (review "A.lean" 40)
  let suggested ← send (review "A.lean" 11 ", \"suggestion\": \"x\"")
  let accepted ← send (review "Gone.lean" 2)
  let read ← route st (req .get s!"/api/v1/jobs/{id}")
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf read)))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let revs ← Platform.revisions id
  let held := revs.back?.bind fun r => (Review.ofJsonString r.reviewRaw).toOption
  let sent := (← gh.posted.get).toList.map fun (_, r, _, _) => r.comments.map (·.side)
  return checkStatus shown 200 "the agent's read"
    ++ check ((field shown "instructions").any (has · "\"side\": \"LEFT\""))
      "its instructions name the side"
    ++ checkStatus outside 400 "a line the diff does not show"
    ++ checkStatus suggested 400 "a suggestion on a removed line"
    ++ checkStatus accepted 200 "a comment on a deleted file"
    ++ checkStatus posted 200 "posted"
    ++ checkEq sent [[.left]] "with its side"
    ++ checkEq (held.map (·.comments.map (·.side))) (some [.left]) "and kept so in the history"

/-- A type change is a deletion and an addition of one path: each side's lines are found. -/
def aTypeChangeIsTwoEntries : Test := do
  let d := "diff --git a/run b/run
deleted file mode 100644
--- a/run
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
diff --git a/run b/run
new file mode 120000
--- /dev/null
+++ b/run
@@ -0,0 +1 @@
+target
"
  let ok (c : InlineComment) := accepts (Diff.check (reviewOf [c]) d)
  return check (ok (on .left "run" 2 2)) "the deleted entry's line"
    ++ check (ok (on .right "run" 1 1)) "the added entry's"
    ++ check (!ok (on .right "run" 2 2)) "not the other's"
    ++ checkEq (Diff.linesAt d "run" false 1 1).toOption (some ["target"]) "nor for a note"

/-- Without the whole diff, the old side's numbers cannot be checked: a review with a comment there
    is not posted, though the diff of the changes since can be had. -/
def leftNeedsTheWholeDiff : Test := withTempDb do
  let svc ← services none none (← IO.mkRef #[])
  let job : Job := { id := "j", owner := "acme", name := "widgets", prNumber := 7
                   , createdAt := "", updatedAt := "", headSha := some headA, baseSha := some base
                   , incrementalSince := some headB }
  Platform.cacheDiff "acme" "widgets" headB headA diff
  let left := reviewOf [on .left "A.lean" 11 11]
  let right := reviewOf [on .right "A.lean" 11 11]
  let strict ← Workers.checkDiffs svc job left (strict := true)
  let submitted ← Workers.checkDiffs svc job left
  let new ← Workers.checkDiffs svc job right (strict := true)
  let full ← Workers.checkDiffs svc { job with incrementalSince := none } left (strict := true)
  Platform.cacheDiff "acme" "widgets" base headA diff
  let both ← Workers.checkDiffs svc job left (strict := true)
  return check (has (refusal strict) "removed lines") "not posted, and why"
    ++ check (accepts submitted) "taken from the agent: posting checks again"
    ++ check (accepts new) "a comment on the new side needs only the changes"
    ++ check (!accepts full) "a full review's neither"
    ++ check (accepts both) "with both diffs, posted"

/-- Comments on removed lines are posted only when the pull request's base now has them where they
    were: retargeted, a pull request may not; its base branch moving on is no matter. -/
def aRetargetedPullIsNotCommentedWrongly : Test := withTempDb do
  let other := "eeeeeeee55555555eeeeeeee55555555eeeeeeee"
  let gh ← FakeGitHub.new #[pull7]
  -- What GitHub gives from each base; `none`, an error.
  let from_ ← IO.mkRef (fun (_ : String) => some diff)
  let asked ← IO.mkRef (#[] : Array String)
  let client : GitHub.Client := { gh.client with
    diff := fun _ _ b _ => do
      asked.modify (·.push b)
      return match (← from_.get) b with
        | some d => .ok d
        | none => .error (.indefinite "GitHub answered 502") }
  let svc ← Workers.Services.new (some client) none (fun _ => pure ())
  let st ← State.new cfg svc
  let shifted := diff.replace "@@ -10,4 +10,3 @@" "@@ -14,4 +10,3 @@"
  -- One post of a review with comment `c`, the pull request now on `base'`, its diff `d`.
  let post (c : InlineComment) (base' : String) (d : Option String) (direct := false) :
      IO (Except Workers.PostError Job × Nat × Array String × Option Job) := do
    asked.set #[]
    Platform.cacheDiff "acme" "widgets" other headA "stale"
    let _ ← Platform.pruneDiffs "9999-01-01T00:00:00Z"
    from_.set fun b => if b == base then some diff else d
    gh.pulls.set #[{ pull7 with baseSha := base' }]
    let before := (← gh.posted.get).size
    let id := (field (← newJob st) "id").getD ""
    let _ ← Platform.updateJob id fun j =>
      return { j.setReview (reviewOf [c]) with
        statusRaw := JobStatus.approved.toString, headSha := some headA, baseSha := some base }
    let r ← Workers.postJob svc id (direct := direct)
    let after ← Platform.findJob id
    let _ ← Platform.updateJob id fun j =>
      return { j with statusRaw := JobStatus.stale.toString }
    return (r, (← gh.posted.get).size - before, ← asked.get, after)
  let left := on .left "A.lean" 11 11
  let why (r : Except Workers.PostError Job) : String := match r with
    | .error (.conflict w) => w
    | .error (.github w _) => s!"github: {w}"
    | _ => ""
  let (_, same, sameAsked, _) ← post left base none
  let (_, moved, movedAsked, _) ← post left other (some diff)
  let (re, retargeted, _, _) ← post left other (some shifted)
  let (gone, goneN, _, _) ← post left other (some "")
  let (unread, unreadN, _, _) ← post left other none
  let (_, right, rightAsked, _) ← post (on .right "A.lean" 11 11) other (some shifted)
  let (di, direct, _, directJob) ← post left other (some shifted) (direct := true)
  return checkEq same 1 "on the job's base: posted"
    ++ checkEq sameAsked #[base] "with no more asked of GitHub"
    ++ checkEq moved 1 "the base branch moved on: posted"
    ++ checkEq movedAsked #[base, other] "once the diff from there was read"
    ++ checkEq retargeted 0 "the line is another there: not posted"
    ++ check (has (why re) "base has changed" && has (why re) "A.lean:11-11" &&
        has (why re) "delete the comment") "saying which, and what to do"
    ++ check (goneN == 0 && has (why gone) "base has changed") "no longer in the diff: not either"
    ++ check (unreadN == 0 && has (why unread) "502" && has (why unread) "try again")
      "nor when it cannot be told"
    ++ checkEq right 1 "comments on the new side are posted as before"
    ++ checkEq rightAsked #[base] "asking nothing more"
    ++ check (direct == 0 && has (why di) "base has changed") "a direct post neither"
    ++ check ((directJob.bind (·.error)).any (has · "base has changed")) "and its job says why"

def all : List (String × Test) :=
  [("sidesAreReadAndWritten", sidesAreReadAndWritten),
   ("linesAreCheckedOnTheirSide", linesAreCheckedOnTheirSide),
   ("theChangesAreCheckedByText", theChangesAreCheckedByText),
   ("aTypeChangeIsTwoEntries", aTypeChangeIsTwoEntries),
   ("leftNeedsTheWholeDiff", leftNeedsTheWholeDiff),
   ("aRetargetedPullIsNotCommentedWrongly", aRetargetedPullIsNotCommentedWrongly),
   ("sidesArePosted", sidesArePosted),
   ("sidesAreTwoPlaces", sidesAreTwoPlaces),
   ("importsKeepBothSides", importsKeepBothSides),
   ("aReviewOfRemovedLinesIsPosted", aReviewOfRemovedLinesIsPosted)]

end DiffReviewerTest.Side