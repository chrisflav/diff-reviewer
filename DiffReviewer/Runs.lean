import Lean.Data.Json
import DiffReviewer.Fanout
import DiffReviewer.Notes
import DiffReviewer.Platform

open Lean (Json)

/-!
# Reviews a person starts, and agent runs on them

The operator may review a pull request alone. `POST /api/v1/jobs` with `"agent": false` makes a
review job of the pull request's head that is a `draft` from the first, with an empty review, and
queues nothing: the person writes the review with the same editor, approves it and posts it as any
draft. A job of that head already under way — a draft, approved, or with an agent's run still to
come — that a person started is opened instead of a second one being made (`openForHead`); a job
the platform made for the head, an agent's review, is not: it is a review of its own. A review a
person started (`startedBy`) is theirs until they settle it: discovery never makes it `stale` when
the pull request moves on, and it is posted at the head it was written at, as GitHub allows.

## Running the agent

Running the agent is a separate action on a draft (`start`): it makes an **agent run**, a review
job of its own whose `runFor` names the draft's job, at the draft's head. The run is queued, run,
fanned out, made incremental and failed exactly as any review job is; only what becomes of its
review differs. One run of a job is under way at a time. Its job stays a `draft` meanwhile, and
the person goes on editing it. A job has at most `maxRunsPerDay` runs started in 24 hours.

When the run's review is in — the agent's submission, or its sub-runs' merge — it goes into its
job's draft (`settle`), and the run is `merged`:

- **The comments.** The person's stay as they are. The agent's are added after them, each marked
  as the agent's (`"origin": "agent"`), unless it repeats one already there (`Fanout.duplicate`:
  the same file, overlapping lines, near-identical words). A marked comment is a proposal: the
  person accepts it (the mark goes), edits it (which makes it theirs) or deletes it, and a draft
  holding one is not approved. Each gets a fresh id, and keeps the run's own as `fromRun`
  (`{run}/{id}`), by which what the person made of the agent's draft is followed
  (`Proposal.personEdits`). Past `maxInlineComments`, the agent's least severe are left out.
- **The summary and the decision** go together, and are never the draft's until the person takes
  them: they are offered beside the person's (`agentSummary`), who uses them or sets them aside,
  either of which removes the offer; a draft holding one is not approved, as one holding a
  proposed comment is not. A later run's offer replaces one still standing. Whatever of the
  agent's reaches GitHub, a person accepted.
- An approved draft is a draft again, as after any edit. A draft whose post may have reached
  GitHub is left until that is settled, and the run waits, a draft, for the workers to try again.
  A job that is no longer a draft, approved or rejected — posted, stale — takes no run's review:
  the run is made `stale`, with why, and keeps its review.

The write of the draft is a revision by `merge` — the person's work and the agent's proposals
together, neither's alone — in the same transaction as the run's move to `merged`. The agent's
draft is the run's own first revision. A run whose review this build cannot read is `failed`, with
why, so that it does not stand in the way of the next.
-/

namespace DiffReviewer.Runs

open Db.Query.DSL

/-- What a review a person starts holds at first: a comment that says nothing yet. -/
def emptyReview : Review := { decision := .comment, body := "", comments := [] }

/-- The field that marks a comment the agent added to a person's draft, until it is accepted. -/
def originField : String := "origin"

/-- The field of a merged review holding the summary and decision the agent's run gave. -/
def summaryField : String := "agentSummary"

/-- The field of a merged comment naming the run's comment it came from, `{run}/{id}`. -/
def fromRunField : String := "fromRun"

/-- The most agent runs a person starts on one job in 24 hours. -/
def maxRunsPerDay : Nat := 5

/-- Whether review `r` holds the agent's summary and decision, offered and not yet used or set
    aside. -/
def summaryPending (r : Review) : Bool := r.extra.any (·.1 == summaryField)

/-- Whether comment `c` is the agent's proposal, not yet accepted. -/
def proposedByAgent (c : InlineComment) : Bool :=
  c.extra.any fun (k, v) => k == originField && v == Json.str "agent"

