import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Inbox
import DiffReviewerTest.Editor
import DiffReviewerTest.Runs
import DiffReviewerTest.NoteReplies

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers (headA headB services submission)
open DiffReviewerTest.Inbox (me tracked prNode reviewNode labelNode commentNode tBefore tReview
  tAfter tLater)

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
    (startedBy runFor kind : Option String := none) (updated drafted : Option String := none)
    (more : Job → Job := fun j => j) : IO Unit := Store.run do
  let job : Job :=
    { id, owner := "acme", name := "widgets", prNumber := pr, headSha := head
    , statusRaw := status, reviewRaw := now.map stored, startedBy, runFor, kindRaw := kind
    , createdAt := at_, updatedAt := updated.getD at_ }
  HasModel.save (more job).toRow
  for ((author, review), i) in revisions.zipIdx do
    HasModel.save ({ job_id := id, version := i + 2, author, review
                     created_at := drafted.getD at_ }
      : Store.RevisionRow)

/-- The inbox of a server the operator is known to, with pull requests 1 to `n` of head `headA`,
    last read at `tAfter`. -/
def inboxOf (n : Nat) : IO State := do
  let svc0 : Workers.Services ← services none none (← IO.mkRef #[])
  let svc : Workers.Services := { svc0 with limits := { svc0.limits with githubLogin := some me } }
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  Inbox.saveSync { owner := "acme", name := "widgets", searchedAt := some (← nowIso) }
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
    let others := String.join <| ((j.getObjValD "others").getArr?.toOption.getD #[]).toList.map
      fun d => s!", another {(d.getStr?.toOption).getD "-"}"
    let flags := String.join <| ["newestRejected", "partial", "mayBeOutdated", "anotherUnderWay",
      "approves"].map flag
    s!"{s j "state"} {s j "jobId"} {s j "decision"} / {s o "status"} {s o "decision"}{since}\
{others}{flags}"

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
  return expect 1 "current a1 approve / draft approve, approves" "as the agent left it"
    ++ checkEq (one.getObjValD "comments").compress "3" "its comments"
    ++ checkEq (one.getObjValD "severities").compress
      "{\"blocker\":0,\"major\":1,\"minor\":0,\"nit\":2}" "by severity"
    ++ check (!DiffReviewerTest.Runs.has one.compress "Words.") "and nothing of what it says"
    ++ expect 2 "current a2 request_changes / posted comment" "posted as another"
    ++ expect 3 "current a3 approve / draft comment, approves" "changed by a person"
    ++ expect 4 "older a4 - / - -" "an older commit's, without its verdict"
    ++ expect 5 "older a5 - / - -" "made stale by the push"
    ++ expect 6 "none" "a failed review is none"
    ++ expect 7 "inProgress b7 - / - -" "under way before an older one"
    ++ expect 8 "inProgress a8 - / - -" "not queued yet"
    ++ expect 9 "none" "stale, failed and rejected ones of the head"
    ++ expect 10 "none" "a person's alone"
    ++ expect 11 "current r11 request_changes / draft -" "a run in a person's draft"
    ++ expect 12 "current r12 request_changes / approved comment" "which they approved"
    ++ expect 13 "current b13 comment / draft comment, another approve, anotherUnderWay"
        "the strictest that finished"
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
  let plain (n : Nat) := whole n ++ ", approves"
  let lost ← do
    Store.run do SQLite.exec (← read) "DROP TABLE review_revision"
    route st (req .get "/api/v1/inbox")
  let rows := ((bodyJson lost).getObjValD "items").getArr?.toOption.getD #[]
  return expect 1 "inProgress b1 - / - -" "a later head under way"
    ++ expect 2 "older a2 - / - -" "a later head only a person reviews"
    ++ expect 3 "inProgress b3 - / - -" "a job that learnt its head since the read"
    ++ expect 4 (whole 4 ++ ", mayBeOutdated") "a job of a commit the timeline has"
    ++ expect 5 (whole 5 ++ ", mayBeOutdated") "a stale job made since"
    ++ expect 6 (whole 6 ++ ", mayBeOutdated") "changed on GitHub since"
    ++ expect 7 (whole 7 ++ ", mayBeOutdated") "not read"
    ++ expect 8 s!"{whole 8}, since {headB} before request_changes" "whatever it was posted as"
    ++ expect 9 s!"{whole 9}, since {headB} before request_changes" "the strictest before"
    ++ expect 10 s!"{whole 10}, since {headB} before -" "not known"
    ++ expect 11 "none" "a run in a rejected review"
    ++ expect 12 "none" "a comment that is no object"
    ++ expect 13 "none" "a comment of no file" ++ expect 14 "none" "an unknown severity"
    ++ expect 23 "none" "of no side of the diff" ++ expect 24 (plain 24) "of the base's side"
    ++ expect 15 "current r15 request_changes / draft -, another approve" "nobody decided yet"
    ++ expect 16 "current a16 comment / draft comment, partial" "a part not reviewed"
    ++ expect 17 "current a17 comment / draft comment" "in an earlier round only"
    ++ (([18, 19, 20, 21, 22] : List Nat).toArray.flatMap fun n => expect n "none" "another kind")
    ++ checkStatus lost 200 "the inbox without the reviews"
    ++ checkEq rows.size 32 "with every row"
    ++ check (DiffReviewerTest.Runs.has ((field lost "note").getD "") "could not be read")
        "which says so"

/-- One way after another to be told of a plain approval that is none, by each line of the rule at
    `Inbox.pick`. Every pull request has a review that approves; the first has nothing else. -/
def aPlainApprovalNeedsAllOfIt : Test := withTempDb do
  let st ← inboxOf 21
  let agent (d : String) := ("agent", stored d)
  for n in [1:22] do
    addJob n s!"a{n}" "draft" (now := "approve") (revisions := [agent "approve"])
  let change (n : Nat) (f : Inbox.Tracked → Inbox.Tracked) : IO Unit := do
    if let some t ← Inbox.find "acme" "widgets" n then Inbox.save (f t)
  let knows (n : Nat) : IO Unit := change n fun t =>
    { t with events := t.events.push { kind := "commit", time := tBefore, commit := some headB } }
  -- 1. Another review of the head: older, with a blocker; a run whose draft was posted first; made
  -- before and finished after; one that does not read; of a job gone stale, or failed since.
  addJob 2 "b2" "draft" (at_ := tBefore) (now := "request_changes")
    (revisions := [("agent", stored "request_changes" ["blocker"])])
  addJob 3 "p3" "posted" (at_ := tBefore) (now := "comment") (startedBy := "person")
  addJob 3 "r3" "stale" (at_ := tBefore) (runFor := "p3") (revisions := [agent "request_changes"])
  addJob 4 "b4" "posted" (at_ := tBefore) (drafted := tLater) (now := "comment")
    (revisions := [agent "comment"])
  addJob 5 "b5" "draft" (at_ := tBefore) (now := "approve") (revisions := [("agent", "{no")])
  addJob 6 "b6" "stale" (at_ := tBefore) (revisions := [agent "request_changes"])
  addJob 7 "b7" "failed" (at_ := tBefore) (revisions := [agent "comment"])
  -- What the operator rejected: finished last, itself or as a run in their review; and before.
  addJob 8 "b8" "rejected" (at_ := tBefore) (drafted := tLater)
    (revisions := [agent "request_changes"])
  addJob 9 "p9" "rejected" (at_ := tBefore) (startedBy := "person")
  addJob 9 "r9" "merged" (at_ := tAfter) (runFor := "p9") (revisions := [agent "approve"])
  addJob 10 "b10" "rejected" (at_ := tBefore) (revisions := [agent "request_changes"])
  -- 2. A job of another commit: stale, and written since the read; made since, of a commit pushed
  -- back; finished, having learnt its head since. An agent run of an old draft says nothing.
  addJob 11 "b11" "stale" (some headB) tBefore (updated := some tLater)
  knows 12
  addJob 12 "b12" "pending" (some headB) tLater
  addJob 13 "b13" "draft" (some headB) tBefore (updated := some tLater) (now := "comment")
    (revisions := [agent "comment"])
  knows 14
  addJob 14 "p14" "draft" (some headB) tBefore (startedBy := "person")
  addJob 14 "r14" "running" (some headB) tLater (runFor := "p14")
  addJob 15 "p15" "draft" (some headB) tBefore (startedBy := "person")
  addJob 15 "r15" "failed" (some headB) tLater (runFor := "p15")
  -- 3. No search looks for it any more. The other lines of 3, and 4, are in
  -- `aVerdictIsNoMoreThanItIs`; the sync's are below.
  change 16 ({ · with involvement := [] })
  change 17 ({ · with syncedAt := none })
  -- 5. Another agent review of the head under way: a second job, one that has no head yet, and an
  -- agent run on the head's review.
  addJob 18 "b18" "queued" (at_ := tBefore)
  addJob 19 "b19" "pending" none (at_ := tBefore)
  addJob 20 "r20" "running" (at_ := tBefore) (runFor := "a20")
  -- 2 again: a job of an old commit the inbox has read, retired since, says nothing of the head.
  knows 21
  addJob 21 "b21" "stale" (some headB) tBefore (updated := some tLater)
  let reviews ← reviewsIn st
  let sync (f : Inbox.SyncState → Inbox.SyncState) : IO Json := do
    Inbox.saveSync (f { owner := "acme", name := "widgets", searchedAt := some (← nowIso) })
    return (← reviewsIn st) 1
  let refused ← sync ({ · with error := some "GitHub's rate limit", resetAt := some tLater })
  let stopped ← sync ({ · with searchedAt := some tLater })
  let never ← sync ({ · with searchedAt := none })
  let again ← sync id
  let expect (n : Nat) (want what : String) := checkEq (line (reviews n)) want s!"{n}: {what}"
  let whole (n : Nat) := s!"current a{n} approve / draft approve"
  let old := ", mayBeOutdated"
  return expect 1 (whole 1 ++ ", approves") "nothing in doubt"
    ++ expect 2 "current b2 request_changes / draft request_changes, another approve" "a blocker"
    ++ expect 3 "current r3 request_changes / posted comment, another approve" "a stale run"
    ++ expect 4 "current b4 comment / posted comment, another approve" "finished later"
    ++ expect 5 (whole 5 ++ ", another -") "one that does not read"
    ++ expect 6 "current b6 request_changes / stale -, another approve" "a stale job's"
    ++ expect 7 "current b7 comment / failed -, another approve" "a failed job's"
    ++ expect 8 (whole 8 ++ ", newestRejected") "the last one rejected"
    ++ expect 9 (whole 9 ++ ", newestRejected") "the last one a run in a rejected review"
    ++ expect 10 (whole 10 ++ ", approves") "an earlier one rejected"
    ++ expect 11 (whole 11 ++ old) "a stale job written since"
    ++ expect 12 (whole 12 ++ old) "a commit pushed back"
    ++ expect 13 (whole 13 ++ old) "a finished job that learnt its head since"
    ++ expect 14 (whole 14 ++ ", approves") "a run of an old draft"
    ++ expect 15 "older a15 - / - -" "a run of a commit not known, newer"
    ++ expect 16 (whole 16 ++ old) "no search looks for it"
    ++ expect 17 (whole 17 ++ old) "never read"
    ++ expect 18 (whole 18 ++ ", anotherUnderWay") "a second job under way"
    ++ expect 19 (whole 19 ++ ", anotherUnderWay") "one that has no head yet"
    ++ expect 20 (whole 20 ++ ", anotherUnderWay") "an agent run on the head's review"
    ++ expect 21 (whole 21 ++ ", approves") "an old job retired since"
    ++ checkEq (line refused) (whole 1 ++ old) "the sync is refused"
    ++ checkEq (line stopped) (whole 1 ++ old) "the sync has stopped"
    ++ checkEq (line never) (whole 1 ++ old) "the sync has not begun"
    ++ checkEq (line again) (whole 1 ++ ", approves") "the sync works"

/-- A pull request and its jobs at random, few values of each field, so that they often meet. -/
structure Case where
  pull     : Inbox.Tracked
  followed : Bool
  jobs     : Array Job
  drafts   : List (String × Inbox.Draft)
  parts    : List String
  /-- Of one discovery found, whether it was read or seen unmoved lately. -/
  fresh    : Bool := true

/-- The later of two instants. -/
def later (a b : String) : String := if a < b then b else a

/-- The rule at `Inbox.pick`, said again on its own: whether `c`'s row is a plain approval. -/
def Case.shouldApprove (c : Case) : Bool := Id.run do
  let t := c.pull
  let read := t.syncedAt.getD ""
  -- What became of the review `j`'s went into.
  let final (j : Job) : String := match j.runFor with
    | none => j.statusRaw
    | some id => ((c.jobs.find? (·.id == id)).map (·.statusRaw)).getD "gone"
  let mut lastKept := ""
  let mut lastRefused := ""
  let mut firstKept : Option String := none
  let mut sound := false
  for j in c.jobs do
    if j.kindRaw.any (· != "review") then continue
    -- 2, of every review job: one of a commit read in the timeline says something only if it was
    -- made since and is no agent run, one of another if it was made or written since.
    if j.headSha.isSome && j.headSha != t.headSha then
      let moved := if t.events.toList.any (·.commit == j.headSha)
        then j.runFor.isNone && read ≤ j.createdAt
        else read ≤ j.createdAt || read ≤ j.updatedAt
      if moved then return false
    if j.startedBy == some "person" && j.runFor.isNone then continue
    -- 5, of the agent reviews under way.
    if ["pending", "queued", "running"].contains j.statusRaw then
      if j.headSha.isNone || j.headSha == t.headSha then return false
      continue
    -- 1 and 4, of the finished agent reviews of the head.
    if j.headSha != t.headSha then continue
    let some d := c.drafts.lookup j.id | continue
    if j.statusRaw == "rejected" || final j == "rejected" then
      lastRefused := later lastRefused d.time
      continue
    lastKept := later lastKept d.time
    firstKept := some ((firstKept.map fun f => if j.createdAt < f then j.createdAt else f).getD
      j.createdAt)
    unless d.verdict.any (·.decision == .approve) do return false
    let stands := ["draft", "approved", "posted", "merged"].contains j.statusRaw ||
      (j.statusRaw == "stale" && j.runFor.isSome)
    if stands && !["stale", "failed"].contains (final j) && j.incrementalSince.isNone &&
        !c.parts.contains j.id then sound := true
  -- 3.
  -- Followed: by a search of the operator's, or as a pull request discovery found for them, whose
  -- newest job a rule made was not dismissed.
  let ruled := c.jobs.filter fun j =>
    j.ruleId.isSome && j.runFor.isNone && j.kindRaw.all (· == "review")
  let newest := ruled.foldl (init := (none : Option Job)) fun b j =>
    match b with
    | some b =>
      if b.createdAt < j.createdAt || (b.createdAt == j.createdAt && b.id < j.id) then some j
      else some b
    | none => some j
  let found := newest.any fun j => !["rejected", "stale"].contains j.statusRaw
  let good := c.followed && t.syncedAt.isSome && !t.dirty && t.error.isNone &&
    (!t.involvement.isEmpty || (found && c.fresh))
  -- 6. News from the start of the first review kept on: labels and the state, by anyone; reviews
  -- by anyone but the operator; comments by people, which bots with names like theirs are too.
  let bots := ["mathlib-bors", "github-actions", "dependabot[bot]"]
  let news := t.events.any fun e => firstKept.any (· ≤ e.time) &&
    (["labeled", "unlabeled", "merged", "closed", "reopened", "convertToDraft",
      "readyForReview"].contains e.kind ||
     (e.kind == "review" && e.actor != me) ||
     (e.kind == "comment" && e.actor != me && !bots.contains e.actor))
  return sound && lastRefused < lastKept && good && !news

/-- Pull request `number` and its jobs at random, few values of each field, so that they often
    meet: heads of commits the timeline has and has not, one never read, agent runs, incremental
    chains, drafts that do not read. -/
def Case.random (below : Nat → IO Nat) (number : Nat) : IO Case := do
  let pick {α : Type} [Inhabited α] (xs : Array α) : IO α := return xs[← below xs.size]!
  let once (n : Nat) : IO Bool := return (← below n) == 0
  let times := #[tBefore, tReview, tAfter, tLater]
  let headC := "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"
  let mut jobs : Array Job := #[]
  let mut drafts := []
  let mut parts := []
  for k in [0:(← below 5) + 1] do
    let made ← pick times
    let updated ← pick times
    let earlier := jobs.map (·.id)
    let runFor ← if k > 0 && (← once 3) then some <$> pick earlier else pure none
    let previous ← if k > 0 && (← once 6) then some <$> pick earlier else pure none
    let status ← pick #["draft", "draft", "approved", "posted", "posted", "merged", "merged",
      "stale", "rejected", "failed", "pending", "queued", "running"]
    let head ← pick #[some headA, some headA, some headA, some headA, some headA, some headA,
      some headB, some headC, none]
    let job : Job :=
      { id := s!"p{number}j{k}", owner := "acme", name := "widgets", prNumber := number
      , headSha := head, statusRaw := status, createdAt := made, updatedAt := later made updated
      , runFor, startedBy := if ← once 5 then some "person" else none
      , kindRaw := if ← once 12 then some "calibration" else none
      , ruleId := if ← once 3 then some "r" else none
      , previousJob := previous, incrementalSince := previous.map fun _ => headB }
    jobs := jobs.push job
    unless ← once 6 do
      let decision ← pick #[some Decision.approve, some .approve, some .approve, some .approve,
        some .approve, some .approve, some .comment, some .requestChanges, none]
      let draft : Inbox.Draft :=
        { version := 2, time := ← pick times, verdict := decision.map ({ decision := · }) }
      drafts := (job.id, draft) :: drafts
    if ← once 12 then parts := job.id :: parts
  let mut events : Array Inbox.Event := if ← once 2 then #[{ kind := "commit", time := tBefore
                                                             commit := some headB }] else #[]
  -- What happened since: labels, comments and reviews by people, the operator and bots.
  for _ in [0:← below 3] do
    let kind ← pick #["labeled", "unlabeled", "comment", "comment", "review", "mention", "closed",
      "assigned", "commit"]
    let actor ← pick #["alice", "talbot", "robot", "snirbroshi", me, "mathlib-bors",
      "github-actions", "dependabot[bot]"]
    events := events.push { kind, actor, time := ← pick times, label := some "awaiting-author" }
  let read := !(← once 15)
  let pull : Inbox.Tracked :=
    { owner := "acme", name := "widgets", number, title := "", author := "alice"
    , headSha := if read then some headA else none, syncedAt := if read then some tAfter else none
    , events, dirty := ← once 15, error := if ← once 15 then some "502" else none
    , involvement := if ← once 15 then [] else ["reviewed"] }
  -- Newest first or not: the rule must not depend on it.
  let ordered := if ← once 2 then jobs.reverse else jobs
  return { pull, followed := !(← once 15), jobs := ordered, drafts, parts, fresh := !(← once 6) }

