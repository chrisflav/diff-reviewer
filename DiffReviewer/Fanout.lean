import Lean.Data.Json
import DiffReviewer.Types
import DiffReviewer.Edit
import DiffReviewer.Rubric
import DiffReviewer.Platform

open Lean (Json)

/-!
# Fan-out: one review, run as one sub-run per category

A long rubric with many categories asks one run to hold all of them in mind at once, and the
categories it reaches last get the least of it. A pull request type — or the document, for every
review — that sets `fanout: true` is reviewed instead by **sub-runs** side by side: one per
category of the type, each told to look only at its category and to file every comment under it,
and one by the default rubric for what no category covers. Each is an orchestra task of its own,
and submits a partial review through the agent API, bound to its job and to itself
(`X-Diff-Reviewer-Job: <job>.<key>`). The platform merges the partial reviews into the job's
draft (`merge`), which then goes on as any draft does: a person edits and approves it, a `direct`
repository posts it, a calibration job is scored on it.

## Which type

The agent picks a pull request's type while it reviews it, but the sub-runs are what reviews it,
and they must be queued — each told its category — before any agent has read the change. Three
ways out were weighed:

  * a classifying run first, which picks the type, after which the platform fans out: correct, but
    every review waits for a run before its real runs start, the platform follows two phases, and
    the type is picked by a run that has read the least of the change;
  * fanning out by the default rubric's categories only: there are none — categories are a
    type's — and a type's own `fanout` could never be honoured;
  * the operator fixes the type per repository (`Repo.prType`).

The last is the simplest that is correct: the type is known when the job is queued, nothing runs
twice, and nothing waits. A repository with one kind of change — or that wants its reviews fanned
out — names it; one that does not keeps the agent's pick and its reviews are single runs, unless
the document's own `fanout` asks for every review to fan out: then, with no type fixed, the
sub-runs are one per category of the whole document, as a review of no type may use
(`Rubric.fanoutPlan`).

## Merging

When every sub-run has submitted, or the rest have failed past their retry, the partial reviews
are merged (`merge`):

  * **the comments** are the union, the default's first and then each category's in the
    rubric's order. Two comments are one when they are on the same file, their line ranges
    overlap, and their bodies are near-identical: of the sets of their words — lower case,
    letters and digits — the common words are at least four fifths of all (`nearIdentical`). The
    one kept is the more severe, the earlier of two alike, in the earlier's place.
  * **the ids** stay unique: the first comment to carry an id keeps it, and a later one with the
    same id is given a fresh one.
  * **the summary** is the default's, then each category's under its name; what
    sub-runs that failed were to review is named before it, as not covered.
  * **the decision** is the strictest: a request for changes over a comment over an approval —
    and never an approval when a sub-run failed, since part of the change went unread.
  * **the cap** (after the edit, when there is an editor) of `maxInlineComments` is kept by dropping
    the least severe comments first (no severity counts as the least), the last of them first;
    the job says which (`cutOf`).

A job that fails every sub-run fails. Until it is merged the job is `running` (`queued` until a
sub-run starts), and its sub-runs' states are shown on it (`subRuns`).

## The editor

A rubric that sets `edit: true` beside `fanout` has the merge gone over by one more sub-run, the
**editor** (`DiffReviewer.Edit`), before it is the job's draft: it drops and merges comments, and
writes the summary and the decision. It is a sub-run of the same round, with the key `editor`
(`editorKey`, which no category's key is) and no category, made with the others and `waiting`
until every one of them is in or failed. Then (`settle`):

  * with a comment in the merge, the merge is kept on the editor's row, its ids given, and the
    editor is `pending`, to be queued as any sub-run is; what it submits decides the draft;
  * with none — or every sub-run failed — it is `skipped`, and the job settles without it;
  * an editor that failed past its retry leaves the merge as it was kept: the job's draft, as it
    would be without an editor, and the job says why (`edited`). Nothing of a review is lost to it.

What the platform knows of the merge it adds to the editor's summary itself, and the cap is applied
to what the editor kept, not to what it is given (`Edit.complete`). An editor that cannot be queued
is given up on after a while (`Workers.followSubRuns`). A `direct` repository's reviews have no
editor (`Platform.Repo.fanoutPlan`): they are posted as they are drafted, and nobody would read what
it dropped.

Each step is one transaction that checks the state it moves from, so a platform that stops
between two of them takes up where the rows say.

## Spend

Every sub-run, the editor among them, counts against its repository's daily cap of jobs —
`--max-jobs-per-day` for a review, `--max-calibration-jobs-per-day` for a calibration job — in place
of the one its job counted for, checked in the transaction that makes them: past it the job waits,
`pending`, with why. A fan-out that would make more sub-runs than the repository's `maxFanout` (8 by
default) is refused: the job fails, saying so.

