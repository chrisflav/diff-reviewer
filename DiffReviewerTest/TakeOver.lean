import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Runs
import DiffReviewerTest.Fanout
import DiffReviewerTest.FakeGit

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Runs (setUp openReview asRun comment review has commentsOf)

/-!
# Taking over the agent's review, against fakes

The platform's review of pull request 7 at `headA`, discovery's or one asked for with the agent,
taken over by a person while it is pending, queued or running: their draft is made, and the job,
left as it was on orchestra, becomes its agent run.
-/

namespace DiffReviewerTest.TakeOver

/-- Take over job `id`, read at `version`. -/
def takeOver (st : State) (id : String) (version : Nat) : IO Reply :=
  route st (req .post s!"/api/v1/jobs/{id}/take-over" s!"\{\"version\": {version}}")

/-- The platform's review of pull request 7 at `headA`, queued by discovery. -/
def queuedByDiscovery (svc : Workers.Services) : IO (Option Job) := do
  Workers.discover svc
  Workers.queuePending svc
  return (← Platform.jobsOfPull "acme" "widgets" 7).find? fun j =>
    j.headSha == some headA && !j.byPerson && !j.isRun

/-- The bodies of a job reply's comments, each with whether the agent proposed it. -/
def bodiesOf (r : Reply) : List (String × Bool) :=
  (commentsOf r).toList.map fun c =>
    ((c.getObjValAs? String "body").toOption.getD "",
     (c.getObjValAs? String "origin").toOption == some "agent")

/-- The agent runs a job reply lists. -/
def runsOf (r : Reply) : Array Json :=
  ((bodyJson r).getObjValD "agentRuns").getArr?.toOption.getD #[]

/-- A queued review taken over: a person's draft at its head, editable at once, the job its agent
    run — still queued, on orchestra as it was, nothing cancelled or queued again. Its agent
    submits as the job it was given, and the review goes into the draft beside the person's.
    Taking it over again answers the same draft; the pull request's review is the draft. -/
def aQueuedReviewIsTakenOver : Test := withTempDb do
  let (svc, st, orch, _) ← setUp "{\"mode\": \"direct\", \"autoReview\": true}"
  let some job ← queuedByDiscovery svc | return #["discovery made no job"]
  let queuedBefore := (← orch.queued.get).size
  let editAgents ← route st (req .put s!"/api/v1/jobs/{job.id}/review"
    (reviewBody job.version fine))
  let taken ← takeOver st job.id job.version
  let draft := (field taken "id").getD ""
  let again ← takeOver st job.id job.version
  let some run ← Platform.findJob job.id | return #["the job is gone"]
  let written ← route st (req .put s!"/api/v1/jobs/{draft}/review"
    (reviewBody (versionOf taken) (review "request_changes" "Mine." [comment 2 "Why 3?"])))
  let early ← route st (req .post s!"/api/v1/jobs/{draft}/runs"
    s!"\{\"version\": {versionOf written}}")
  let opened ← route st (req .post "/api/v1/open" "{\"ref\": \"acme/widgets#7\"}")
  let shown ← route st (asRun job.id .get "")
  let done ← route st (asRun job.id .post "/review" (submission headA
    (review "approve" "Theirs." [comment 2 "why 3", comment 4 "Name w better."])))
  let merged ← route st (req .get s!"/api/v1/jobs/{draft}")
  let some after ← Platform.findJob job.id | return #["the job is gone"]
  let listed := runsOf merged
  return checkStatus editAgents 409 "the queued review is not edited"
    ++ checkStatus taken 201 "taken over"
    ++ checkEq (field taken "status") (some "draft") "into a draft"
    ++ checkEq (field taken "startedBy") (some "person") "the person's"
    ++ checkEq (field taken "headSha") (some headA) "at the job's head"
    ++ checkEq (field taken "title") (some "Add widgets") "with its title"
    ++ checkStatus again 200 "taken over again"
    ++ checkEq (field again "id") (some draft) "the same draft"
    ++ checkEq run.runFor (some draft) "the job is the draft's run"
    ++ check run.takenOverAt.isSome "taken over, and when"
    ++ checkEq run.statusRaw "queued" "still queued"
    ++ checkEq (run.queueEntry, run.attempts) (job.queueEntry, job.attempts)
        "on orchestra as it was"
    ++ checkEq (← orch.cancelled.get).size 0 "nothing cancelled"
    ++ checkEq (← orch.queued.get).size queuedBefore "nor queued again"
    ++ checkStatus written 200 "the person writes the draft at once"
    ++ checkStatus early 409 "no run of the draft while the one taken over is under way"
    ++ checkEq (field opened "id") (some draft) "the pull request's review is the draft"
    ++ checkStatus shown 200 "the agent is shown the job"
    ++ checkStatus done 200 "and submits as it"
    ++ checkEq after.statusRaw "merged" "the run is merged"
    ++ checkEq (bodiesOf merged) [("Why 3?", false), ("Name w better.", true)]
        "the person's comment, the agent's beside it, its repeat left out"
    ++ checkEq (field merged "status") (some "draft") "a draft, not posted in a direct repository"
    ++ checkEq (listed.map (·.getObjValAs? String "id" |>.toOption)) #[some job.id]
        "the draft lists its run"
    ++ check (listed.all fun r => (r.getObjValAs? String "takenOverAt").isOk)
        "taken over, it says"