/-- What `c` looks like when it goes wrong. -/
def Case.describe (c : Case) : String :=
  s!"{c.pull.number} {c.pull.headSha.isSome} {c.pull.events.size}: {c.jobs.toList.map fun j =>
    (j.id, j.statusRaw, j.headSha.map (·.take 1), j.runFor, j.createdAt.take 10,
     j.updatedAt.take 10, (c.drafts.lookup j.id).map fun d => (d.time.take 10,
       d.verdict.map (·.decision.toJson.compress)))}"

/-- Of many pull requests at random, a row approves exactly when the rule said on its own does: no
    plain approval in doubt, and none withheld without one. -/
def noApprovalInDoubt : Test := do
  let gen ← IO.mkRef (mkStdGen 20261221)
  let below (n : Nat) : IO Nat := gen.modifyGet fun g => randNat g 0 (n - 1)
  let mut approving := 0
  let mut doubted := 0
  let mut wrong : Array String := #[]
  for i in [0:30000] do
    let c ← Case.random below (i + 1)
    let shown := Inbox.pick c.pull c.followed c.jobs (c.drafts.lookup ·) (c.parts.contains ·) me
      c.fresh
    let approves := match shown with
      | some (.current s) => s.approves
      | _ => false
    if approves then approving := approving + 1
    if let some (.current s) := shown then
      if s.verdict.decision == .approve && !approves then doubted := doubted + 1
    if approves != c.shouldApprove && wrong.size < 3 then
      wrong := wrong.push s!"approves {approves}, but should {c.shouldApprove}: {c.describe}"
  return wrong ++ check (approving > 500) s!"only {approving} approve: the test says little"
    ++ check (doubted > 500) s!"only {doubted} are in doubt: the test says little"