The editor is charged with the others, when the review fans out, though it runs last: a review
that could pay for its sub-runs and not for its editor would otherwise stop, paid for, short of
its draft. One that is then `skipped` is not refunded, as a sub-run cancelled before it ran is not.
-/

namespace DiffReviewer.Fanout

open Db.Query.DSL

/-! ## Sub-runs -/

/-- The states of a sub-run that are final. `skipped` is an editor's that had nothing to edit. -/
def finalStatuses : List String := ["submitted", "failed", "cancelled", "skipped"]

/-- The states in which a sub-run is on orchestra, or about to be. `waiting` is an editor's whose
    sub-runs are not all in yet. -/
def liveStatuses : List String := ["waiting", "pending", "queued", "running"]

/-- The key of the editor's sub-run, which no category's is (`keysOf`). -/
def editorKey : String := "editor"

/-- How many times a sub-run is queued at most: its first run, and one more when that ends
    without a submission. Past it the sub-run has failed, and the review is merged without it. -/
def maxAttempts : Nat := 2

structure SubRun where
  id           : String
  jobId        : String
  owner        : String
  name         : String
  round        : Nat
  position     : Nat
  key          : String
  /-- The category it reviews; `none` for the default review. -/
  category     : Option String
  status       : String := "pending"
  queueEntry   : Option String := none
  attempts     : Nat := 0
  externalBase : String
  reviewRaw    : Option String := none
  error        : Option String := none
  createdAt    : String
  updatedAt    : String
  deriving Repr, Inhabited

def SubRun.ofRow (r : Store.SubRunRow) : SubRun :=
  { id := r.id, jobId := r.job_id, owner := r.owner, name := r.name, round := r.round.toNat
  , position := r.position.toNat, key := r.key, category := r.category, status := r.status
  , queueEntry := r.queue_entry, attempts := r.attempts.toNat, externalBase := r.external_base
  , reviewRaw := r.review, error := r.error, createdAt := r.created_at
  , updatedAt := r.updated_at }

def SubRun.toRow (s : SubRun) : Store.SubRunRow :=
  { id := s.id, job_id := s.jobId, owner := s.owner, name := s.name, round := s.round
  , position := s.position, key := s.key, category := s.category, status := s.status
  , queue_entry := s.queueEntry, attempts := s.attempts, external_base := s.externalBase
  , review := s.reviewRaw, error := s.error, created_at := s.createdAt
  , updated_at := s.updatedAt }

def SubRun.isFinal (s : SubRun) : Bool := finalStatuses.contains s.status

/-- Whether `s` is the editor of its round. One of a category named `editor`, made before the key
    was kept for the editor, has a category. -/
def SubRun.isEditor (s : SubRun) : Bool := s.key == editorKey && s.category.isNone

/-- The id an agent names the sub-run by (`--job`): `<job>.<key>` for its first run, and
    `<job>.<key>.<n>` for its `n`th, so that the platform can tell a run it gave up on — which
    may still submit — from the one that replaced it. -/
def SubRun.agentIdFor (s : SubRun) (attempt : Nat) : String :=
  if attempt ≤ 1 then s!"{s.jobId}.{s.key}" else s!"{s.jobId}.{s.key}.{attempt}"

