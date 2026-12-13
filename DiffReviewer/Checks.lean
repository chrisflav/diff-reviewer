import Lean.Data.Json
import DiffReviewer.Outcome
import DiffReviewer.Platform

open Lean (Json)

/-!
# The outcomes of a job's build and suggestion checks, as the platform keeps them

What `agent fetch-build`, `agent try-suggestion` and `agent try-lean` report
(`DiffReviewer.Outcome`), kept per job (`check_outcome`, `0018`, `0020`), and what a job's answer
says of them (`checks`): the last fetch of the build — of the job, and of each fan-out sub-run that
fetched one — how many checks of suggestions compiled, failed, or could not check, and as many of
`try-lean`'s scratch files. The operator reads there why a suggestion is "Untested.": the build
was not fetched, and why not, or `try-suggestion` could not check it.

`agent submit` is held to them (`refusals`), where the repository checks suggestions: once the
run's last fetch succeeded, every suggestion must be one whose last `try-suggestion` — of the same
file, lines and text, by `Outcome.suggestionHash` — compiled, or could not check and says
"Untested."; once it failed, every suggestion says "Untested.". A run is the job's own, or one
fan-out sub-run's, from its last fetch on. A run whose fetch came of an older CLI, which hashes no
suggestion (`Outcome.Report.hashesSuggestions`), or that reported no fetch at all, is not held
to anything; nor is one that reached the most reports a run keeps (`maxPerRun`), past which a
check is not kept and so cannot be held against.
-/

namespace DiffReviewer.Checks

open Db.Query.DSL
open Outcome

/-- The most reports of each class (`Class`) a run keeps — the job's own, or one fan-out
    sub-run's; one past them is refused. A review checks a few suggestions, each perhaps a few
    times, and fetches its build once a run. -/
def maxPerRun : Nat := 400

/-- What a report is counted against `maxPerRun` as: the build and the checks of suggestions,
    which `agent submit` is held to, or `try-lean`'s, which it is not — so that claims tested
    never crowd out the checks of suggestions. -/
inductive Class where
  | suggestions
  | lean
  deriving BEq

def Class.of : Kind → Class
  | .tryLean => .lean
  | _ => .suggestions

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
                       errorClass := r.error_class, lines := lines.getD []
                       suggestionHash := r.suggestion_hash
                       hashesSuggestions := r.hashes_suggestions.getD false }
           subRun := r.sub_run, createdAt := r.created_at }

/-- The reports of job `jobId`, oldest first: by when they were kept, to the second, and within
    a second by their ids, which since `0020` begin with their number in the job (`record`), so
    that a check and the one after it in the same second keep their order — what `agent submit`
    reads as the last check of a suggestion. -/
def ofJob (jobId : String) : IO (Array Recorded) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let c ← from Store.CheckOutcomeRow
    guard c.job_id = jobId
    select c
  let rows := rows.qsort fun a b => a.created_at < b.created_at ||
    (a.created_at == b.created_at && a.id < b.id)
  return rows.filterMap Recorded.ofRow

/-- Keep report `r` of job `jobId`, of its sub-run `subRun` when a sub-run's agent sent it; refused
    once that run has `cap` (`maxPerRun`) of its class (`Class`). Its id is its number in the
    job, then random digits. -/
def record (jobId : String) (subRun : Option String) (r : Report) (cap : Nat := maxPerRun) :
    IO (Except String Unit) := do
  let random ← randomHex 6
  let now ← nowIso
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let c ← from Store.CheckOutcomeRow
      guard c.job_id = jobId
      select c
    -- Its number in the job first, zero-padded: ids sort as the reports came (`ofJob`).
    let n := toString rows.size
    let id := "".pushn '0' (6 - n.length) ++ n ++ random
    let same := rows.filter fun row => row.sub_run == subRun &&
      ((Kind.ofString? row.kind).map Class.of) == some (Class.of r.kind)
    if same.size ≥ cap then
      return .error s!"{(subRun.map (s!"sub-run " ++ ·)).getD s!"job {jobId}"} has {same.size} \
reports of this kind, the most one run keeps"
    HasModel.save ({ id, job_id := jobId, sub_run := subRun, kind := r.kind.toString
                     exit_code := r.exitCode, duration_ms := r.durationMs
                     error_class := r.errorClass
                     lines := if r.lines.isEmpty then none
                       else some (Json.arr (r.lines.map Json.str).toArray).compress
                     created_at := now, suggestion_hash := r.suggestionHash
                     hashes_suggestions :=
                       if r.kind == .fetchBuild then some r.hashesSuggestions else none
                     } : Store.CheckOutcomeRow)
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
    `couldNotCheck`), each run of `try-suggestion` counted; and the same of `try-lean`'s
    (`tryLean`). -/
