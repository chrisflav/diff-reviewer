import Lean.Data.Json
import DiffReviewer.Outcome
import DiffReviewer.Platform
import DiffReviewer.Runs

open Lean (Json)

/-!
# The outcomes of a job's build and suggestion checks, as the platform keeps them

What `agent fetch-build`, `agent try-suggestion` and `agent try-lean` report
(`DiffReviewer.Outcome`), kept per job (`check_outcome`, `0018`, `0020`), and what a job's answer
says of them (`checks`): the last fetch of the build — of the job, and of each fan-out sub-run that
fetched one — how many checks of suggestions compiled, failed, or could not check, and as many of
`try-lean`'s scratch files. The operator reads there why a suggestion is "Untested.": the build
was not fetched, and why not, or `try-suggestion` could not check it.

## What became of each suggestion

`agent submit` is not held to the checks: a review is taken whatever its checks came to. Instead
each comment of the job's review with a suggestion is shown what its check came to (`Status`), as
the review is read — so that an edit shows at once — never stored, and never sent to GitHub:

- the run that wrote it (`origin`): a comment of a person's draft that an agent run's merge added
  is that run's (`fromRun`, of a run of this job); any other is the job's own agent's, when the
  job's first draft by the agent (its first `agent` revision) has a comment of its id. A comment of
  neither is the person's own, and has no status. Of a job, or a run, fanned out, the sub-run
  whose partial review holds the comment as it was drafted — the same file, lines and suggestion
  — wrote it;
- `edited`, when its suggestion, file or lines are no longer what the agent drafted: a person
  changed it after the check;
- else, from that run's reports from its last fetch on (`gateOf`): `noBuild` when the fetch
  failed; after a fetch that succeeded, the last `try-suggestion` of the same file, lines and text
  (by `Outcome.suggestionHash`) — `compiled`, `failed` or `couldNotCheck` — or `notChecked`
  when there is none; `unknown` when the run reported no fetch, its CLI hashes no suggestion
  (`Outcome.Report.hashesSuggestions`), it reached the most reports a run keeps (`maxPerRun`), or
  the repository does not check suggestions.
-/

namespace DiffReviewer.Checks

open Db.Query.DSL
open Outcome

/-- The most reports of each class (`Class`) a run keeps — the job's own, or one fan-out
    sub-run's; one past them is refused. A review checks a few suggestions, each perhaps a few
    times, and fetches its build once a run. -/
def maxPerRun : Nat := 400

/-- What a report is counted against `maxPerRun` as: the build and the checks of suggestions,
    which give each suggestion its status, or `try-lean`'s, which do not — so that claims tested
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
                       hashesSuggestions := r.hashes_suggestions.getD false
                       withHelper := r.with_helper.getD false }
           subRun := r.sub_run, createdAt := r.created_at }

/-- The reports of job `jobId`, oldest first: by when they were kept, to the second, and within
    a second by their ids, which since `0020` begin with their number in the job (`record`), so
    that a check and the one after it in the same second keep their order — what a suggestion's
    status reads as its last check. -/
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
                     with_helper := if r.withHelper then some true else none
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

/-! ## What became of each suggestion -/

/-- What a run's suggestions are judged by, from its last fetch of the build. -/
inductive Gate where
  /-- Nothing: no fetch was reported, or its CLI hashes no suggestion. -/
  | none
  /-- The fetch failed, with this exit code: no suggestion could be checked. -/
  | fetchFailed (exitCode : Nat)
  /-- The fetch succeeded, and these are the run's checks of suggestions since, oldest first;
      `refetched` when an earlier fetch had succeeded too, whose checks no longer count. -/
  | fetched (checks : Array Recorded) (refetched : Bool := false)

/-- Whether the run `subRun` of the reports `recorded` has as many reports of the build and of
    checks of suggestions as it keeps (`maxPerRun`, or `cap`): one more was refused, and its
    suggestions cannot be told from their checks. -/
def atCap (recorded : Array Recorded) (subRun : Option String) (cap : Nat := maxPerRun) : Bool :=
  (recorded.filter fun r => r.subRun == subRun && Class.of r.report.kind == .suggestions).size ≥ cap

