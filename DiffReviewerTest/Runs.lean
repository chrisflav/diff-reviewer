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
# Reviews a person starts, agent runs on them, and notes for the agent, against fakes

Pull request 7 changes `A.lean`: at `headA` lines 1 to 5 of the new side, lines 1 to 3 of the old.
At `headB` line 2 reads otherwise, and lines 4 and 5 are as they were.
-/

namespace DiffReviewerTest.Runs

/-- The diff at `headA`, and at `headB`, where line 2 of the new side changed. -/
def diffAt (head : String) : String :=
  let two := if head == headB then "def y := 30" else "def y := 3"
  s!"diff --git a/A.lean b/A.lean\n--- a/A.lean\n+++ b/A.lean\n@@ -1,3 +1,5 @@\n def x := 1\n\
-def y := 2\n+{two}\n+def z := 4\n+def w := 5\n def v := 6\n"

/-- `gh`'s client, answering each head's diff. -/
def client (gh : FakeGitHub) : GitHub.Client :=
  { gh.client with
    diff := fun _ _ _ head => do
      gh.diffCalls.modify (· + 1)
      return .ok (diffAt head) }

/-- The fakes and a registered repository, `staged` unless `repo` says otherwise. -/
def setUp (repo : String := "{\"mode\": \"staged\"}") :
    IO (Workers.Services × State × FakeOrchestra × FakeGitHub) := do
  let gh ← FakeGitHub.new #[pull7 headA]
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some (client gh)) (some orch.client) (fun _ => pure ())
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" repo)
  return (svc, st, orch, gh)

/-- A person's review of pull request 7, `"agent": false`, at `head` when named. -/
def openReview (st : State) (head : Option String := none) : IO Reply :=
  route st (req .post "/api/v1/jobs" <| match head with
    | some h => s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \
\"headSha\": \"{h}\", \"agent\": false}"
    | none => "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"agent\": false}")

/-- An agent's request for job `id`, as `--job` names it. -/
def asRun (id : String) (method : Std.Http.Method) (suffix : String) (body : String := "") : Req :=
  let r := agentReq method suffix body
  { r with header := fun k => if k == "x-diff-reviewer-job" then some id else r.header k }

def comment (line : Nat) (body : String) (extra : String := "") : String :=
  s!"\{\"file\": \"A.lean\", \"start_line\": {line}, \"end_line\": {line}, \"body\": \"{body}\"\
{extra}}"

def review (decision body : String) (comments : List String) : String :=
  s!"\{\"decision\": \"{decision}\", \"body\": \"{body}\", \"comments\": \
[{", ".intercalate comments}]}"

def has (s t : String) : Bool := (s.splitOn t).length > 1

/-- The comments of a job reply's review. -/
def commentsOf (r : Reply) : Array Json :=
  (((bodyJson r).getObjValD "review").getObjValD "comments").getArr?.toOption.getD #[]

/-- Start an agent run on job `id`, as read at `version`, queue it and let it read the job and
    submit `submitted`; answers the start, what the agent was shown, and the submission. -/