/-- A running review taken over: the agent, already at work, submits into the draft. A run taken
    over is not counted among the runs started on the draft in a day. -/
def aRunningReviewIsTakenOver : Test := withTempDb do
  let (svc, st, _, _) ← setUp "{\"mode\": \"staged\", \"autoReview\": true}"
  let some job ← queuedByDiscovery svc | return #["discovery made no job"]
  let shown ← route st (asRun job.id .get "")
  let some running ← Platform.findJob job.id | return #["the job is gone"]
  let taken ← takeOver st job.id running.version
  let draft := (field taken "id").getD ""
  let done ← route st (asRun job.id .post "/review" (submission headA
    (review "comment" "Theirs." [comment 4 "Name w better."])))
  let merged ← route st (req .get s!"/api/v1/jobs/{draft}")
  let start : IO Reply := do
    let now ← route st (req .get s!"/api/v1/jobs/{draft}")
    route st (req .post s!"/api/v1/jobs/{draft}/runs" s!"\{\"version\": {versionOf now}}")
  let mut more : Array Reply := #[]
  for _ in [0:Runs.maxRunsPerDay] do
    let s ← start
    more := more.push s
    let _ ← Platform.updateJob ((field s "id").getD "") fun r =>
      .ok { r with statusRaw := "failed" }
  let capped ← start
  return checkStatus shown 200 "the agent at work"
    ++ checkEq running.statusRaw "running" "running"
    ++ checkStatus taken 201 "taken over"
    ++ checkStatus done 200 "the agent's submission"
    ++ checkEq (bodiesOf merged) [("Name w better.", true)] "in the draft, the agent's"
    ++ checkEq (more.map (·.status.toCode.toNat)) (List.replicate Runs.maxRunsPerDay 201).toArray
        "as many runs started as on any draft"
    ++ checkStatus capped 429 "and no more"

/-- A pending review — not yet on orchestra — taken over: queued afterwards as the draft's run.
    The notes written on it are the draft's, and its next run's. -/
