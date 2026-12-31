import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.FakeGit
import DiffReviewerTest.Fanout

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Fanout (asJob commentJson reviewJson has strOf)

/-!
# Reviews by subagents, and the runs' budgets, against fakes

A repository whose `feature` type reviews by subagents (`subagents: true`), fixed as its type: a
job is one run, queued with the budget of a review by subagents and told how to run them; any
other run is queued with the ordinary budget; and a budget orchestra refuses is asked again without.
-/

namespace DiffReviewerTest.Subagents

/-- A rubric whose `feature` type reviews by subagents over a concern and a category, and fans out
    too, which `subagents` wins over. -/
def subagentRubric : String :=
  "{\"defaultRubric\": \"Be careful.\", \"prTypes\": [\
{\"name\": \"feature\", \"subagents\": true, \"fanout\": true, \"description\": \"New things.\", \
\"categories\": [{\"name\": \"naming\", \"description\": \"Against the naming convention.\"}], \
\"concerns\": [{\"name\": \"correctness\", \"note\": \"Mind the bounds.\"}]}, \
{\"name\": \"refactor\", \"categories\": [{\"name\": \"loss\"}]}], \
\"concerns\": [{\"name\": \"correctness\", \"description\": \"Wrong.\", \
\"rubric\": \"1. Check every bound.\"}]}"

/-- A staged repository under `rubric`, `feature` fixed unless `repo` says otherwise, and a job for
    pull request 7; its id. -/
def subagentRepo (st : State) (rubric : String := subagentRubric)
    (repo : String := "{\"mode\": \"staged\", \"prType\": \"feature\"}") : IO String := do
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" rubric
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" repo)
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{jobHead}\"}")
  return (field job "id").getD ""

/-- The fakes, with `queue` wrapped by `wrap`: a services and a state. -/
def setUp (wrap : Orchestra.Client → Orchestra.Client := id) :
    IO (FakeOrchestra × Workers.Services × State) := do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some gh.client) (some (wrap orch.client)) (fun _ => pure ())
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  return (orch, svc, ← State.new cfg svc)

/-- The key is `subagents`, on a type and on the document, in JSON and in the files; with
    `fanout` too, it wins: no fan-out, one run by subagents of the type's categories. -/
def theKeyIsRead : Test := do
  let some doc := (Json.parse subagentRubric).toOption.bind
      (fun j => (Rubric.ofJson j ["version"]).toOption)
    | return #["the rubric does not read"]
  let back := (Rubric.ofJson doc.toJson).toOption
  let files := RubricFiles.render doc ""
  let typeFile := (files.find? (·.path == "types/feature.md")).map (·.content)
  let read := (RubricFiles.parseDir files).toOption
  let plain (t : PrType) : PrType := { t with subagents := false, fanout := false }
  let wide := { doc with subagents := true, prTypes := doc.prTypes.map plain }
  let mdFile := ((RubricFiles.render wide "").find? (·.path == "rubric.md")).map (·.content)
  return checkEq ((doc.findType? "feature").map (·.subagents)) (some true) "a type's key"
    ++ checkEq back (some doc) "written back as read"
    ++ check (typeFile.any (has · "subagents: true")) s!"in a type's front matter: {typeFile}"
    ++ check (mdFile.any (has · "subagents: true")) s!"and the document's: {mdFile}"
    ++ checkEq (read.map (·.rubric.prTypes.map (·.subagents))) (some [true, false])
        "read from the files"
    ++ checkEq (doc.fanoutPlan (some "feature")) none "with fanout too, there is no fan-out"
    ++ checkEq ((doc.subagentPlan (some "feature")).map (·.categories.map (·.name)))
        (some ["naming", "correctness"]) "but subagents over the type's categories"
    ++ checkEq (doc.subagentPlan (some "refactor")) none "not for another type"
    ++ checkEq ((wide.subagentPlan none).map (·.prType)) (some none)
        "the document's: of the type the agent picks"