/-- How many of `r`'s comments are the agent's proposals. -/
def proposals (r : Review) : Nat := (r.comments.filter proposedByAgent).length

/-- The statuses in which a review job of a head is under way: what `openForHead` opens rather
    than making another. -/
def openStatuses : List JobStatus := [.pending, .queued, .running, .draft, .approved]

/-- The statuses in which an agent run is under way, its review not yet in its job's draft. -/
def liveStatuses : List JobStatus := [.pending, .queued, .running, .draft]

/-- `id` unless `used` holds it; then `id` with `-a` added until it is unique, within
    `maxCommentIdLength`. -/
private def uniqueId (used : List String) (id : String) : Option String := Id.run do
  let mut out := id
  for _ in [0:8] do
    unless used.contains out do return some out
    out := out ++ "-a"
  return none

/-- `agent`'s comments, marked as the agent's, with every one that repeats a comment of `mine` or
    an earlier one of its own left out, and ids unique among `mine`'s; and how many were left out
    as repeats. -/
def proposed (mine agent : Review) : List InlineComment × Nat := Id.run do
  let marked := agent.comments.map fun c =>
    { c with extra := c.extra.filter (·.1 != originField) ++ [(originField, Json.str "agent")] }
  let (own, repeats) := Fanout.dedupe marked
  let fresh := own.filter fun c => !mine.comments.any (Fanout.duplicate · c)
  let mut used : List String := mine.comments.filterMap (·.id)
  let mut out : Array InlineComment := #[]
  for c in fresh do
    let id := c.id.bind (uniqueId used ·) |>.filter (·.length ≤ maxCommentIdLength)
    used := id.toList ++ used
    out := out.push { c with id }
  return (out.toList, repeats + (own.length - fresh.length))

/-- The person's review `mine` with run `runId`'s review `agent` merged in (see "Running the agent"
    above). Comments left without an id get one from `Review.assignIds` when written. -/
def merge (mine agent : Review) (runId : String) : Review :=
  let (fresh, repeats) := proposed mine agent
  let (kept, dropped) := capComments fresh (maxInlineComments - mine.comments.length)
  let left : Nat := dropped.foldl (fun n (_, k) => n + k) 0
  let note : Json := .mkObj [
    ("run", runId), ("decision", agent.decision.toJson), ("body", agent.body),
    ("added", kept.length), ("repeats", repeats), ("dropped", left)]
  { mine with
    comments := mine.comments ++ kept
    extra := mine.extra.filter (·.1 != summaryField) ++ [(summaryField, note)] }

/-- Run `runId`'s review `agent` with a fresh id on every comment, the run's own kept as
    `fromRun`: a merged comment is new to the draft, whatever id the agent gave it. -/
def withFreshIds (agent : Review) (runId : String) : IO Review := do
  let marked := agent.comments.map fun c =>
    let origin := c.id.map fun i => [(fromRunField, Json.str s!"{runId}/{i}")]
    { c with id := none
             extra := c.extra.filter (·.1 != fromRunField) ++ origin.getD [] }
  Review.assignIds { agent with comments := marked }

/-! ## The jobs -/

/-- The agent runs of job `id`, newest first. -/
def runsOf (id : String) : IO (Array Job) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.run_for = some id
    select j
    order_by_desc j.created_at
    order_by_desc j.id
  return rows.map Job.ofRow

/-- A run as its job's answers show it (`agentRuns`). -/
def runJson (r : Job) : Json :=
  let opt : Option String → Json := fun o => (o.map Json.str).getD .null
  .mkObj [("id", r.id), ("status", r.statusRaw), ("headSha", opt r.headSha),
          ("error", opt r.error), ("attempts", r.attempts), ("queueEntry", opt r.queueEntry),
          ("createdAt", r.createdAt), ("updatedAt", r.updatedAt)]

