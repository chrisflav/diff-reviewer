import Lean.Data.Json
import DiffReviewer.Types
import DiffReviewer.Rubric
import DiffReviewer.Store
import DiffReviewer.GitHub
import DiffReviewer.PostActions

open Lean (Json)

/-!
# The platform's records

What the review platform keeps: the repositories it reviews, and one **job** per review of a pull
request. A job moves through `pending → queued → running → draft → approved → posted`; `rejected`
is a draft somebody discarded, `stale` a draft whose pull request has moved on since, and `failed`
a run that ended without a review. The moves a person may make are here (`personCanMove`); the
platform's own — queueing, following the run, the agent's submission, posting — are made by
`DiffReviewer.Workers` and the agent API, each with the check of the state it expects.

A job is of a **kind** (`JobKind`): a `review` of a pull request, posted once a person approves
it, or a `calibration` — a review of a past commit, scored against a trusted reviewer's review of
it (`DiffReviewer.Calibration`) and never approved, claimed or posted, a rubric `proposal`, or
one of evaluation's (`DiffReviewer.Eval`): a `judge` of an eval review against the person's, or a
`curation` of a repository's eval set; none of those is ever posted either. A kind this build does
not know is treated as one that is never posted.

A review a person starts without the agent is a `draft` from the first (`DiffReviewer.Runs`). An
agent run they start on it later is a review job of its own (`runFor` names the job it is for):
it is queued and run as any other, and its review goes into the person's draft beside theirs,
after which it is `merged`. A run is never edited, approved or posted.