/-- The id the agent of its latest run names it by. -/
def SubRun.agentId (s : SubRun) : String := s.agentIdFor s.attempts

/-- Orchestra's id for the sub-run's current attempt: `<base>.<key>` for the first, and
    `<base>.<key>.<n>` for the `n`th, since orchestra answers an id it has seen with the entry it
    made. `base` is the job's own external id for the attempt that fanned out. -/
def SubRun.externalId (s : SubRun) : String :=
  if s.attempts == 0 then s!"{s.externalBase}.{s.key}"
  else s!"{s.externalBase}.{s.key}.{s.attempts + 1}"

/-- The partial review it submitted: `none` when there is none, as an editor has none. -/
def SubRun.review? (s : SubRun) : Option (Except String Review) :=
  if s.isEditor then none else s.reviewRaw.map Review.ofJsonString

/-- What the editor `s` was given, and what it submitted (`Edit.State`), kept where another
    sub-run keeps its review: `none` before its sub-runs are in, and for any other. -/
def SubRun.edit? (s : SubRun) : Option Edit.State :=
  if s.isEditor then s.reviewRaw.bind (Edit.State.ofJsonString · |>.toOption) else none

private def optStr : Option String → Json
  | some s => .str s
  | none => .null

/-- What the job's answer shows of a sub-run; an editor's `comments` are those it kept. -/
def SubRun.toJson (s : SubRun) : Json :=
  let comments : Json := match s.review?, s.edit?.bind (·.edited?) with
    | some (.ok r), _ | _, some r => (r.comments.length : Json)
    | _, _ => .null
  .mkObj [("key", s.key), ("category", optStr s.category), ("status", s.status),
          ("queueEntry", optStr s.queueEntry), ("attempts", s.attempts),
          ("error", optStr s.error), ("comments", comments), ("updatedAt", s.updatedAt)]

/-! ## Keys -/

/-- `name` as a key: lower case, letters and digits, other runs of characters one `-`, at most 40
    characters; one that is empty or all digits is prefixed with `c`, so that a key never reads as
    an attempt's number in an external id. -/
def slug (name : String) : String := Id.run do
  let mut out : List Char := []
  for c in name.toLower.toList do
    if c.isAlphanum && c.toNat < 128 then out := out ++ [c]
    else if !out.isEmpty && out.getLast? != some '-' then out := out ++ ['-']
  let s := String.ofList ((out.reverse.dropWhile (· == '-')).reverse.take 40)
  let s := (s.dropEndWhile (· == '-')).toString
  if s.isEmpty || s.all Char.isDigit then "c" ++ s else s

/-- The keys of a plan's sub-runs, in order: `default` for the default review, then each
    category's `slug`, with `-2`, `-3`, … after one already taken. The editor's (`editorKey`) is
    taken whether or not there is one. -/
def keysOf (categories : List String) : List String := Id.run do
  let mut used : List String := ["default", editorKey]
  let mut out : List String := ["default"]
  for c in categories do
    let base := slug c
    let mut k := base
    let mut n := 2
    while used.contains k do
      k := s!"{base}-{n}"
      n := n + 1
    used := k :: used
    out := out ++ [k]
  return out

/-! ## Merging -/

/-- A sub-run's part in the merge: its category (`none`, the default) and its review, `none` when
    it failed. -/
structure Part where
  category : Option String
  review   : Option Review

/-- How strict a decision is: an approval, a comment, a request for changes. -/
def decisionRank : Decision → Nat
  | .approve => 0
  | .comment => 1
  | .requestChanges => 2

/-- The words of a comment's body, for comparing two: lower case, letters and digits. -/
def words (s : String) : List String :=
  ((s.toLower.map fun c => if c.isAlphanum then c else ' ').splitOn " ").filter (!·.isEmpty)
    |>.eraseDups

/-- Whether two bodies say near enough the same: of all the words of the two, at least four
    fifths are in both. Two empty bodies are the same. -/
def nearIdentical (a b : String) : Bool :=
  let (wa, wb) := (words a, words b)
  let common := (wa.filter wb.contains).length
  let all := wa.length + wb.length - common
  all == 0 || 5 * common ≥ 4 * all