def summaryJson (recorded : Array Recorded) : Json := Id.run do
  let mut latest : Array Recorded := #[]
  let mut compiled := 0
  let mut failed := 0
  let mut couldNot := 0
  let mut lean : Nat × Nat × Nat := (0, 0, 0)
  for r in recorded do
    match r.report.kind with
    | .fetchBuild => latest := (latest.filter (·.subRun != r.subRun)).push r
    | .trySuggestion =>
      match Check.ofExit r.report.exitCode with
      | .compiled => compiled := compiled + 1
      | .failed => failed := failed + 1
      | .couldNotCheck => couldNot := couldNot + 1
    | .tryLean =>
      let (c, f, n) := lean
      lean := match Check.ofExit r.report.exitCode with
        | .compiled => (c + 1, f, n)
        | .failed => (c, f + 1, n)
        | .couldNotCheck => (c, f, n + 1)
  let builds := latest.qsort fun a b => match a.subRun, b.subRun with
    | none, some _ => true
    | some x, some y => x < y
    | _, _ => false
  return .mkObj [("builds", .arr (builds.map buildJson)), ("compiled", compiled),
                 ("failed", failed), ("couldNotCheck", couldNot),
                 ("tryLean", .mkObj [("compiled", lean.1), ("failed", lean.2.1),
                                     ("couldNotCheck", lean.2.2)])]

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

/-! ## Holding `agent submit` to the checks -/

/-- Whether a comment's `body` marks its suggestion "Untested.". -/
def saysUntested (body : String) : Bool := (body.splitOn "Untested.").length > 1

/-- What a run is held to at `agent submit`, from its last fetch of the build. -/
inductive Gate where
  /-- Nothing: no fetch was reported, or its CLI hashes no suggestion. -/
  | none
  /-- The fetch failed, with this exit code: every suggestion says "Untested.". -/
  | fetchFailed (exitCode : Nat)
  /-- The fetch succeeded: every suggestion was checked, and these are the run's checks of
      suggestions since, oldest first; `refetched` when an earlier fetch had succeeded too, whose
      checks no longer count. -/
  | fetched (checks : Array Report) (refetched : Bool := false)

/-- Whether the run `subRun` of the reports `recorded` has as many reports of the build and of
    checks of suggestions as it keeps (`maxPerRun`, or `cap`): one more was refused, and is not
    there to hold the run to. -/
def atCap (recorded : Array Recorded) (subRun : Option String) (cap : Nat := maxPerRun) : Bool :=
  (recorded.filter fun r => r.subRun == subRun && Class.of r.report.kind == .suggestions).size ≥ cap

