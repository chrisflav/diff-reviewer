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
  — wrote it. An editor that went over the merge (`DiffReviewer.Edit`) changes none of this: the
  comments it kept are as they were drafted, its own checks are of no suggestion of its own, and a
  comment it dropped that a person put back is the agent's again, found by its id in the merge the
  editor was given;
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
  /-- The job's head when it was kept; none for a report kept before `0021`. -/
  headSha : Option String := none
  deriving Repr

private def Recorded.ofRow (r : Store.CheckOutcomeRow) : Option Recorded := do
  let kind ← Kind.ofString? r.kind
  let lines := ((r.lines.bind (Json.parse · |>.toOption)).bind
    (·.getArr? |>.toOption)).map (·.toList.filterMap (·.getStr? |>.toOption))
  return { report := { kind, exitCode := r.exit_code.toNat, durationMs := r.duration_ms.toNat
                       errorClass := r.error_class, lines := lines.getD []
                       suggestionHash := r.suggestion_hash
                       hashesSuggestions := r.hashes_suggestions.getD false
                       helperHash := r.helper_hash }
           subRun := r.sub_run, createdAt := r.created_at, headSha := r.head_sha }

/-- The reports of job `jobId`, oldest first: by when they were kept, to the second, and within
    a second by their ids, which since `0020` begin with their number in the job (`record`), so
    that a check and the one after it in the same second keep their order — what a suggestion's
    status reads as its last check. -/
def fetchOfJob (jobId : String) : Sqlite.M (Array Recorded) := do
  let rows ← HasModel.fetch <| query% do
    let c ← from Store.CheckOutcomeRow
    guard c.job_id = jobId
    select c
  let rows := rows.qsort fun a b => a.created_at < b.created_at ||
    (a.created_at == b.created_at && a.id < b.id)
  return rows.filterMap Recorded.ofRow

/-- `fetchOfJob`, as one use of the store. -/
def ofJob (jobId : String) : IO (Array Recorded) := Store.run (fetchOfJob jobId)

/-- Keep report `r` of job `jobId`, of its sub-run `subRun` when a sub-run's agent sent it, at the
    job's head `headSha`; refused once that run has `cap` (`maxPerRun`) of its class (`Class`).
    Its id is its number in the job, then random digits. -/
def record (jobId : String) (subRun : Option String) (r : Report) (cap : Nat := maxPerRun)
    (headSha : Option String := none) : IO (Except String Unit) := do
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
                     helper_hash := r.helperHash, head_sha := headSha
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
    failed fetch, and whether the check inserted the lemma the comment writes out
    (`try-suggestion --with`). -/
structure Verdict where
  status : Status
  exitCode : Option Nat := none
  checkedAt : Option String := none
  withHelper : Bool := false
  deriving Repr, BEq, Inhabited

/-- How good a status is, for the best of a suggestion's several drafting sub-runs: compiled
    first, then failed, could not check, not checked, no build, edited, unknown. -/
def Status.rank : Status → Nat
  | .compiled => 0
  | .failed => 1
  | .couldNotCheck => 2
  | .notChecked => 3
  | .noBuild => 4
  | .edited => 5
  | .unknown => 6

/-- The status of the suggestion `text` for lines `start`..`stop` of `file`, in a comment whose
    body is now `body` and was `draftedBody` when the agent drafted it, under `gate`. A check with
    a helper (`--with`) counts only while the body writes the lemma out as it was checked (one of
    its `Outcome.codeBlocks`, `Outcome.helperHash`): else the suggestion is `edited` when the body
    changed, and `notChecked` when it did not. -/
def verdictOf (gate : Gate) (file : String) (start stop : Nat) (text : String)
    (body : String := "") (draftedBody : String := body) : Verdict :=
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
      let checked : Verdict := { status, exitCode := some r.report.exitCode
                                 checkedAt := some r.createdAt
                                 withHelper := r.report.helperHash.isSome }
      match r.report.helperHash with
      | none => checked
      | some hh =>
        if (codeBlocks body).any (helperHash · == hh) then checked
        else if body != draftedBody then { status := .edited }
        else { status := .notChecked }

/-- Whether comment `c` holds the suggestion `drafted` drafted: its file, lines and text. -/
def sameSuggestion (c drafted : InlineComment) : Bool :=
  c.file == drafted.file && c.range == drafted.range &&
    (c.suggestion.map normaliseSuggestion) == (drafted.suggestion.map normaliseSuggestion)