def runAgent (svc : Workers.Services) (st : State) (id : String) (version : Nat)
    (submitted : String) : IO (Reply × Reply × Reply) := do
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs" s!"\{\"version\": {version}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let shown ← route st (asRun run .get "")
  let done ← route st (asRun run .post "/review" (submission headA submitted))
  return (started, shown, done)

/-- A review by a person alone: opened as a draft with nothing queued, opened again rather than
    made twice, refused at a head the pull request has left; written, approved and posted under
    the operator's name, as any draft. -/
def aPersonReviewsWithoutTheAgent : Test := withTempDb do
  let (svc, st, orch, gh) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let again ← openReview st (some headA)
  let wrongHead ← openReview st (some headB)
  let unregistered ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"other\", \"prNumber\": 7, \"agent\": false}")
  let badAgent ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"agent\": \"no\"}")
  Workers.tick svc
  let some afterTick ← Platform.findJob id | return #["the job is gone"]
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review "request_changes" "Two things." [comment 2 "Why 3?"])))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf written)))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let onGitHub ← gh.posted.get
  let noGitHub ← State.new cfg (← services none none (← IO.mkRef #[]))
  let unavailable ← openReview noGitHub
  return checkStatus opened 201 "opening a review"
    ++ checkEq (field opened "status") (some "draft") "a person's review starts a draft"
    ++ checkEq (field opened "headSha") (some headA) "at the pull request's head"
    ++ checkEq (field opened "title") (some "Add widgets") "with its title"
    ++ checkEq (commentsOf opened).size 0 "and an empty review"
    ++ checkStatus again 200 "opening it again"
    ++ checkEq (field again "id") (some id) "the same job"
    ++ checkStatus wrongHead 409 "a head the pull request has left"
    ++ checkStatus unregistered 404 "an unregistered repository"
    ++ checkStatus badAgent 400 "'agent' not a boolean"
    ++ checkEq (← orch.queued.get).size 0 "nothing queued"
    ++ checkEq afterTick.statusRaw "draft" "the draft after a pass of the workers"
    ++ checkStatus written 200 "the person's review"
    ++ checkStatus approved 200 "approved"
    ++ checkStatus posted 200 "posted"
    ++ checkEq (field posted "status") (some "posted") "the job after posting"
    ++ checkEq (onGitHub.map fun (_, r, c, e) => (r.comments.length, c, e))
        #[(1, some headA, some Decision.requestChanges)] "the review on GitHub, as the person's"
    ++ check (onGitHub.all fun (_, r, _, _) => has r.body "Two things.") "its summary"
    ++ checkStatus unavailable 503 "a person's review without GitHub"

/-- The merge of a run's review into a person's draft: the person's comments kept, the agent's
    marked, a repeat left out, a clashing id made unique, the cap kept by the agent's least
    severe; the summary and decision offered, never taken, even when the person wrote neither. -/
def theMergeKeepsThePersons : Test := do
  let c (line : Nat) (body : String) (id : String) (sev : Option Severity := none) :
      InlineComment :=
    { file := "A.lean", range := { startLine := line, endLine := line }, body, suggestion := none
    , id := some id, severity := sev }
  let mine : Review :=
    { decision := .requestChanges, body := "Mine.", comments := [c 2 "Why 3?" "a1"] }
  let agent : Review :=
    { decision := .approve, body := "Theirs.",
      comments := [c 2 "why 3" "b1", c 4 "Name w better." "a1", c 5 "Odd." "b2"] }
  let m := Runs.merge mine agent "run1"
  let blank := Runs.merge Runs.emptyReview agent "run1"
  let summary (r : Review) : Json := (r.extra.lookup Runs.summaryField).getD .null
  let full : Review := { mine with comments := (List.range 199).map fun i => c 3 s!"n{i}" s!"m{i}" }
  let capped := Runs.merge full
    { agent with
      comments := [c 4 "Minor." "x1" (some .minor), c 5 "Blocker." "x2" (some .blocker)] }
    "run2"
  return checkEq (m.comments.map (·.body)) ["Why 3?", "Name w better.", "Odd."]
      "the person's comment first, the agent's after, its repeat left out"
    ++ checkEq (m.comments.map Runs.proposedByAgent) [false, true, true] "the agent's marked"
    ++ checkEq (m.comments.map (·.id)) [some "a1", some "a1-a", some "b2"] "ids kept unique"
    ++ checkEq (m.body, m.decision) ("Mine.", Decision.requestChanges)
        "the person's summary and decision"
    ++ checkEq ((summary m).getObjValAs? String "body" |>.toOption) (some "Theirs.")
        "the agent's offered"
    ++ check (Runs.summaryPending m) "pending"
    ++ checkEq ((summary m).getObjValAs? Nat "repeats" |>.toOption) (some 1) "one repeat"
    ++ checkEq (blank.body, blank.decision) ("", Decision.comment)
        "not the agent's, even while the person has written neither"
    ++ checkEq ((summary blank).getObjValAs? String "body" |>.toOption) (some "Theirs.")
        "only offered"
    ++ check (Runs.summaryPending blank) "and pending"
    ++ checkEq capped.comments.length maxInlineComments "the cap"
    ++ checkEq (capped.comments.getLast?.map (·.body)) (some "Blocker.")
        "the agent's least severe left out first"
    ++ checkEq ((summary capped).getObjValAs? Nat "dropped" |>.toOption) (some 1) "one dropped"
    ++ checkEq (Runs.proposals m) 2 "the proposals counted"
    ++ check (!has (GitHub.reviewRequestBody m none none).compress "agentSummary" &&
        !has (GitHub.reviewRequestBody m none none).compress "origin")
        "nothing of the merge is sent to GitHub"

/-- Running the agent on a draft the person has written: a run of its own, one at a time, that
    leaves the draft at its version; its review goes in beside the person's, and the draft is
    approved only once the agent's proposals are accepted. A run is never edited or approved. -/
def anAgentRunOnAPersonsDraft : Test := withTempDb do
  let (svc, st, orch, _) ← setUp "{\"mode\": \"direct\"}"
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review "request_changes" "Mine." [comment 2 "Why 3?"])))
  let staleStart ← route st (req .post s!"/api/v1/jobs/{id}/runs" "{\"version\": 1}")
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf written}}")
  let run := (field started "id").getD ""
  let twice ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf written}}")
  let whileRunning ← route st (req .get s!"/api/v1/jobs/{id}")
  Workers.queuePending svc
  let queued ← orch.queued.get
  let _ ← route st (asRun run .get "")
  let editRun ← route st (req .put s!"/api/v1/jobs/{run}/review" (reviewBody 2 fine))
  let submitted ← route st (asRun run .post "/review" (submission headA
    (review "approve" "Theirs." [comment 2 "why 3", comment 4 "Name w better."])))
  let merged ← route st (req .get s!"/api/v1/jobs/{id}")
  let some runJob ← Platform.findJob run | return #["the run is gone"]
  let approveEarly ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf merged)))
  let approveRun ← route st (req .post s!"/api/v1/jobs/{run}/status"
    (statusBody "approved" runJob.version))
  let accepted ← route st (req .put s!"/api/v1/jobs/{id}/review" (reviewBody (versionOf merged)
    (review "request_changes" "Mine." [comment 2 "Why 3?", comment 4 "Name w better."])))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf accepted)))
  let revs ← Platform.revisions id
  let runs := ((bodyJson merged).getObjValD "agentRuns").getArr?.toOption.getD #[]
  let summary := ((bodyJson merged).getObjValD "review").getObjValD "agentSummary"
  return checkStatus staleStart 409 "a run started from a stale page"
    ++ checkStatus started 201 "the run"
    ++ checkEq (field started "status") (some "pending") "pending"
    ++ checkEq (field started "runFor") (some id) "for the job"
    ++ checkEq (field started "headSha") (some headA) "at its head"
    ++ checkStatus twice 409 "a second run while one is under way"
    ++ checkEq (versionOf whileRunning) (versionOf written) "the job is not written"
    ++ checkEq (field whileRunning "status") (some "draft") "and stays a draft"
    ++ checkEq (queued.map (·.externalId)) #[run] "the run queued under its own id"
    ++ checkStatus editRun 409 "editing the run's review"
    ++ checkStatus submitted 200 "the agent's submission"
    ++ checkEq runJob.statusRaw "merged" "the run, once its review is in"
    ++ checkEq (field merged "status") (some "draft") "the job: a draft, not posted in direct mode"
    ++ checkEq ((commentsOf merged).map (·.getObjValAs? String "body" |>.toOption))
        #[some "Why 3?", some "Name w better."] "the person's comment and the agent's new one"
    ++ checkEq ((commentsOf merged).map (·.getObjValAs? String "origin" |>.toOption))
        #[none, some "agent"] "the agent's marked"
    ++ checkEq (((bodyJson merged).getObjValD "review").getObjValAs? String "body" |>.toOption)
        (some "Mine.") "the person's summary"
    ++ checkEq (summary.getObjValAs? String "body" |>.toOption) (some "Theirs.")
        "the agent's offered beside it"
    ++ checkEq (runs.map (·.getObjValAs? String "status" |>.toOption)) #[some "merged"]
        "the job shows its run"
    ++ checkEq ((revs.find? (·.version == versionOf merged)).map (·.author)) (some "merge")
        "the merge, a revision by `merge`, not by the agent"
    ++ check (!revs.any (·.author == "agent")) "the job has no draft by the agent of its own"
    ++ checkStatus approveEarly 409 "approving while the agent's proposals stand"
    ++ checkStatus approveRun 409 "approving the run"
    ++ checkStatus approved 200 "approving once they are accepted"

/-- Notes for the agent: checked, given to the run in `agent show` with each scope, kept in the
    job's history, and a `run` note given once. -/