/-- What the run `subRun` (the job's own when none) of the reports `recorded` (oldest first) is
    judged by (`Gate`). -/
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
  return .fetched ((ofRun.extract (i + 1) ofRun.size).filter fun (r : Recorded) =>
    r.report.kind == .trySuggestion) refetched

/-- What became of a comment's suggestion (see "What became of each suggestion" above). -/
inductive Status where
  | compiled
  | failed
  | couldNotCheck
  | notChecked
  | noBuild
  | edited
  | unknown
  deriving Repr, BEq, Inhabited

def Status.toString : Status → String
  | .compiled => "compiled"
  | .failed => "failed"
  | .couldNotCheck => "couldNotCheck"
  | .notChecked => "notChecked"
  | .noBuild => "noBuild"
  | .edited => "edited"
  | .unknown => "unknown"

def Status.all : List Status :=
  [.compiled, .failed, .couldNotCheck, .notChecked, .noBuild, .edited, .unknown]

/-- A suggestion's status, with what tells it: the exit code and time of the check or of the
    failed fetch, and whether the check inserted a helper (`try-suggestion --with`). -/
structure Verdict where
  status : Status
  exitCode : Option Nat := none
  checkedAt : Option String := none
  withHelper : Bool := false
  deriving Repr, BEq, Inhabited

/-- The status of the suggestion `text` for lines `start`..`stop` of `file` under `gate`. -/
def verdictOf (gate : Gate) (file : String) (start stop : Nat) (text : String) : Verdict :=
  match gate with
  | .none => { status := .unknown }
  | .fetchFailed code => { status := .noBuild, exitCode := some code }
  | .fetched checks _ =>
    let h := suggestionHash file start stop (normaliseSuggestion text)
    match checks.findRev? (·.report.suggestionHash == some h) with
    | none => { status := .notChecked }
    | some r =>
      let status := match Check.ofExit r.report.exitCode with
        | .compiled => .compiled
        | .failed => .failed
        | .couldNotCheck => .couldNotCheck
      { status, exitCode := some r.report.exitCode, checkedAt := some r.createdAt
        withHelper := r.report.withHelper }

/-- Whether comment `c` holds the suggestion `drafted` drafted: its file, lines and text. -/
def sameSuggestion (c drafted : InlineComment) : Bool :=
  c.file == drafted.file && c.range == drafted.range &&
    (c.suggestion.map normaliseSuggestion) == (drafted.suggestion.map normaliseSuggestion)

/-- The run that wrote a comment, and the comment as it drafted it. -/
structure Origin where
  /-- The job whose reports judge it: the job's own, or the agent run that proposed it. -/
  jobId : String
  subRun : Option String
  drafted : InlineComment

/-- The review job `jobId`'s first draft by the agent: its first `agent` revision. -/
def agentDraft (jobId : String) : IO (Option Review) := do
  let revs ← Platform.revisions jobId
  let some r := revs.find? (·.author == Author.agent.toString) | return none
  return (Review.ofJsonString r.reviewRaw).toOption

/-- The key of the sub-run of job `jobId` whose partial review drafted `c`'s suggestion as it is,
    if the job was fanned out. -/
def subRunOf (jobId : String) (c : InlineComment) : IO (Option String) := do
  for s in ← Fanout.current jobId do
    if let some (.ok r) := s.review? then
      if r.comments.any (sameSuggestion c ·) then return some s.key
  return none

/-- Which run of `job` drafted each of `comments` (`Origin`), by its index; the person's own are
    left out. -/
def origins (job : Job) (comments : List InlineComment) : IO (List (Nat × Origin)) := do
  let own ← agentDraft job.id
  let runs ← Runs.runsOf job.id
  let mut drafts : List (String × Option Review) := []
  let mut out := []
  for (c, i) in comments.zipIdx do
    let fromRun := c.extra.find? (·.1 == Runs.fromRunField) |>.bind (·.2.getStr?.toOption)
    let found ← match fromRun with
      | some ref =>
        let runId := (ref.splitOn "/").headD ""
        let commentId := ((ref.drop (runId.length + 1)).toString)
        -- Only a run of this job: the field is the person's to edit.
        if !runs.any (·.id == runId) then pure none
        else do
          let draft ← match drafts.lookup runId with
            | some d => pure d
            | none => do
              let d ← agentDraft runId
              drafts := (runId, d) :: drafts
              pure d
          pure ((draft.bind (·.comments.find? (·.id == some commentId))).map (runId, ·))
      | none =>
        pure ((c.id.bind fun id => own.bind (·.comments.find? (·.id == some id))).map
          (job.id, ·))
    let some (jobId, drafted) := found | continue
    out := out ++ [(i, { jobId, subRun := ← subRunOf jobId drafted, drafted })]
  return out

/-- A comment's status as a job's answer shows it (`checks.suggestions`): its place in the review
    (from 1), id, file and lines, and its `Verdict`. -/
def verdictJson (i : Nat) (c : InlineComment) (v : Verdict) : Json :=
  .mkObj [("comment", ((i + 1 : Nat) : Json)), ("id", (c.id.map Json.str).getD .null),
          ("file", c.file), ("startLine", c.range.startLine), ("endLine", c.range.endLine),
          ("status", v.status.toString),
          ("exitCode", (v.exitCode.map fun n => (n : Json)).getD .null),
          ("at", (v.checkedAt.map Json.str).getD .null), ("withHelper", v.withHelper)]

/-- The statuses of the suggestions of `review`, job `job`'s, whose repository checks suggestions
    when `checkSuggestions`: each comment with a suggestion that an agent drafted, by its index,
    with its `Verdict`. -/
def verdicts (job : Job) (review : Review) (checkSuggestions : Bool) :
    IO (List (Nat × InlineComment × Verdict)) := do
  let withSuggestion := review.comments.filter (·.suggestion.isSome)
  if withSuggestion.isEmpty then return []
  let mut reports : List (String × Array Recorded) := []
  let mut out := []
  for (i, o) in ← origins job review.comments do
    let some c := review.comments[i]? | continue
    let some text := c.suggestion | continue
    if !sameSuggestion c o.drafted then
      out := out ++ [(i, c, { status := .edited })]
      continue
    if !checkSuggestions then
      out := out ++ [(i, c, { status := .unknown })]
      continue
    let recorded ← match reports.lookup o.jobId with
      | some r => pure r
      | none => do
        let r ← ofJob o.jobId
        reports := (o.jobId, r) :: reports
        pure r
    out := out ++ [(i, c, verdictOf (gateOf recorded o.subRun) c.file c.range.startLine
      c.range.endLine text)]
  return out

/-- How many of `vs` have each status, every status named. -/
def statusCounts (vs : List (Nat × InlineComment × Verdict)) : Json :=
  .mkObj (Status.all.map fun s => (s.toString, (vs.filter (·.2.2.status == s)).length))

/-- `checks` of `job`, whose repository checks suggestions when `checkSuggestions`: what its
    reports say (`summaryJson`), whether an agent ran it (`agentRan`), and, with `suggestions`,
    each suggestion's status in its review as it is now (`verdicts`) and how many have each
    (`statuses`); or `null` where there is nothing to say — a job of another kind than a review, or
    one with no report and no suggestion an agent drafted that its repository does not check
    suggestions on, or that no agent ran. -/
def jobJson (job : Job) (checkSuggestions : Bool) (suggestions := true) : IO Json := do
  unless job.isReview do return .null
  let recorded ← ofJob job.id
  let ran := job.attempts > 0 || job.queueEntry.isSome
  let vs ← if suggestions then
      match job.review? with
      | some (.ok r) => verdicts job r checkSuggestions
      | _ => pure []
    else pure []
  if recorded.isEmpty && !(checkSuggestions && ran) && vs.isEmpty then return .null
  let base := summaryJson recorded |>.setObjVal! "agentRan" (ran || !recorded.isEmpty)
  unless suggestions do return base
  return base.setObjVal! "suggestions" (.arr (vs.map fun (i, c, v) => verdictJson i c v).toArray)
    |>.setObjVal! "statuses" (statusCounts vs)

end DiffReviewer.Checks