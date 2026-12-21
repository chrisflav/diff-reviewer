import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Inbox
import DiffReviewerTest.Editor
import DiffReviewerTest.Runs

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers (headA headB services)
open DiffReviewerTest.Inbox (me tracked prNode reviewNode tBefore tReview tAfter tLater)

/-!
# The agent's review in the inbox

Which of a pull request's jobs its row tells of, with the verdict the agent submitted and what
became of it since: rows written as the platform writes them, and a fan-out run through its editor.
-/

namespace DiffReviewerTest.AgentVerdict

/-- A review as it is stored. -/
def stored (decision : String) (severities : List String := []) : String :=
  (Json.mkObj [("decision", decision), ("body", "Words."), ("comments", Json.arr (severities.map
    fun (s : String) => Json.mkObj [("file", "A.lean"), ("start_line", (2 : Nat)),
      ("end_line", (2 : Nat)), ("body", "Why?"), ("severity", s)]).toArray)]).compress

/-- A job of pull request `pr` at `head`, made at `at_`, whose review now has decision `now`, with
    its revisions `(author, review)`. -/
def addJob (pr : Nat) (id status : String) (head : Option String := some headA)
    (at_ := tReview) (now : Option String := none) (revisions : List (String × String) := [])
    (startedBy runFor kind : Option String := none) : IO Unit := Store.run do
  let job : Job :=
    { id, owner := "acme", name := "widgets", prNumber := pr, headSha := head
    , statusRaw := status, reviewRaw := now.map stored, startedBy, runFor, kindRaw := kind
    , createdAt := at_, updatedAt := at_ }
  HasModel.save job.toRow
  for ((author, review), i) in revisions.zipIdx do
    HasModel.save ({ job_id := id, version := i + 2, author, review, created_at := at_ }
      : Store.RevisionRow)

/-- The inbox of a server the operator is known to, with pull requests 1 to `n` of head `headA`,
    last read at `tAfter`. -/