def notesAreGivenToTheAgent : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let v := versionOf opened
  let note (body : String) : IO Reply := route st (req .post s!"/api/v1/jobs/{id}/notes" body)
  let general ← note s!"\{\"version\": {v}, \"scope\": \"all\", \"body\": \"Check the names.\"}"
  let anchored ← note s!"\{\"version\": {v}, \"scope\": \"run\", \"body\": \"Is z needed?\", \
\"anchor\": \{\"file\": \"A.lean\", \"side\": \"RIGHT\", \"startLine\": 2, \"endLine\": 3}}"
  let left ← note s!"\{\"version\": {v}, \"scope\": \"all\", \"body\": \"Why was y 2?\", \
\"anchor\": \{\"file\": \"A.lean\", \"side\": \"LEFT\", \"startLine\": 2, \"endLine\": 2}}"
  let outside ← note s!"\{\"version\": {v}, \"scope\": \"all\", \"body\": \"x\", \
\"anchor\": \{\"file\": \"A.lean\", \"side\": \"RIGHT\", \"startLine\": 5, \"endLine\": 7}}"
  let otherFile ← note s!"\{\"version\": {v}, \"scope\": \"all\", \"body\": \"x\", \
\"anchor\": \{\"file\": \"B.lean\", \"side\": \"RIGHT\", \"startLine\": 1, \"endLine\": 1}}"
  let tooLong ← note s!"\{\"version\": {v}, \"scope\": \"all\", \"body\": \"{"".pushn 'x' 4001}\"}"
  let badScope ← note s!"\{\"version\": {v}, \"scope\": \"ever\", \"body\": \"x\"}"
  let staleNote ← note s!"\{\"version\": {v + 1}, \"scope\": \"all\", \"body\": \"x\"}"
  let (_, shown, _) ← runAgent svc st id v (review "comment" "Theirs." [comment 4 "Hm."])
  let given' := (bodyJson shown).getObjValD "operatorNotes"
  let givenNotes := given'.getArr?.toOption.getD #[]
  let bodies := givenNotes.filterMap (·.getObjValAs? String "body" |>.toOption)
  let anchorOf (b : String) : Json :=
    ((givenNotes.find? fun n => (n.getObjValAs? String "body").toOption == some b).map
      (·.getObjValD "anchor")).getD .null
  let instructions := (field shown "instructions").getD ""
  let afterRun ← route st (req .get s!"/api/v1/jobs/{id}")
  let deleteGiven ← route st
    (req .delete s!"/api/v1/jobs/{id}/notes/{(field anchored "id").getD ""}")
  let deleteGeneral ← route st
    (req .delete s!"/api/v1/jobs/{id}/notes/{(field general "id").getD ""}")
  let listed ← route st (req .get s!"/api/v1/jobs/{id}/notes")
  let items := ((bodyJson listed).getObjValD "items").getArr?.toOption.getD #[]
  let (_, second, _) ← runAgent svc st id (versionOf afterRun) (review "comment" "Again." [])
  let secondBodies := (((bodyJson second).getObjValD "operatorNotes").getArr?.toOption.getD #[])
    |>.filterMap (·.getObjValAs? String "body" |>.toOption)
  return checkStatus general 201 "a general note"
    ++ checkStatus anchored 201 "an anchored note"
    ++ checkEq ((bodyJson anchored).getObjValD "anchor" |>.getObjValAs? String "code" |>.toOption)
        (some "def y := 3\ndef z := 4") "the lines it is anchored to, kept"
    ++ checkEq ((bodyJson left).getObjValD "anchor" |>.getObjValAs? String "code" |>.toOption)
        (some "def y := 2") "a note on the base's side"
    ++ checkStatus outside 400 "lines outside the diff's hunks"
    ++ checkStatus otherFile 400 "a file the diff does not change"
    ++ checkStatus tooLong 400 "a note too long"
    ++ checkStatus badScope 400 "a scope that is none"
    ++ checkStatus staleNote 409 "a note written on a stale page"
    ++ checkEq (bodies.qsort (· < ·)).toList ["Check the names.", "Is z needed?", "Why was y 2?"]
        "the agent is given every note for it"
    ++ checkEq ((anchorOf "Is z needed?").getObjValAs? Bool "outdated" |>.toOption) (some false)
        "an anchor at its own head is not outdated"
    ++ checkEq ((anchorOf "Is z needed?").getObjValAs? String "code" |>.toOption)
        (some "def y := 3\ndef z := 4") "with its code"
    ++ check (has instructions "# The operator's notes") "the instructions say what notes are"
    ++ check (has instructions "not as\nreview content" || has instructions "not as review content")
        "and that they are not review content"
    ++ checkStatus deleteGiven 409 "deleting a note a merged run was given"
    ++ checkStatus deleteGeneral 200 "deleting a general note"
    ++ checkEq (items.map (·.getObjValAs? String "body" |>.toOption)).size 3
        "the history keeps every note"
    ++ check (items.any fun n => (n.getObjValAs? String "deletedAt").toOption.isSome)
        "the deleted one marked"
    ++ check (items.any fun n => (n.getObjValAs? String "runJob").toOption.isSome)
        "the run note names its run"
    ++ checkEq secondBodies.toList ["Why was y 2?"]
        "a later run: neither the deleted note nor the run note given before"

/-- A note of scope `all` goes to every later run of the pull request, of a newer head too: one
    whose lines changed is outdated, one whose lines are as they were is not, and a `run` note of
    another job is not given. The same in an agent's run discovery makes. -/
def notesCarryToALaterHead : Test := withTempDb do
  let (svc, st, _, gh) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let v := versionOf opened
  let note (scope body : String) (start stop : Nat) : IO Reply :=
    route st (req .post s!"/api/v1/jobs/{id}/notes" s!"\{\"version\": {v}, \"scope\": \
\"{scope}\", \"body\": \"{body}\", \"anchor\": \{\"file\": \"A.lean\", \"side\": \"RIGHT\", \
\"startLine\": {start}, \"endLine\": {stop}}}")
  let _ ← note "all" "Changed lines." 2 3
  let _ ← note "all" "Kept lines." 4 5
  let _ ← note "run" "Only for this job." 1 1
  gh.pulls.set #[pull7 headB]
  let later ← openReview st
  let laterId := (field later "id").getD ""
  let listed ← route st (req .get s!"/api/v1/jobs/{laterId}/notes")
  let started ← route st (req .post s!"/api/v1/jobs/{laterId}/runs"
    s!"\{\"version\": {versionOf later}}")
  Workers.queuePending svc
  let shown ← route st (asRun ((field started "id").getD "") .get "")
  let given' := ((bodyJson shown).getObjValD "operatorNotes").getArr?.toOption.getD #[]
  let outdated (j : Json) : Option Bool :=
    (j.getObjValD "anchor").getObjValAs? Bool "outdated" |>.toOption
  let byBody (xs : Array Json) (b : String) : Option Json :=
    xs.find? fun n => (n.getObjValAs? String "body").toOption == some b
  let items := ((bodyJson listed).getObjValD "items").getArr?.toOption.getD #[]
  -- An agent's review of the new head that discovery made, with no person's job in between.
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"autoReview\": true}")
  gh.pulls.set #[pull7 headA]
  Workers.discover svc
  let auto := (← Platform.jobsOfPull "acme" "widgets" 7).find? fun j =>
    j.headSha == some headA && !j.isRun && j.status? == some .pending
  return checkStatus later 201 "a person's review of the new head"
    ++ checkEq ((given'.filterMap (·.getObjValAs? String "body" |>.toOption)).qsort (· < ·)).toList
        ["Changed lines.", "Kept lines."] "the notes of scope all, not the other job's run note"
    ++ checkEq ((byBody given' "Changed lines.").bind outdated) (some true)
        "an anchor whose lines changed is outdated"
    ++ checkEq ((byBody given' "Kept lines.").bind outdated) (some false)
        "one whose lines are as they were is not"
    ++ checkEq (((byBody given' "Changed lines.").map (·.getObjValD "anchor")).bind
        (·.getObjValAs? Nat "startLine" |>.toOption)) (some 2) "not moved"
    ++ checkEq ((byBody items "Changed lines.").bind outdated) (some true)
        "the new job's page says so too"
    ++ check ((byBody items "Only for this job.").isNone) "and lists no other job's run note"
    ++ check auto.isNone "discovery makes no job of a head with a person's review"
    ++ checkEq given'.size 2 "both given"

/-- A database `0013` built, with a job in it, takes the new column and table: the job is no
    agent run, and it takes notes. -/
def theMigrationFrom0013 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 13) 0
    let db ← read
    SQLite.exec db "INSERT INTO repo (owner, name, mode, created_at) VALUES \
('acme', 'widgets', 'staged', '2026-01-01T00:00:00Z')"
    SQLite.exec db "INSERT INTO review_job (id, owner, name, pr_number, head_sha, status, \
queue_entry, review, version, created_at, updated_at) VALUES ('j1', 'acme', 'widgets', 7, NULL, \
'draft', NULL, NULL, 3, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')"
  let some job ← Platform.findJob "j1" | return #["the old job is gone"]
  let made ← Notes.create "j1" 3 { scope := "all", body := "Look at the proofs." }
  let notes ← Notes.ofJob job
  let runs ← Runs.runsOf "j1"
  return checkEq job.runFor none "an old job is no agent run"
    ++ checkEq (job.toJson.getObjValD "runFor") Json.null "and says so"
    ++ check (made matches .ok _) "an old job takes notes"
    ++ checkEq (notes.map (·.body)) #["Look at the proofs."] "and lists them"
    ++ checkEq runs.size 0 "it has no runs"

/-- The agent's summary and decision are only offered, even on a draft that has neither: approval
    is refused until the person uses them or sets them aside, and a later run's offer replaces one
    still standing. -/
def theSummaryIsOnlyOffered : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let _ ← runAgent svc st id (versionOf opened) (review "approve" "Ship it." [])
  let first ← route st (req .get s!"/api/v1/jobs/{id}")
  let early ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf first)))
  let _ ← runAgent svc st id (versionOf first) (review "request_changes" "Not yet." [])
  let second ← route st (req .get s!"/api/v1/jobs/{id}")
  let rev := (bodyJson second).getObjValD "review"
  let offer := rev.getObjValD "agentSummary"
  -- Used: the person's write takes the agent's words, and the offer goes with it.
  let used ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf second) (review "request_changes" "Not yet." [])))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf used)))
  let firstRev := (bodyJson first).getObjValD "review"
  return checkEq (field opened "startedBy") (some "person") "a person started it"
    ++ checkEq (firstRev.getObjValAs? String "body" |>.toOption) (some "")
        "the draft's summary stays the person's, empty"
    ++ checkEq (firstRev.getObjValAs? String "decision" |>.toOption) (some "comment")
        "and its decision"
    ++ checkStatus early 409 "approving while the agent's summary is offered"
    ++ check (has ((field early "error").getD (bodyJson early).compress) "summary")
        "and saying why"
    ++ checkEq (offer.getObjValAs? String "body" |>.toOption) (some "Not yet.")
        "a later run's offer replaces the first"
    ++ checkStatus used 200 "the person uses it"
    ++ check (((bodyJson used).getObjValD "review").getObjValD "agentSummary" == .null)
        "and the offer is gone"
    ++ checkStatus approved 200 "approved once it is used"