/-- The same through the store, several pull requests at once, as the inbox asks: their jobs and
    drafts written as the platform writes them, the reviews read by SQLite. -/
def noApprovalInDoubtStored : Test := withTempDb do
  let _ ← inboxOf 0
  let gen ← IO.mkRef (mkStdGen 1221)
  let below (n : Nat) : IO Nat := gen.modifyGet fun g => randNat g 0 (n - 1)
  let mut approving := 0
  let mut wrong : Array String := #[]
  for round in [0:300] do
    let mut cases : Array Case := #[]
    for p in [0:(← below 6) + 1] do
      -- Fan-outs are left to the other test: the store keeps their sub-runs apart.
      let c ← Case.random below (round * 10 + p + 1)
      let c := { c with parts := [] }
      Store.run do
        for j in c.jobs do
          let drafted := c.drafts.lookup j.id
          let review := drafted.map fun d => match d.verdict with
            | some v => stored (v.decision.toJson.getStr?.toOption.getD "")
            | none => "{no"
          HasModel.save { j with reviewRaw := review }.toRow
          if let (some d, some text) := (drafted, review) then
            HasModel.save ({ job_id := j.id, version := 2, author := "agent", review := text
                           , created_at := d.time } : Store.RevisionRow)
      cases := cases.push c
    let rows ← Inbox.agentReviews <| ← cases.mapM fun c => do
      return { pull := c.pull, followed := c.followed, me, foundFresh := c.fresh
               jobs := ← Platform.jobsOfPull "acme" "widgets" c.pull.number : Inbox.Asked }
    for (c, row) in cases.zip rows do
      let approves := row.getObjValD "approves" == Json.bool true
      if approves then approving := approving + 1
      if approves != c.shouldApprove && wrong.size < 3 then
        wrong := wrong.push s!"approves {approves}, but should {c.shouldApprove}: {c.describe}"
  return wrong ++ check (approving > 30) s!"only {approving} approve: the test says little"