/-- Whether `a` and `b` are one comment: on the same file and side, overlapping lines,
    near-identical bodies. -/
def duplicate (a b : InlineComment) : Bool :=
  a.file == b.file && a.side == b.side && a.range.startLine ≤ b.range.endLine &&
    b.range.startLine ≤ a.range.endLine && nearIdentical a.body b.body

/-- `cs` with every duplicate merged into the first of its kind, which takes the more severe of
    the two in its place; answers how many were merged. -/
def dedupe (cs : List InlineComment) : List InlineComment × Nat := Id.run do
  let mut kept : Array InlineComment := #[]
  let mut merged := 0
  for c in cs do
    match kept.findIdx? (duplicate · c) with
    | some i =>
      merged := merged + 1
      -- The more severe replaces the other whole — its body, category, severity, suggestion and
      -- id together — so that no comment says one thing filed under another's category.
      if let some k := kept[i]? then
        if severityRank c.severity > severityRank k.severity then
          kept := kept.set! i c
    | none => kept := kept.push c
  return (kept.toList, merged)

/-- `cs` with the id of every comment after the first that carries it cleared, for
    `Review.assignIds` to give a fresh one. -/
def uniqueIds (cs : List InlineComment) : List InlineComment := Id.run do
  let mut seen : List String := []
  let mut out : Array InlineComment := #[]
  for c in cs do
    match c.id with
    | some i =>
      if seen.contains i then out := out.push { c with id := none }
      else
        seen := i :: seen
        out := out.push c
    | none => out := out.push c
  return out.toList

/-- How a category is named in the merged summary. -/
private def heading : Option String → String
  | none => "General"
  | some c => c

/-- The reviews of `parts` put together (see "Merging" above), every comment of theirs but the
    duplicates, their ids not yet all assigned: give it to `Review.assignIds`. What the platform
    says of them itself is not in its summary (`partNotes`), nor is it cut to what a review may
    carry: `Edit.complete` does both. -/
def combine (parts : List Part) : Review :=
  let reviews := parts.filterMap (·.review)
  let (comments, _) := dedupe (reviews.flatMap (·.comments))
  let strictest := reviews.foldl (fun d r => if decisionRank r.decision > decisionRank d then
    r.decision else d) Decision.approve
  let decision := if parts.any (·.review.isNone) && strictest == .approve then Decision.comment
    else strictest
  let sections := parts.filterMap fun p => p.review.bind fun r =>
    let b := r.body.trimAscii.toString
    if b.isEmpty then none
    else if p.category.isNone then some b
    else some s!"**{heading p.category}.** {b}"
  { decision, body := "\n\n".intercalate sections, comments := uniqueIds comments }

/-- What the platform says in the summary of the parts nobody reviewed, when there are any. It is
    posted with the review, and worded for who reads it there, the pull request's author. -/
def partNotes (parts : List Part) : List String :=
  let missing := (parts.filter (·.review.isNone)).map fun p => p.category.getD "general points"
  if missing.isEmpty then [] else
    [s!"Part of this change ({", ".intercalate missing}) was not covered by this review."]

/-- `combined`, the reviews of a fan-out put together, as the draft of one that is not edited. -/
def unedited (combined : Review) (notes : List String) (cap : Nat := maxInlineComments) : Review :=
  let (r, _) := Edit.complete combined notes cap
  if r.body.isEmpty && r.decision != .approve then
    { r with body := "Reviewed category by category; see the inline comments." }
  else r

/-- The merged review of `parts` (see "Merging" above), its ids not yet all assigned: give it to
    `Review.assignIds`. At least one part must have a review. -/
def merge (parts : List Part) (cap : Nat := maxInlineComments) : Review :=
  unedited (combine parts) (partNotes parts) cap

/-! ## The store -/