Beside them, the **revisions** of each job's review, only ever appended to — every write of it, by
the agent, a person or (once posted) GitHub, with what it said. (The versions of each repository's
rubric document kept here before rubrics lived in git, `DiffReviewer.Rubrics`, are read and never
written.) The agent's draft beside what was
posted is what calibration learns from, so a revision is written in the same transaction as the
write it records (`updateJob`'s `revision`): there is no review the history does not have.
-/

namespace DiffReviewer

/-! ## Time and ids -/

/-- Days since 1970-01-01 to a civil date (Howard Hinnant's `civil_from_days`). -/
private def civilOfDays (z : Int) : Int × Nat × Nat :=
  let z := z + 719468
  let era := (if z ≥ 0 then z else z - 146096) / 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  ((if m ≤ 2 then y + 1 else y), m.toNat, d.toNat)

private def pad2 (n : Nat) : String := if n < 10 then s!"0{n}" else toString n

/-- An epoch second as RFC 3339 in UTC, `2026-10-24T20:18:25Z`. -/
def isoOfEpoch (t : Int) : String :=
  let days := (if t ≥ 0 then t else t - 86399) / 86400
  let secs := (t - days * 86400).toNat
  let (y, m, d) := civilOfDays days
  s!"{y}-{pad2 m}-{pad2 d}T{pad2 (secs / 3600)}:{pad2 (secs / 60 % 60)}:{pad2 (secs % 60)}Z"

/-- The epoch second of an instant as `isoOfEpoch` writes it, `2026-10-24T20:18:25Z`; none for
    anything else. -/
def epochOfIso? (s : String) : Option Int := do
  let num (a b : Nat) : Option Int := ((s.drop a).take (b - a)).toString.toNat?.map Int.ofNat
  guard (s.length == 20 && s.endsWith "Z")
  let y ← num 0 4
  let m ← num 5 7
  let d ← num 8 10
  let hh ← num 11 13
  let mm ← num 14 16
  let ss ← num 17 19
  -- Days from the civil date, the inverse of `civilOfDays`.
  let y' := if m ≤ 2 then y - 1 else y
  let era := (if y' ≥ 0 then y' else y' - 399) / 400
  let yoe := y' - era * 400
  let doy := (153 * (if m > 2 then m - 3 else m + 9) + 2) / 5 + d - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  let days := era * 146097 + doe - 719468
  return days * 86400 + hh * 3600 + mm * 60 + ss

def nowIso : IO String := do
  return isoOfEpoch (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

private def hexDigit (n : Nat) : Char :=
  "0123456789abcdef".toList[n % 16]!

/-- `n` random bytes, hex-encoded. -/
def randomHex (n : Nat) : IO String := do
  let bytes ← IO.getRandomBytes n.toUSize
  return String.ofList (bytes.toList.flatMap fun b => [hexDigit (b.toNat / 16), hexDigit b.toNat])

/-! ## Repositories -/

/-- Whether a review is posted as soon as the agent submits it, or waits for a person. -/
inductive PostingMode where
  | staged
  | direct
  deriving Repr, BEq, DecidableEq

def PostingMode.toString : PostingMode → String
  | .staged => "staged"
  | .direct => "direct"

def PostingMode.ofString? : String → Option PostingMode
  | "staged" => some .staged
  | "direct" => some .direct
  | _        => none

/-- The most sub-runs a fan-out review makes unless the repository says otherwise. -/
def defaultMaxFanout : Nat := 8

/-- The largest `maxFanout` a repository may set: a sub-run for every category a type may have,
    and the default. -/
def maxFanoutLimit : Nat := maxCategories + 1

/-- The largest ready target a repository may set. -/
def maxReadyTarget : Nat := 500

/-- What, after the operator's last review of a pull request, puts it back in the inbox's
    *waiting for me* (`DiffReviewer.Inbox`): a repository's rule, since repositories mark "the
    author is done" differently. Each fires on what someone other than the operator did after that
    review. -/
inductive Trigger where
  /-- The operator is mentioned (`@login`) in a comment, a review or the description. -/
  | mention
  /-- The operator's review is requested again: a request of them, or of a team of theirs,
      standing now, whose latest making is after their last review. GitHub drops a request when
      its reviewer reviews, but not for a reply in a thread, so one standing now need not be new. -/
  | reRequest
  /-- The pull request's head is not the commit the operator last reviewed. -/
  | newCommits
  /-- Label `name` was removed, and is not back: mathlib's `awaiting-author`, say. -/
  | labelRemoved (name : String)
  deriving Repr, BEq, Inhabited

def Trigger.toString : Trigger → String
  | .mention => "mention"
  | .reRequest => "reRequest"
  | .newCommits => "newCommits"
  | .labelRemoved n => s!"labelRemoved:{n}"

/-- The longest label name a trigger names, in characters, as `GitHub.maxLabelNameChars`. -/
def maxTriggerLabelChars : Nat := 100

/-- The most triggers a repository sets. -/
def maxTriggers : Nat := 10

/-- The trigger `s` names, if it names one: a `labelRemoved:` names a label, without line breaks
    and at most `maxTriggerLabelChars` long, compared without case. -/
def Trigger.ofString? (s : String) : Option Trigger :=
  match s with
  | "mention" => some .mention
  | "reRequest" => some .reRequest
  | "newCommits" => some .newCommits
  | _ =>
    if s.startsWith "labelRemoved:" then
      let n := (s.drop "labelRemoved:".length).toString.trimAscii.toString
      if n.isEmpty || n.length > maxTriggerLabelChars || n.toList.any (fun c => c.toNat < 32) then
        none
      else some (.labelRemoved n)
    else none

/-- The triggers of a repository that sets none: a mention, or the review requested again. -/
def defaultTriggers : List Trigger := [.mention, .reRequest]

/-- The triggers a column holds: a JSON array of their names, none read being the default. A name
    this build does not know is left out. -/
def triggersOfRaw (raw : Option String) : List Trigger :=
  match raw.map Json.parse with
  | some (.ok (.arr xs)) => xs.toList.filterMap fun x => x.getStr?.toOption.bind Trigger.ofString?
  | _ => defaultTriggers

structure Repo where
  owner      : String
  name       : String
  mode       : PostingMode := .staged
  /-- Whether the platform finds the open pull requests itself and makes a job for each new head,
      rather than reviewing only what it is asked to. -/
  autoReview : Bool := false
  /-- The GitHub logins, in lower case, whose reviews of the repository's pull requests
      calibration imports and scores the agent against. -/
  trustedReviewers : List String := []
  /-- The style notes the repository had before they moved to the rubrics repository
      (`style.md`): what the export reads, and nothing else does. -/
  styleNotes : String := ""
  /-- The share of new calibration samples, in percent, held out for measuring (`eval`); the rest
      are the `pool` examples and proposals learn from. A sample's split is fixed once made. -/
  evalShare  : Nat := 50
  /-- The version of the style notes before they moved to the rubrics repository; 0 before any. -/
  styleNotesVersion : Nat := 0
  /-- The pull request type every review of the repository is of, fixed by the operator: the
      agent does not pick one, and a type with `fanout` fans out (`Rubric.fanoutPlan`). `none`
      lets the agent pick. -/
  prType     : Option String := none
  /-- The most sub-runs one fan-out review may make; a review that would make more is refused
      (`failed`, with why). -/
  maxFanout  : Nat := defaultMaxFanout
  /-- Whether a new head of a pull request whose review was posted is reviewed incrementally: the
      changes since the posted review only, with that review in the agent's context. -/
  incremental : Bool := true
  /-- Whether the agent's instructions ask it to check its code suggestions with `agent
      try-suggestion`, which elaborates the pull request's code in a sandbox. Off by default: it
      needs a sandbox and a build in the agent's checkout, which not every deployment has. -/
  checkSuggestions : Bool := false
  /-- What puts a pull request the operator reviewed back in the inbox's *waiting for me*. -/
  reReviewTriggers : List Trigger := defaultTriggers
  /-- What may be done on a pull request once its review is posted, picked at each approval
      (`DiffReviewer.PostActions`), in the order they run. -/
  postActions : List PostActions.Action := []
  /-- The list as its column keeps it, entries that do not read among them
      (`PostActions.listEntriesOfRaw`): what is written back, so that a write of other settings
      keeps them. Set with `postActions` whenever that is written. -/
  postActionsRaw : Option String := none
  /-- The triage presets a review's post-review actions are taken from
      (`DiffReviewer.PostActions.Preset`), in the order they are offered: while none was written,
      those `postActions` stand for, and mathlib4's own (`PostActions.defaultPresets`). -/
  presets : List PostActions.Preset := []
  /-- The presets as their column keeps them, entries that do not read among them; none while
      none was written. -/
  presetsRaw : Option String := none
  /-- How many pull requests discovery keeps ready for the operator: found for them and reviewed
      by the agent at their head (`Discovery.Pool`). Rules with a `priority` make review jobs only
      while fewer are ready or under way; none is no target, and every rule runs as it would. -/
  readyTarget : Option Nat := none
  /-- Incremented by every write of the settings, so that a stale page is refused (`409`) rather
      than overwriting what it never saw. -/
  version    : Nat := 1
  createdAt  : String
  deriving Repr

def Repo.slug (r : Repo) : String := s!"{r.owner}/{r.name}"

/-- How a review of the repository under `doc` is fanned out (`Rubric.fanoutPlan`), for the type it
    fixes. Without an editor in `direct` mode, whatever the rubric says: its reviews are posted as
    they are drafted, so nobody would read what an editor dropped before they are out. -/
def Repo.fanoutPlan (r : Repo) (doc : Rubric) : Option FanoutPlan :=
  (doc.fanoutPlan r.prType).map fun p => { p with edit := p.edit && r.mode != .direct }

/-- How a review of the repository under `doc` reviews by subagents (`Rubric.subagentPlan`), for
    the type it fixes, if it does. -/
def Repo.subagentPlan (r : Repo) (doc : Rubric) : Option SubagentPlan :=
  doc.subagentPlan r.prType

def Repo.toJson (r : Repo) : Json :=
  .mkObj [("owner", r.owner), ("name", r.name), ("mode", r.mode.toString),
          ("autoReview", r.autoReview),
          ("trustedReviewers", .arr (r.trustedReviewers.map Json.str).toArray),
          ("evalShare", r.evalShare),
          ("prType", (r.prType.map Json.str).getD .null), ("maxFanout", r.maxFanout),
          ("incremental", r.incremental), ("checkSuggestions", r.checkSuggestions),
          ("reReviewTriggers", .arr (r.reReviewTriggers.map (Json.str ·.toString)).toArray),
          ("presets", .arr (r.presets.map (·.toJson)).toArray),
          ("invalidPresets", .arr (PostActions.invalidOf
            (PostActions.presetEntriesOfRaw r.presetsRaw) |>.map (·.toJson))),
          ("readyTarget", (r.readyTarget.map fun (n : Nat) => (n : Json)).getD .null),
          ("version", r.version), ("createdAt", r.createdAt)]

/-- The strings a column holding a JSON array of strings holds; anything else is none. -/
def stringsOfRaw (raw : Option String) : List String :=
  match raw.map Json.parse with
  | some (.ok (.arr xs)) => xs.toList.filterMap (·.getStr?.toOption)
  | _ => []

private def trustedOfRaw (raw : Option String) : List String := stringsOfRaw raw

/-- `xs` as a column of a JSON array of strings. -/
def rawOfStrings (xs : List String) : String := (Json.arr (xs.map Json.str).toArray).compress

private def Repo.ofRow (row : Store.RepoRow) : Repo :=
  { owner := row.owner, name := row.name, createdAt := row.created_at
  , mode := (PostingMode.ofString? row.mode).getD .staged
  , autoReview := row.auto_review.getD false
  , trustedReviewers := trustedOfRaw row.trusted_reviewers
  , styleNotes := row.style_notes.getD ""
  , evalShare := (row.eval_share.getD 50).toNat
  , styleNotesVersion := (row.style_notes_version.getD 0).toNat
  , prType := row.pr_type.filter (!·.isEmpty)
  , maxFanout := (row.max_fanout.map (·.toNat)).getD defaultMaxFanout
  , incremental := row.incremental.getD true
  , checkSuggestions := row.check_suggestions.getD false
  , reReviewTriggers := triggersOfRaw row.re_review_triggers
  , postActions := PostActions.listOfRaw row.post_actions, postActionsRaw := row.post_actions
  , presets := match row.presets with
      | none => PostActions.defaultPresets s!"{row.owner}/{row.name}"
          (PostActions.listOfRaw row.post_actions)
      | some _ => (PostActions.presetEntriesOfRaw row.presets).toList.filterMap (·.toOption)
  , presetsRaw := row.presets
  , readyTarget := row.ready_target.map (·.toNat)
  , version := (row.version.getD 1).toNat }

/-- The repository as its row, for a write. -/
private def Repo.toRow (r : Repo) : Store.RepoRow :=
  { owner := r.owner, name := r.name, mode := r.mode.toString, created_at := r.createdAt
  , auto_review := some r.autoReview
  , trusted_reviewers := some (Json.arr (r.trustedReviewers.map Json.str).toArray).compress
  , style_notes := some r.styleNotes, eval_share := some r.evalShare
  , style_notes_version := some r.styleNotesVersion, pr_type := r.prType
  , max_fanout := some r.maxFanout, incremental := some r.incremental
  , check_suggestions := some r.checkSuggestions
  , re_review_triggers := some (rawOfStrings (r.reReviewTriggers.map (·.toString)))
  , post_actions := r.postActionsRaw, presets := r.presetsRaw
  , ready_target := r.readyTarget.map Int.ofNat
  , version := some r.version }

/-! ## Provenance -/

/-- What a rubric version or a version of the style notes was derived from: the calibration
    samples (by id) and the pull requests (`owner/name#pr`) the context of the rubric proposal it
    came from drew on — its misses, its unmatched comments, its people's edits — and every earlier
    version's, since what a version learned is never forgotten by the next. A score of any sample
    of those pull requests, made under such a version, is `derived`
    (`Calibration.derivedOf`). -/
structure Provenance where
  samples : List String := []
  prs     : List String := []
  deriving Repr, BEq, Inhabited

def Provenance.union (a b : Provenance) : Provenance :=
  { samples := (a.samples ++ b.samples).eraseDups, prs := (a.prs ++ b.prs).eraseDups }

/-- The key of pull request `pr` of `owner/name`, as provenance records it. -/
def prKey (owner name : String) (pr : Nat) : String := s!"{owner}/{name}#{pr}"

/-- Whether `s` can be a GitHub login: 1 to 39 letters, digits and single hyphens, not starting or
    ending with one. -/
def validLogin (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 39 && !s.startsWith "-" && !s.endsWith "-" &&
    (s.splitOn "--").length == 1 && s.all fun c => c.isAlphanum || c == '-'

/-- The most trusted reviewers a repository names. -/
def maxTrustedReviewers : Nat := 50

/-- Whether `s` can be one half of a GitHub `owner/name`: letters, digits, `-`, `_` and `.`, not
    starting with a dot. Checked because both halves end up in URLs and, later, clone paths. -/
def validSlugPart (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 100 && !s.startsWith "." &&
    s.all fun c => c.isAlphanum || c == '-' || c == '_' || c == '.'

/-! ## Jobs -/

inductive JobStatus where
  | pending | queued | running | draft | approved | posted | rejected | stale | failed
  /-- An agent run of another job (`Job.runFor`) whose review went into that job's draft. -/
  | merged
  deriving Repr, BEq, DecidableEq

def JobStatus.all : List JobStatus :=
  [.pending, .queued, .running, .draft, .approved, .posted, .rejected, .stale, .failed, .merged]

def JobStatus.toString : JobStatus → String
  | .pending  => "pending"
  | .queued   => "queued"
  | .running  => "running"
  | .draft    => "draft"
  | .approved => "approved"
  | .posted   => "posted"
  | .rejected => "rejected"
  | .stale    => "stale"
  | .failed   => "failed"
  | .merged   => "merged"

def JobStatus.ofString? (s : String) : Option JobStatus :=
  JobStatus.all.find? (·.toString == s)

/-- The moves a person makes on a job from the platform. Everything else — queueing, running, the
    agent's draft, posting to GitHub — is the platform's own doing, and no request can claim it.
    Posting is asked for with its own action (`POST /api/v1/jobs/{id}/post`), which makes the
    `draft → approved` move as it asks GitHub, and the `approved → posted` move only once GitHub
    has the review: `approved` is a review whose post was asked for and is not on GitHub yet. A
    person no longer approves a review on its own. `failed → pending` asks for another run. -/
def JobStatus.personCanMove : JobStatus → JobStatus → Bool
  | .draft,    .rejected => true
  | .draft,    .stale    => true
  | .approved, .draft    => true
  | .rejected, .draft    => true
  | .failed,   .pending  => true
  | _,         _         => false

/-- Whether a person may replace the review of a job in this state. Not while the agent may still
    be writing one (`queued`, `running`) — the person takes the agent's review over instead, into
    a draft of their own (`Runs.takeOver`) — and not once it is history (`posted`, `stale`). A
    `pending` job may be reviewed by hand. -/
def JobStatus.personCanEdit : JobStatus → Bool
  | .pending | .draft | .approved | .rejected => true
  | _ => false

/-- What a job is for. -/
inductive JobKind where
  /-- A review of a pull request, posted once a person approves it. -/
  | review
  /-- A review of a past commit of a closed pull request, scored against a trusted reviewer's
      review of the same commit. Never posted, never approved, never made `stale` by discovery. -/
  | calibration
  /-- A rubric proposal: an agent reads the repository's calibration data and proposes a rubric
      document, which a person accepts or rejects (`DiffReviewer.Proposal`). Of the repository,
      not of a pull request (its `prNumber` is 0), and never posted. -/
  | proposal
  /-- An eval judge: an agent reads the diff of an eval sample, the trusted reviewer's comments on
      it and the agent's review of it, and says which of the person's points the review caught
      (`DiffReviewer.Eval`). Of the sample's pull request and commit, and never posted. -/
  | judge
  /-- An eval curator: an agent reads the pre-filtered candidates for a repository's eval set and
      proposes a ranked, diverse set of them, which a person confirms (`DiffReviewer.Eval`). Of
      the repository, like a proposal (`prNumber` 0), and never posted. -/
  | curation
  /-- A picker: an agent reads the open pull requests a discovery rule matched and picks the few
      to review now, with why (`DiffReviewer.Discovery`); the platform makes their review jobs. Of
      the repository, like a curator (`prNumber` 0), and never posted. -/
  | picker
  deriving Repr, BEq, DecidableEq

def JobKind.toString : JobKind → String
  | .review      => "review"
  | .calibration => "calibration"
  | .proposal    => "proposal"
  | .judge       => "judge"
  | .curation    => "curation"
  | .picker      => "picker"

def JobKind.ofString? : String → Option JobKind
  | "review"      => some .review
  | "calibration" => some .calibration
  | "proposal"    => some .proposal
  | "judge"       => some .judge
  | "curation"    => some .curation
  | "picker"      => some .picker
  | _             => none

/-- One review job.

    The status and the review are kept as the strings the row holds, and parsed when read: a value
    this build does not understand — a status a newer one wrote, a review with a decision it does
    not know — is shown as it is and written back untouched, never replaced by a default. Such a
    job is read-only to this build. -/
structure Job where
  id         : String
  owner      : String
  name       : String
  prNumber   : Nat
  headSha    : Option String := none
  statusRaw  : String := "pending"
  queueEntry : Option String := none
  /-- The review as stored: `Review.toJson`, compressed. -/
  reviewRaw  : Option String := none
  /-- Incremented by every write, so that a client acting on what it last read can be told it was
      not the latest (`409`) instead of overwriting what it never saw. -/
  version    : Nat := 1
  createdAt  : String
  updatedAt  : String
  /-- The pull request's base commit, title and description, from GitHub. -/
  baseSha    : Option String := none
  title      : Option String := none
  prBody     : Option String := none
  /-- What the last platform step on the job failed with, until one succeeds. -/
  error      : Option String := none
  /-- The kind of pull request the agent said it reviewed. -/
  prType     : Option String := none
  /-- How many times the job has been queued on orchestra. -/
  attempts   : Nat := 0
  /-- When posting the review last began, while its outcome is not known. -/
  postStartedAt : Option String := none
  /-- The posted review on GitHub. -/
  postedUrl  : Option String := none
  /-- How the review was posted, when that differs from what it says. -/
  postNote   : Option String := none
  /-- The review as GitHub holds it, `{"id", "url", "body"}`, once posted. -/
  postedReview : Option String := none
  /-- The version of the repository's rubric the review was checked against: 0 when the repository
      had none, `none` for a job reviewed before rubrics existed. -/
  rubricVersion : Option Nat := none
  /-- How many times the platform has posted the review on its own (`direct`). -/
  directPosts : Nat := 0
  /-- Whether the last claim to post was the platform's own, which it may make again. -/
  postDirect : Bool := false
  /-- What the job is for, as stored: `none` is a review (`JobKind`). -/
  kindRaw    : Option String := none
  /-- The calibration sample a `calibration` job reviews, and the run that asked for it. -/
  sampleId   : Option String := none
  runId      : Option String := none
  /-- The version of the style notes the agent was given when it read the job, as
      `rubricVersion` records the rubric: what `Calibration.derivedOf` judges its score by. -/
  notesVersion : Option Nat := none
  /-- The round of sub-runs the job's current attempt is reviewed by (`DiffReviewer.Fanout`), or
      `none` when it is run as one run: a sub-run of any other round is history. -/
  fanoutRound : Option Nat := none
  /-- An incremental re-review: the job whose posted review it follows up, the head that review
      was of, from which the diff it reviews starts, and the commits since, as stored (a JSON
      array of `{"sha", "message"}`). -/
  previousJob : Option String := none
  incrementalSince : Option String := none
  incrementalCommitsRaw : Option String := none
  /-- Why a review that would have been incremental is a full one (a force-push). -/
  fullReviewReason : Option String := none
  /-- The head the incremental decision was made at: it is made once a head. -/
  incrementalHead : Option String := none
  /-- Whether a calibration job's task is checked out at its commit, isolated (`true`), or —
      its commit no longer reached by its pull request's head, after a force-push — runs on the
      default branch, from the diff alone (`false`); `none` until it is decided, when it is first
      queued, and for a job of another kind. A job run before checkouts has `none`, and ran on
      the default branch. -/
  isolated : Option Bool := none
  /-- The commit of the rubrics repository the job's agent reviews by (`DiffReviewer.Rubrics`):
      pinned when the job is queued (a calibration job's, when its run is made), so that what its
      agent reads never moves under it. `none` for a job reviewed before rubrics lived in git —
      `rubricVersion` names its rubric — or with no rubrics repository to read. -/
  rubricSha : Option String := none
  /-- The pull request's labels as stored, a JSON array of `GitHub.Label.toJson`: what GitHub
      gave when the platform last read the pull request, `none` until it has. Shown, never acted
      on, and so written without a new version (`setLabels`). -/
  labelsRaw : Option String := none
  /-- What the agent said of the operator's earlier inline comments it was shown, as stored: a
      JSON array of `{"id", "addressed", "note"}` (`DiffReviewer.Inbox`). -/
  previousCommentsRaw : Option String := none
  /-- The ids of the operator's earlier comments `agent show` offered its agent, a JSON array. -/
  previousOfferedRaw : Option String := none
  /-- For an agent run a person started on a review job, that job (`DiffReviewer.Runs`). -/
  runFor : Option String := none
  /-- `person` for a review a person started without the agent (`Runs.openForHead`). -/
  startedBy : Option String := none
  /-- The post-review actions picked when the review was approved, and what became of each: a
      JSON array of `PostActions.Run`. -/
  postActionsRaw : Option String := none
  /-- The repository the pull request's head branch is of, `owner/name` in lower case, when the
      platform has read it: a fork's, or the repository's own. -/
  headRepo : Option String := none
  /-- The discovery rule that found the pull request (`DiffReviewer.Discovery`): a rule's id,
      `autoReview` for the repository's unfiltered discovery, `none` for a job asked for by
      hand. -/
  ruleId : Option String := none
  /-- Why a picker chose the pull request, and the picker job, when one did. -/
  pickReason : Option String := none
  pickerJob : Option String := none
  /-- Whether the review is run as one run whatever its rubric says of fan-out, as the rule that
      found it asks. -/
  fanoutOff : Bool := false
  /-- When a person last approved or rejected the review: kept when the job is made `stale`,
      cleared when the verdict is taken back (back to `draft`). Set by `updateJob`. -/
  approvedAt : Option String := none
  rejectedAt : Option String := none
  /-- Whether its run reviews by subagents (`Rubric.subagentPlan`), as decided when it was queued:
      one run, given `Limits.subagentRunBudget`. -/
  subagents : Bool := false
  /-- The budget, in cents of a dollar, its runs were queued with (each sub-run's, in a fan-out);
      `none` before it was queued, or when orchestra was asked for none. -/
  runBudget : Option Nat := none
  /-- What orchestra did with the budget asked for, when it was not that: refused over its
      ceiling, and the run queued with the client's default instead. -/
  budgetNote : Option String := none
  /-- Whether a person set the review's post-review actions, even to none: an agent run's
      proposals are then not taken. -/
  postActionsByPerson : Bool := false
  /-- The sequence number of the page's last write of the actions, if any. -/
  postActionsSeq : Option Nat := none
  /-- The model its runs were queued with (orchestra's `model`), when one was named: a review of
      an eval run that names one (`Eval.Run.model`). -/
  model : Option String := none
  /-- For an agent run that was the platform's review of the head until a person took it over
      (`Runs.takeOver`), when they did. -/
  takenOverAt : Option String := none

/-- The post-review actions of `j`, in the order they run. -/
def Job.postActions (j : Job) : Array PostActions.Run := PostActions.runsOfRaw j.postActionsRaw

/-- The job's post-review actions entry by entry, those that do not read among them: kept, shown
    as invalid, never run. -/
def Job.postActionEntries (j : Job) : Array (Except PostActions.Invalid PostActions.Run) :=
  PostActions.runEntriesOfRaw j.postActionsRaw

/-- The ids a job's `previousOfferedRaw` holds; none when it holds nothing readable. -/
def offeredIds (raw : Option String) : List Nat :=
  match raw.bind (Json.parse · |>.toOption) with
  | some (.arr xs) => xs.toList.filterMap (·.getNat?.toOption)
  | _ => []

def Job.status? (j : Job) : Option JobStatus := JobStatus.ofString? j.statusRaw

/-- The job's kind; `none` for a kind this build does not know. -/
def Job.kind? (j : Job) : Option JobKind :=
  match j.kindRaw with
  | none   => some .review
  | some k => JobKind.ofString? k

/-- Whether the job is a review to post: of the kind `review`. A job of any other kind — a
    calibration, or a kind a newer build wrote — is never approved, claimed or posted. -/
def Job.isReview (j : Job) : Bool := j.kind? == some .review

/-- Whether the job is of the repository rather than of a pull request (its `prNumber` is 0): a
    rubric proposal, an eval curator or a picker, queued through the proposals' orchestra client
    and read and submitted through the proposals' agent routes. -/
def Job.ofRepository (j : Job) : Bool :=
  j.kind? == some .proposal || j.kind? == some .curation || j.kind? == some .picker

/-- Whether the job is calibration's or evaluation's own — a review of a past commit, a judge —
    which nobody waits for as they do for a review: queued after the reviews, and through a client
    of its own when there is one (`Workers.Services.evals`). -/
def Job.forEvals (j : Job) : Bool :=
  j.kind? == some .calibration || j.kind? == some .judge

/-- Whether the job is an agent run of another review job, whose draft its review goes into. -/
def Job.isRun (j : Job) : Bool := j.runFor.isSome

/-- Whether a person started the review, without the agent (`Runs.openForHead`). -/
def Job.byPerson (j : Job) : Bool := j.startedBy == some "person"

/-- Whether review job `j` is a person's draft nobody wrote to: opened by visiting the pull
    request's page (`Runs.openForHead`), at its first version, its review empty, no agent run
    started on it among `jobs`, the pull request's, and no note written on it (`noted`, the jobs
    that have one). Such a draft holds no head (`holdsHead`): looking at a pull request never
    keeps discovery from reviewing it, which takes the draft over (`adoptInto`). -/
def Job.untouched (j : Job) (jobs : Array Job) (noted : Array String) : Bool :=
  let empty := match j.reviewRaw.map Review.ofJsonString with
    | none => true
    | some (.ok r) => r.body.isEmpty && r.comments.isEmpty
    | some (.error _) => false
  -- Actions picked (`PUT …/actions`, which makes no version) are writing too.
  let acted := j.postActionsByPerson ||
    j.postActionsRaw.any fun a => !a.isEmpty && a != "[]"
  j.isReview && j.byPerson && !j.isRun && j.status? == some .draft && j.version == 1 && empty &&
    !acted && !jobs.any (·.runFor == some j.id) && !noted.contains j.id

/-- Whether `jobs`, a pull request's, have a review job of `head` that discovery leaves the head
    to: any but an untouched draft (`Job.untouched`). -/
def holdsHead (jobs : Array Job) (head : String) (noted : Array String) : Bool :=
  jobs.any fun j => j.isReview && j.headSha == some head && !j.untouched jobs noted

/-- `job`, the review job discovery was to make, written over `old`, an untouched draft of its
    head: the same id, so that a page open on the draft follows it to the agent's review, at a new
    version, so that the page's edits from before are not taken unseen. -/
def adoptInto (old job : Job) (now : String) : Job :=
  { old with startedBy := none, statusRaw := job.statusRaw, reviewRaw := none
             baseSha := job.baseSha, title := job.title, prBody := job.prBody
             labelsRaw := job.labelsRaw.orElse fun _ => old.labelsRaw
             ruleId := job.ruleId, pickReason := job.pickReason, pickerJob := job.pickerJob
             fanoutOff := job.fanoutOff, version := old.version + 1, updatedAt := now
             -- Made now, as far as the daily caps (counted by `createdAt`) and the order of
             -- jobs go: a draft opened days ago is a run discovery makes today.
             createdAt := now }

/-- Why job `j` is not one to approve, claim or post, if it is not one: anything but a review, and
    an agent run of another job, whose review is approved and posted with that job's. -/
def Job.notPostable (j : Job) : Option String :=
  if let some p := j.runFor then
    some s!"job {j.id} is an agent run of job {p}; its review goes into that job's draft, which is \
approved and posted"
  else if j.isReview then none
  else s!"job {j.id} is a {j.kindRaw.getD "review"} job; it is never approved or posted"

/-- The review, `none` when there is none, and an error when the stored one does not parse. -/
def Job.review? (j : Job) : Option (Except String Review) :=
  j.reviewRaw.map Review.ofJsonString

/-- Why job `j` may not leave `approved`, have its review replaced or be made `stale` now: a post
    of it may have reached GitHub, and until that is known, what it says is what was posted. -/
def Job.claimBlocks (j : Job) : Option String :=
  j.postStartedAt.map fun t =>
    s!"a post of job {j.id} (begun {t}) may have reached GitHub; it is being checked — post it \
again (POST /api/v1/jobs/{j.id}/post) or check it (POST /api/v1/jobs/{j.id}/reconcile) to \
settle it"

def Job.setReview (j : Job) (r : Review) : Job :=
  { j with reviewRaw := some r.toJson.compress }

private def optStr : Option String → Json
  | some s => .str s
  | none   => .null

/-- A job as the API answers it. `suggestionWarnings` is computed from the review as it is read
    (`Review.suggestionWarnings`), for the person approving the draft; it is not stored, and the
    agent is never told of it. -/
def Job.toJson (j : Job) : Json :=
  let (review, reviewError, warnings) : Json × Json × Json := match j.review? with
    | none            => (.null, .null, .arr #[])
    | some (.ok r)    =>
      (r.toJson, .null, .arr (r.suggestionWarnings.map SuggestionWarning.toJson).toArray)
    | some (.error e) => (.null, .str e, .arr #[])
  let incremental : List (String × Json) :=
    [("previousJob", optStr j.previousJob), ("incrementalSince", optStr j.incrementalSince),
     ("incrementalCommits",
       (j.incrementalCommitsRaw.bind (Json.parse · |>.toOption)).getD .null),
     ("fullReviewReason", optStr j.fullReviewReason)]
  -- Cut down again as read: a row written by hand, or by a build with other limits, is shown only
  -- as the platform would have kept it.
  let labels : Json := match j.labelsRaw.bind (Json.parse · |>.toOption) with
    | some l => .arr ((GitHub.labelsOfJson l).map (·.toJson))
    | none   => .null
  let known : List (String × Json) := [
    ("id", j.id), ("owner", j.owner), ("name", j.name), ("prNumber", j.prNumber),
    ("headSha", optStr j.headSha), ("status", j.statusRaw),
    ("queueEntry", optStr j.queueEntry), ("review", review), ("reviewError", reviewError),
    ("suggestionWarnings", warnings),
    ("version", j.version), ("createdAt", j.createdAt), ("updatedAt", j.updatedAt),
    ("baseSha", optStr j.baseSha), ("title", optStr j.title), ("prBody", optStr j.prBody),
    ("error", optStr j.error), ("prType", optStr j.prType), ("attempts", j.attempts),
    ("postStartedAt", optStr j.postStartedAt), ("postedUrl", optStr j.postedUrl),
    ("postNote", optStr j.postNote),
    ("postedReview", (j.postedReview.bind (Json.parse · |>.toOption)).getD .null),
    ("rubricVersion", (j.rubricVersion.map fun v => (v : Json)).getD .null),
    ("directPosts", j.directPosts), ("postDirect", j.postDirect),
    ("kind", j.kindRaw.getD JobKind.review.toString), ("sampleId", optStr j.sampleId),
    ("runId", optStr j.runId),
    ("notesVersion", (j.notesVersion.map fun v => (v : Json)).getD .null),
    ("isolated", (j.isolated.map fun b => (b : Json)).getD .null),
    ("rubricSha", optStr j.rubricSha)]
  let previous : Json := (j.previousCommentsRaw.bind (Json.parse · |>.toOption)).getD .null
  .mkObj (known ++ incremental ++ [("labels", labels), ("previousComments", previous),
    ("runFor", optStr j.runFor), ("startedBy", optStr j.startedBy), ("headRepo", optStr j.headRepo),
    ("ruleId", optStr j.ruleId), ("pickReason", optStr j.pickReason),
    ("pickerJob", optStr j.pickerJob), ("fanoutOff", j.fanoutOff),
    ("subagents", j.subagents),
    ("runBudget", (j.runBudget.map fun c => Json.num ⟨c, 2⟩).getD .null),
    ("budgetNote", optStr j.budgetNote), ("model", optStr j.model),
    ("takenOverAt", optStr j.takenOverAt),
    ("postActions", .arr (j.postActions.map (·.toJson))),
    ("invalidPostActions", .arr (PostActions.invalidOf j.postActionEntries |>.map (·.toJson)))])

def Job.ofRow (row : Store.JobRow) : Job :=
  { id := row.id, owner := row.owner, name := row.name, prNumber := row.pr_number.toNat
  , headSha := row.head_sha, statusRaw := row.status, queueEntry := row.queue_entry
  , reviewRaw := row.review, version := row.version.toNat
  , createdAt := row.created_at, updatedAt := row.updated_at
  , baseSha := row.base_sha, title := row.title, prBody := row.pr_body, error := row.error
  , prType := row.pr_type, attempts := (row.attempts.getD 0).toNat
  , postStartedAt := row.post_started_at, postedUrl := row.posted_url, postNote := row.post_note
  , postedReview := row.posted_review, rubricVersion := row.rubric_version.map (·.toNat)
  , directPosts := (row.direct_posts.getD 0).toNat, postDirect := row.post_direct.getD false
  , kindRaw := row.kind, sampleId := row.sample_id, runId := row.run_id
  , notesVersion := row.notes_version.map (·.toNat)
  , fanoutRound := row.fanout_round.map (·.toNat)
  , previousJob := row.previous_job, incrementalSince := row.incremental_since
  , incrementalCommitsRaw := row.incremental_commits, fullReviewReason := row.full_review_reason
  , incrementalHead := row.incremental_head, isolated := row.isolated
  , rubricSha := row.rubric_sha, labelsRaw := row.labels
  , previousCommentsRaw := row.previous_comments, previousOfferedRaw := row.previous_offered
  , runFor := row.run_for, startedBy := row.started_by, postActionsRaw := row.post_actions
  , headRepo := row.head_repo, ruleId := row.rule_id, pickReason := row.pick_reason
  , pickerJob := row.picker_job, fanoutOff := row.fanout_off.getD false
  , approvedAt := row.approved_at, rejectedAt := row.rejected_at
  , subagents := row.subagents.getD false, runBudget := row.run_budget.map (·.toNat)
  , budgetNote := row.budget_note
  , postActionsByPerson := row.post_actions_by_person.getD false
  , postActionsSeq := row.post_actions_seq.map (·.toNat), model := row.model
  , takenOverAt := row.taken_over_at }

def Job.toRow (j : Job) : Store.JobRow :=
  { id := j.id, owner := j.owner, name := j.name, pr_number := j.prNumber
  , head_sha := j.headSha, status := j.statusRaw, queue_entry := j.queueEntry
  , review := j.reviewRaw, version := j.version
  , created_at := j.createdAt, updated_at := j.updatedAt
  , base_sha := j.baseSha, title := j.title, pr_body := j.prBody, error := j.error
  , pr_type := j.prType, attempts := some j.attempts
  , post_started_at := j.postStartedAt, posted_url := j.postedUrl, post_note := j.postNote
  , posted_review := j.postedReview, rubric_version := j.rubricVersion.map Int.ofNat
  , direct_posts := some j.directPosts, post_direct := some j.postDirect
  , kind := j.kindRaw, sample_id := j.sampleId, run_id := j.runId
  , notes_version := j.notesVersion.map Int.ofNat
  , fanout_round := j.fanoutRound.map Int.ofNat
  , previous_job := j.previousJob, incremental_since := j.incrementalSince
  , incremental_commits := j.incrementalCommitsRaw, full_review_reason := j.fullReviewReason
  , incremental_head := j.incrementalHead, isolated := j.isolated
  , rubric_sha := j.rubricSha, labels := j.labelsRaw
  , previous_comments := j.previousCommentsRaw, previous_offered := j.previousOfferedRaw
  , run_for := j.runFor, started_by := j.startedBy, post_actions := j.postActionsRaw
  , head_repo := j.headRepo, rule_id := j.ruleId, pick_reason := j.pickReason
  , picker_job := j.pickerJob, fanout_off := if j.fanoutOff then some true else none
  , approved_at := j.approvedAt, rejected_at := j.rejectedAt
  , subagents := if j.subagents then some true else none
  , run_budget := j.runBudget.map Int.ofNat, budget_note := j.budgetNote
  , post_actions_by_person := if j.postActionsByPerson then some true else none
  , post_actions_seq := j.postActionsSeq.map Int.ofNat, model := j.model
  , taken_over_at := j.takenOverAt }

/-- The largest pull request number accepted: what fits a 32-bit column with room to spare. -/
def maxPrNumber : Nat := 2147483647

/-- Whether `s` is a whole git commit id: 40 hexadecimal digits (SHA-1), or 64 (SHA-256). Never an
    abbreviation: a job's head is what a review is pinned to and compared against, and a prefix is
    neither unique nor what GitHub answers. -/
def validSha (s : String) : Bool :=
  (s.length == 40 || s.length == 64) && s.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')

/-! ## Rubrics and revisions -/

/-- One version of a repository's rubric document. The document is kept as the row holds it and
    parsed when read, so that one this build cannot read is shown as it is, never defaulted. -/
structure RubricVersion where
  owner     : String
  name      : String
  /-- 1 for the first document, and one more for each change. -/
  version   : Nat
  createdAt : String
  documentRaw : String
  /-- What it was derived from: the rubric proposal it came from, and every earlier version's —
      a version a person wrote over a derived one may keep what it learned. -/
  derived : Provenance := {}

def RubricVersion.rubric? (r : RubricVersion) : Except String Rubric :=
  (Json.parse r.documentRaw).bind Rubric.ofJson

def RubricVersion.toJson (r : RubricVersion) : Json :=
  let fields : List (String × Json) :=
    [("owner", r.owner), ("name", r.name), ("version", r.version), ("createdAt", r.createdAt),
     ("derivedFrom", .arr (r.derived.samples.map Json.str).toArray),
     ("derivedFromPulls", .arr (r.derived.prs.map Json.str).toArray)]
  -- The document's own fields, those this build does not know among them, under the version's.
  match r.rubric? with
  | .ok doc =>
    let known : List (String × Json) := [("defaultRubric", doc.defaultRubric),
      ("prTypes", .arr (doc.prTypes.map PrType.toJson).toArray), ("fanout", doc.fanout),
      ("subagents", doc.subagents), ("documentError", .null)]
    .mkObj (doc.extra ++ fields ++ known)
  | .error e =>
    let known : List (String × Json) :=
      [("defaultRubric", .null), ("prTypes", .null), ("documentError", e)]
    .mkObj (fields ++ known)

/-- The fields of a rubric answer that are the version's, not the document's: a client that sends
    the answer back as its next write sends them too, and they are not kept as the document's. -/
def RubricVersion.fields : List String :=
  ["version", "owner", "name", "createdAt", "documentError", "derivedFrom", "derivedFromPulls",
   "fromProposal"]

/-- The answer for a repository with no rubric yet: version 0, an empty document. -/
def RubricVersion.none (owner name : String) : Json :=
  .mkObj [("owner", owner), ("name", name), ("version", (0 : Nat)), ("createdAt", .null),
          ("derivedFrom", .arr #[]), ("derivedFromPulls", .arr #[]), ("defaultRubric", ""),
          ("prTypes", .arr #[]), ("fanout", false), ("documentError", .null)]

private def RubricVersion.ofRow (row : Store.RubricRow) : RubricVersion :=
  { owner := row.owner, name := row.name, version := row.version.toNat
  , createdAt := row.created_at, documentRaw := row.document
  , derived := { samples := stringsOfRaw row.derived_samples
               , prs := stringsOfRaw row.derived_prs } }

/-- Who wrote a revision of a job's review. -/
inductive Author where
  /-- The agent's submission. -/
  | agent
  /-- A person's edit. -/
  | person
  /-- What GitHub holds once the review is posted. -/
  | github
  /-- An agent run's review merged into a person's draft (`Runs.settle`): the person's comments
      and the agent's proposals together, neither's alone. The agent's draft is the run's own
      first `agent` revision. -/
  | merge
  deriving Repr, BEq

def Author.toString : Author → String
  | .agent  => "agent"
  | .person => "person"
  | .github => "github"
  | .merge  => "merge"

/-- One write of a job's review. -/
structure Revision where
  jobId     : String
  /-- The job's version the write made. -/
  version   : Nat
  /-- `agent`, `person` or `github`; kept as stored. -/
  author    : String
  /-- The review as written, `Review.toJson`, compressed. -/
  reviewRaw : String
  createdAt : String

def Revision.toJson (r : Revision) : Json :=
  -- The JSON as it was written, not as this build reads reviews: a revision is a record.
  let (review, err) : Json × Json := match Json.parse r.reviewRaw with
    | .ok j => (j, .null)
    | .error e => (.null, .str e)
  .mkObj [("jobId", r.jobId), ("version", r.version), ("author", r.author),
          ("review", review), ("reviewError", err), ("createdAt", r.createdAt)]

/-- The revision a write of `j`'s own review records: by `author`, the review as now stored. -/
def Job.revisionBy (author : Author) (j : Job) : Option (Author × String) :=
  j.reviewRaw.map (author, ·)

/-! ## The store -/

namespace Platform

open Db.Query.DSL

def listRepos : IO (Array Repo) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
    order_by r.owner
    order_by r.name
  return rows.map Repo.ofRow

def findRepo (owner name : String) : IO (Option Repo) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    guard r.owner = owner
    guard r.name = name
    select r
  if let some r := rows[0]? then return some (Repo.ofRow r)
  -- Registered in lower case; one kept from before as GitHub spelled it is found in any case.
  let (o, n) := (owner.toLower, name.toLower)
  let all ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
  return (all.find? fun r => r.owner.toLower == o && r.name.toLower == n).map Repo.ofRow

/-- Why an update was not made. -/
inductive UpdateError where
  | notFound
  /-- The job is not in a state, or not at the version, the update was meant for. -/
  | conflict (why : String)
  | invalid (why : String)

/-- What a write of a repository's settings changes. A field left `none` keeps the current value
    — or, for a repository not yet registered, the default — so that a client that does not know
    a setting cannot wipe it. -/
structure RepoUpdate where
  mode             : Option PostingMode := none
  autoReview       : Option Bool := none
  trustedReviewers : Option (List String) := none
  evalShare        : Option Nat := none
  /-- The fixed pull request type: `some none` clears it. -/
  prType           : Option (Option String) := none
  maxFanout        : Option Nat := none
  incremental      : Option Bool := none
  checkSuggestions : Option Bool := none
  reReviewTriggers : Option (List Trigger) := none
  postActions      : Option (List PostActions.Action) := none
  presets          : Option (List PostActions.Preset) := none
  /-- The ready target: `some none` clears it. -/
  readyTarget      : Option (Option Nat) := none
  /-- The version of the settings the client last read (0 for a repository not yet registered);
      `none` writes whatever is there. -/
  expected         : Option Nat := none

/-- One version of a repository's style notes, and what it was derived from. -/
structure NotesVersion where
  version : Nat
  notes   : String
  derived : Provenance

private def NotesVersion.ofRow (r : Store.NotesRow) : NotesVersion :=
  { version := r.version.toNat, notes := r.notes
  , derived := { samples := stringsOfRaw (some r.derived_samples)
               , prs := stringsOfRaw (some r.derived_prs) } }

/-- The latest version of `owner/name`'s style notes, if there is one. -/
def fetchNotes (owner name : String) : Sqlite.M (Option NotesVersion) := do
  let rows ← HasModel.fetch <| query% do
    let n ← from Store.NotesRow
    guard n.owner = owner
    guard n.name = name
    select n
    order_by_desc n.version
    limit 1
  return rows[0]?.map NotesVersion.ofRow

/-- Every version of `owner/name`'s style notes, newest first. -/
def notesHistory (owner name : String) : IO (Array NotesVersion) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let n ← from Store.NotesRow
    guard n.owner = owner
    guard n.name = name
    select n
    order_by_desc n.version
  return rows.map NotesVersion.ofRow

/-- The last settings version of `owner/name` when it was deleted, if it ever was. -/
private def fetchTombstone (owner name : String) : Sqlite.M (Option Store.TombstoneRow) := do
  let rows ← HasModel.fetch <| query% do
    let t ← from Store.TombstoneRow
    guard t.owner = owner
    guard t.name = name
    select t
  return rows[0]?

/-- Create or update a repository: a versioned write, the check and the write in one transaction.
    Answers whether it existed before, and the repository as written. Names are stored in lower
    case, as GitHub compares them, so `Acme/Widgets` and `acme/widgets` are one repository; so are
    the trusted reviewers' logins. -/
def putRepo (owner name : String) (u : RepoUpdate) : IO (Except UpdateError (Bool × Repo)) := do
  let owner := owner.toLower
  let name := name.toLower
  let now ← nowIso
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let r ← from Store.RepoRow
      guard r.owner = owner
      guard r.name = name
      select r
    let existing := rows[0]?.map Repo.ofRow
    -- A registration is version 0 to a client, but goes on from the last version a deleted one of
    -- the same name had: versions never repeat, so a page of the old one is refused by the new.
    let current := (existing.map (·.version)).getD 0
    let last := ((← fetchTombstone owner name).map (·.version.toNat)).getD 0
    if let some v := u.expected then
      unless v == current do
        return .error <| .conflict s!"the settings of {owner}/{name} have changed since they \
were read (version {v}, now {current}); reload them"
    let latest ← fetchNotes owner name
    let old : Repo := existing.getD { owner, name, createdAt := now, version := last
                                    , styleNotesVersion := (latest.map (·.version)).getD 0 }
    let trusted := (u.trustedReviewers.map (·.map String.toLower |>.eraseDups)).getD
      old.trustedReviewers
    let repo : Repo :=
      { old with mode := u.mode.getD old.mode, autoReview := u.autoReview.getD old.autoReview
                 trustedReviewers := trusted
                 evalShare := u.evalShare.getD old.evalShare, prType := u.prType.getD old.prType
                 maxFanout := u.maxFanout.getD old.maxFanout
                 incremental := u.incremental.getD old.incremental
                 checkSuggestions := u.checkSuggestions.getD old.checkSuggestions
                 reReviewTriggers := u.reReviewTriggers.getD old.reReviewTriggers
                 postActions := u.postActions.getD old.postActions
                 readyTarget := u.readyTarget.getD old.readyTarget
                 postActionsRaw := (u.postActions.map PostActions.listToRaw).orElse
                   fun _ => old.postActionsRaw
                 presets := u.presets.getD old.presets
                 presetsRaw := (u.presets.map PostActions.presetsToRaw).orElse
                   fun _ => old.presetsRaw
                 version := old.version + 1 }
    HasModel.save repo.toRow
    return .ok (existing.isSome, repo)

/-- Repository `owner/name` read inside a transaction, as `findRepo` reads it. -/
def fetchRepo (owner name : String) : Sqlite.M (Option Repo) := do
  let rows ← HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    guard r.owner = owner
    guard r.name = name
    select r
  return rows[0]?.map Repo.ofRow

/-- Delete a repository. Its jobs are kept: they are the record of reviews that happened. So are
    its rubric versions, which those jobs name (`rubricVersion`): registering the repository again
    picks up its rubric where it was. Its row goes — every lookup, listing, worker and agent route
    finds it gone — and the version its settings had is kept apart (`Store.TombstoneRow`), for
    registering it again to go on from. -/
def deleteRepo (owner name : String) : IO Bool := do
  let (owner, name) := (owner.toLower, name.toLower)
  let now ← nowIso
  Store.transact do
    let some repo ← fetchRepo owner name | return false
    let _ ← HasModel.delete (α := Store.RepoRow)
      (.and (.eq (.var Store.RepoRowIndex.owner .text) (.text owner))
            (.eq (.var Store.RepoRowIndex.name .text) (.text name)))
    -- What registering it again goes on from (`putRepo`).
    HasModel.save ({ owner, name, version := repo.version, deleted_at := now }
      : Store.TombstoneRow)
    return true

def listJobs : IO (Array Job) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let j ← from Store.JobRow
    select j
    order_by_desc j.created_at
    order_by_desc j.id
  return rows.map Job.ofRow

def fetchJob (id : String) : Sqlite.M (Option Job) := do
  let rows ← HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.id = id
    select j
  return rows[0]?.map Job.ofRow

def findJob (id : String) : IO (Option Job) :=
  Store.run (fetchJob id)

/-- Labels as a job stores them. -/
def labelsString (labels : Array GitHub.Label) : String :=
  (Json.arr (labels.map (·.toJson))).compress

/-- Record `labels` as job `id`'s pull request's, when they differ from what it has. Not a write
    a person or the agent acts on — they are shown, never acted on — so the job keeps its version
    and its `updatedAt`, and a person editing a draft is not told it changed under them. Answers
    whether anything was written. -/
def setLabels (id : String) (labels : Array GitHub.Label) : IO Bool := do
  let raw := labelsString labels
  Store.transact do
    let some job ← fetchJob id | return false
    if job.labelsRaw == some raw then return false
    HasModel.save { job with labelsRaw := some raw }.toRow
    return true

/-- Record `repo`, the repository of the pull request's head branch as GitHub names it, on job
    `id` — and on the job it is an agent run of, when it is one — where it has none: a job written
    before the platform kept it (`0017`), or a run of such a job, which copied none. Like
    `setLabels`, without a new version: a person editing the draft is not told it changed. Answers
    whether anything was written. -/
def setHeadRepo (id repo : String) : IO Bool := do
  if repo.isEmpty then return false
  Store.transact do
    let some job ← fetchJob id | return false
    let mut wrote := false
    if job.headRepo.isNone then
      HasModel.save { job with headRepo := some repo }.toRow
      wrote := true
    if let some parent := job.runFor then
      if let some p ← fetchJob parent then
        if p.headRepo.isNone && p.owner == job.owner && p.name == job.name &&
            p.prNumber == job.prNumber then
          HasModel.save { p with headRepo := some repo }.toRow
          wrote := true
    return wrote

/-- Set the post-review actions job `id`'s review holds (`Job.postActions`) to what `f` makes of
    the job as stored, in one transaction: checked and written without a new version, so that the
    review's edits under way — saved against the version they were made to — are not refused for
    it. What is posted is what the operator was shown: the post names the actions it shows
    (`POST /api/v1/jobs/{id}/post`). -/
def setReviewActions (id : String) (f : Job → Except UpdateError (Option String))
    (seq : Option Nat := none) : IO (Except UpdateError Job) := do
  Store.transact do
    let some job ← fetchJob id | return .error .notFound
    if let (some s, some last) := (seq, job.postActionsSeq) then
      if s ≤ last then
        return .error (.conflict s!"job {id}'s actions were written by a newer change ({last}) \
than this one ({s})")
    match f job with
    | .error e => return .error e
    | .ok raw =>
      let next := { job with postActionsRaw := raw, postActionsByPerson := true
                             postActionsSeq := seq.orElse fun _ => job.postActionsSeq }
      HasModel.save next.toRow
      return .ok next

/-- Record `raw`, what the general sub-run of fan-out job `id` said of the operator's earlier
    comments, on the job: a sub-run's submission is kept on the sub-run, and this is the one part of
    it the merge does not carry. Shown, never acted on, so written without a new version, as
    `setLabels` writes. Answers whether the job was there. -/
def setPreviousComments (id raw : String) : IO Bool := do
  Store.transact do
    let some job ← fetchJob id | return false
    HasModel.save { job with previousCommentsRaw := some raw }.toRow
    return true

/-- Record on job `id` the ids of the operator's earlier comments `agent show` offered its agent,
    adding to those offered before: what its report is checked against, whatever became of the
    threads since. Like `setPreviousComments`, not a revision of the job. -/
def addPreviousOffered (id : String) (ids : List Nat) : IO Unit := do
  if ids.isEmpty then return
  Store.transact do
    let some job ← fetchJob id | return
    let before := offeredIds job.previousOfferedRaw
    let all := before ++ ids.filter (!before.contains ·)
    unless all.length == before.length do
      HasModel.save { job with
        previousOfferedRaw :=
          some (Json.arr (all.map (fun (n : Nat) => (n : Json))).toArray).compress }.toRow

/-- The most jobs `jobsWithoutLabels` answers, the limit of its query. -/
def maxJobsWithoutLabels : Nat := 5

/-- The review jobs that have never had their pull request's labels read, but those in `except`,
    newest first and at most `maxJobsWithoutLabels`: jobs made before the platform kept them. -/
def jobsWithoutLabels (except : List String := []) : IO (Array Job) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.labels.isNone
    guard (j.kind.isNone ∨ j.kind = some "review")
    guard !(Db.Query.DSL.isIn j.id except)
    select j
    order_by_desc j.created_at
    order_by_desc j.id
    limit 5
  return rows.map Job.ofRow

/-- A new job for pull request `prNumber` of a registered repository. -/
def createJob (repo : Repo) (prNumber : Nat) (headSha : Option String) : IO Job := do
  let now ← nowIso
  let job : Job :=
    { id := ← randomHex 8, owner := repo.owner, name := repo.name, prNumber, headSha
    , createdAt := now, updatedAt := now }
  Store.run <| HasModel.save job.toRow
  return job

/-- The jobs of pull request `pr` of `owner/name` a note was written on, deleted or not. -/
def notedJobsIn (owner name : String) (pr : Nat) : Sqlite.M (Array String) := do
  let rows ← HasModel.fetch <| query% do
    let n ← from Store.NoteRow
    guard n.owner = owner
    guard n.name = name
    guard n.pr_number = (pr : Int)
    select n
  return rows.map (·.job_id)

/-- `holdsHead` of `jobs`, pull request `pr`'s, as its notes are now. -/
def holdsHeadNow (owner name : String) (pr : Nat) (jobs : Array Job) (head : String) :
    IO Bool := do
  return holdsHead jobs head (← Store.run (notedJobsIn owner name pr))

/-- The jobs of one pull request, newest first. -/
def jobsOfPull (owner name : String) (prNumber : Nat) : IO (Array Job) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.owner = owner
    guard j.name = name
    guard j.pr_number = (prNumber : Int)
    select j
    order_by_desc j.created_at
    order_by_desc j.id
  return rows.map Job.ofRow

/-- The jobs in one of `statuses`, oldest first: the order the workers take them in. -/
def jobsWithStatus (statuses : List JobStatus) : IO (Array Job) := do
  let names := statuses.map (·.toString)
  return ((← listJobs).filter (names.contains ·.statusRaw)).reverse

/-- Where a review job discovery makes came from: the rule that found it, and the picker that
    chose it and why. -/
structure Origin where
  ruleId     : Option String := none
  pickReason : Option String := none
  pickerJob  : Option String := none
  fanoutOff  : Bool := false

/-- A new job for a pull request at head `headSha`, unless a review job already exists for that
    head: one review per commit, whatever calibration jobs there are of it. An untouched draft of
    the head (`Job.untouched`) is taken over instead (`adoptInto`). The check and the write are
    one transaction, so discovery running twice over the same head makes one job. Answers the job
    made, if one was. -/
def createJobForHead (repo : Repo) (prNumber : Nat) (headSha : String)
    (baseSha title body : Option String) (labels : Option (Array GitHub.Label) := none)
    (origin : Origin := {}) : IO (Option Job) := do
  let now ← nowIso
  let job : Job :=
    { id := ← randomHex 8, owner := repo.owner, name := repo.name, prNumber
    , headSha := some headSha, baseSha, title, prBody := body
    , labelsRaw := labels.map labelsString, createdAt := now, updatedAt := now
    , ruleId := origin.ruleId, pickReason := origin.pickReason, pickerJob := origin.pickerJob
    , fanoutOff := origin.fanoutOff }
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let j ← from Store.JobRow
      guard j.owner = repo.owner
      guard j.name = repo.name
      guard j.pr_number = (prNumber : Int)
      select j
    let jobs := rows.map Job.ofRow
    let noted ← notedJobsIn repo.owner repo.name prNumber
    if holdsHead jobs headSha noted then return none
    if let some old := jobs.find? fun j => j.headSha == some headSha && j.untouched jobs noted then
      let next := adoptInto old job now
      HasModel.save next.toRow
      return some next
    HasModel.save job.toRow
    return some job

/-- The jobs of `owner/name` of kind `kind` made at or after `since` (RFC 3339, so that the
    strings compare as the instants do): what the daily caps count. A job of a kind this build
    does not know counts as neither. -/
def jobsSinceIn (owner name since : String) (kind : JobKind) : Sqlite.M Nat := do
  let rows ← HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.owner = owner
    guard j.name = name
    select j
  return (rows.filter fun r => r.created_at ≥ since && (Job.ofRow r).kind? == some kind).size

/-- How many review jobs of `owner/name` were made at or after `since`. -/
def jobsSince (owner name since : String) : IO Nat :=
  Store.run (jobsSinceIn owner name since .review)

/-- The statuses in which a job still has a use for its diff. -/
def liveStatuses : List JobStatus := [.pending, .queued, .running, .draft, .approved]

/-- What a file at a commit is kept under, in place of a diff's base: never a commit's sha. -/
def fileKey (path : String) : String := s!"file:{path}"

/-- Drop the kept diffs no live job is of — its own, or an incremental review's of the changes
    since its previous review — the kept files (`cachedFile`) of heads no live job is at, and
    every one fetched before `before`. Answers how many were dropped. -/
def pruneDiffs (before : String) : IO Nat := do
  -- `before` is an instant this process formatted, and the statuses are constants: nothing in the
  -- statement comes from a request.
  let live := ", ".intercalate (liveStatuses.map fun st => s!"'{st.toString}'")
  Store.run do
    let db ← read
    -- An incremental review's diff is from the head its previous review was of.
    SQLite.exec db s!"DELETE FROM pull_diff WHERE fetched_at < '{before}' OR NOT EXISTS \
(SELECT 1 FROM review_job j WHERE j.owner = pull_diff.owner AND j.name = pull_diff.name AND \
(j.base_sha = pull_diff.base_sha OR j.incremental_since = pull_diff.base_sha OR \
pull_diff.base_sha LIKE '{fileKey ""}%') AND \
j.head_sha = pull_diff.head_sha AND j.status IN ({live}))"
    return (← db.changes).toInt.toNat

/-- The diff kept for a pull request with base `base` at head `head`. -/
def cachedDiff (owner name base head : String) : IO (Option String) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let d ← from Store.DiffRow
    guard d.owner = owner
    guard d.name = name
    guard d.base_sha = base
    guard d.head_sha = head
    select d
  return rows[0]?.map (·.diff)

def cacheDiff (owner name base head diff : String) : IO Unit := do
  let fetched_at ← nowIso
  Store.run <| HasModel.save
    ({ owner, name, base_sha := base, head_sha := head, diff, fetched_at } : Store.DiffRow)

/-- The most files kept at once (`cacheFile`), of every job together: the newest. -/
def maxFilesKept : Nat := 200

/-- The most bytes of files kept at once: 50 MB. -/
def maxFileBytesKept : Nat := 50 * 1024 * 1024

/-- The text kept of file `path` of `owner/name` at commit `sha`. -/
def cachedFile (owner name sha path : String) : IO (Option String) :=
  cachedDiff owner name (fileKey path) sha

/-- Keep `text`, file `path` of `owner/name` at commit `sha`, beside the diffs, and only the newest
    `keep` files with it, of at most `keepBytes` together. -/
def cacheFile (owner name sha path text : String) (keep := maxFilesKept)
    (keepBytes := maxFileBytesKept) : IO Unit := do
  cacheDiff owner name (fileKey path) sha text
  Store.run do
    SQLite.exec (← read) s!"DELETE FROM pull_diff WHERE rowid IN (SELECT id FROM (SELECT \
rowid AS id, ROW_NUMBER() OVER newest AS place, SUM(LENGTH(CAST(diff AS BLOB))) OVER newest AS \
bytes FROM pull_diff WHERE base_sha LIKE '{fileKey ""}%' WINDOW newest AS (ORDER BY fetched_at \
DESC, rowid DESC)) WHERE place > {keep} OR bytes > {keepBytes})"

/-- The most recent revisions of a job's review kept, beside its first draft and what was posted. -/
def maxRevisions : Nat := 100

/-- Bound job `id`'s history: keep the agent's first draft, every revision by GitHub — what was
    posted — every merge of an agent run's review (`Runs.settle`: what the agent proposed, which
    `Proposal.personEdits` follows, at most `Runs.maxRunsPerDay` a day), and the last
    `maxRevisions`; drop the rest. What calibration needs is the draft and the posted review; the
    edits between are kept as far back as is useful, and a job edited without end does not grow
    without bound. A merge is never the first draft: the agent's draft is the run's own. -/
private def pruneRevisions (id : String) : Sqlite.M Unit := do
  let rows ← HasModel.fetch <| query% do
    let r ← from Store.RevisionRow
    guard r.job_id = id
    select r
    order_by r.version
  if rows.size ≤ maxRevisions + 1 then return
  let firstDraft := (rows.find? (·.author == Author.agent.toString)).map (·.version)
  let recent := (rows.extract (rows.size - maxRevisions) rows.size).map (·.version)
  let drop := rows.filter fun r =>
    some r.version != firstDraft && !recent.contains r.version &&
      r.author != Author.github.toString && r.author != Author.merge.toString
  if drop.isEmpty then return
  let _ ← HasModel.delete (α := Store.RevisionRow)
    (.and (.eq (.var Store.RevisionRowIndex.job_id .text) (.text id))
          (.inList (.var Store.RevisionRowIndex.version .int) (drop.map (·.version)).toList))

/-- `next`, a write of `job` at `now`, with when its review was approved or rejected: set as it
    moves to `approved` or `rejected`, cleared as it moves from one back to `draft`, kept
    otherwise — a job made `stale` keeps its verdict. -/
def withVerdicts (job next : Job) (now : String) : Job :=
  let moved (to : String) := next.statusRaw == to && job.statusRaw != to
  let undone (from_ : String) := job.statusRaw == from_ && next.statusRaw == "draft"
  { next with
    approvedAt := if moved "approved" then some now else if undone "approved" then none
      else next.approvedAt
    rejectedAt := if moved "rejected" then some now else if undone "rejected" then none
      else next.rejectedAt }

/-- Change job `id` with `f`, reading and writing it under one hold of the store's lock and in one
    transaction, so no other write — from this process or another — can land between the check `f`
    makes and the write that follows it. Bumps the version and the time on every write.

    A write of the review passes `revision`, which given the job as written answers who wrote the
    review and what it says; the revision is appended in the same transaction, at the job's new
    version. `within` is what else is written in it, once `f` agreed: all of it is, or nothing. -/
def updateJob (id : String) (f : Job → Except UpdateError Job)
    (revision : Job → Option (Author × String) := fun _ => none)
    (within : Sqlite.M Unit := pure ()) : IO (Except UpdateError Job) := do
  let now ← nowIso
  Store.transact do
    let some job ← fetchJob id | return .error .notFound
    match f job with
    | .error e => return .error e
    | .ok next =>
      let next := { withVerdicts job next now with version := job.version + 1, updatedAt := now }
      HasModel.save next.toRow
      if let some (author, review) := revision next then
        HasModel.save ({ job_id := id, version := next.version, author := author.toString
                       , review, created_at := now } : Store.RevisionRow)
        pruneRevisions id
      within
      return .ok next

/-- Change jobs `first` and `second` together, as `updateJob` changes one, in one transaction: `f`
    is given both as stored, and answers the first as it is to be written — or `none`, to leave it
    as it is — and the second. Each job written is at its next version. `revision` records a write
    of the first's review, as `updateJob`'s does. -/
def updateJobs (first second : String) (f : Job → Job → Except UpdateError (Option Job × Job))
    (revision : Job → Option (Author × String) := fun _ => none) :
    IO (Except UpdateError (Option Job × Job)) := do
  let now ← nowIso
  Store.transact do
    let some a ← fetchJob first | return .error .notFound
    let some b ← fetchJob second | return .error .notFound
    match f a b with
    | .error e => return .error e
    | .ok (a', b') =>
      let b' := { withVerdicts b b' now with version := b.version + 1, updatedAt := now }
      HasModel.save b'.toRow
      let some a' := a' | return .ok (none, b')
      let a' := { withVerdicts a a' now with version := a.version + 1, updatedAt := now }
      HasModel.save a'.toRow
      if let some (author, review) := revision a' then
        HasModel.save ({ job_id := first, version := a'.version, author := author.toString
                       , review, created_at := now } : Store.RevisionRow)
        pruneRevisions first
      return .ok (some a', b')

/-- The revisions of job `id`'s review, oldest first. -/
def revisions (id : String) : IO (Array Revision) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RevisionRow
    guard r.job_id = id
    select r
    order_by r.version
  return rows.map fun r =>
    { jobId := r.job_id, version := r.version.toNat, author := r.author, reviewRaw := r.review
    , createdAt := r.created_at }

private def fetchRubrics (owner name : String) : Sqlite.M (Array RubricVersion) := do
  let rows ← HasModel.fetch <| query% do
    let r ← from Store.RubricRow
    guard r.owner = owner
    guard r.name = name
    select r
    order_by_desc r.version
  return rows.map RubricVersion.ofRow

/-- Every version of `owner/name`'s rubric document from before rubrics lived in git, newest
    first: what the export reads, and what the jobs of before are judged by. -/
def rubricHistory (owner name : String) : IO (Array RubricVersion) :=
  Store.run (fetchRubrics owner name)

/-- Version `version` of `owner/name`'s rubric document, from before rubrics lived in git. -/
def rubricAt (owner name : String) (version : Nat) : IO (Option RubricVersion) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RubricRow
    guard r.owner = owner
    guard r.name = name
    guard r.version = (version : Int)
    select r
  return rows[0]?.map RubricVersion.ofRow

end Platform

end DiffReviewer