/-- The agent's review of a `direct` repository, posted by the platform as a comment whatever it
    decided: the verdict is the agent's, the outcome what GitHub holds. -/
def aDirectRepositoryPosts : Test := withTempDb do
  let (svc, st, _, gh) ← DiffReviewerTest.Runs.setUp "{\"mode\": \"direct\"}"
  let (id, _) ← DiffReviewerTest.NoteReplies.agentsJob svc st
  let done ← route st (DiffReviewerTest.Runs.asRun id .post "/review" (submission headA
    (DiffReviewerTest.Runs.review "request_changes" "No."
      [DiffReviewerTest.Runs.comment 4 "Hm."])))
  let .ok t := tracked (prNode 7) | return #["the pull request did not read"]
  let pull := { t with
    dirty := false, involvement := ["reviewed"], syncedAt := some "2999-01-01T00:00:00Z" }
  let jobs ← Platform.jobsOfPull "acme" "widgets" 7
  let review := (← Inbox.agentReviews #[{ pull, jobs, followed := true }])[0]?.getD .null
  return checkStatus done 200 "the review" ++ checkEq (← gh.posted.get).size 1 "posted"
    ++ checkEq (line review) s!"current {id} request_changes / posted comment" "as a comment"

/-- Pull requests discovery found for the operator, who is in nothing of them: shown as found,
    with the rule, a picker's reason and the size, filtered by rule; not those the operator is in,
    which their tabs show, nor those dismissed, moved on, closed or reviewed by hand. -/
def foundForYou : Test := withTempDb do
  let st ← inboxOf 0
  let made ← route st (req .post "/api/v1/repos/acme/widgets/rules"
    "{\"name\": \"quick approvals\", \"query\": \"label:easy\"}")
  let rule := (field made "id").getD ""
  let pull (n : Nat) (mine : Bool := false) (state := "OPEN") : IO Unit := do
    let timeline := if mine then [reviewNode 1 tReview me] else []
    let now ← nowIso
    if let .ok t := tracked (prNode n (timeline := timeline) (state := state) (updatedAt := now)) n
    then
      Inbox.save { t with involvement := if mine then ["reviewed"] else [], dirty := false
                          syncedAt := some now, additions := some (n * 10)
                          deletions := some 1, changedFiles := some 1 }
  let agent (d : String) := ("agent", stored d)
  for n in [1:9] do pull n (mine := n == 6) (state := if n == 7 then "MERGED" else "OPEN")
  -- Merged a moment ago: the operator's, it would be under "Recently closed"; it is not.
  pull 9 (mine := true) (state := "MERGED")
  let byRule (n : Nat) (id status : String) (more : Job → Job := fun j => j) := do
    addJob n id status (now := "approve") (revisions := [agent "approve"])
      (more := fun j => more { j with ruleId := some rule })
  byRule 1 "a1" "draft"
  byRule 2 "a2" "draft" fun j => { j with pickReason := some "Small, and tested." }
  byRule 3 "a3" "rejected"
  byRule 4 "a4" "draft" (more := ({ · with createdAt := tBefore }))
  byRule 4 "b4" "stale"
  addJob 5 "a5" "draft" (now := "approve") (revisions := [agent "approve"])
  byRule 6 "a6" "draft"
  byRule 7 "a7" "draft"
  byRule 9 "a9" "draft"
  addJob 8 "a8" "draft" (now := "approve") (revisions := [agent "approve"])
    (more := ({ · with ruleId := some "autoReview" }))
  let items (q : String := "") : IO (Array Json) := do
    let r ← route st { req .get "/api/v1/inbox" with query := q }
    return ((bodyJson r).getObjValD "items").getArr?.toOption.getD #[]
  let all ← items
  let ofRule ← items s!"rule={rule}"
  let row (n : Nat) : Json := ((all.find? fun i => (i.getObjValAs? Nat "number").toOption ==
    some n)).getD .null
  let s (j : Json) (k : String) : String := (j.getObjValAs? String k).toOption.getD "-"
  let numbers (xs : Array Json) : List Nat :=
    (xs.toList.filterMap (·.getObjValAs? Nat "number" |>.toOption)).mergeSort
  let page := bodyJson (← route st (req .get "/api/v1/pulls/acme/widgets/1"))
  return checkEq (numbers all) [1, 2, 6, 8, 9]
      "the found ones and the operator's, but not a found one merged"
    ++ checkEq (s (row 1) "state") "found" "found for them"
    ++ checkEq (s (row 6) "state") "waitingOnAuthor" "one of theirs is in its own tab"
    ++ checkEq (s (row 1 |>.getObjValD "found") "rule") "quick approvals" "by its rule"
    ++ checkEq (s (row 8 |>.getObjValD "found") "rule") "autoReview" "or autoReview"
    ++ checkEq (s (row 2 |>.getObjValD "found") "pickReason") "Small, and tested."
        "with a picker's reason"
    ++ checkEq (s ((row 1).getObjValD "reasons" |>.getArrVal? 0 |>.toOption |>.getD .null) "text")
        "found by quick approvals" "which the row says"
    ++ checkEq ((row 1).getObjValD "size").compress
        "{\"additions\":10,\"changedFiles\":1,\"deletions\":1}" "and its size"
    ++ checkEq (line ((row 1).getObjValD "agentReview"))
        "current a1 approve / draft approve, approves" "and the agent's review"
    ++ checkEq (numbers ofRule) [1, 2, 6, 9] "the rule's"
    ++ checkEq (s page "state") "found" "the pull request's page says so too"

/-- mathlib4#47627 as it happened: a picker chose it, the agent approved it at night, and hours
    later another reviewer commented and added `awaiting-author`, which the rule's query leaves out.
    No plain approval any more, what happened is said, on the row and on the job's page, and the
    pull request moves out of the tab, its job kept. What the operator or a bot did is no news, and
    a size past the rule's limit is left out as a label is. -/
def sinceTheDraft : Test := withTempDb do
  let st ← inboxOf 0
  let made ← route st (req .post "/api/v1/repos/acme/widgets/rules"
    "{\"name\": \"picked\", \"query\": \"-label:awaiting-author \
-label:\\\"awaiting zulip\\\" -label:WIP\", \"maxLines\": 100}")
  let rule := (field made "id").getD ""
  let night := "2026-12-21T23:20:00Z"
  let morning := "2026-12-22T02:23:00Z"
  let pull (n : Nat) (timeline : List Json) (lines : Nat := 10) (labels : List String := []) :
      IO Unit := do
    if let .ok t := tracked (prNode n (timeline := timeline) (labels := labels)) n then
      let now ← nowIso
      Inbox.save { t with involvement := [], dirty := false, syncedAt := some now
                          additions := some lines, deletions := some 0, changedFiles := some 1 }
  -- 1: the sequence; 2: only the operator and a bot since; 3: too large since; 4: a review.
  pull 1 [labelNode morning "SnirBroshi" "awaiting-author" (removed := false),
          commentNode 501 morning "SnirBroshi" "This is wrong: see the lemma below."]
    (labels := ["awaiting-author"])
  pull 2 [commentNode 502 morning me "Looks fine.", commentNode 503 morning "mathlib-bors" "Ok"]
  pull 3 [] (lines := 500)
  pull 4 [reviewNode 9 morning "alice" "CHANGES_REQUESTED"]
  -- 5: a person whose name ends as a bot's; 6: a bot requesting changes; 7: a comment after the
  -- review began, before its draft; 8: a label the rule leaves out, nothing since.
  pull 5 [commentNode 504 morning "talbot" "No."]
  pull 6 [reviewNode 10 morning "mathlib-bors" "CHANGES_REQUESTED"]
  pull 7 [commentNode 505 "2026-12-21T23:30:00Z" "bob" "Wait."]
  pull 8 [] (labels := ["WIP"])
  -- 9: read long ago, as a proxy refusing `updatedAt` leaves it; 10: seen unmoved lately.
  pull 9 []
  pull 10 []
  let now ← nowIso
  for n in [9, 10] do
    if let some t ← Inbox.find "acme" "widgets" n then
      Inbox.save { t with syncedAt := some night, seenAt := if n == 10 then some now else none }
  for n in [1:11] do
    addJob n s!"a{n}" "draft" (at_ := night) (now := "approve")
      (revisions := [("agent", stored "approve")]) (drafted := "2026-12-22T00:10:00Z")
      (more := ({ · with ruleId := some rule, pickReason := some "Small." }))
  let r ← route st (req .get "/api/v1/inbox")
  let items := ((bodyJson r).getObjValD "items").getArr?.toOption.getD #[]
  let row (n : Nat) : Json := (items.find? fun i => (i.getObjValAs? Nat "number").toOption ==
    some n).getD .null
  let since (n : Nat) : List (String × String) :=
    (((row n).getObjValD "agentReview").getObjValD "sinceDraft").getArr?.toOption.getD #[]
      |>.toList.map fun e => ((e.getObjValAs? String "kind").toOption.getD "",
        (e.getObjValAs? String "actor").toOption.getD "")
  let approves (n : Nat) : Bool :=
    ((row n).getObjValD "agentReview").getObjValD "approves" == Json.bool true
  let leftOut (n : Nat) : Option String :=
    (((row n).getObjValD "found").getObjValAs? String "noLongerMatches").toOption
  let job := bodyJson (← route st (req .get "/api/v1/jobs/a1"))
  let onJob := (job.getObjValD "sinceDraft").getArr?.toOption.map (·.size)
  let some kept ← Platform.findJob "a1" | return #["the job is gone"]
  return checkEq (since 1) [("labeled", "snirbroshi"), ("comment", "snirbroshi")]
      "what happened since the draft"
    ++ check (!approves 1) "is no plain approval"
    ++ checkEq (leftOut 1) (some "labelled `awaiting-author`, which rule 'picked' leaves out")
        "and leaves the rule"
    ++ checkEq kept.statusRaw "draft" "its job kept"
    ++ checkEq onJob (some 2) "the job's page says so too"
    ++ checkEq (since 2) [] "the operator's comment and a bot's are no news"
    ++ check (approves 2) "and leave the approval"
    ++ checkEq (leftOut 2) none "and the rule"
    ++ checkEq (leftOut 3) (some "500 lines changed, more than rule 'picked' takes (100)")
        "too large for the rule"
    ++ checkEq (since 4) [("review", "alice")] "a review by somebody else"
    ++ check (!approves 4) "is news too"
    ++ checkEq (since 5) [("comment", "talbot")] "a person whose name ends as a bot's"
    ++ checkEq (since 6) [("review", "mathlib-bors")] "a bot's request for changes"
    ++ checkEq (since 7) [("comment", "bob")] "from when the review began, not its draft"
    ++ check (leftOut 8 |>.isSome) "a label the rule leaves out"
    ++ check (!approves 8) "folded: no plain approval"
    ++ check (!approves 9) "a found one not read lately"
    ++ check (approves 10) "and one seen unmoved lately"

/-- The labels a rule's query leaves out, however written. -/
def excludedLabelsAreRead : Test := do
  let r (q : String) : Discovery.Rule :=
    { id := "r", owner := "acme", name := "widgets", label := "x", query := q, createdAt := ""
    , updatedAt := "" }
  return checkEq (r "-label:WIP -label:\"awaiting zulip\" label:easy -label:a,b").excludedLabels
      ["wip", "awaiting zulip", "a", "b"] "excluded, in lower case"
    ++ checkEq (r "-label:\"a,b\" (-label:x) NOT label:y -label: z label:w").excludedLabels
      ["a,b", "x", "y", "z"] "a quoted comma, parentheses, NOT and a space"
    ++ checkEq ((r "-label:WIP").leftOut ["wip"] none none) (some "labelled `wip`, which rule 'x' \
leaves out") "matched without regard to case"
    ++ checkEq ((r "label:WIP").leftOut ["WIP"] none none) none
        "a label it asks for is no exclusion"
    ++ checkEq ({ r "" with maxFiles := some 2 }.leftOut [] (some 1) (some 3))
        (some "3 files changed, more than rule 'x' takes (2)") "too many files"

/-- As many verdicts as the inbox may have are asked for in statements SQLite takes. -/
def manyVerdictsAreRead : Test := withTempDb do
  let _ ← inboxOf 0
  let n := 2300
  Store.run do SQLite.exec (← read) s!"INSERT INTO review_revision (job_id, version, author, \
review, created_at) WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM k WHERE i < {n}) \
SELECT 'j' || i, 2, 'agent', '{stored "approve"}', '{tReview}' FROM k"
  let .ok t := tracked (prNode 7) | return #["the pull request did not read"]
  let pulls := (List.range n).toArray.map fun i =>
    { pull := t, followed := true
      jobs := #[{ id := s!"j{i + 1}", owner := "acme", name := "widgets", prNumber := 7
                  headSha := some headA, statusRaw := "draft", createdAt := tBefore
                  updatedAt := tBefore }] : Inbox.Asked }
  let reviews ← Inbox.agentReviews pulls
  return checkEq (reviews.filter fun j => (j.getObjValAs? String "decision").toOption ==
    some "approve").size n "every one"