/-- Every sub-run of job `jobId`, of every round, in round and merge order. -/
def fetchAll (jobId : String) : Sqlite.M (Array SubRun) := do
  let rows ← HasModel.fetch <| query% do
    let s ← from Store.SubRunRow
    guard s.job_id = jobId
    select s
  let subs := rows.map SubRun.ofRow
  return subs.qsort fun a b => a.round < b.round || (a.round == b.round && a.position < b.position)

/-- The current sub-runs of job `jobId`: those of the round its current attempt fanned out to
    (`Job.fanoutRound`), in merge order; none for a job run as one run — a job fanned out once and
    run again as one run has only history. -/
def fetchCurrent (jobId : String) : Sqlite.M (Array SubRun) := do
  let some job ← Platform.fetchJob jobId | return #[]
  let some round := job.fanoutRound | return #[]
  return (← fetchAll jobId).filter (·.round == round)

def current (jobId : String) : IO (Array SubRun) := Store.run (fetchCurrent jobId)

/-- The current sub-runs of each of `jobs` that is fanned out, by job id (`fetchCurrent`). -/
def currentByJob (jobs : Array Job) : IO (List (String × Array SubRun)) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let s ← from Store.SubRunRow
    select s
  let subs := rows.map SubRun.ofRow
  return (jobs.toList.filterMap fun j => j.fanoutRound.map fun r =>
    (j.id, (subs.filter fun s => s.jobId == j.id && s.round == r).qsort
      (·.position < ·.position)))

/-- What `owner/name` has spent of its daily cap of review jobs since `since`: one for each review
    job made since whose current attempt is one run — a job fanned out before and run again as
    one run counts for that run too — and, for each sub-run of a review job made since, one for
    each of its runs, the one it waits to run again among them (a sub-run run again costs
    twice). A review a person started (`Job.byPerson`) runs no agent, and spends nothing: its agent
    runs, each a review job of its own, do. -/
def reviewSpendIn (owner name since : String) : Sqlite.M Nat := do
  let rows ← HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.owner = owner
    guard j.name = name
    select j
  let jobs := rows.map Job.ofRow
  let reviews := (jobs.filter (·.isReview)).map (·.id)
  let subs ← HasModel.fetch <| query% do
    let s ← from Store.SubRunRow
    guard s.owner = owner
    guard s.name = name
    select s
  let single := jobs.filter fun j =>
    j.isReview && !j.byPerson && j.createdAt ≥ since && j.fanoutRound.isNone
  let subsSince := subs.filter fun s => s.created_at ≥ since && reviews.contains s.job_id
  -- A sub-run `pending` after a run is to run again: that run is spent already, reserved when it
  -- was made pending, so that several ending in one pass cannot all pass the cap.
  let cost (s : Store.SubRunRow) : Nat :=
    if s.status == "pending" && s.attempts ≥ 1 then s.attempts.toNat + 1
    else max 1 s.attempts.toNat
  return single.size + subsSince.foldl (fun n s => n + cost s) 0

def reviewSpend (owner name since : String) : IO Nat := Store.run (reviewSpendIn owner name since)

/-- The check of `owner/name`'s daily cap of review jobs for review job `job` fanned out to `size`
    sub-runs, inside the transaction that makes them: its sub-runs count in place of the job, which
    counted for one if it was made since `since` (it is pending, so not fanned out now). Why not,
    when they would pass `cap`. -/
def reviewChargeIn (job : Job) (size cap : Nat) (since : String) :
    Sqlite.M (Except String Unit) := do
  let spent ← reviewSpendIn job.owner job.name since
  let self := if job.createdAt ≥ since && job.fanoutRound.isNone then 1 else 0
  if spent - self + size > cap then
    return .error s!"{job.owner}/{job.name} has spent {spent} of its {cap} review jobs in the last \
24 hours (--max-jobs-per-day), each sub-run of a fan-out counting as one; this review's {size} \
sub-runs would pass it, and wait"
  return .ok ()

/-- The check of `owner/name`'s daily cap of review jobs for running a sub-run of review job `job`
    again, which costs one more: why not, when it would pass `cap`. -/