/-- What a person made of an agent run's proposals, as `personEdits` reads it: the run's own draft
    against what was posted, its comments followed by `fromRun` under the fresh ids the merge gave
    them. Five of the person's comments, three proposed, two accepted: one removed, and none of
    the person's own taken as added. -/
def personEditsFollowTheRun : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let mine := (List.range 5).map fun i => comment (i + 1) s!"Mine {i}."
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review "request_changes" "Mine." mine)))
  let proposed := [comment 1 "Rename the binding x to something clearer." ",\"id\": \"p1\"",
    comment 3 "This definition duplicates one in Mathlib." ",\"id\": \"p2\"",
    comment 5 "The constant five deserves a docstring." ",\"id\": \"p3\""]
  let (started, _, _) ← runAgent svc st id (versionOf written) (review "comment" "" proposed)
  let run := (field started "id").getD ""
  let merged ← route st (req .get s!"/api/v1/jobs/{id}")
  let some (.ok m) := (← Platform.findJob id).bind (·.review?) | return #["no merged review"]
  let fromRun (c : InlineComment) : Option String :=
    (c.extra.lookup Runs.fromRunField).bind (·.getStr?.toOption)
  let agentIds := (m.comments.filter Runs.proposedByAgent).map (·.id)
  -- Two accepted (the mark dropped), the third deleted, the offered summary set aside.
  let kept := m.comments.filter fun c =>
    !Runs.proposedByAgent c || fromRun c != some s!"{run}/p3"
  let kept := kept.map fun c => { c with extra := c.extra.filter (·.1 != Runs.originField) }
  let accepted : Review := { m with comments := kept, extra := [] }
  let put ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf merged) accepted.toJson.compress))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf put)))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let (edits, prs) ← Proposal.personEdits "acme" "widgets"
  let kinds := edits.filterMap (·.getObjValAs? String "change" |>.toOption)
  let removed := edits.filterMap fun e =>
    ((e.getObjValD "before").getObjValAs? String "body").toOption
  return checkEq (m.comments.length) 8 "five of the person's and three proposed"
    ++ check (agentIds.all fun i => i.isSome && !["p1", "p2", "p3"].contains (i.getD ""))
        "each proposal with a fresh id"
    ++ checkEq ((m.comments.filter Runs.proposedByAgent).map fromRun)
        [some s!"{run}/p1", some s!"{run}/p2", some s!"{run}/p3"] "naming the run's comment"
    ++ checkStatus put 200 "two accepted, one deleted"
    ++ checkStatus approved 200 "approved"
    ++ checkStatus posted 200 "posted"
    ++ checkEq kinds.toList ["removed"] "the agent drafted three, and one was dropped"
    ++ checkEq removed.toList ["The constant five deserves a docstring."] "that one"
    ++ checkEq prs [7] "of pull request 7"