def aPendingReviewIsTakenOver : Test := withTempDb do
  let (svc, st, orch, _) ← setUp
  let made ← route st (req .post "/api/v1/jobs" s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \
\"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field made "id").getD ""
  let note ← route st (req .post s!"/api/v1/jobs/{id}/notes"
    s!"\{\"version\": {versionOf made}, \"scope\": \"run\", \"body\": \"Is z needed?\"}")
  let taken ← takeOver st id (versionOf made)
  let draft := (field taken "id").getD ""
  let notesOfDraft ← route st (req .get s!"/api/v1/jobs/{draft}/notes")
  Workers.queuePending svc
  let some queued ← Platform.findJob id | return #["the job is gone"]
  let shown ← route st (asRun id .get "")
  let done ← route st (asRun id .post "/review" (submission headA
    (review "comment" "Theirs." [comment 4 "Name w better."])))
  let merged ← route st (req .get s!"/api/v1/jobs/{draft}")
  let notes := ((bodyJson notesOfDraft).getObjValD "items").getArr?.toOption.getD #[]
  return checkEq (field made "status") (some "pending") "a review asked for with the agent"
    ++ checkStatus note 201 "a note on it"
    ++ checkStatus taken 201 "taken over while pending"
    ++ checkEq queued.statusRaw "queued" "then queued"
    ++ checkEq queued.runFor (some draft) "as the draft's run"
    ++ checkEq (← orch.queued.get).size 1 "once"
    ++ checkStatus shown 200 "shown to its agent"
    ++ check (!has (bodyJson shown).compress "Is z needed?")
        "which is not given the note for the draft's next run"
    ++ checkStatus done 200 "its submission"
    ++ checkEq (bodiesOf merged) [("Name w better.", true)] "in the draft"
    ++ checkEq (notes.map (·.getObjValAs? String "body" |>.toOption)) #[some "Is z needed?"]
        "the note is the draft's"

/-- What is not taken over: a review whose agent's review is in, a person's draft, an agent run,
    another kind, a job read at another version, one not there. A failed run taken over leaves the
    draft, which runs the agent again. -/
def whatIsNotTakenOver : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let made ← route st (req .post "/api/v1/jobs" s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \
\"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field made "id").getD ""
  let stale ← takeOver st id (versionOf made + 1)
  let badBody ← route st (req .post s!"/api/v1/jobs/{id}/take-over" "{}")
  let missing ← takeOver st "nope" 1
  Workers.queuePending svc
  let _ ← route st (asRun id .get "")
  let _ ← route st (asRun id .post "/review" (submission headA fine))
  let some drafted ← Platform.findJob id | return #["the job is gone"]
  let done ← takeOver st id drafted.version
  let opened ← openReview st
  let person := (field opened "id").getD ""
  let persons ← takeOver st person (versionOf opened)
  let started ← route st (req .post s!"/api/v1/jobs/{person}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  let some r ← Platform.findJob run | return #["the run is gone"]
  let ofRun ← takeOver st run r.version
  let some repo ← Platform.findRepo "acme" "widgets" | return #["the repository is gone"]
  let other ← Platform.createJob repo 7 (some headA)
  let _ ← Platform.updateJob other.id fun j => .ok { j with kindRaw := some "calibration" }
  let some cal ← Platform.findJob other.id | return #["the job is gone"]
  let ofCalibration ← takeOver st cal.id cal.version
  -- A second platform review of the head, taken over into the person's draft with a run under way.
  let second ← Platform.createJob repo 7 (some headA)
  let busy ← takeOver st second.id second.version
  let _ ← Platform.updateJob run fun j => .ok { j with statusRaw := "failed" }
  let intoMine ← takeOver st second.id second.version
  let _ ← Platform.updateJob second.id fun j => .ok { j with statusRaw := "failed" }
  let after ← route st (req .get s!"/api/v1/jobs/{person}")
  let again ← route st (req .post s!"/api/v1/jobs/{person}/runs"
    s!"\{\"version\": {versionOf after}}")
  let runs := runsOf after
  return checkStatus stale 409 "read at another version"
    ++ checkStatus badBody 400 "no version"
    ++ checkStatus missing 404 "no such job"
    ++ checkEq drafted.statusRaw "draft" "the agent's review in"
    ++ checkStatus done 409 "is reviewed as it is"
    ++ checkStatus persons 409 "a person's draft is theirs already"
    ++ checkStatus ofRun 409 "an agent run"
    ++ checkStatus ofCalibration 409 "a calibration job"
    ++ checkStatus busy 409 "the person's draft of the head has a run under way"
    ++ checkStatus intoMine 200 "once it has none, the job is taken into that draft"
    ++ checkEq (field intoMine "id") (some person) "the person's own"
    ++ checkEq (field after "status") (some "draft") "a failed run leaves the draft"
    ++ check (runs.any fun j => (j.getObjValAs? String "id").toOption == some second.id &&
        (j.getObjValAs? String "status").toOption == some "failed") "the run shows failed"
    ++ checkStatus again 201 "and the agent is run again"

/-- Two take-overs at once make one draft. -/
def twoTakeOversMakeOneDraft : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let made ← route st (req .post "/api/v1/jobs" s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \
\"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field made "id").getD ""
  let tasks ← (List.range 4).mapM fun _ => IO.asTask (takeOver st id (versionOf made))
  let mut ids : Array (Option String) := #[]
  let mut codes : Array Nat := #[]
  for t in tasks do
    match ← IO.wait t with
    | .ok r =>
      ids := ids.push (field r "id")
      codes := codes.push r.status.toCode.toNat
    | .error e => return #[s!"a take-over threw: {e}"]
  let drafts := (← Platform.jobsOfPull "acme" "widgets" 7).filter (·.byPerson)
  return checkEq drafts.size 1 "one draft"
    ++ check (ids.all (· == drafts[0]?.map (·.id))) "every take-over answers it"
    ++ checkEq (codes.filter (· == 201)).size 1 "made once"

/-- A fanned-out review taken over once a sub-run is in: the others submit as before, and the merge
    of all of them goes into the draft. -/
def aFanoutIsTakenOverMidway : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let svc ← services gh orch (← IO.mkRef #[])
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  let id ← DiffReviewerTest.Fanout.fannedRepo st
  Workers.queuePending svc
  let a (sub : String) (r : Req) := route st (DiffReviewerTest.Fanout.asJob r s!"{id}{sub}")
  let c (line : Nat) (body category : String) : String :=
    DiffReviewerTest.Fanout.commentJson line line body category "minor"
  let submit (sub : String) (comments : List String) : IO Reply := do
    let _ ← a sub (agentReq .get "")
    a sub (agentReq .post "/review" (submission jobHead
      (DiffReviewerTest.Fanout.reviewJson "comment" "x" comments) "\"feature\""))
  let first ← submit ".correctness" [c 4 "Wrong." "correctness"]
  let some job ← Platform.findJob id | return #["the job is gone"]
  let taken ← takeOver st id job.version
  let draft := (field taken "id").getD ""
  let second ← submit ".naming" [c 8 "Rename." "naming"]
  let third ← submit ".default" []
  let merged ← route st (req .get s!"/api/v1/jobs/{draft}")
  let some after ← Platform.findJob id | return #["the job is gone"]
  return checkStatus first 200 "one sub-run in"
    ++ checkEq job.statusRaw "running" "the job running"
    ++ checkStatus taken 201 "taken over"
    ++ checkStatus second 200 "the next sub-run submits"
    ++ checkStatus third 200 "and the last"
    ++ checkEq after.statusRaw "merged" "the job is merged"
    ++ checkEq ((bodiesOf merged).map (·.1) |>.mergeSort (· ≤ ·)) ["Rename.", "Wrong."]
        "every sub-run's comments in the draft"
    ++ check ((bodiesOf merged).all (·.2)) "as the agent's"

/-- Discovery after a take-over: the job is a run, the pull request the person's. The head is held,
    nothing more is spent of the day's cap, the job is no longer what found the pull request, and
    a push retires neither. -/
def discoveryCountsTheDraft : Test := withTempDb do
  let (svc, st, _, gh) ← setUp "{\"mode\": \"staged\", \"autoReview\": true}"
  let some job ← queuedByDiscovery svc | return #["discovery made no job"]
  let since := isoOfEpoch 0
  let spentBefore ← Fanout.reviewSpend "acme" "widgets" since
  let foundBefore := Inbox.foundJob (← Platform.jobsOfPull "acme" "widgets" 7)
  let taken ← takeOver st job.id job.version
  let draft := (field taken "id").getD ""
  Workers.discover svc
  let jobs ← Platform.jobsOfPull "acme" "widgets" 7
  let spentAfter ← Fanout.reviewSpend "acme" "widgets" since
  gh.pulls.set #[pull7 headB]
  Workers.discover svc
  let some run ← Platform.findJob job.id | return #["the job is gone"]
  let some mine ← Platform.findJob draft | return #["the draft is gone"]
  return checkEq (foundBefore.map (·.id)) (some job.id) "found by discovery's job"
    ++ checkEq jobs.size 2 "no other review of the head"
    ++ checkEq spentAfter spentBefore "the draft spends nothing of the cap"
    ++ checkEq ((Inbox.foundJob jobs).map (·.id)) none "the pull request is no longer found"
    ++ checkEq run.ruleId job.ruleId "though the job keeps its rule"
    ++ checkEq (run.statusRaw, mine.statusRaw) ("queued", "draft") "a push retires neither"

def all : List (String × Test) :=
  [("aQueuedReviewIsTakenOver", aQueuedReviewIsTakenOver),
   ("aRunningReviewIsTakenOver", aRunningReviewIsTakenOver),
   ("aPendingReviewIsTakenOver", aPendingReviewIsTakenOver),
   ("whatIsNotTakenOver", whatIsNotTakenOver),
   ("twoTakeOversMakeOneDraft", twoTakeOversMakeOneDraft),
   ("aFanoutIsTakenOverMidway", aFanoutIsTakenOverMidway),
   ("discoveryCountsTheDraft", discoveryCountsTheDraft)]

end DiffReviewerTest.TakeOver