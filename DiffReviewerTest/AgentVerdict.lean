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
    (startedBy runFor kind : Option String := none) (updated : Option String := none)
    (more : Job → Job := fun j => j) : IO Unit := Store.run do
  let job : Job :=
    { id, owner := "acme", name := "widgets", prNumber := pr, headSha := head
    , statusRaw := status, reviewRaw := now.map stored, startedBy, runFor, kindRaw := kind
    , createdAt := at_, updatedAt := updated.getD at_ }
  HasModel.save (more job).toRow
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
    let flag (k : String) : String := if j.getObjValD k == Json.bool true then s!", {k}" else ""
    let since := if j.getObjValD "incrementalSince" matches .null then "" else
      s!", since {s j "incrementalSince"} before {s (j.getObjValD "before") "decision"}"
    s!"{s j "state"} {s j "jobId"} {s j "decision"} / {s o "status"} {s o "decision"}{since}\
{flag "partial"}{flag "mayBeOutdated"}"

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
    ++ expect 11 "current r11 request_changes / draft -" "a run in a person's draft"
    ++ expect 12 "current r12 request_changes / approved comment" "which they approved"
    ++ expect 13 "current b13 comment / draft comment" "the newest that finished"
    ++ expect 14 "none" "a calibration review"
    ++ expect 15 "current a15 approve / draft approve, mayBeOutdated" "of a head not read yet"
    ++ expect 16 "none" "a review that does not read"
    ++ checkEq (line page) (line (reviews 2)) "the pull request's page says the same"

/-- What makes a verdict one of less than the whole latest version: a head the inbox may not know
    of yet, a read that failed or is due, an incremental re-review, a part of a fan-out that
    failed. And what is no verdict of a review of the pull request at all. -/
def aVerdictIsNoMoreThanItIs : Test := withTempDb do
  let st ← inboxOf 32
  let agent (d : String) := ("agent", stored d)
  let approve (n : Nat) (more : Job → Job := fun j => j) : IO Unit :=
    addJob n s!"a{n}" "draft" (now := "approve") (revisions := [agent "approve"]) (more := more)
  let change (n : Nat) (f : Inbox.Tracked → Inbox.Tracked) : IO Unit := do
    if let some t ← Inbox.find "acme" "widgets" n then Inbox.save (f t)
  -- A job of another head made since the read: the agent's under way, a person's; one that learnt
  -- its head since; and one whose head the inbox has read as an earlier commit, or is stale.
  for n in [1, 2, 3, 4, 5] do approve n
  addJob 1 "b1" "running" (some headB) tLater
  addJob 2 "b2" "draft" (some headB) tLater (startedBy := "person")
  addJob 3 "b3" "queued" (some headB) tBefore (updated := some tLater)
  addJob 4 "b4" "failed" (some headB) tLater
  change 4 fun t =>
    { t with events := t.events.push { kind := "commit", time := tBefore, commit := some headB } }
  addJob 5 "b5" "stale" (some headB) tLater
  -- A read that is due, and one that failed.
  approve 6; change 6 ({ · with dirty := true })
  approve 7; change 7 ({ · with error := some "502" })
  -- An incremental re-review, of a review posted as a comment by a `direct` repository; and of
  -- another incremental one that approved, of one that did not.
  let follows (id : String) (j : Job) : Job :=
    { j with previousJob := some id, incrementalSince := some headB }
  addJob 8 "p8" "posted" (some headB) tBefore (now := "request_changes")
    (revisions := [agent "request_changes", ("github", stored "comment")])
  approve 8 (follows "p8")
  addJob 9 "p9" "posted" (some headB) tBefore (now := "request_changes")
    (revisions := [agent "request_changes"])
  addJob 9 "q9" "posted" (some headB) tBefore (now := "approve") (revisions := [agent "approve"])
    (more := follows "p9")
  approve 9 (follows "q9")
  approve 10 (follows "gone")
  -- An agent run in a review a person rejected.
  addJob 11 "p11" "rejected" (at_ := tBefore) (now := "comment") (startedBy := "person")
  addJob 11 "r11" "merged" (runFor := "p11") (now := "approve") (revisions := [agent "approve"])
  -- A comment that is no object, one without a file, and one of a severity nobody knows.
  let odd (c : String) : String × String :=
    ("agent", s!"\{\"decision\": \"approve\", \"body\": \"\", \"comments\": [{c}]}")
  for (n, c) in [(12, "\"not json\""), (13, "{\"body\": \"x\"}"), (14, "{\"file\": \"A.lean\", \
\"start_line\": 1, \"end_line\": 1, \"body\": \"x\", \"severity\": \"dire\"}"),
      (23, "{\"file\": \"A.lean\", \"start_line\": 1, \"end_line\": 1, \"side\": \"UP\"}"),
      (24, "{\"file\": \"A.lean\", \"start_line\": 1, \"end_line\": 1, \"side\": \"LEFT\"}")] do
    addJob n s!"a{n}" "draft" (now := "approve") (revisions := [odd c])
  -- A second agent run whose decision is offered, and not taken yet.
  let offered := "{\"decision\": \"approve\", \"body\": \"\", \"comments\": [], \
\"agentSummary\": {}}"
  approve 15 fun j => { j with reviewRaw := some offered }
  addJob 15 "r15" "merged" (at_ := tAfter) (runFor := "a15") (now := "request_changes")
    (revisions := [agent "request_changes"])
  -- A fan-out one of whose sub-runs failed, in this round and in an earlier one.
  for (n, round) in [(16, 1), (17, 2)] do
    addJob n s!"a{n}" "draft" (now := "comment") (revisions := [agent "comment"])
      (more := ({ · with fanoutRound := some round }))
    let sub : Store.SubRunRow :=
      { id := s!"s{n}", job_id := s!"a{n}", owner := "acme", name := "widgets", round := 1
      , position := 1, key := "naming", category := some "naming", status := "failed"
      , queue_entry := none, attempts := 1, external_base := "x", review := none
      , error := some "no answer", created_at := tReview, updated_at := tReview }
    Store.run <| HasModel.save sub
  -- Jobs of other kinds, an eval review with a sample among them.
  for (n, kind) in [(18, "judge"), (19, "curation"), (20, "picker"), (21, "proposal")] do
    addJob n s!"a{n}" "draft" (now := "approve") (revisions := [agent "approve"]) (kind := kind)
  addJob 22 "a22" "draft" (now := "approve") (revisions := [agent "approve"])
    (kind := "calibration") (more := ({ · with sampleId := some "s", runId := some "e" }))
  let reviews ← reviewsIn st
  let expect (n : Nat) (want what : String) := checkEq (line (reviews n)) want s!"{n}: {what}"
  let whole (n : Nat) := s!"current a{n} approve / draft approve"
  let lost ← do
    Store.run do SQLite.exec (← read) "DROP TABLE review_revision"
    route st (req .get "/api/v1/inbox")
  let rows := ((bodyJson lost).getObjValD "items").getArr?.toOption.getD #[]
  return expect 1 "inProgress b1 - / - -" "a later head under way"
    ++ expect 2 "older a2 - / - -" "a later head only a person reviews"
    ++ expect 3 "inProgress b3 - / - -" "a job that learnt its head since the read"
    ++ expect 4 (whole 4) "a job of a commit the timeline has"
    ++ expect 5 (whole 5) "a stale job made since"
    ++ expect 6 (whole 6 ++ ", mayBeOutdated") "changed on GitHub since"
    ++ expect 7 (whole 7 ++ ", mayBeOutdated") "not read"
    ++ expect 8 s!"{whole 8}, since {headB} before request_changes" "whatever it was posted as"
    ++ expect 9 s!"{whole 9}, since {headB} before request_changes" "the strictest before"
    ++ expect 10 s!"{whole 10}, since {headB} before -" "not known"
    ++ expect 11 "none" "a run in a rejected review"
    ++ expect 12 "none" "a comment that is no object"
    ++ expect 13 "none" "a comment of no file" ++ expect 14 "none" "an unknown severity"
    ++ expect 23 "none" "of no side of the diff" ++ expect 24 (whole 24) "of the base's side"
    ++ expect 15 "current r15 request_changes / draft -" "nobody decided yet"
    ++ expect 16 "current a16 comment / draft comment, partial" "a part not reviewed"
    ++ expect 17 "current a17 comment / draft comment" "in an earlier round only"
    ++ (([18, 19, 20, 21, 22] : List Nat).toArray.flatMap fun n => expect n "none" "another kind")
    ++ checkStatus lost 200 "the inbox without the reviews"
    ++ checkEq rows.size 32 "with every row"
    ++ check (DiffReviewerTest.Runs.has ((field lost "note").getD "") "could not be read")
        "which says so"