/-- A review a person started outlives a push on an `autoReview` repository: discovery reviews the
    new head, leaves the person's draft as it was, and a person's review of the new head is a job
    of its own, not the agent's. -/
def aPersonsDraftOutlivesAPush : Test := withTempDb do
  let (svc, st, _, gh) ← setUp "{\"mode\": \"staged\", \"autoReview\": true}"
  let opened ← openReview st
  let id := (field opened "id").getD ""
  gh.pulls.set #[pull7 headB]
  Workers.discover svc
  let jobs ← Platform.jobsOfPull "acme" "widgets" 7
  let agentJob := jobs.find? fun j => j.headSha == some headB && !j.byPerson
  let later ← openReview st
  return checkEq ((jobs.find? (·.id == id)).map (·.statusRaw)) (some "draft")
      "the person's draft is not made stale"
    ++ check agentJob.isSome "discovery reviews the new head"
    ++ checkStatus later 201 "a person's review of the new head is made"
    ++ check (field later "id" != agentJob.map (·.id)) "not the agent's job opened in its place"
    ++ checkEq (field later "startedBy") (some "person") "a person's"

/-- A run whose review this build cannot read is `failed`, and the next may be started; at most
    `maxRunsPerDay` are started on a job in 24 hours, the next refused with why. -/
def runsFailAndAreCapped : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let v := versionOf opened
  let start : IO Reply := route st (req .post s!"/api/v1/jobs/{id}/runs" s!"\{\"version\": {v}}")
  let first ← start
  let run := (field first "id").getD ""
  Workers.queuePending svc
  let _ ← Platform.updateJob run fun r =>
    .ok { r with statusRaw := "draft", reviewRaw := some "{\"decision\": 5}" }
  let some r ← Platform.findJob run | return #["the run is gone"]
  let outcome ← Runs.settle r
  let some after ← Platform.findJob run | return #["the run is gone"]
  let mut more : Array Reply := #[]
  for _ in [0:4] do
    let s ← start
    more := more.push s
    let _ ← Platform.updateJob ((field s "id").getD "") fun r =>
      .ok { r with statusRaw := "failed" }
  let capped ← start
  return check (outcome matches .dropped _) "an unreadable review is not merged"
    ++ checkEq after.statusRaw "failed" "the run fails"
    ++ check (after.error.any (has · "cannot be read")) "saying why"
    ++ checkEq (more.map (·.status.toCode.toNat)) #[201, 201, 201, 201] "and the next runs start"
    ++ checkStatus capped 429 "the sixth in 24 hours"
    ++ check (has ((field capped "error").getD (bodyJson capped).compress) "24 hours")
        "saying when the next may be"

/-- A note for the next run is refused on a posted job, where none is started; and an anchor of
    another head whose diff cannot be read is neither outdated nor not: `null`. -/
def notesOnDoneJobsAndUnreadDiffs : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 headA]
  let failing : GitHub.Client :=
    { client gh with
      diff := fun o n b head =>
        if head == headB then return .error (.definite "GitHub is down")
        else (client gh).diff o n b head }
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some failing) (some orch.client) (fun _ => pure ())
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let anchored ← route st (req .post s!"/api/v1/jobs/{id}/notes" s!"\{\"version\": \
{versionOf opened}, \"scope\": \"all\", \"body\": \"Is z needed?\", \"anchor\": \{\"file\": \
\"A.lean\", \"side\": \"RIGHT\", \"startLine\": 2, \"endLine\": 3}}")
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) fine))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf written)))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let note (scope : String) : IO Reply := route st (req .post s!"/api/v1/jobs/{id}/notes"
    s!"\{\"version\": {versionOf posted}, \"scope\": \"{scope}\", \"body\": \"Later.\"}")
  let forRun ← note "run"
  let forAll ← note "all"
  gh.pulls.set #[pull7 headB]
  let later ← openReview st
  let listed ← route st (req .get s!"/api/v1/jobs/{(field later "id").getD ""}/notes")
  let items := ((bodyJson listed).getObjValD "items").getArr?.toOption.getD #[]
  let anchorOf := (items.find? fun n => (n.getObjValAs? String "body").toOption ==
    some "Is z needed?").map (·.getObjValD "anchor")
  return checkStatus anchored 201 "an anchored note"
    ++ checkStatus posted 200 "the review posted"
    ++ checkStatus forRun 409 "a note for the next run of a posted job"
    ++ checkStatus forAll 201 "one for every run of the pull request"
    ++ checkStatus later 201 "a review of the new head"
    ++ checkEq (anchorOf.map (·.getObjValD "outdated")) (some .null)
        "its diff unread, the anchor is not called outdated"

/-- An agent run outlives a push on an `autoReview` repository, as the draft it is for does: a run
    queued at `headA` is still queued after the pull request moves on to `headB`, and its review
    goes into the draft. -/
def aRunOutlivesAPush : Test := withTempDb do
  let (svc, st, _, gh) ← setUp "{\"mode\": \"staged\", \"autoReview\": true}"
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  gh.pulls.set #[pull7 headB]
  Workers.discover svc
  let some after ← Platform.findJob run | return #["the run is gone"]
  let shown ← route st (asRun run .get "")
  let done ← route st (asRun run .post "/review"
    (submission headA (review "comment" "Looks fine." [comment 4 "Name w better."])))
  Workers.tick svc
  let draft ← route st (req .get s!"/api/v1/jobs/{id}")
  return checkStatus started 201 "a run started at headA"
    ++ checkEq after.statusRaw "queued" "still queued after the push to headB"
    ++ check after.error.isNone "with no error"
    ++ checkStatus shown 200 "shown to its agent"
    ++ checkStatus done 200 "its review taken"
    ++ check ((commentsOf draft).any fun c =>
        (c.getObjValAs? String "body").toOption == some "Name w better.")
        "and merged into the person's draft"