/-- Of a fan-out with an editor, the verdict is the merged review's as the editor left it; until
    then the review is in progress. -/
def aFanoutsVerdictIsTheEditors : Test := withTempDb do
  let s ← DiffReviewerTest.Editor.setup
  let .ok t := tracked (prNode 7 (head := jobHead)) | return #["the pull request did not read"]
  let t := { t with
    dirty := false, involvement := ["reviewed"], syncedAt := some "2999-01-01T00:00:00Z" }
  let review : IO Json := do
    let jobs ← Platform.jobsOfPull "acme" "widgets" 7
    return (← Inbox.agentReviews #[{ pull := t, jobs, followed := true }])[0]?.getD .null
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
   ("aPlainApprovalNeedsAllOfIt", aPlainApprovalNeedsAllOfIt),
   ("noApprovalInDoubt", noApprovalInDoubt),
   ("noApprovalInDoubtStored", noApprovalInDoubtStored),
   ("aDirectRepositoryPosts", aDirectRepositoryPosts),
   ("foundForYou", foundForYou),
   ("sinceTheDraft", sinceTheDraft),
   ("excludedLabelsAreRead", excludedLabelsAreRead),
   ("manyVerdictsAreRead", manyVerdictsAreRead),
   ("aFanoutsVerdictIsTheEditors", aFanoutsVerdictIsTheEditors)]

end DiffReviewerTest.AgentVerdict