/-- As many verdicts as the inbox may have are asked for in statements SQLite takes. -/
def manyVerdictsAreRead : Test := withTempDb do
  let _ ← inboxOf 0
  let n := 2300
  Store.run do SQLite.exec (← read) s!"INSERT INTO review_revision (job_id, version, author, \
review, created_at) WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM k WHERE i < {n}) \
SELECT 'j' || i, 2, 'agent', '{stored "approve"}', '{tReview}' FROM k"
  let .ok t := tracked (prNode 7) | return #["the pull request did not read"]
  let pulls := (List.range n).toArray.map fun i =>
    (t, #[({ id := s!"j{i + 1}", owner := "acme", name := "widgets", prNumber := 7
             headSha := some headA, statusRaw := "draft", createdAt := tBefore
             updatedAt := tBefore } : Job)])
  let reviews ← Inbox.agentReviews pulls
  return checkEq (reviews.filter fun j => (j.getObjValAs? String "decision").toOption ==
    some "approve").size n "every one"

/-- Of a fan-out with an editor, the verdict is the merged review's as the editor left it; until
    then the review is in progress. -/
def aFanoutsVerdictIsTheEditors : Test := withTempDb do
  let s ← DiffReviewerTest.Editor.setup
  let .ok t := tracked (prNode 7 (head := jobHead)) | return #["the pull request did not read"]
  let t := { t with dirty := false, syncedAt := some "2999-01-01T00:00:00Z" }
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
   ("aVerdictIsNoMoreThanItIs", aVerdictIsNoMoreThanItIs),
   ("manyVerdictsAreRead", manyVerdictsAreRead),
   ("aFanoutsVerdictIsTheEditors", aFanoutsVerdictIsTheEditors)]

end DiffReviewerTest.AgentVerdict