def reviewRetryChargeIn (job : Job) (cap : Nat) (since : String) :
    Sqlite.M (Except String Unit) := do
  let spent ← reviewSpendIn job.owner job.name since
  if spent + 1 > cap then
    return .error s!"{job.owner}/{job.name} has spent {spent} of its {cap} review jobs in the last \
24 hours (--max-jobs-per-day); the sub-run is not run again"
  return .ok ()

/-- Why a fan-out was not begun. -/
inductive BeginError where
  /-- The job moved on meanwhile. -/
  | moved
  /-- The day's cap would be passed: the job waits, with why. -/
  | capped (why : String)

/-- Fan job `job`, read `pending`, out by `plan` under the rubric at `rubricSha`: in one
    transaction with the check that it is still `pending` at the version read, and `charge` —
    the check of the day's cap for the sub-runs and its charge, answering why not — a new round
    of `pending` sub-runs — and the editor, `waiting` for them, when the plan has one — their
    external ids under `base`, and the job `queued`, of the plan's
    type and rubric commit, which every sub-run reads, with what queueing learnt of its pull
    request (`learnt`). -/
def begin (job : Job) (learnt : Job → Job) (plan : FanoutPlan) (rubricSha : Option String)
    (base : String) (charge : Sqlite.M (Except String Unit)) :
    IO (Except BeginError (Job × Array SubRun)) := do
  let now ← nowIso
  let categories : List (Option String) := none :: plan.categories.map (some ·.name)
  let editor := if plan.edit then [editorKey] else []
  let keys := keysOf (plan.categories.map (·.name)) ++ editor
  let categories := categories ++ editor.map fun _ => none
  let ids ← keys.mapM fun _ => randomHex 8
  Store.transact do
    let some j ← Platform.fetchJob job.id | return .error .moved
    unless j.status? == some .pending && j.version == job.version do return .error .moved
    if let .error why ← charge then return .error (.capped why)
    let subs : Array SubRun := ((categories.zip keys).zip ids).toArray.zipIdx.map
      fun (((category, key), id), i) =>
        { id, jobId := j.id, owner := j.owner, name := j.name, round := j.attempts
        , position := i, key, category, externalBase := base, createdAt := now
        , updatedAt := now
        , status := if key == editorKey then "waiting" else "pending" }
    for s in subs do HasModel.save s.toRow
    let next := { learnt j with
      statusRaw := JobStatus.queued.toString, queueEntry := none, attempts := j.attempts + 1
      error := none, prType := plan.prType, rubricSha := rubricSha
      rubricVersion := if rubricSha.isSome then none else some 0
      fanoutRound := some j.attempts
      version := j.version + 1, updatedAt := now }
    HasModel.save next.toRow
    return .ok (next, subs)

/-- Change sub-run `id` with `f`, given its job, run in one transaction: for a change that
    writes something else with it, and checks what it reads — the charge for running a sub-run
    again, reserved in the transaction that makes it `pending`. -/
def updateM (id : String) (f : Job → SubRun → Sqlite.M (Except String SubRun)) :
    IO (Except String SubRun) := do
  let now ← nowIso
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let s ← from Store.SubRunRow
      guard s.id = id
      select s
    let some row := rows[0]? | return .error s!"sub-run {id} is gone"
    let s := SubRun.ofRow row
    let some job ← Platform.fetchJob s.jobId | return .error s!"job {s.jobId} is gone"
    match ← f job s with
    | .error e => return .error e
    | .ok next =>
      let next := { next with updatedAt := now }
      HasModel.save next.toRow
      return .ok next

/-- Change sub-run `id` with `f`, given its job, in one transaction; `f` answers why not. -/
def update (id : String) (f : Job → SubRun → Except String SubRun) :
    IO (Except String SubRun) :=
  updateM id fun j s => pure (f j s)

/-- Record `why` as sub-run `s`'s error while it is still `status`, unless it is recorded already:
    a failure repeated on every pass is written once. -/
def recordError (s : SubRun) (status : String) (why : String) : IO Unit := do
  if s.error == some why then return
  let _ ← update s.id fun _ cur => do
    unless cur.status == status do throw "moved on"
    return { cur with error := some why }