/-- What a run that drafted suggestions holds of them, read once per answer: its first draft by
    the agent (its first `agent` revision), the merge its editor was given, when it had one, which
    has the comments the editor left out of that draft, the partial reviews of its fan-out's
    current round by key, and its reports of the head it is at now (and those kept before `0021`,
    which name none), oldest first. -/
structure RunData where
  draft : Option Review
  merged : Option Review := none
  partials : List (String × Review)
  reports : Array Recorded

/-- The comment with id `id` as the run drafted it: in its first draft, or left out of that by its
    editor. -/
def RunData.drafted? (d : RunData) (id : String) : Option InlineComment :=
  let find (r : Option Review) := r.bind (·.comments.find? (·.id == some id))
  find d.draft <|> find d.merged

/-- Those of `recorded`, job `job`'s reports, of the head it is at now, and those kept before
    `0021`, which name none: an attempt at another head fetched another build. -/
def ofHead (job : Job) (recorded : Array Recorded) : Array Recorded :=
  recorded.filter fun r => r.headSha.isNone || r.headSha == job.headSha

/-- `RunData` of the review job `job`, its reports `recorded` (`fetchOfJob`). -/
def fetchRunData (job : Job) (recorded : Array Recorded) : Sqlite.M RunData := do
  let revs ← HasModel.fetch <| query% do
    let r ← from Store.RevisionRow
    guard r.job_id = job.id
    guard r.author = Author.agent.toString
    select r
    order_by r.version
  let draft := revs[0]?.bind fun r => (Review.ofJsonString r.review).toOption
  let subs ← Fanout.fetchCurrent job.id
  let partials := subs.toList.filterMap fun s => match s.review? with
    | some (.ok r) => some (s.key, r)
    | _ => none
  let merged := (subs.findSome? (·.edit?)).map (·.merged)
  return { draft, merged, partials, reports := ofHead job recorded }

/-- The status of `c`'s suggestion, which the run `data` drafted as `drafted`: `edited` when it
    is no longer that, `unknown` where the repository does not check suggestions, and else by the
    reports of the sub-run that drafted it — the best of them, should several have drafted the
    same — or of the run's own. -/
def verdictIn (data : RunData) (c drafted : InlineComment) (checkSuggestions : Bool) : Verdict :=
  match c.suggestion with
  | none => { status := .unknown }
  | some text =>
    if !sameSuggestion c drafted then { status := .edited }
    else if !checkSuggestions then { status := .unknown }
    else
      let subs := data.partials.filterMap fun (k, r) =>
        if r.comments.any (sameSuggestion c ·) then some (some k) else none
      let runs := if subs.isEmpty then [none] else subs
      let vs := runs.map fun sub =>
        verdictOf (gateOf data.reports sub) c.file c.range.startLine c.range.endLine text
          c.body drafted.body
      vs.foldl (fun best v => if v.status.rank < best.status.rank then v else best)
        (vs.headD { status := .unknown })

/-- The statuses of the suggestions of `review`, job `job`'s (whose reports are `recorded`), each
    comment with a suggestion that an agent drafted by its index, with its `Verdict`: of the run
    that drafted it — the agent run its `fromRun` names, when that is a run of `job`, or else the
    job's own agent, when its first draft has a comment of its id. The person's own are left out.
    Read in the one use of the store its caller makes. -/
def fetchVerdicts (job : Job) (recorded : Array Recorded) (review : Review)
    (checkSuggestions : Bool) : Sqlite.M (List (Nat × InlineComment × Verdict)) := do
  let withSuggestion := review.comments.zipIdx.filter
    fun (p : InlineComment × Nat) => p.1.suggestion.isSome
  if withSuggestion.isEmpty then return []
  let refs : List (InlineComment × Nat × Option String) := withSuggestion.map fun (c, i) =>
    (c, i, c.extra.find? (fun (p : String × Json) => p.1 == Runs.fromRunField) |>.bind
      (·.2.getStr?.toOption))
  let runs : Array Job ← if refs.any (·.2.2.isSome) then do
      let rows ← HasModel.fetch <| query% do
        let j ← from Store.JobRow
        guard j.run_for = some job.id
        select j
      pure (rows.map Job.ofRow)
    else pure #[]
  let own ← fetchRunData job recorded
  let mut loaded : List (String × RunData) := []
  let mut out := []
  for (c, i, ref) in refs do
    match ref with
    | some ref =>
      let runId := (ref.splitOn "/").headD ""
      let commentId := (ref.drop (runId.length + 1)).toString
      -- Only a run of this job: the field is the person's to edit.
      let some run := runs.find? (·.id == runId) | continue
      let data ← match loaded.lookup runId with
        | some d => pure d
        | none => do
          let d ← fetchRunData run (← fetchOfJob runId)
          loaded := (runId, d) :: loaded
          pure d
      let some drafted := data.drafted? commentId | continue
      out := out ++ [(i, c, verdictIn data c drafted checkSuggestions)]
    | none =>
      let some drafted := c.id.bind own.drafted? | continue
      out := out ++ [(i, c, verdictIn own c drafted checkSuggestions)]
  return out