/-- What the run `subRun` (the job's own when none) of the reports `recorded` (oldest first) is
    held to (`Gate`). -/
def gateOf (recorded : Array Recorded) (subRun : Option String) (cap : Nat := maxPerRun) :
    Gate := Id.run do
  if atCap recorded subRun cap then return .none
  let ofRun := recorded.filter (·.subRun == subRun)
  let fetches := ofRun.zipIdx.filter fun (r, _) => r.report.kind == .fetchBuild
  let some ((last : Recorded), i) := fetches.back? | return .none
  let fetch := last.report
  unless fetch.hashesSuggestions do return .none
  if fetch.exitCode != 0 then return .fetchFailed fetch.exitCode
  let refetched := (ofRun.extract 0 i).any fun (r : Recorded) =>
    r.report.kind == .fetchBuild && r.report.exitCode == 0
  return .fetched ((ofRun.extract (i + 1) ofRun.size).filterMap fun (r : Recorded) =>
    if r.report.kind == .trySuggestion then some r.report else none) refetched

/-- Why `agent submit` refuses comment `c`'s suggestion under `gate`, if it does: under a failed
    fetch, one that does not say "Untested."; under a fetch that succeeded, one whose last check
    of the same file, lines and text did not compile, unless that check could not check (exit 2)
    and the comment says "Untested.". A comment without a suggestion is never refused. -/
def refusal (gate : Gate) (c : InlineComment) : Option String := do
  let text ← c.suggestion
  match gate with
  | .none => none
  | .fetchFailed code =>
    guard !(saysUntested c.body)
    return s!"`agent fetch-build` failed (exit {code}), so it could not be checked; its body \
must say \"Untested.\""
  | .fetched checks _ =>
    let h := suggestionHash c.file c.range.startLine c.range.endLine (normaliseSuggestion text)
    let last := checks.findRev? (·.suggestionHash == some h)
    match last.map (Check.ofExit ·.exitCode) with
    | some .compiled => none
    | some .couldNotCheck =>
      guard !(saysUntested c.body)
      return "its check could not check it (exit 2), so its body must say \"Untested.\""
    | some .failed => return "its last check failed (exit 1)"
    | none => return "no `agent try-suggestion` checked it as submitted: this file, these \
lines and this exact text (a check of other lines or of an earlier text does not count)"

/-- The comments of `comments` whose suggestions `agent submit` refuses under `gate`, each with
    its number (from 1) and why (`refusal`). -/
def refusals (gate : Gate) (comments : List InlineComment) : List (Nat × InlineComment × String) :=
  comments.zipIdx.filterMap fun (c, i) => (refusal gate c).map (i + 1, c, ·)

/-- What `agent submit` answers when it refuses `refused`: each comment, and what to do. -/
def refusalMessage (gate : Gate) (refused : List (Nat × InlineComment × String)) : String :=
  let each := refused.map fun (i, c, why) =>
    s!"comment {i} ({c.file}, lines {c.range.startLine}-{c.range.endLine}): {why}"
  let what := match gate with
    | .fetchFailed _ => "Add \"Untested.\" to the body of each, or drop its suggestion."
    | _ => "For each, run `diff-reviewer agent try-suggestion <file> --start <n> --end <m> \
--suggestion <file>` on exactly the file, lines and text you submit; if it fails, fix the \
suggestion and check it again, or drop the suggestion; if it exits 2, say \"Untested.\" in the \
body. A check that passed but warned that its report did not reach the platform is not counted: \
check it again. Then submit again."
  let what := match gate with
    | .fetched _ true => "The build was fetched again after an earlier successful fetch: checks \
before the last fetch do not count. " ++ what
    | _ => what
  s!"the repository checks code suggestions, and {refused.length} of this review's were not \
checked as they are submitted:\n" ++ "\n".intercalate (each.map ("- " ++ ·)) ++ "\n" ++ what

/-- Whether `review`, submitted by the run `subRun` of `job` (the job's own when none), is held
    back by its checks: never where the repository does not check suggestions
    (`checkSuggestions`) or the job is no review; otherwise as `refusals` says, with the message
    the agent is answered. -/
def enforce (job : Job) (checkSuggestions : Bool) (subRun : Option String) (review : Review) :
    IO (Except String Unit) := do
  unless checkSuggestions && job.isReview do return .ok ()
  unless review.comments.any (·.suggestion.isSome) do return .ok ()
  let recorded ← ofJob job.id
  if atCap recorded subRun then
    IO.eprintln s!"diff-reviewer: {(subRun.map (s!"sub-run " ++ ·)).getD "the run"} of job \
{job.id} has as many check reports as a run keeps ({maxPerRun}); its suggestions are not held \
to them"
  let gate := gateOf recorded subRun
  match refusals gate review.comments with
  | [] => return .ok ()
  | refused => return .error (refusalMessage gate refused)

end DiffReviewer.Checks