/-- A run of a person's draft at a head neither supersedes the platform's own review of that head
    nor is superseded by it: the platform's job, queued before the run was started, is still shown
    to its agent and takes its review. -/
def aRunLeavesThePlatformsJob : Test := withTempDb do
  let (svc, st, _, _) ← setUp "{\"mode\": \"staged\", \"autoReview\": true}"
  Workers.discover svc
  Workers.queuePending svc
  let some platform := (← Platform.jobsOfPull "acme" "widgets" 7).find? fun j =>
      j.headSha == some headA && !j.byPerson && !j.isRun
    | return #["discovery made no job"]
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let shown ← route st (asRun platform.id .get "")
  let runShown ← route st (asRun run .get "")
  let done ← route st (asRun platform.id .post "/review" (submission headA fine))
  let runDone ← route st (asRun run .post "/review" (submission headA fine))
  return checkEq platform.statusRaw "queued" "the platform's job queued"
    ++ checkStatus opened 201 "a person's review of the same head"
    ++ check (field opened "id" != some platform.id) "a job of its own"
    ++ checkStatus started 201 "a run started on it"
    ++ checkStatus shown 200 "the platform's job is still shown to its agent"
    ++ checkStatus runShown 200 "and the run to its"
    ++ checkStatus done 200 "the platform's job takes its review"
    ++ checkStatus runDone 200 "and the run its"

/-- A run of a job made before the platform kept head repositories (`0017`) learns its head
    repository from GitHub when it is queued, and so does the job it is a run of: `agent show`
    names it, which `agent fetch-build --repo` needs. -/
def aRunLearnsItsHeadRepo : Test := withTempDb do
  let (svc, st, _, gh) ← setUp
  gh.pulls.set #[{ pull7 headA with headRepo := "someone/widgets" }]
  let opened ← openReview st
  let id := (field opened "id").getD ""
  -- As a job written before `0017` reads: no head repository.
  let old ← Platform.updateJob id fun j => return { j with headRepo := none }
  let version := match old with | .ok j => j.version | .error _ => 0
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs" s!"\{\"version\": {version}}")
  let run := (field started "id").getD ""
  let before ← Platform.findJob run
  Workers.queuePending svc
  let shown ← route st (asRun run .get "")
  let after ← Platform.findJob run
  let parent ← Platform.findJob id
  let runGot ← route st (req .get s!"/api/v1/jobs/{run}")
  let jobGot ← route st (req .get s!"/api/v1/jobs/{id}")
  return checkStatus started 201 "a run started"
    ++ checkEq (before.bind (·.headRepo)) none "the run copies none from its job"
    ++ checkEq (field runGot "headRepo") (some "someone/widgets") "the operator sees the run's"
    ++ checkEq (field jobGot "headRepo") (some "someone/widgets") "and the job's"
    ++ checkEq (after.map (·.statusRaw)) (some "running") "queued and shown"
    ++ checkEq (after.bind (·.headRepo)) (some "someone/widgets") "learnt when it was queued"
    ++ checkEq (field shown "headRepo") (some "someone/widgets") "and shown to its agent"
    ++ checkEq (parent.bind (·.headRepo)) (some "someone/widgets") "the job it is a run of too"

/-- A run queued without its head repository — by a build that did not keep it, before the job
    it is a run of had one — learns it when its agent reads the job: `agent show` names it, and
    both jobs keep it. -/
def agentShowLearnsTheHeadRepo : Test := withTempDb do
  let (svc, st, _, gh) ← setUp
  gh.pulls.set #[{ pull7 headA with headRepo := "someone/widgets" }]
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  for j in [run, id] do
    let _ ← Platform.updateJob j fun r => return { r with headRepo := none }
  let shown ← route st (asRun run .get "")
  let after ← Platform.findJob run
  let parent ← Platform.findJob id
  return checkStatus shown 200 "shown"
    ++ checkEq (field shown "headRepo") (some "someone/widgets") "agent show names it"
    ++ checkEq (after.bind (·.headRepo)) (some "someone/widgets") "the run keeps it"
    ++ checkEq (parent.bind (·.headRepo)) (some "someone/widgets") "and its job"

/-- A person's draft written before the platform kept head repositories learns its own when the
    person opens a review of its head again: its next run copies it. -/
def reopeningLearnsTheHeadRepo : Test := withTempDb do
  let (_, st, _, gh) ← setUp
  gh.pulls.set #[{ pull7 headA with headRepo := "someone/widgets" }]
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let _ ← Platform.updateJob id fun r => return { r with headRepo := none }
  let again ← openReview st
  let job ← Platform.findJob id
  return checkStatus again 200 "the draft under way is opened"
    ++ checkEq (field again "id") (some id) "the same job"
    ++ checkEq (job.bind (·.headRepo)) (some "someone/widgets") "with its head repository"

/-- What `agent fetch-build` and `agent try-suggestion` report is kept with the run and shown on
    it, and on the job it is a run of (`checks`): the fetch, its class and lines as text, and the
    checks counted. A run of a repository that checks suggestions with no report yet shows no
    build; the person's draft shows nothing of its own. A report that is not one is refused, and
    so is one for a job not being run. -/