/-- The statuses of the suggestions of `merged`, the merge of `job`'s sub-runs its editor is given:
    each comment with a suggestion by its index, judged by the sub-run that drafted it. -/
def ofMerged (job : Job) (merged : Review) : IO (List (Nat × Verdict)) := do
  let data ← Store.run do fetchRunData job (← fetchOfJob job.id)
  return merged.comments.zipIdx.filterMap fun ((c : InlineComment), i) =>
    if c.suggestion.isSome then some (i, verdictIn data c c true) else none

/-- A comment's status as a job's answer shows it (`checks.suggestions`): its place in the review
    (from 1), id, file and lines, and its `Verdict`. -/
def verdictJson (i : Nat) (c : InlineComment) (v : Verdict) : Json :=
  .mkObj [("comment", ((i + 1 : Nat) : Json)), ("id", (c.id.map Json.str).getD .null),
          ("file", c.file), ("startLine", c.range.startLine), ("endLine", c.range.endLine),
          ("status", v.status.toString),
          ("exitCode", (v.exitCode.map fun n => (n : Json)).getD .null),
          ("at", (v.checkedAt.map Json.str).getD .null), ("withHelper", v.withHelper)]

/-- How many of `vs` have each status, every status named. -/
def statusCounts (vs : List (Nat × InlineComment × Verdict)) : Json :=
  .mkObj (Status.all.map fun s => (s.toString, (vs.filter (·.2.2.status == s)).length))

/-- `jobJson` of `job`, from its reports `recorded` and its suggestions' statuses `vs`. -/
def checksJson (job : Job) (checkSuggestions suggestions : Bool) (recorded : Array Recorded)
    (vs : List (Nat × InlineComment × Verdict)) : Json := Id.run do
  let recorded := ofHead job recorded
  let ran := job.attempts > 0 || job.queueEntry.isSome
  if recorded.isEmpty && !(checkSuggestions && ran) && vs.isEmpty then return .null
  let base := summaryJson recorded |>.setObjVal! "agentRan" (ran || !recorded.isEmpty)
  unless suggestions do return base
  return base.setObjVal! "suggestions" (.arr (vs.map fun (i, c, v) => verdictJson i c v).toArray)
    |>.setObjVal! "statuses" (statusCounts vs)

/-- `checks` of `job`, whose repository checks suggestions when `checkSuggestions`: what its
    reports of its head say (`ofHead`, `summaryJson`), whether an agent ran it (`agentRan`), and,
    with `suggestions`, each suggestion's status in its review as it is now (`fetchVerdicts`) and
    how many have each (`statuses`); or `null` where there is nothing to say — a job of another
    kind than a review, or one with no report and no suggestion an agent drafted that its
    repository does not check suggestions on, or that no agent ran. One use of the store. -/
def jobJson (job : Job) (checkSuggestions : Bool) (suggestions := true) : IO Json := do
  unless job.isReview do return .null
  let review := if suggestions then match job.review? with
      | some (.ok r) => some r
      | _ => none
    else none
  let (recorded, vs) ← Store.run do
    let recorded ← fetchOfJob job.id
    let vs ← match review with
      | some r => fetchVerdicts job recorded r checkSuggestions
      | none => pure []
    return (recorded, vs)
  return checksJson job checkSuggestions suggestions recorded vs

/-- `jobJson` of each of `jobs` without `suggestions` (a job's list of agent runs), in one use of
    the store. -/
def runsJson (jobs : Array Job) (checkSuggestions : Bool) : IO (Array Json) := do
  let recorded ← Store.run (jobs.mapM (fetchOfJob ·.id))
  return (jobs.zip recorded).map fun (j, r) =>
    if j.isReview then checksJson j checkSuggestions false r [] else .null

end DiffReviewer.Checks