/-- The most runs of a job its answers show. -/
def maxRunsShown : Nat := 20

/-- The review job of `p`'s head of registered repository `repo` that a person's review opens: the
    newest one a person started that is under way (`openStatuses`), or else a new one, a `draft`
    with an empty review, `startedBy` `person`. A job the platform made, the agent's review of
    the head, is never opened in its place. Answers whether it was made, and the job. One
    transaction: two
    clicks make one job. -/
def openForHead (repo : Repo) (p : GitHub.Pull) : IO (Bool × Job) := do
  let now ← nowIso
  let job : Job :=
    { id := ← randomHex 8, owner := repo.owner, name := repo.name, prNumber := p.number
    , headSha := some p.headSha, baseSha := some p.baseSha, title := some p.title
    , prBody := some p.body, labelsRaw := some (Platform.labelsString p.labels)
    , headRepo := if p.headRepo.isEmpty then none else some p.headRepo
    , statusRaw := JobStatus.draft.toString, reviewRaw := some emptyReview.toJson.compress
    , startedBy := some "person", createdAt := now, updatedAt := now }
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let j ← from Store.JobRow
      guard j.owner = repo.owner
      guard j.name = repo.name
      guard j.pr_number = (p.number : Int)
      select j
      order_by_desc j.created_at
      order_by_desc j.id
    let under := (rows.map Job.ofRow).find? fun j =>
      j.isReview && j.byPerson && j.headSha == some p.headSha &&
        j.status?.any (openStatuses.contains ·)
    if let some j := under then
      -- A job written before the platform kept head repositories (`0017`) learns its own now,
      -- without a new version (`Platform.setHeadRepo`): its agent runs copy it.
      if j.headRepo.isNone && !p.headRepo.isEmpty then
        let j := { j with headRepo := some p.headRepo }
        HasModel.save j.toRow
        return (false, j)
      return (false, j)
    HasModel.save job.toRow
    return (true, job)

private def nowEpoch : IO Int :=
  return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- Why an agent run is not started. -/
inductive StartError where
  | notFound
  | conflict (why : String)
  /-- `maxRunsPerDay` runs were started on the job in the last 24 hours. -/
  | capped (why : String)

/-- Start an agent run on job `id`, which the client read at `version`: a review job's `draft`,
    not itself a run, at a head, whose post is not under way, and with no run under way. The run
    is a new `pending` review job of the same head, for the workers to queue; the job itself is
    not written. The job's `run` notes for the next run are given to it. At most `maxRunsPerDay`
    are started on a job in 24 hours (`capped`). Answers the run. -/
def start (id : String) (version : Nat) : IO (Except StartError Job) := do
  let now ← nowIso
  let dayAgo := isoOfEpoch ((← nowEpoch) - 86400)
  let runId ← randomHex 8
  Store.transact do
    let some job ← Platform.fetchJob id | return .error .notFound
    unless job.version == version do
      return .error (.conflict s!"job {id} has changed since it was read (version {version}, now \
{job.version}); reload it")
    if let some p := job.runFor then
      return .error (.conflict s!"job {id} is itself an agent run of job {p}")
    unless job.isReview do
      return .error (.conflict s!"job {id} is a {job.kindRaw.getD "review"} job; the agent runs \
on reviews only")
    unless job.status? == some .draft do
      return .error (.conflict s!"job {id} is {job.statusRaw}; the agent is run on a draft")
    let some head := job.headSha
      | return .error (.conflict s!"job {id} names no head commit to review")
    let runs ← HasModel.fetch <| query% do
      let j ← from Store.JobRow
      guard j.run_for = some id
      select j
    if let some r := (runs.map Job.ofRow).find? (·.status?.any (liveStatuses.contains ·)) then
      return .error (.conflict s!"agent run {r.id} of job {id} is {r.statusRaw}; wait for its \
review")
    let recent := runs.filter (dayAgo < ·.created_at)
    if recent.size ≥ maxRunsPerDay then
      let first := ((recent.map (·.created_at)).qsort (· < ·))[0]?.getD now
      return .error (.capped s!"job {id} has had {recent.size} agent runs in 24 hours, the most \
one review may have; the next may be started 24 hours after {first}")
    let run : Job :=
      { id := runId, owner := job.owner, name := job.name, prNumber := job.prNumber
      , headSha := some head, baseSha := job.baseSha, title := job.title, prBody := job.prBody
      , labelsRaw := job.labelsRaw, runFor := some id, headRepo := job.headRepo
      , createdAt := now, updatedAt := now }
    HasModel.save run.toRow
    Notes.bindIn id runId
    return .ok run