/-- Budgets in USD, and orchestra's refusals of them, as its `SpawnPolicy.resolve` words them. -/
def budgetsAreSent : Test := do
  let r : Orchestra.QueueRequest :=
    { prompt := "p", goal := "g", upstream := "a/b", issueNumber := some 1, externalId := "x"
    , budget := some 1200 }
  let refused := "orchestra answered 400: budget 12.000000 is over the 3.000000 client \
'diff-reviewer' may queue"
  let none' := "orchestra answered 400: client 'diff-reviewer' may not choose the budget of a \
task it queues, only inherit orchestra's default; no 'max_budget' is set in its queue_policy"
  return checkEq ((r.toJson.getObjVal? "budget").toOption.map (·.compress)) (some "12")
      "the budget, in USD"
    ++ checkEq ({ r with budget := none }.toJson.getObjVal? "budget" |>.toOption) none
        "or none"
    ++ checkEq (["3", "2.5", "$12", "0.01", "12.50"].map Orchestra.centsOf?)
        [some 300, some 250, some 1200, some 1, some 1250] "dollars read"
    ++ checkEq (["0", "1.234", "x", "", "1.2.3"].map Orchestra.centsOf?)
        [none, none, none, none, none] "and refused"
    ++ checkEq ([refused, none'].map Orchestra.budgetRefusal) [true, true]
        "a refusal of the budget"
    ++ checkEq (Orchestra.budgetRefusal "orchestra answered 400: repository x is not allowed")
        false "is told from another"
    ++ checkEq ([300, 1200, 250].map Orchestra.dollarsText) ["$3", "$12", "$2.50"] "said"

/-- A review by subagents is one run, queued with their budget and told how to run them: one a
    part, the build fetched once before, a fixed shape back, then composed; its notes name their
    parts. An ordinary review is queued with the ordinary budget. -/
def aReviewBySubagents : Test := withTempDb do
  let (orch, svc, st) ← setUp
  let id ← subagentRepo st
  Workers.queuePending svc
  let queued ← orch.queued.get
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let shown ← route st (asJob (agentReq .get "") id)
  let said := (field shown "instructions").getD ""
  let send (notes : String) : IO Reply := route st (asJob (agentReq .post "/review"
    (s!"\{\"headSha\": \"{jobHead}\", \"prType\": \"feature\", \"review\": \
{reviewJson "comment" "Fine." [commentJson 4 4 "Off by one." "correctness" "major"]}, \
\"notes\": [{notes}]}")) id)
  let wrongPart ← send "{\"body\": \"Not built.\", \"part\": \"style\"}"
  let done ← send "{\"body\": \"Not built.\", \"part\": \"correctness\"}"
  let notes := ((bodyJson (← route st (req .get s!"/api/v1/jobs/{id}/notes"))).getObjValD
    "items").getArr?.toOption.getD #[]
  return checkEq (queued.map (·.externalId)) #[id] "one run, not a fan-out"
    ++ checkEq (queued.map (·.budget)) #[some 1200] "with the budget of subagents"
    ++ checkEq ((bodyJson job).getObjValD "subagents") (Json.bool true) "the job says so"
    ++ checkEq ((bodyJson job).getObjValD "runBudget" |>.compress) "12" "and its budget"
    ++ checkEq ((bodyJson shown).getObjValD "subagents") (Json.bool true) "the run is told"
    ++ check (has said "# Reviewing by subagents") "how to review by subagents"
    ++ check (has said "`naming`, `correctness` (a concern: its rubric is above)")
        s!"its parts, the concern marked: {said}"
    ++ check (has said "no subagent runs `agent fetch-build`") "the build is fetched once"
    ++ check (has said "\"checked\"") "a fixed shape back"
    ++ check (has said "Keep each comment's part as its `category`") "then composed"
    ++ check (has said "with `\"part\"`") "its notes marked by part"
    ++ checkStatus wrongPart 400 "a note of no part of it"
    ++ checkStatus done 200 s!"the review with its note: {textOf done}"
    ++ checkEq (notes.map (strOf · "part")) #[some "correctness"] "the note keeps its part"
  where textOf (r : Reply) : String := String.fromUTF8! r.body

/-- A type that does not review by subagents: one run at the ordinary budget, not told of them, and
    a note naming a part refused. A fan-out's sub-runs are queued at the ordinary budget each. -/
def ordinaryRuns : Test := withTempDb do
  let (orch, svc, st) ← setUp
  let id ← subagentRepo st (repo := "{\"mode\": \"staged\", \"prType\": \"refactor\"}")
  Workers.queuePending svc
  let shown ← route st (asJob (agentReq .get "") id)
  let part ← route st (asJob (agentReq .post "/review"
    (s!"\{\"headSha\": \"{jobHead}\", \"prType\": \"refactor\", \"review\": \
{reviewJson "comment" "Fine." []}, \"notes\": [\{\"body\": \"Hm.\", \"part\": \"loss\"}]}")) id)
  let (fanOrch, fanSvc, fanSt) ← setUp
  let fanned ← DiffReviewerTest.Fanout.fannedRepo fanSt
  Workers.queuePending fanSvc
  let fanJob ← route fanSt (req .get s!"/api/v1/jobs/{fanned}")
  return checkEq ((← orch.queued.get).map (·.budget)) #[some 300] "the ordinary budget"
    ++ checkEq ((bodyJson shown).getObjValD "subagents") (Json.bool false) "not by subagents"
    ++ check (!has ((field shown "instructions").getD "") "Reviewing by subagents")
        "and not told of them"
    ++ checkStatus part 400 "a note naming a part"
    ++ checkEq ((← fanOrch.queued.get).map (·.budget)) #[some 300, some 300, some 300]
        "each sub-run of a fan-out"
    ++ checkEq ((bodyJson fanJob).getObjValD "runBudget" |>.compress) "3" "the job says so"

/-- Orchestra refusing a budget over its client's ceiling: the run is asked again with none, as
    one agent, and the job says why; one under the ceiling is kept. -/
def aBudgetOverTheCeiling : Test := withTempDb do
  let ceiling (c : Orchestra.Client) : Orchestra.Client :=
    { c with queue := fun r =>
        if r.budget.any (· > 300) then
          return .error (.refused s!"orchestra answered 400: budget 12.000000 is over the \
3.000000 client 'diff-reviewer' may queue")
        else c.queue r }
  let (orch, svc, st) ← setUp ceiling
  let id ← subagentRepo st
  Workers.queuePending svc
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let shown ← route st (asJob (agentReq .get "") id)
  return checkEq ((← orch.queued.get).map (·.budget)) #[none] "asked again with no budget"
    ++ checkEq (field job "status") (some "queued") "and queued"
    ++ checkEq ((bodyJson job).getObjValD "subagents") (Json.bool false) "to review as one agent"
    ++ checkEq ((bodyJson job).getObjValD "runBudget") Json.null "at a budget not known here"
    ++ check ((field job "budgetNote").any fun n => has n "refused the budget of $12" &&
        has n "not by subagents") s!"which it says: {field job "budgetNote"}"
    ++ check (!has ((field shown "instructions").getD "") "Reviewing by subagents")
        "the run is not told of subagents"

/-- An eval review counts as one run under a rubric of subagents, and is queued as theirs. -/
def evalsCountOne : Test := do
  let some doc := (Json.parse subagentRubric).toOption.bind
      (fun j => (Rubric.ofJson j ["version"]).toOption)
    | return #["the rubric does not read"]
  let repo : Repo := { owner := "acme", name := "widgets", prType := some "feature"
                       createdAt := "2026-01-01T00:00:00Z" }
  return checkEq (Eval.fanoutWeight repo (some doc)) 1 "one run, not a fan-out's"
    ++ checkEq ((repo.subagentPlan doc).map (·.prType)) (some (some "feature")) "by subagents"

/-- A database from before the budgets, at migration 29, opens; its jobs say none. -/
def migratedFrom29 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 29) 0
  let _ ← Platform.listJobs
  return checkEq (Store.migrations.length) 33
    "the budgets' migration, then the review actions', the eval models' and the take-over's"

def all : List (String × Test) :=
  [("theKeyIsRead", theKeyIsRead),
   ("budgetsAreSent", budgetsAreSent),
   ("aReviewBySubagents", aReviewBySubagents),
   ("ordinaryRuns", ordinaryRuns),
   ("aBudgetOverTheCeiling", aBudgetOverTheCeiling),
   ("evalsCountOne", evalsCountOne),
   ("theMigrationFrom0029", migratedFrom29)]

end DiffReviewerTest.Subagents