/-- Mark every live sub-run of job `jobId`'s current round `cancelled`, with why; answers their
    queue entries, for their runs to be cancelled. -/
def cancelLive (jobId why : String) : IO (List String) := do
  let now ← nowIso
  Store.transact do
    let subs ← fetchCurrent jobId
    let live := subs.filter (liveStatuses.contains ·.status)
    for s in live do
      HasModel.save { s with status := "cancelled", error := some why, updatedAt := now }.toRow
    return (live.filterMap (·.queueEntry)).toList

/-- What settling a fan-out job came to. -/
inductive Settled where
  /-- Sub-runs are still to submit or fail, or the job has moved on. -/
  | waiting
  /-- Every other sub-run is in, and the editor is to be queued. -/
  | editing (job : Job)
  /-- The merged review, edited when it has an editor, is the job's draft. -/
  | drafted (job : Job)
  /-- Every sub-run failed, or the merge could not be made: the job failed. -/
  | failed (job : Job)

/-- The key of the sub-run of `subs` that wrote comment `c` of their merge: the first whose review
    has it, its id aside, which the merge may have changed. -/
private def originOf (subs : List SubRun) (c : InlineComment) : Option String :=
  (subs.find? fun s => match s.review? with
    | some (.ok r) => r.comments.any ({ · with id := none } == { c with id := none })
    | _ => false).map (·.key)

/-- The draft `s` comes to: the edit, or the merge the editor was given, when it submitted none. -/
def draftOf (s : Edit.State) : Review :=
  s.edited?.getD (unedited s.merged s.notes)

/-- Settle fan-out job `jobId`: once every current sub-run that reviews is final, merge their
    partial reviews into its draft — written as the agent's, the first revision of its history,
    which is what a calibration job is scored on, after `finish` (an incremental re-review's
    follow-up line) — or, when none submitted one, fail it. With an editor (see "The editor"
    above) the merge is given to it first, and the draft is what it makes of it; or the merge, when
    it failed or there was nothing to edit. The job must still be
    `queued` or `running` at the version read, which keeps two settlements from both writing. -/
