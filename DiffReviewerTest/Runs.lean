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
    severe; the summary and decision the agent's until the person wrote one, offered after. -/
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
    ++ checkEq ((summary m).getObjValAs? Bool "taken" |>.toOption) (some false) "not taken"
    ++ checkEq ((summary m).getObjValAs? Nat "repeats" |>.toOption) (some 1) "one repeat"
    ++ checkEq (blank.body, blank.decision) ("Theirs.", Decision.approve)
        "the agent's, while the person has written neither"
    ++ checkEq ((summary blank).getObjValAs? Bool "taken" |>.toOption) (some true) "taken"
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
    ++ checkEq ((revs.find? (·.version == versionOf merged)).map (·.author)) (some "agent")
        "the merge, a revision by the agent"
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
  let given := (bodyJson shown).getObjValD "operatorNotes"
  let givenNotes := given.getArr?.toOption.getD #[]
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
  let given := ((bodyJson shown).getObjValD "operatorNotes").getArr?.toOption.getD #[]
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
    ++ checkEq ((given.filterMap (·.getObjValAs? String "body" |>.toOption)).qsort (· < ·)).toList
        ["Changed lines.", "Kept lines."] "the notes of scope all, not the other job's run note"
    ++ checkEq ((byBody given "Changed lines.").bind outdated) (some true)
        "an anchor whose lines changed is outdated"
    ++ checkEq ((byBody given "Kept lines.").bind outdated) (some false)
        "one whose lines are as they were is not"
    ++ checkEq (((byBody given "Changed lines.").map (·.getObjValD "anchor")).bind
        (·.getObjValAs? Nat "startLine" |>.toOption)) (some 2) "not moved"
    ++ checkEq ((byBody items "Changed lines.").bind outdated) (some true)
        "the new job's page says so too"
    ++ check ((byBody items "Only for this job.").isNone) "and lists no other job's run note"
    ++ check auto.isNone "discovery makes no job of a head with a person's review"
    ++ checkEq given.size 2 "both given"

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

def all : List (String × Test) :=
  [("aPersonReviewsWithoutTheAgent", aPersonReviewsWithoutTheAgent),
   ("theMergeKeepsThePersons", theMergeKeepsThePersons),
   ("anAgentRunOnAPersonsDraft", anAgentRunOnAPersonsDraft),
   ("notesAreGivenToTheAgent", notesAreGivenToTheAgent),
   ("notesCarryToALaterHead", notesCarryToALaterHead),
   ("theMigrationFrom0013", theMigrationFrom0013)]

end DiffReviewerTest.Runs