def checksAreReported : Test := withTempDb do
  let (svc, st, _, _) ← setUp "{\"mode\": \"staged\", \"checkSuggestions\": true}"
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let notRun ← route st (req .get s!"/api/v1/jobs/{run}")
  let _ ← route st (asRun run .get "")
  let report (body : String) : IO Reply := route st (asRun run .post "/outcomes" body)
  let fetched ← report "{\"kind\": \"fetch-build\", \"exitCode\": 1, \"durationMs\": 252000, \
\"errorClass\": \"dns\", \"lines\": [\"probe: github.com does not resolve\", \
\"\\u001b[31m<b>boom</b>\\u001b[0m\\u0007\", \"\"]}"
  let checked ← [0, 1, 2, 0].mapM fun c =>
    report s!"\{\"kind\": \"try-suggestion\", \"exitCode\": {c}, \"durationMs\": 9000}"
  let withLines ← report "{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1, \
\"lines\": [\"x\"]}"
  let badClass ← report "{\"kind\": \"fetch-build\", \"exitCode\": 1, \"durationMs\": 1, \
\"errorClass\": \"DNS failed!\"}"
  let noClass ← report "{\"kind\": \"fetch-build\", \"exitCode\": 1, \"durationMs\": 1}"
  let badKind ← report "{\"kind\": \"lake-build\", \"exitCode\": 0, \"durationMs\": 1}"
  let sixteen := (Json.arr ((List.replicate 16 (Json.str "l")).toArray)).compress
  let tooMany ← report s!"\{\"kind\": \"fetch-build\", \"exitCode\": 1, \"durationMs\": 1, \
\"errorClass\": \"network\", \"lines\": {sixteen}}"
  let other ← route st (asRun "0123456789abcdef" .post "/outcomes"
    "{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1}")
  let got ← route st (req .get s!"/api/v1/jobs/{run}")
  let parent ← route st (req .get s!"/api/v1/jobs/{id}")
  let _ ← route st (asRun run .post "/review" (submission headA fine))
  let late ← report "{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1}"
  let checksOf (j : Json) : Json := (j.getObjVal? "checks").toOption.getD .null
  let checks := checksOf (bodyJson got)
  let build := ((checks.getObjValAs? (Array Json) "builds").toOption.getD #[])[0]?.getD .null
  let count (k : String) := (checks.getObjValAs? Nat k).toOption
  let runShown := (((bodyJson parent).getObjValAs? (Array Json) "agentRuns").toOption.getD #[]
    )[0]?.getD .null
  return checkStatus fetched 201 "a fetch reported"
    ++ checkEq (checked.map (·.status.toCode.toNat)) [201, 201, 201, 201] "and four checks"
    ++ checkEq ((checksOf (bodyJson notRun)).getObjValAs? (Array Json) "builds").toOption
      (some #[]) "before, the run shows no build: not run"
    ++ checkEq (build.getObjValAs? String "errorClass").toOption (some "dns") "the fetch's class"
    ++ checkEq (build.getObjValAs? Nat "durationMs").toOption (some 252000) "and duration"
    ++ checkEq (build.getObjValAs? (Array String) "lines").toOption
      (some #["probe: github.com does not resolve", "<b>boom</b>"])
      "its lines, without escapes or control characters, the empty one dropped"
    ++ checkEq (count "compiled", count "failed", count "couldNotCheck") (some 2, some 1, some 1)
      "the checks counted by what they came to"
    ++ checkEq ((checksOf runShown).getObjVal? "builds").toOption
      (checks.getObjVal? "builds").toOption
      "the job it is a run of shows them on the run"
    ++ checkEq ((checksOf runShown).getObjValAs? Nat "compiled").toOption (count "compiled")
      "and its checks counted"
    ++ checkEq (checksOf (bodyJson parent)) .null "and nothing of its own: no agent ran it"
    ++ checkEq ([withLines, badClass, noClass, badKind, tooMany].map (·.status.toCode.toNat))
      [400, 400, 400, 400, 400] "a report that is not one is refused"
    ++ checkStatus other 404 "one for no job being run"
    ++ checkStatus late 404 "and one once the run's review is in"

/-- `agent submit` is no longer held to the checks: a review with a suggestion never checked,
    one whose last check failed and one that could not be checked, unmarked, is taken. Each
    suggestion the run's merge added to the person's draft shows what its last check came to, by
    the run's reports (`checks.suggestions`, and their counts in `checks.statuses`): compiled
    (a CRLF suggestion too, by the CLI's hash), failed, could not check, not checked; a suggestion
    a person changed is `edited`, and a person's own has none. A repository that no longer checks
    suggestions shows them unknown. A `fromRun` that names no run of the job — here the job
    itself — is the person's to write, and gives their comment no status. -/
def suggestionsShowTheirChecks : Test := withTempDb do
  let (svc, st, _, _) ← setUp "{\"mode\": \"staged\", \"checkSuggestions\": true}"
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun run .get "")
  let report (body : String) : IO Unit := do
    let _ ← route st (asRun run .post "/outcomes" body)
  let check_ (line : Nat) (text : String) (code : Nat) : IO Unit :=
    report s!"\{\"kind\": \"try-suggestion\", \"exitCode\": {code}, \"durationMs\": 1, \
\"suggestionHash\": \"{Outcome.suggestionHash "A.lean" line line text}\"}"
  let sugg (line : Nat) (text : String) (body := "") : String :=
    s!"\{\"file\": \"A.lean\", \"start_line\": {line}, \"end_line\": {line}, \
\"body\": \"{body}\", \"suggestion\": \"{text}\"}"
  report "{\"kind\": \"fetch-build\", \"exitCode\": 0, \"durationMs\": 1, \
\"errorClass\": \"ok\", \"hashesSuggestions\": true}"
  check_ 2 "def y := 30" 0
  check_ 2 "def y := 30" 1
  check_ 3 "def z := 40" 2
  check_ 4 "def u := 1" 0
  -- The CLI's hash of a suggestion file with CRLF line ends and a last newline, as
  -- `try-suggestion` reports it, is the platform's of the comment submitted with the same text.
  let cliHash ← Agent.suggestionReportHash "A.lean" 1 2 "def w := 50\r\ndef v := 6\r\n"
  report s!"\{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1, \
\"suggestionHash\": \"{cliHash}\"}"
  let crlf := "{\"file\": \"A.lean\", \"start_line\": 1, \"end_line\": 2, \
\"body\": \"Both at once.\", \"suggestion\": \"def w := 50\\r\\ndef v := 6\\r\\n\"}"
  let taken ← route st (asRun run .post "/review" (submission headA (review "comment" "Two."
    [sugg 2 "def y := 30", sugg 3 "def z := 40", sugg 4 "def u := 1", sugg 5 "def q := 2",
     comment 1 "Why one?", crlf])))
  let checksOf (r : Reply) : Json := ((bodyJson r).getObjVal? "checks").toOption.getD .null
  let statuses (r : Reply) : List (Nat × String) :=
    (((checksOf r).getObjValAs? (Array Json) "suggestions").toOption.getD #[]).toList.map fun v =>
      ((v.getObjValAs? Nat "startLine").toOption.getD 0,
       (v.getObjValAs? String "status").toOption.getD "")
  let count (r : Reply) (k : String) :=
    (((checksOf r).getObjVal? "statuses").toOption.bind (·.getObjValAs? Nat k |>.toOption))
  let merged ← route st (req .get s!"/api/v1/jobs/{id}")
  let some (.ok m) := (← Platform.findJob id).bind (·.review?) | return #["no merged review"]
  -- The person edits one suggestion and writes one of their own.
  let edited := m.comments.map fun (c : InlineComment) =>
    if c.range.startLine == 4 then { c with suggestion := some "def u := 2" } else c
  let drafted := (m.comments.find? (·.range.startLine == 3)).bind fun c =>
    (c.extra.find? (·.1 == Runs.fromRunField)).bind (·.2.getStr?.toOption)
  let forged := s!"{id}/" ++ ((drafted.getD "").splitOn "/").getLastD ""
  let mine : InlineComment := { file := "A.lean", range := { startLine := 3, endLine := 3 }
                                body := "Mine.", suggestion := some "def z := 40"
                                extra := [(Runs.fromRunField, Json.str forged)] }
  let put ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf merged) { m with comments := edited ++ [mine] }.toJson.compress))
  let after ← route st (req .get s!"/api/v1/jobs/{id}")
  let _ ← route st (req .put "/api/v1/repos/acme/widgets"
    "{\"mode\": \"staged\", \"checkSuggestions\": false}")
  let off ← route st (req .get s!"/api/v1/jobs/{id}")
  let verdict := ((((checksOf after).getObjValAs? (Array Json) "suggestions").toOption.getD #[]
    ).find? fun v => (v.getObjValAs? Nat "startLine").toOption == some 2).getD .null
  return checkStatus taken 200 "unchecked, failed last, could not check and unmarked: taken"
    ++ checkEq (statuses merged) [(2, "failed"), (3, "couldNotCheck"), (4, "compiled"),
        (5, "notChecked"), (1, "compiled")]
      "each suggestion the run proposed, by the run's checks; the CRLF one by the CLI's hash"
    ++ checkEq ((checksOf merged).getObjValAs? Bool "agentRan").toOption (some false)
      "the draft itself no agent ran"
    ++ check drafted.isSome "the run's comments name it"
    ++ checkStatus put 200 "the person's edit"
    ++ checkEq (statuses after) [(2, "failed"), (3, "couldNotCheck"), (4, "edited"),
        (5, "notChecked"), (1, "compiled")]
      "the edited one edited; the person's own, none, though its `fromRun` names the job"
    ++ checkEq (count after "compiled", count after "edited", count after "noBuild")
      (some 1, some 1, some 0) "counted by status"
    ++ checkEq ((verdict.getObjValAs? Nat "exitCode").toOption,
        (verdict.getObjValAs? Bool "withHelper").toOption) (some 1, some false)
      "with its exit code"
    ++ check ((verdict.getObjValAs? String "at").toOption.isSome) "and when"
    ++ checkEq (statuses off) [(2, "unknown"), (3, "unknown"), (4, "edited"), (5, "unknown"),
        (1, "unknown")] "a repository that no longer checks suggestions: unknown"

/-- A job's own agent, not fanned out, drafts its suggestions: each shows its check, by the reports
    of the head the job is at — reports from an attempt at an earlier head (its fetch and its
    checks) count for nothing, though the same text was checked then. -/
def theJobsOwnAgentsSuggestions : Test := withTempDb do
  let (svc, st, _, _) ← setUp "{\"mode\": \"staged\", \"checkSuggestions\": true}"
  let made ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field made "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun id .get "")
  let hash (line : Nat) (text : String) := Outcome.suggestionHash "A.lean" line line text
  -- An earlier attempt's, at another head: its fetch, and a check of line 3's text.
  let old (r : Outcome.Report) := Checks.record id none r (headSha := some "0123456789abcdef")
  let _ ← old { kind := .fetchBuild, exitCode := 0, durationMs := 1, errorClass := some "ok"
                hashesSuggestions := true }
  let _ ← old { kind := .trySuggestion, exitCode := 0, durationMs := 1
                suggestionHash := some (hash 3 "def z := 40") }
  let report (body : String) : IO Unit := do
    let _ ← route st (asRun id .post "/outcomes" body)
  report "{\"kind\": \"fetch-build\", \"exitCode\": 0, \"durationMs\": 1, \
\"errorClass\": \"ok\", \"hashesSuggestions\": true}"
  report s!"\{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1, \
\"suggestionHash\": \"{hash 2 "def y := 30"}\"}"
  let sugg (line : Nat) (text : String) : String :=
    s!"\{\"file\": \"A.lean\", \"start_line\": {line}, \"end_line\": {line}, \
\"body\": \"\", \"suggestion\": \"{text}\"}"
  let taken ← route st (asRun id .post "/review" (submission headA (review "comment" "Two."
    [sugg 2 "def y := 30", sugg 3 "def z := 40"])))
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let checks := ((bodyJson job).getObjVal? "checks").toOption.getD .null
  let statuses := ((checks.getObjValAs? (Array Json) "suggestions").toOption.getD #[]).toList.map
    fun v => ((v.getObjValAs? Nat "startLine").toOption.getD 0,
      (v.getObjValAs? String "status").toOption.getD "")
  return checkStatus taken 200 "the agent's review"
    ++ checkEq statuses [(2, "compiled"), (3, "notChecked")]
      "by the job's own agent's checks, of its head only"
    ++ checkEq ((checks.getObjValAs? (Array Json) "builds").toOption.map (·.size)) (some 1)
      "and its build of this head only"

def all : List (String × Test) :=
  [("aPersonReviewsWithoutTheAgent", aPersonReviewsWithoutTheAgent),
   ("theMergeKeepsThePersons", theMergeKeepsThePersons),
   ("anAgentRunOnAPersonsDraft", anAgentRunOnAPersonsDraft),
   ("notesAreGivenToTheAgent", notesAreGivenToTheAgent),
   ("notesCarryToALaterHead", notesCarryToALaterHead),
   ("theMigrationFrom0013", theMigrationFrom0013),
   ("theSummaryIsOnlyOffered", theSummaryIsOnlyOffered),
   ("personEditsFollowTheRun", personEditsFollowTheRun),
   ("aPersonsDraftOutlivesAPush", aPersonsDraftOutlivesAPush),
   ("runsFailAndAreCapped", runsFailAndAreCapped),
   ("notesOnDoneJobsAndUnreadDiffs", notesOnDoneJobsAndUnreadDiffs),
   ("aRunOutlivesAPush", aRunOutlivesAPush),
   ("aRunLeavesThePlatformsJob", aRunLeavesThePlatformsJob),
   ("aRunLearnsItsHeadRepo", aRunLearnsItsHeadRepo),
   ("agentShowLearnsTheHeadRepo", agentShowLearnsTheHeadRepo),
   ("reopeningLearnsTheHeadRepo", reopeningLearnsTheHeadRepo),
   ("checksAreReported", checksAreReported),
   ("theJobsOwnAgentsSuggestions", theJobsOwnAgentsSuggestions),
   ("suggestionsShowTheirChecks", suggestionsShowTheirChecks)]

end DiffReviewerTest.Runs