def inboxOf (n : Nat) : IO State := do
  let svc0 : Workers.Services ← services none none (← IO.mkRef #[])
  let svc : Workers.Services := { svc0 with limits := { svc0.limits with githubLogin := some me } }
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  for i in [1:n + 1] do
    if let .ok t := tracked (prNode i (timeline := [reviewNode 1 tReview me])) i then
      Inbox.save { t with involvement := ["reviewed"], dirty := false, syncedAt := some tAfter }
  return st

/-- The agent's review of each pull request of the inbox, by its number. -/
def reviewsIn (st : State) : IO (Nat → Json) := do
  let r ← route st (req .get "/api/v1/inbox")
  let items := ((bodyJson r).getObjValD "items").getArr?.toOption.getD #[]
  return fun n => ((items.find? fun i => (i.getObjValAs? Nat "number").toOption == some n).map
    (·.getObjValD "agentReview")).getD "no such row"

/-- The state, job, decision and what became of it, in a line. -/
def line (j : Json) : String :=
  let s (j : Json) (k : String) : String := (j.getObjValAs? String k).toOption.getD "-"
  if j matches .null then "none" else
    let o := j.getObjValD "outcome"
    s!"{s j "state"} {s j "jobId"} {s j "decision"} / {s o "status"} {s o "decision"}"

/-- Every way the jobs of a pull request may stand. -/
def theRowSaysWhatTheAgentSaid : Test := withTempDb do
  let st ← inboxOf 16
  let agent (d : String) (ss : List String := []) := ("agent", stored d ss)
  let person (d : String) := ("person", stored d)
  -- A draft as the agent left it.
  addJob 1 "a1" "draft" (now := "approve") (revisions := [agent "approve" ["nit", "major", "nit"]])
  -- Posted as something else.
  addJob 2 "a2" "posted" (now := "request_changes")
    (revisions := [agent "request_changes", ("github", stored "comment")])
  -- A person changed the draft.
  addJob 3 "a3" "draft" (now := "comment") (revisions := [agent "approve", person "comment"])
  -- Of an older commit: posted, or made stale by the push; and one that failed there.
  addJob 4 "a4" "posted" (some headB) (now := "approve") (revisions := [agent "approve"])
  addJob 5 "a5" "stale" (some headB) (now := "approve") (revisions := [agent "approve"])
  addJob 6 "a6" "failed" (some headB)
  -- Under way, beside an older one; and not queued yet, its head not read.
  addJob 7 "a7" "posted" (some headB) tBefore (now := "approve") (revisions := [agent "approve"])
  addJob 7 "b7" "running"
  addJob 8 "a8" "pending" none
  -- No verdict of the head: stale, failed, rejected.
  addJob 9 "a9" "stale" (now := "approve") (revisions := [agent "approve"])
  addJob 9 "b9" "failed"
  addJob 9 "c9" "rejected" (now := "approve") (revisions := [agent "approve"])
  -- A person's review alone; with an agent run, still a draft; and approved as something else.
  addJob 10 "p10" "draft" (now := "approve") (revisions := [person "approve"])
    (startedBy := "person")
  for (n, status) in [(11, "draft"), (12, "approved")] do
    addJob n s!"p{n}" status (at_ := tBefore) (now := "comment") (startedBy := "person")
      (revisions := [("merge", stored "comment"), person "comment"])
    addJob n s!"r{n}" "merged" (runFor := s!"p{n}") (now := "request_changes")
      (revisions := [agent "request_changes"])
  -- The newest finished one, whatever is under way after it.
  addJob 13 "a13" "posted" (at_ := tBefore) (now := "approve") (revisions := [agent "approve"])
  addJob 13 "b13" "draft" (now := "comment") (revisions := [agent "comment"])
  addJob 13 "c13" "queued" (at_ := tAfter)
  -- A calibration review is none of the pull request's.
  addJob 14 "a14" "draft" (now := "approve") (revisions := [agent "approve"])
    (kind := "calibration")
  -- Of a commit the inbox has not read of yet.
  addJob 15 "a15" "draft" (some headB) tLater (now := "approve") (revisions := [agent "approve"])
  -- A review that does not read.
  addJob 16 "a16" "draft" (now := "approve") (revisions := [("agent", "{not json")])
  let reviews ← reviewsIn st
  let one := reviews 1
  let page := (bodyJson (← route st (req .get "/api/v1/pulls/acme/widgets/2"))).getObjValD
    "agentReview"
  let expect (n : Nat) (want what : String) := checkEq (line (reviews n)) want s!"{n}: {what}"
  return expect 1 "current a1 approve / draft approve" "as the agent left it"
    ++ checkEq (one.getObjValD "comments").compress "3" "its comments"
    ++ checkEq (one.getObjValD "severities").compress
      "{\"blocker\":0,\"major\":1,\"minor\":0,\"nit\":2}" "by severity"
    ++ check (!DiffReviewerTest.Runs.has one.compress "Words.") "and nothing of what it says"
    ++ expect 2 "current a2 request_changes / posted comment" "posted as another"
    ++ expect 3 "current a3 approve / draft comment" "changed by a person"
    ++ expect 4 "older a4 - / - -" "an older commit's, without its verdict"
    ++ expect 5 "older a5 - / - -" "made stale by the push"
    ++ expect 6 "none" "a failed review is none"
    ++ expect 7 "inProgress b7 - / - -" "under way before an older one"
    ++ expect 8 "inProgress a8 - / - -" "not queued yet"
    ++ expect 9 "none" "stale, failed and rejected ones of the head"
    ++ expect 10 "none" "a person's alone"
    ++ expect 11 "current r11 request_changes / - -" "a run in a person's draft"
    ++ expect 12 "current r12 request_changes / approved comment" "which they approved"
    ++ expect 13 "current b13 comment / draft comment" "the newest that finished"
    ++ expect 14 "none" "a calibration review"
    ++ expect 15 "none" "a head the inbox does not know"
    ++ expect 16 "current a16 - / draft approve" "a review that does not read"
    ++ checkEq (line page) (line (reviews 2)) "the pull request's page says the same"

/-- Of a fan-out with an editor, the verdict is the merged review's as the editor left it; until
    then the review is in progress. -/
def aFanoutsVerdictIsTheEditors : Test := withTempDb do
  let s ← DiffReviewerTest.Editor.setup
  let .ok t := tracked (prNode 7 (head := jobHead)) | return #["the pull request did not read"]
  let t := { t with syncedAt := some "2999-01-01T00:00:00Z" }
  let review : IO Json := do
    let jobs ← Platform.jobsOfPull "acme" "widgets" 7
    return (← Inbox.agentReviews #[(t, jobs)])[0]?.getD .null
  let _ ← s.review "default" [] "approve"
  let _ ← s.review "correctness"
    [DiffReviewerTest.Fanout.commentJson 4 5 "The bound." "correctness" "major"] "request_changes"
  let _ ← s.review "naming" [DiffReviewerTest.Fanout.commentJson 12 12 "Rename." "naming" "nit"]
  let before ← review
  Workers.tick s.svc
  let shown ← s.show
  let comments := ((shown.getObjValD "merged").getObjValD "comments").getArr?.toOption.getD #[]
  let entries := comments.toList.map fun c =>
    let id := (c.getObjValAs? String "id").toOption.getD ""
    if (c.getObjValAs? String "severity").toOption == some "major" then
      DiffReviewerTest.Editor.entry id "drop" ", \"reason\": \"It holds.\""
    else DiffReviewerTest.Editor.entry id "keep"
  let done ← s.submit (DiffReviewerTest.Editor.editBody entries "comment")
  let after ← review
  return checkEq (line before) s!"inProgress {s.id} - / - -" "while the editor is awaited"
    ++ checkStatus done 200 "the edit"
    ++ checkEq (line after) s!"current {s.id} comment / draft comment" "the editor's decision"
    ++ checkEq (after.getObjValD "comments").compress "1" "of the comments it kept"

def all : List (String × Test) :=
  [("theRowSaysWhatTheAgentSaid", theRowSaysWhatTheAgentSaid),
   ("aFanoutsVerdictIsTheEditors", aFanoutsVerdictIsTheEditors)]

end DiffReviewerTest.AgentVerdict