def settle (jobId : String) (finish : Job → Review → IO Review := fun _ r => pure r) :
    IO Settled := do
  let some job ← Platform.findJob jobId | return .waiting
  unless job.status? == some .queued || job.status? == some .running do return .waiting
  let all := (← current jobId).toList
  let subs := all.filter (!·.isEditor)
  let editor? := all.find? (·.isEditor)
  if subs.isEmpty || !subs.all (·.isFinal) then return .waiting
  let parts : List Part := subs.map fun s =>
    { category := s.category
    , review := if s.status == "submitted" then
        match s.review? with
        | some (.ok r) => some r
        | _ => none
      else none }
  let write (f : Job → Job) (revision : Job → Option (Author × String) := fun _ => none) :
      IO (Option Job) := do
    match ← Platform.updateJob jobId (revision := revision) fun j => do
        unless j.version == job.version &&
            (j.status? == some .queued || j.status? == some .running) do
          throw (.conflict "moved on")
        return f j
    with
    | .ok j => return some j
    | .error _ => return none
  -- Move the editor `e` from `waiting`, while the job is under way: whether this pass did.
  let begin_ (e : SubRun) (f : SubRun → SubRun) : IO Bool := do
    let r ← update e.id fun j cur => do
      unless cur.status == "waiting" do throw "moved on"
      unless j.status? == some .queued || j.status? == some .running do throw "moved on"
      return f cur
    return r matches .ok _
  let skip (e : SubRun) : IO Bool := begin_ e ({ · with status := "skipped" })
  if parts.all (·.review.isNone) then
    if let some e := editor? then
      if e.status == "waiting" then unless ← skip e do return .waiting
    let why := "; ".intercalate (subs.map fun s =>
      s!"{s.key}: {s.error.getD s.status}")
    match ← write fun j => { j with statusRaw := JobStatus.failed.toString
                                    error := some s!"every sub-run failed ({why})" } with
    | some j => return .failed j
    | none => return .waiting
  let merged ← match editor? with
    | none => (merge parts).assignIds
    | some e =>
      if !e.isFinal && e.status != "waiting" then return .waiting
      match e.edit? with
      -- Submitted, or failed: what it made of the merge, or the merge it was given.
      | some s => pure (draftOf s)
      | none =>
        let combined ← (combine parts).assignIds
        let notes := partNotes parts
        let merged := unedited combined notes
        if e.status == "waiting" then
          if merged.comments.isEmpty || (merged.validate matches .error _) then
            unless ← skip e do return .waiting
          else
            let (given', cut) := splitAtCap combined.comments Edit.maxGiven
            let state : Edit.State :=
              { merged := { combined with comments := given' }, cut, notes
              , pendingSince := some (← nowIso)
              , origins := combined.comments.filterMap fun c =>
                  return (← c.id, ← originOf subs c)
              , notReviewed := (subs.zip parts).filterMap fun (s, p) =>
                  if p.review.isNone then some s.key else none }
            unless ← begin_ e ({ · with status := "pending"
                                        reviewRaw := some state.toJson.compress }) do
              return .waiting
            return .editing job
        pure merged
  let merged ← finish job merged
  if let .error e := merged.validate then
    match ← write fun j => { j with statusRaw := JobStatus.failed.toString
                                    error := some s!"the sub-runs' reviews do not merge: {e}" } with
    | some j => return .failed j
    | none => return .waiting
  match ← write (revision := Job.revisionBy .agent) fun j =>
      { j.setReview merged with statusRaw := JobStatus.draft.toString, error := none } with
  | some j => return .drafted j
  | none => return .waiting

/-- What the platform cut of the merge of `subs`, a fan-out no editor was given: the least severe
    comments past what a review may carry. None while one is still to submit, nor of one that was
    cancelled. -/
def cutOf (subs : Array SubRun) : List InlineComment :=
  let reviews := subs.toList.filterMap fun s => (s.review?.bind (·.toOption)).map fun r =>
    ({ category := s.category, review := some r } : Part)
  -- Most fan-outs are far from it: those are not merged again to find nothing.
  let count := (reviews.map fun p => ((p.review.map (·.comments.length)).getD 0)).sum
  let unsettled (s : SubRun) : Bool := !s.isEditor && (!s.isFinal || s.status == "cancelled")
  if count ≤ maxInlineComments || subs.any unsettled then [] else
    (splitAtCap (combine reviews).comments maxInlineComments).2

/-- Every comment of `subs`, a job's current sub-runs, that is not in its draft, and why: those its
    editor, or the platform, left out. -/
def leftOut (subs : Array SubRun) : List (InlineComment × String) :=
  match subs.findSome? (·.edit?) with
  | some s => s.left
  | none => (cutOf subs).map (·, Edit.cutReason)

/-- What the editor of `subs`, a job's current sub-runs, came to (`edited` of the job's answer): the
    comments it dropped and merged and those the platform cut, or why it did not finish — it failed,
    or its job was made `stale` first, and the review is the merge unedited. Without an editor, what
    the platform cut alone; `null` with nothing to say, and until the editor is done. -/
def editedJson (subs : Array SubRun)
    (shown : Edit.State → Option String → Json := Edit.State.editedJson) : Json :=
  match subs.findSome? fun e => e.edit?.map (e, ·) with
  | some (e, s) => match e.status with
    | "submitted" => shown s none
    | "failed" | "cancelled" => shown s (some (e.error.getD "the editor did not finish"))
    | _ => .null
  | none =>
    let cut := cutOf subs
    if cut.isEmpty then .null else
      shown { merged := { decision := .comment, body := "", comments := [] }, cut } none

/-- What the editor of job `jobId`'s current round was given and did, once it was given anything. -/
def editOf (jobId : String) : IO (Option Edit.State) := return (← current jobId).findSome? (·.edit?)

end DiffReviewer.Fanout