import Lean.Data.Json
import DiffReviewer.Outcome
import DiffReviewer.Platform

open Lean (Json)

/-!
# The outcomes of a job's build and suggestion checks, as the platform keeps them

What `agent fetch-build` and `agent try-suggestion` report (`DiffReviewer.Outcome`), kept per job
(`check_outcome`, `0018`), and what a job's answer says of them (`checks`): the last fetch of the
build — of the job, and of each fan-out sub-run that fetched one — and how many checks of
suggestions compiled, failed, or could not check. The operator reads there why a suggestion is
"Untested.": the build was not fetched, and why not, or `try-suggestion` could not check it.
-/

namespace DiffReviewer.Checks

open Db.Query.DSL
open Outcome

/-- The most reports a job keeps; one past them is refused. A review checks a few suggestions,
    each perhaps a few times, and fetches its build once a run. -/
def maxPerJob : Nat := 400

/-- One report as kept. -/
structure Recorded where
  report : Report
  subRun : Option String
  createdAt : String
  deriving Repr

private def Recorded.ofRow (r : Store.CheckOutcomeRow) : Option Recorded := do
  let kind ← Kind.ofString? r.kind
  let lines := ((r.lines.bind (Json.parse · |>.toOption)).bind
    (·.getArr? |>.toOption)).map (·.toList.filterMap (·.getStr? |>.toOption))
  return { report := { kind, exitCode := r.exit_code.toNat, durationMs := r.duration_ms.toNat
                       errorClass := r.error_class, lines := lines.getD [] }
           subRun := r.sub_run, createdAt := r.created_at }

/-- The reports of job `jobId`, oldest first. -/
def ofJob (jobId : String) : IO (Array Recorded) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let c ← from Store.CheckOutcomeRow
    guard c.job_id = jobId
    select c
  let rows := rows.qsort fun a b => a.created_at < b.created_at ||
    (a.created_at == b.created_at && a.id < b.id)
  return rows.filterMap Recorded.ofRow

/-- Keep report `r` of job `jobId`, of its sub-run `subRun` when a sub-run's agent sent it; refused
    once the job has `maxPerJob`. -/
def record (jobId : String) (subRun : Option String) (r : Report) : IO (Except String Unit) := do
  let id ← randomHex 8
  let now ← nowIso
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let c ← from Store.CheckOutcomeRow
      guard c.job_id = jobId
      select c
    if rows.size ≥ maxPerJob then
      return .error s!"job {jobId} has {rows.size} reports, the most one job keeps"
    HasModel.save ({ id, job_id := jobId, sub_run := subRun, kind := r.kind.toString
                     exit_code := r.exitCode, duration_ms := r.durationMs
                     error_class := r.errorClass
                     lines := if r.lines.isEmpty then none
                       else some (Json.arr (r.lines.map Json.str).toArray).compress
                     created_at := now } : Store.CheckOutcomeRow)
    return .ok ()

/-- A fetch of the build as a job's answer shows it. -/
def buildJson (r : Recorded) : Json :=
  .mkObj [("subRun", (r.subRun.map Json.str).getD .null), ("exitCode", r.report.exitCode),
          ("durationMs", r.report.durationMs),
          ("errorClass", (r.report.errorClass.map Json.str).getD .null),
          ("lines", .arr (r.report.lines.map Json.str).toArray), ("at", r.createdAt)]

/-- What `recorded` says of a job (`checks`): its last fetch of the build, and each sub-run's, the
    job's first and then by key (`builds`, empty when none was reported), and of the checks of
    suggestions, how many compiled, failed or could not check (`compiled`, `failed`,
    `couldNotCheck`), each run of `try-suggestion` counted. -/
def summaryJson (recorded : Array Recorded) : Json := Id.run do
  let mut latest : Array Recorded := #[]
  let mut compiled := 0
  let mut failed := 0
  let mut couldNot := 0
  for r in recorded do
    match r.report.kind with
    | .fetchBuild => latest := (latest.filter (·.subRun != r.subRun)).push r
    | .trySuggestion =>
      match Check.ofExit r.report.exitCode with
      | .compiled => compiled := compiled + 1
      | .failed => failed := failed + 1
      | .couldNotCheck => couldNot := couldNot + 1
  let builds := latest.qsort fun a b => match a.subRun, b.subRun with
    | none, some _ => true
    | some x, some y => x < y
    | _, _ => false
  return .mkObj [("builds", .arr (builds.map buildJson)), ("compiled", compiled),
                 ("failed", failed), ("couldNotCheck", couldNot)]

/-- `checks` of `job`, whose repository checks suggestions when `checkSuggestions`: what its
    reports say (`summaryJson`), or `null` where there is nothing to say — a job of another kind
    than a review, or one with no report that its repository does not check suggestions on, or
    that no agent ran (a person's draft, whose agent runs are jobs of their own). -/
def jobJson (job : Job) (checkSuggestions : Bool) : IO Json := do
  unless job.isReview do return .null
  let recorded ← ofJob job.id
  let ran := job.attempts > 0 || job.queueEntry.isSome
  if recorded.isEmpty && !(checkSuggestions && ran) then return .null
  return summaryJson recorded

end DiffReviewer.Checks