/-- What became of a run's review. -/
inductive Outcome where
  /-- Merged into its job's draft, now this job. -/
  | merged (job : Job)
  /-- Its job's post may have reached GitHub: the run is tried again once that is settled. -/
  | waiting (why : String)
  /-- Its job takes no run's review: the run is `stale`, with why. -/
  | dropped (why : String)
  /-- Not a run with a review in, or not there. -/
  | none

/-- Put the review of `run`, an agent run that is a `draft`, into its job's draft, and make the
    run `merged` (see "Running the agent" above). -/
def settle (run : Job) : IO Outcome := do
  let some jobId := run.runFor | return .none
  let agent ← match run.review? with
    | some (.ok a) => pure a
    | none => return .none
    | some (.error e) =>
      -- Unreadable, it would stand as a run under way for ever, and no other could be started.
      let why := s!"the agent's review cannot be read by this build ({e}); it was not merged"
      match ← Platform.updateJob run.id fun r => do
          unless r.status? == some .draft do throw (.conflict "moved on")
          return { r with statusRaw := JobStatus.failed.toString, error := some why } with
      | .ok _ => return .dropped why
      | .error _ => return .none
  let agent ← withFreshIds agent run.id
  let r ← Platform.updateJobs jobId run.id (revision := Job.revisionBy .merge) fun job r => do
    unless r.status? == some .draft do throw (.conflict "moved on")
    let drop (why : String) : Except Platform.UpdateError (Option Job × Job) :=
      .ok (none, { r with statusRaw := JobStatus.stale.toString, error := some why })
    let takes := [JobStatus.draft, .approved, .rejected]
    unless job.isReview && !job.isRun && job.status?.any (takes.contains ·) do
      return ← drop s!"job {job.id} is {job.statusRaw}; the agent's review was not merged into it"
    if let some why := job.claimBlocks then throw (.conflict why)
    let mine ← match job.review? with
      | none => pure emptyReview
      | some (.ok m) => pure m
      | some (.error e) =>
        return ← drop s!"job {job.id}'s review cannot be read by this build ({e}); the agent's \
review was not merged into it"
    let (rubricSha, rubricVersion) := if job.rubricSha.isNone && job.rubricVersion.isNone
      then (r.rubricSha, r.rubricVersion) else (job.rubricSha, job.rubricVersion)
    let status := if job.status? == some .approved then JobStatus.draft.toString else job.statusRaw
    let merged := { job.setReview (merge mine agent r.id) with
      statusRaw := status, postDirect := false, prType := job.prType <|> r.prType
      -- The draft's post-review actions are the person's; the run's proposals when it has none.
      -- None kept from the run once a person set them, even to none.
      postActionsRaw := if job.postActions.isEmpty && !job.postActionsByPerson then
        r.postActionsRaw else job.postActionsRaw
      rubricSha, rubricVersion, previousCommentsRaw := r.previousCommentsRaw <|>
        job.previousCommentsRaw }
    return (some merged, { r with statusRaw := JobStatus.merged.toString, error := none })
  match r with
  | .ok (some j, _) => return .merged j
  | .ok (none, r) => return .dropped (r.error.getD "")
  | .error (.conflict "moved on") | .error .notFound => return .none
  | .error (.conflict why) | .error (.invalid why) => return .waiting why

end DiffReviewer.Runs