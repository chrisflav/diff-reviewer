import Db

/-!
# The platform's database

One `@[model]` structure per table, and the migrations that build them. SQLite, through `Db`: the
platform is one service with one writer, and SQLite needs nothing on the machine but the binary.

The rows are flat — a column holds a `String`, `Int`, `Bool` or an `Option` of one — so anything
structured, a review above all, is a `text` column holding the JSON its own `toJson` produces. The
conversions live in `DiffReviewer.Platform`, beside the records they convert.

`Store.target` is the schema the code declares and `migrations` is how a database gets there;
`DiffReviewerTest.Platform` asserts that the two agree, so a model change without a migration fails
the suite rather than a deployment.
-/

namespace DiffReviewer.Store

initialize_database reviewdb

/-- A repository the platform reviews pull requests of. -/
@[model (dbName := "repo") (primaryKey := ["owner", "name"]) reviewdb]
structure RepoRow where
  owner : String
  name : String
  /-- `staged` (a person approves each review before it is posted) or `direct`. -/
  mode : String
  created_at : String
  /-- Whether the platform finds the repository's pull requests itself (`0002`); a row written
      before has none, which is `false`. -/
  auto_review : Option Bool
  /-- The GitHub logins whose reviews calibration learns from, as a JSON array of strings
      (`0004`); a row written before has none, which is nobody. -/
  trusted_reviewers : Option String
  /-- Incremented by every write of the repository's settings (`0004`); a row written before has
      none, which is 1. -/
  version : Option Int
  /-- What the operator says of how the repository's reviews are written, in markdown, which the
      agent's instructions carry (`0005`); a row written before has none, which is nothing. -/
  style_notes : Option String
  /-- The share of new calibration samples, in percent, held out for measuring (`eval`); the rest
      are the `pool` that examples and proposals learn from (`0005`). None is 50. -/
  eval_share : Option Int
  /-- The version of the style notes the repository has (`NotesRow`), whose provenance a job's
      agent saw (`0005`); none is none yet. -/
  style_notes_version : Option Int
  /-- The pull request type every review of the repository is of, fixed by the operator rather
      than picked by the agent — what a fan-out needs before it is queued (`0006`); none lets the
      agent pick. -/
  pr_type : Option String
  /-- The most sub-runs one fan-out review may make (`0006`); none is 8. -/
  max_fanout : Option Int
  /-- Whether a new head of a pull request with a posted review is reviewed incrementally, the
      changes since that review only (`0007`); none is `true`. -/
  incremental : Option Bool
  /-- Whether the agent is asked to check its code suggestions with `agent try-suggestion`
      (`0011`); none is `false`. -/
  check_suggestions : Option Bool
  /-- What puts a pull request the operator reviewed back in the inbox's *waiting for me*, as a
      JSON array of `Platform.Trigger` names (`0013`); none is `mention` and `reRequest`. -/
  re_review_triggers : Option String
  /-- What may be done on a pull request once its review is posted, as a JSON array of
      `PostActions.Action` (`0015`); none is none. -/
  post_actions : Option String
  /-- The triage presets a review's post-review actions are taken from, as a JSON array of
      `PostActions.Preset` (`0031`); none is the presets made of `post_actions`. -/
  presets : Option String
  /-- How many pull requests discovery keeps ready for the operator, reviewed by the agent at their
      head (`0027`); none is no target. -/
  ready_target : Option Int
  deriving Repr

/-- One review of one pull request at one head commit: queued, run, drafted, approved, posted. -/
@[model (dbName := "review_job") (primaryKey := ["id"]) reviewdb]
structure JobRow where
  id : String
  owner : String
  name : String
  pr_number : Int
  /-- The head commit the review was asked for, when known. -/
  head_sha : Option String
  status : String
  /-- The orchestra queue entry running the review, once it has been queued. -/
  queue_entry : Option String
  /-- The current review, as `Review.toJson`: the agent's draft, then each edit over it. -/
  review : Option String
  /-- Incremented by every write; what a client sends back to say which job it acted on. -/
  version : Int
  created_at : String
  updated_at : String
  /-- The pull request's base commit, title and description, as GitHub gave them when the job was
      made or queued (`0002`). -/
  base_sha : Option String
  title : Option String
  pr_body : Option String
  /-- What the last platform step on the job failed with — queueing, the run, posting — cleared
      when one succeeds (`0002`). -/
  error : Option String
  /-- The kind of pull request the agent said it reviewed (`0002`). -/
  pr_type : Option String
  /-- How many times the job has been queued on orchestra (`0002`); none is 0. -/
  attempts : Option Int
  /-- When posting the review to GitHub last began: the claim that keeps it from being posted
      twice, kept until the outcome is known (`0002`). -/
  post_started_at : Option String
  /-- The posted review on GitHub (`0002`). -/
  posted_url : Option String
  /-- How the review was posted, when that differs from what it says — a decision posted as a
      comment (`0002`). -/
  post_note : Option String
  /-- The review as GitHub holds it, `{"id", "url", "body"}`: what was posted, which after a
      reconciliation may not be the job's own review (`0002`). -/
  posted_review : Option String
  /-- The version of the repository's rubric the review was checked against, 0 for none (`0003`).
      Null for a job reviewed before rubrics existed. -/
  rubric_version : Option Int
  /-- How many times the platform has posted the review on its own, in a `direct` repository: each
      a claim, and a request to GitHub (`0003`); none is 0. A person's posts are not counted. -/
  direct_posts : Option Int
  /-- Whether the last claim to post was the platform's own, in a `direct` repository, and so a
      post the platform may make again once the claim is settled as not having reached GitHub
      (`0003`); none is `false`. -/
  post_direct : Option Bool
  /-- What the job is for: none (or `review`) is a review of a pull request, posted once a person
      approves it; `calibration` is a review of a past commit, scored against a person's review
      of it and never posted (`0004`). -/
  kind : Option String
  /-- The calibration sample a `calibration` job reviews, and the run that asked for it
      (`0004`). -/
  sample_id : Option String
  run_id : Option String
  /-- The version of the repository's style notes the agent was given when it read the job
      (`0005`), as `rubric_version` records the rubric it was checked against; none is none. -/
  notes_version : Option Int
  /-- The round of sub-runs the job is reviewed by, when its current attempt fanned out
      (`0006`); none for a job run as one run. Sub-runs of any other round are history. -/
  fanout_round : Option Int
  /-- An incremental re-review (`0007`): the job whose posted review it follows up, the head that
      review was of — the diff it reviews is from there — and the commits since, as a JSON array
      of `{"sha", "message"}`. None for a full review. -/
  previous_job : Option String
  incremental_since : Option String
  incremental_commits : Option String
  /-- Why a review that would have been incremental is a full one: the head the last review was
      of is not an ancestor of this one (a force-push) (`0007`). -/
  full_review_reason : Option String
  /-- The head the incremental decision above was made at (`0007`): made once a head, not on
      every pass a job waits; none before it is made. -/
  incremental_head : Option String
  /-- Whether a calibration job's task is checked out isolated at its commit, or runs on the
      default branch because its pull request's head no longer reaches the commit (`0008`); none
      until decided, and for a job of another kind. -/
  isolated : Option Bool
  /-- The commit of the rubrics repository the job's agent reviews by (`0009`): pinned when it is
      queued — for a calibration job, when its run is made — and never moved. None for a job
      reviewed before rubrics lived in git (its `rubric_version` says), or with no rubrics
      repository to read. -/
  rubric_sha : Option String
  /-- The pull request's labels, as a JSON array of `{"name", "color", "description"}`, as GitHub
      gave them when the platform last read the pull request (`0012`). None until it has. -/
  labels : Option String
  /-- What the agent said of each of the operator's earlier inline comments it was shown, as a
      JSON array of `{"id", "addressed", "note"}` — whether the code it reviewed addresses it
      (`0013`). None when it was shown none, or said nothing of them. -/
  previous_comments : Option String
  /-- The ids of the operator's earlier comments `agent show` offered the agent (`0013`), a JSON
      array: what its report is checked against. -/
  previous_offered : Option String
  /-- For an agent run a person started on a review job (`0014`), that job: the run's review goes
      into its draft beside the person's, and the run itself is never approved or posted. None for
      any other job. -/
  run_for : Option String
  /-- `person` for a review a person started without the agent (`0014`): discovery never makes it
      `stale`, and a person's review of its head opens it. None for one the platform made. -/
  started_by : Option String
  /-- The post-review actions picked when the review was approved, and what became of each, as a
      JSON array of `PostActions.Run` (`0015`). None when none was picked. -/
  post_actions : Option String
  /-- The repository the pull request's head branch is of, `owner/name` in lower case, as GitHub
      gave it when the job was queued (`0017`): where Mathlib's CI keeps the cache of a fork's
      head. None until then, and for a job of no pull request's head. -/
  head_repo : Option String
  /-- The discovery rule that found the review (`0019`, `DiffReviewer.Discovery`): a rule's id,
      `autoReview` for the repository's unfiltered discovery, none for a job asked for by hand. -/
  rule_id : Option String
  /-- Why a picker chose the pull request, when one did (`0019`). -/
  pick_reason : Option String
  /-- The picker job that chose it, when one did (`0019`). -/
  picker_job : Option String
  /-- Whether the review is run as one run whatever its rubric says of fan-out, as the rule that
      found it asks (`0019`); none is `false`. -/
  fanout_off : Option Bool
  /-- When a person last approved the review, kept when the job is made `stale` and cleared when
      the approval is taken back (`0028`). -/
  approved_at : Option String
  /-- When a person last rejected the review, kept and cleared as `approved_at` (`0028`). -/
  rejected_at : Option String
  /-- Whether its run reviews by subagents, as decided when it was queued (`0030`); none is
      `false`. -/
  subagents : Option Bool
  /-- The budget its runs were queued with, in cents of a dollar, and what orchestra did with it
      when not as asked (`0030`). -/
  run_budget : Option Int
  budget_note : Option String
  /-- Whether a person set the review's post-review actions, even to none (`0031`): an agent
      run's proposals are then not taken. None is `false`. -/
  post_actions_by_person : Option Bool
  /-- The page's sequence number of the last write of the actions (`0031`): an older write,
      arriving late, is refused rather than undoing a newer one. -/
  post_actions_seq : Option Int
  /-- The model its runs were queued with (orchestra's `model`), when one was named (`0032`): an
      eval run's reviews, of a run that names one. None is the client's default. -/
  model : Option String
  /-- When a person took the agent's review over (`0033`, `Runs.takeOver`): the job, the
      platform's review while it was still under way, became an agent run of the person's draft
      (`run_for`) then. None for any other job. -/
  taken_over_at : Option String
  deriving Repr

/-- The diff of a pull request at one head commit, as GitHub gave it. A commit's diff never
    changes, so it is fetched once and kept: the agent and the front-end both read it, and neither
    should cost a GitHub request each time (`0002`). -/
@[model (dbName := "pull_diff") (primaryKey := ["owner", "name", "base_sha", "head_sha"]) reviewdb]
structure DiffRow where
  owner : String
  name : String
  base_sha : String
  head_sha : String
  diff : String
  fetched_at : String
  deriving Repr

/-- One version of a repository's rubric document, as `Rubric.toJson` (`0003`). Never changed once
    written: a change is the next version. -/
@[model (dbName := "repo_rubric") (primaryKey := ["owner", "name", "version"]) reviewdb]
structure RubricRow where
  owner : String
  name : String
  version : Int
  document : String
  created_at : String
  /-- The calibration samples, and the pull requests (`owner/name#pr`), whose evidence the version
      was written from, as JSON arrays: those of the proposal it came from, and every earlier
      version's (`0005`). -/
  derived_samples : Option String
  derived_prs : Option String
  deriving Repr

/-- One write of a job's review: who wrote it — the agent, a person, or GitHub, as what it holds
    once posted — and the review as written (`0003`). `version` is the job's version the write
    made, so a revision is named by the job's history and no two share one. -/
@[model (dbName := "review_revision") (primaryKey := ["job_id", "version"]) reviewdb]
structure RevisionRow where
  job_id : String
  version : Int
  author : String
  review : String
  created_at : String
  deriving Repr

/-- What one trusted reviewer said of one commit of a pull request — every review they submitted
    of it, merged — kept to score the agent's review of the same commit against (`0004`). An import
    that finds another review of the group adds it; deleting the sample sets `deleted_at`, and the
    row stays, so that importing again neither brings it back nor adds to it. -/
@[model (dbName := "calibration_sample") (primaryKey := ["id"]) reviewdb]
structure SampleRow where
  id : String
  owner : String
  name : String
  pr_number : Int
  /-- GitHub's ids of the reviews merged into it, as a JSON array. -/
  review_ids : String
  reviewer : String
  /-- The strongest `state` of its reviews, as GitHub gave it: `CHANGES_REQUESTED`, then
      `APPROVED`, then `COMMENTED`. -/
  state : String
  body : String
  /-- The commit the review was of, and the base the pull request's diff had there. -/
  commit_id : String
  base_sha : String
  title : String
  pr_body : String
  /-- The review's inline comments on the diff, as a JSON array. -/
  comments : String
  /-- The review's comments that were not kept: on the old side (none since those are kept), not on
      a line of the review's commit, or replies in a thread. -/
  dropped_left : Int
  dropped_outdated : Int
  dropped_replies : Int
  /-- What it is scored for: `full`; `partial`, when comments were dropped and its comments are
      not the whole of what was said, so that only its decision counts; `decision`, an approval or
      a request for changes that says nothing else. -/
  scope : String
  submitted_at : Option String
  imported_at : String
  updated_at : String
  deleted_at : Option String
  /-- `eval` (held out: what runs measure) or `pool` (what examples and proposals learn from),
      assigned once by a stable hash of the group (`0005`); none is not assigned yet. -/
  split : Option String
  deriving Repr

/-- Every review an import has looked at and what became of it (`0004`): what makes importing
    idempotent by GitHub's review id — a review in here is never looked at again, whether it
    went into a sample or was dropped — so that importing again neither adds nor counts it. -/
@[model (dbName := "calibration_review") (primaryKey := ["owner", "name", "review_id"]) reviewdb]
structure ReviewSeenRow where
  owner : String
  name : String
  review_id : Int
  /-- `sample` (it went into `sample_id`), `empty`, `unreachable` or `deleted` (its group's
      sample had been deleted). -/
  outcome : String
  sample_id : Option String
  seen_at : String
  deriving Repr

/-- One calibration job's claim on its repository's daily cap (`0004`): one when a run makes it,
    and one each time a person runs it again. -/
@[model (dbName := "calibration_charge") (primaryKey := ["id"]) reviewdb]
structure ChargeRow where
  id : String
  owner : String
  name : String
  job_id : String
  charged_at : String
  deriving Repr

/-- A request to import the samples of a repository's closed pull requests, and how far the
    workers have got with it (`0004`). -/
@[model (dbName := "calibration_import") (primaryKey := ["id"]) reviewdb]
structure ImportRow where
  id : String
  owner : String
  name : String
  /-- How many closed pull requests to read. -/
  pull_limit : Int
  /-- `queued`, `running`, `done`, `failed` or `cancelled`. -/
  status : String
  /-- The pull requests to read, as a JSON array, once they have been listed. -/
  pulls : Option String
  /-- How many of `pulls` have been read. -/
  next_index : Int
  /-- How many times reading the next of them has failed; past 3 it is skipped. -/
  failures : Int
  /-- What was found so far, as a JSON object of counts. -/
  stats : String
  error : Option String
  requested_at : String
  updated_at : String
  /-- When GitHub's rate limit resets, while the import waits for it — refused for the limit, or
      paused under the reserve (`0005`); none otherwise. -/
  reset_at : Option String
  /-- `byReviewer` or `recent`: how the pull requests are found (`0010`); none, written before,
      is `recent`. -/
  mode : Option String
  /-- While a `byReviewer` import lists its pull requests, each trusted reviewer's search so far,
      as a JSON array (`0010`); once listed, only whose ended and why. -/
  walks : Option String
  /-- The trusted reviewers it was asked with, as a JSON array (`0010`): whose reviews it reads,
      and so whose an import by reviewer may pass over later. None, written before, is unknown. -/
  trusted : Option String
  deriving Repr

/-- A set of calibration jobs asked for together (`0004`). -/
@[model (dbName := "calibration_run") (primaryKey := ["id"]) reviewdb]
structure RunRow where
  id : String
  owner : String
  name : String
  /-- The samples it reviews, as a JSON array of ids. -/
  sample_ids : String
  created_at : String
  /-- The split its samples are of, `eval` or `pool` (`0008`); none for a run made before, whose
      samples say. -/
  split : Option String
  /-- The commit of the rubrics repository every job of the run reviews by (`0009`). -/
  rubric_sha : Option String
  deriving Repr

/-- The score of one calibration job's review against its sample, by one version of the matcher
    (`0004`). A better matcher writes rows of its own version beside the old ones rather than over
    them. -/
@[model (dbName := "calibration_score") (primaryKey := ["job_id", "matcher_version"]) reviewdb]
structure ScoreRow where
  job_id : String
  matcher_version : Int
  run_id : Option String
  sample_id : String
  owner : String
  name : String
  rubric_version : Option Int
  /-- The score, as `Score.toJson`. -/
  score : String
  created_at : String
  /-- Whether the sample has grown since — a later review of its commit by its reviewer joined
      it — so that the score is of a sample that is no longer the whole of it. The score itself is
      left as it was; aggregates leave a stale one out unless asked. None is `false`. -/
  stale : Option Bool
  /-- The commit of the rubrics repository its job reviewed by (`0009`), as `rubric_version`
      records the version of a job of before. -/
  rubric_sha : Option String
  deriving Repr

/-- The last version of a deleted repository's settings (`0005`), so that registering it again
    goes on from there: a version is never given twice to one `owner/name`, and a page that read a
    version of the old registration cannot have its write taken for one of the new. -/
@[model (dbName := "repo_tombstone") (primaryKey := ["owner", "name"]) reviewdb]
structure TombstoneRow where
  owner : String
  name : String
  version : Int
  deleted_at : String
  deriving Repr

/-- A rubric document an agent proposed for a repository, from its calibration data, and what a
    person made of it (`0005`). Written once by the agent's submission; a person's decision sets
    `status` and `decided_at`, and an accepted one the rubric version it became. -/
@[model (dbName := "rubric_proposal") (primaryKey := ["id"]) reviewdb]
structure ProposalRow where
  id : String
  owner : String
  name : String
  /-- The `proposal` job that wrote it. -/
  job_id : String
  /-- The rubric version it was written from, 0 for none, before rubrics lived in git; 0 since,
      when `base_sha` says. -/
  base_version : Int
  /-- The proposed document, as `Rubric.toJson`. -/
  document : String
  /-- The style notes it proposes, if it proposes any, and the ones its agent was given when it
      first read its context (`ContextRow`), which applying its notes checks are still the
      repository's. -/
  style_notes : Option String
  base_style_notes : Option String
  /-- The calibration samples and the pull requests its context drew on, as JSON arrays. -/
  context_samples : Option String
  context_prs : Option String
  /-- Why, in markdown. -/
  rationale : String
  /-- `pending`, `accepted` or `rejected`. -/
  status : String
  created_at : String
  decided_at : Option String
  /-- The rubric version accepting it wrote, before rubrics lived in git. -/
  accepted_version : Option Int
  /-- The commit of the rubrics repository it was written from: its job's (`0009`). -/
  base_sha : Option String
  /-- Its branch in the rubrics repository, and the pull request opened from it, once it is:
      its number, its page, `open`, `merged` or `closed`, and the commit its merge made — what
      `status` follows (`0009`). -/
  branch : Option String
  pr_number : Option Int
  pr_url : Option String
  pr_state : Option String
  merge_sha : Option String
  /-- Why the pull request is not open yet, while the workers try again (`0009`). -/
  pr_error : Option String
  /-- The commit of the proposal on its branch, once written (`0009`). -/
  commit_sha : Option String
  deriving Repr

/-- What a rubric proposal job's agent was first given (`0005`): the style notes it read, which
    accepting the proposal's notes checks are still the repository's, and the calibration samples
    its context drew on, which every rubric and style notes version made from it records. -/
@[model (dbName := "proposal_context") (primaryKey := ["job_id"]) reviewdb]
structure ContextRow where
  job_id : String
  style_notes : String
  /-- A JSON array of sample ids, and one of pull requests (`owner/name#pr`). -/
  sample_ids : String
  prs : String
  read_at : String
  deriving Repr

/-- One version of a repository's style notes, and what they were derived from (`0005`). Kept by
    name, like the rubric's versions: deleting a repository keeps them, and registering it again
    goes on from the last, so provenance is never lost. -/
@[model (dbName := "repo_notes") (primaryKey := ["owner", "name", "version"]) reviewdb]
structure NotesRow where
  owner : String
  name : String
  version : Int
  notes : String
  /-- The samples and pull requests (`owner/name#pr`) the notes were derived from, by rubric
      proposals, as JSON arrays: this version's and every earlier one's. -/
  derived_samples : String
  derived_prs : String
  created_at : String
  deriving Repr

/-- One sub-run of a fan-out review (`0006`): the review of one category of the job's pull request
    type, or the default review beside them, run as an orchestra task of its own and submitted as
    a partial review, which the platform merges with the others into the job's draft. A job
    fanned out again — a person ran a failed one again — has a new `round`; the old rows stay, and
    count towards the day's spend. -/
@[model (dbName := "fanout_run") (primaryKey := ["id"]) reviewdb]
structure SubRunRow where
  id : String
  job_id : String
  owner : String
  name : String
  /-- The job's attempt the fan-out was made at: the current sub-runs are the latest round's. -/
  round : Int
  /-- Its place in the merge: the default first, then the categories as the rubric lists them. -/
  position : Int
  /-- Unique within the round, made of the category's name: what the agent names it by (`--job
      <job>.<key>`), and the end of its orchestra `external_id`. -/
  key : String
  /-- The category it reviews; none for the default review, and for the editor. -/
  category : Option String
  /-- `waiting` (the editor, until the others are in), `pending`, `queued`, `running`, `submitted`,
      `failed`, `cancelled` or `skipped` (the editor, with nothing to edit). -/
  status : String
  queue_entry : Option String
  /-- How many times it has been queued on orchestra. -/
  attempts : Int
  /-- What its orchestra `external_id`s start with: the job's own for the attempt that fanned
      out. -/
  external_base : String
  /-- The partial review it submitted, as `Review.toJson`; of the editor, the review it was given
      and what it submitted (`Edit.State`). -/
  review : Option String
  error : Option String
  created_at : String
  updated_at : String
  deriving Repr

/-- What one commit of the rubrics repository holds for one repository (`0009`): the tree of its
    directory, none when it has none, and the document and style notes it reads as, or the errors
    it does not read for, as a JSON array of `{"file", "line", "message"}`. A commit never changes,
    so this is read from GitHub once. -/
@[model (dbName := "rubric_snapshot") (primaryKey := ["commit_sha", "owner", "name"]) reviewdb]
structure SnapshotRow where
  commit_sha : String
  owner : String
  name : String
  tree_sha : Option String
  /-- The document, as `Rubric.toJson`, when it reads. -/
  document : Option String
  style_notes : Option String
  errors : Option String
  fetched_at : String
  deriving Repr

/-- Where a repository's rubric stands (`0009`): the head of the rubrics repository's branch last
    read, the commit whose rubric is in use — the head, unless it does not read, when the last that
    did stays — and why the head is not it, or why there is none. -/
@[model (dbName := "rubric_head") (primaryKey := ["owner", "name"]) reviewdb]
structure HeadRow where
  owner : String
  name : String
  head_sha : Option String
  good_sha : Option String
  /-- As a JSON array of `{"file", "line", "message"}`; one of no file is the rubrics
      repository's own (it could not be read). -/
  error : Option String
  checked_at : String
  /-- When the rubrics repository was last read for it, successfully; none before it ever was —
      and until then its reviews wait. -/
  read_at : Option String
  deriving Repr

/-- How a commit of the rubrics repository that was a head descends from the history before it,
    for a repository's directory (`0009`): from the head before it (`parent_sha`), by the commits
    between them (`commits`, a JSON array), or — the first head read, or one that does not descend
    from the last (a force-push) — by the commits of the directory's history (`parent_sha` none).
    What makes a commit's provenance the union of every commit before it that carries one
    (`Rubrics.provenanceOf`). -/
@[model (dbName := "rubric_lineage") (primaryKey := ["owner", "name", "commit_sha"]) reviewdb]
structure LineageRow where
  owner : String
  name : String
  commit_sha : String
  parent_sha : Option String
  commits : String
  created_at : String
  deriving Repr

/-- Which commit of the rubrics repository an old version of a repository's rubric, or of its
    style notes (`kind` `rubric` or `notes`), was exported as (`diff-reviewer rubrics export`), so
    that the jobs and scores that name the version find it (`0009`). -/
@[model (dbName := "rubric_mapping") (primaryKey := ["owner", "name", "kind", "version"]) reviewdb]
structure MappingRow where
  owner : String
  name : String
  kind : String
  version : Int
  commit_sha : String
  imported_at : String
  deriving Repr

/-- What a commit of the rubrics repository was derived from, for a repository (`0009`): the
    samples and pull requests (`owner/name#pr`) of a merged rubric proposal, on its merge commit, or
    of an exported version, on its commit, as JSON arrays. Every commit whose directory is the same
    tree carries it (`Rubrics.provenanceOf`). `source` names it: `proposal:<id>` or `export`. -/
@[model (dbName := "rubric_provenance") (primaryKey := ["owner", "name", "commit_sha", "source"])
  reviewdb]
structure ProvenanceRow where
  owner : String
  name : String
  commit_sha : String
  source : String
  samples : String
  prs : String
  created_at : String
  deriving Repr

/-- A pull request of a registered repository in the operator's inbox (`DiffReviewer.Inbox`): one
    a search found them involved in, as its lifecycle was last read through GraphQL (`0013`). Kept
    once merged or closed, marked so. What was read is kept as GitHub gave it, cut down —
    `events` and `threads` are JSON arrays (`Inbox.Event`, `Inbox.Thread`) — and the inbox's
    states are computed from it when read, under the repository's re-review triggers as they are
    then. Before its first read it holds only what the search gave. -/
@[model (dbName := "inbox_pull") (primaryKey := ["owner", "name", "number"]) reviewdb]
structure InboxPullRow where
  owner : String
  name : String
  number : Int
  title : String
  author : String
  /-- `open`, `merged` or `closed`. -/
  state : String
  draft : Bool
  head_sha : Option String
  base_sha : Option String
  /-- JSON arrays: of labels (`GitHub.Label.toJson`), of the assignees' logins, and of the reviews
      requested, `{"login"}` of a person or `{"team": "org/slug"}` of a team. -/
  labels : String
  assignees : String
  requests : String
  /-- The state of the head commit's checks, as GitHub rolls them up (`SUCCESS`, `FAILURE`, …). -/
  ci_state : Option String
  opened_at : Option String
  /-- GitHub's `updatedAt` as last read, and when it was closed or merged. -/
  updated_at : Option String
  closed_at : Option String
  events : String
  threads : String
  /-- Whether GitHub had more of the timeline, or of the review threads, than was read: the
      oldest are not kept. -/
  truncated : Bool
  /-- When the timeline was read in part, the time of the oldest of its events read. -/
  timeline_from : Option String
  /-- What the searches last found the operator involved as, a JSON array of `reviewed`,
      `assigned`, `requested`, `mentioned` and `authored`; empty once none finds the pull
      request. -/
  involvement : String
  /-- The `updated_at` the last search that found it gave, and when that search was. -/
  search_updated_at : Option String
  seen_at : Option String
  /-- The `updatedAt` its lifecycle was last read at, and when: it is read again once a search
      gives a later one (`dirty`), or once it is older than the refresh period. -/
  fetched_updated_at : Option String
  synced_at : Option String
  dirty : Bool
  /-- Why the last read of it failed, until one succeeds. -/
  error : Option String
  /-- How many of the threads the operator started are in each status, as of the last read
      (`Inbox.ThreadCounts`, JSON): what the inbox's list shows without reading `threads`. -/
  thread_counts : Option String
  /-- Reads that failed in a row, and when the next may be tried: each failure doubles the wait,
      so that one pull request GitHub will not answer for does not hold up the others. -/
  failures : Option Int
  retry_at : Option String
  /-- Of a pull request a discovery rule or picker found, as `Discovery.sizesQuery` last read it:
      lines added and deleted and files changed (`0025`). None of the others. -/
  additions : Option Int
  deletions : Option Int
  changed_files : Option Int
  /-- Of one of the operator's own pull requests, whether it merges without conflicts, as GitHub's
      REST read of it last said (`0026`); none when it did not say, and of the others. -/
  mergeable : Option Bool
  deriving Repr

/-- How far the inbox's sync has got with one registered repository (`0013`): when its searches
    last ran, the operator's teams in its owner — a review requested of one is requested of them —
    and when those were read, and why the last pass stopped, with when GitHub's limit it waits for
    resets. -/
@[model (dbName := "inbox_sync") (primaryKey := ["owner", "name"]) reviewdb]
structure InboxSyncRow where
  owner : String
  name : String
  searched_at : Option String
  /-- A JSON array of `org/slug`, in lower case. -/
  teams : Option String
  teams_at : Option String
  error : Option String
  reset_at : Option String
  updated_at : String
  /-- Discovery's failures in a row other than for a rate limit, and when it may be tried again:
      each doubles the wait. -/
  failures : Option Int
  retry_at : Option String
  deriving Repr

/-- A note on a pull request's review (`0014`), never posted: the operator's for the agent reviewing
    it — guidance on where to look — or, since `0029`, an agent's for the operator. It is written
    on a job, at that job's head, and is for the next agent run started on that job (`scope`
    `run`) or for every agent run of the pull request from then on (`all`). It may be anchored
    to lines of the diff: a file, a side and a range, with the code there when it was written.
    Deleting it sets `deleted_at`; the row stays, as the job's history shows it. -/
@[model (dbName := "agent_note") (primaryKey := ["id"]) reviewdb]
structure NoteRow where
  id : String
  owner : String
  name : String
  pr_number : Int
  /-- The job it was written on, and that job's head commit then. -/
  job_id : String
  head_sha : Option String
  /-- `run` or `all`. -/
  scope : String
  body : String
  /-- The anchor, when it has one: the file (its new path, or its old one when the diff deletes
      it), `RIGHT` or `LEFT`, the lines on that side, and their text. -/
  file : Option String
  side : Option String
  start_line : Option Int
  end_line : Option Int
  code : Option String
  /-- For a note of scope `run`, the agent run it was given to. -/
  run_job : Option String
  created_at : String
  deleted_at : Option String
  /-- Whether the operator answered in the thread of a `run` note after a run was given it (`0024`):
      it is then for the next run again. None is not. -/
  reopened : Option Bool
  /-- Who wrote it (`0029`): `agent`, or none for the operator. An agent's names its run (the job
      it reviewed as) and, in a fan-out, the part of the review it is of. -/
  author : Option String
  author_run : Option String
  part : Option String
  /-- An agent's: when the operator was shown it (`0029`); none while it is unread. -/
  seen_at : Option String
  deriving Repr

/-- What was said under a note for the agent (`0024`, `DiffReviewer.Notes`): by an agent run that
    was given it, or by the operator, answering. Never posted. -/
@[model (dbName := "note_reply") (primaryKey := ["id"]) reviewdb]
structure NoteReplyRow where
  /-- Begins with its number among the pull request's replies, so that those of one second keep
      their order. -/
  id : String
  note_id : String
  /-- The note's pull request. -/
  owner : String
  name : String
  pr_number : Int
  /-- `agent` or `operator`. -/
  author : String
  body : String
  /-- The job whose page it is news on: the one it was answered on, or that the run is of. -/
  job_id : String
  /-- An agent's: its run, and in a fan-out the part of the review it covers (a category's name, or
      `general`). -/
  run_job : Option String
  part : Option String
  created_at : String
  /-- An agent's: when the operator was shown it; none while it is unread. -/
  seen_at : Option String
  deriving Repr

/-- What the eval set's deterministic pre-filter found of one calibration sample (`0016`):
    `DiffReviewer.EvalFilter`'s assessment, read from the sample and the size of its diff. Made
    by the workers, a few samples a pass, and made again when the sample or the filter changes. -/
@[model (dbName := "eval_candidate") (primaryKey := ["sample_id"]) reviewdb]
structure EvalCandidateRow where
  sample_id : String
  owner : String
  name : String
  /-- `EvalFilter.Assessment.toJson`, compressed. -/
  assessment : String
  /-- Whether it passed, and its rank among those that did. -/
  passed : Bool
  score : Int
  /-- The filter's version, and the sample's `updated_at`, when it was assessed. -/
  filter_version : Int
  sample_updated_at : String
  assessed_at : String
  /-- Why its diff could not be read, when it could not; it is tried again later. -/
  error : Option String
  deriving Repr

/-- One sample of a repository's eval set, proposed by the curator or added by a person, and what
    a person decided of it (`0016`). Only `accepted` items go into a frozen version. -/
@[model (dbName := "eval_item") (primaryKey := ["id"]) reviewdb]
structure EvalItemRow where
  id : String
  owner : String
  name : String
  sample_id : String
  /-- `proposed`, `accepted` or `rejected`. -/
  status : String
  /-- `curator` or `operator`. -/
  source : String
  /-- The curation job that proposed it, if one did. -/
  curation_job : Option String
  rationale : String
  /-- The curator's estimate of its review potential, 0 to 100. -/
  potential : Option Int
  /-- What makes it one of a diverse set, as a JSON object: area, PR type, size and the rest. -/
  facets : String
  created_at : String
  decided_at : Option String
  /-- What its sample's comments are worth as ground truth (`EvalLabel.Label`), a JSON array
      (`0023`); none for no label. -/
  labels : Option String
  /-- `test` when it is held out, `dev` when it may be learnt from (`0023`); none is `dev`. -/
  split : Option String
  /-- Counts a person's writes of it, so that one made of an older state is refused (`0023`); none
      is 1. -/
  version : Option Int
  deriving Repr

/-- One frozen version of a repository's eval set (`0016`): the accepted samples, with what each
    sample's human review said when it was frozen, so that later imports merged into a sample do
    not move what runs of this version are judged by. Never changed once written. -/
@[model (dbName := "eval_version") (primaryKey := ["owner", "name", "version"]) reviewdb]
structure EvalVersionRow where
  owner : String
  name : String
  version : Int
  /-- A JSON array of `Eval.FrozenItem.toJson`. -/
  items : String
  note : String
  created_at : String
  deriving Repr

/-- What a curator job was given (`0016`): the candidates it reads and how many picks are asked
    for. -/
@[model (dbName := "eval_curation") (primaryKey := ["job_id"]) reviewdb]
structure EvalCurationRow where
  job_id : String
  owner : String
  name : String
  /-- A JSON array of sample ids. -/
  candidate_ids : String
  target : Int
  created_at : String
  /-- The curator's summary of its picks, once it has submitted. -/
  summary : Option String
  deriving Repr

/-- An eval run (`0016`): one frozen version of the set, reviewed by one commit of the rubrics
    repository — its calibration jobs carry the run's id as their `run_id` — and judged. -/
@[model (dbName := "eval_run") (primaryKey := ["id"]) reviewdb]
structure EvalRunRow where
  id : String
  owner : String
  name : String
  set_version : Int
  /-- The commit of the rubrics repository its reviews are pinned to; `""` for none. -/
  rubric_sha : String
  /-- A JSON array of sample ids, in the version's order. -/
  sample_ids : String
  label : String
  created_at : String
  /-- The split it was asked to run (`0023`); none for a run of the whole version or of samples
      named one by one. -/
  split : Option String
  /-- The model its reviews are queued with (`0032`); none for the client's default. Its judges
      are never queued with it. -/
  model : Option String
  deriving Repr

/-- One sample's result in an eval run (`0016`): its review job, its judge job once the review is
    in, and the judge's verdicts once submitted. -/
@[model (dbName := "eval_result") (primaryKey := ["run_id", "sample_id"]) reviewdb]
structure EvalResultRow where
  run_id : String
  sample_id : String
  owner : String
  name : String
  review_job : String
  judge_job : Option String
  /-- `EvalJudge.Judgement.toJson`, compressed, once the judge has submitted. -/
  judgement : Option String
  /-- What the leak check found (`EvalJudge.leakOf`), as JSON, once judged. -/
  leak : Option String
  judged_at : Option String
  /-- Why no judge job could be made yet (the day's cap), until one is. -/
  error : Option String
  deriving Repr

/-- The category and severity of one of the person's comments in a frozen version (`0016`): set
    by the first judge that files it, and given to every later one, so that every run of a version
    files its comments alike and two rubrics are compared bucket by bucket. -/
@[model (dbName := "eval_label")
  (primaryKey := ["owner", "name", "version", "sample_id", "comment_id"]) reviewdb]
structure EvalLabelRow where
  owner : String
  name : String
  version : Int
  sample_id : String
  comment_id : Int
  category : String
  severity : String
  /-- The judge job that set it. -/
  judge_job : String
  created_at : String
  deriving Repr

/-- One eval job's claim on its repository's daily cap of eval jobs (`0016`), apart from
    calibration's: each review and judge job of a run, the curator, a run again, and the
    sub-runs a review fans out to. -/
@[model (dbName := "eval_charge") (primaryKey := ["id"]) reviewdb]
structure EvalChargeRow where
  id : String
  owner : String
  name : String
  job_id : String
  charged_at : String
  deriving Repr

/-- What `agent fetch-build`, `agent try-suggestion` or `agent try-lean` reported of one run of it
    (`0018`, `0020`), for the job it ran for — and the fan-out sub-run, by its key, when a sub-run's
    agent ran it (`DiffReviewer.Outcome`). The agent is shown none of it. -/
@[model (dbName := "check_outcome") (primaryKey := ["id"]) reviewdb]
structure CheckOutcomeRow where
  id : String
  job_id : String
  sub_run : Option String
  /-- `fetch-build`, `try-suggestion` or `try-lean`. -/
  kind : String
  exit_code : Int
  duration_ms : Int
  /-- `fetch-build`'s: its error class and the last lines of its output, a JSON array. -/
  error_class : Option String
  lines : Option String
  created_at : String
  /-- `try-suggestion`'s: the hash of the suggestion it checked (`Outcome.suggestionHash`). -/
  suggestion_hash : Option String
  /-- `fetch-build`'s: whether its CLI hashes the suggestions it checks
      (`Outcome.Report.hashesSuggestions`). -/
  hashes_suggestions : Option Bool
  /-- `try-suggestion`'s: the hash of the helper it inserted (`--with`), `0021`. -/
  helper_hash : Option String
  /-- The head of the job when the report was kept, `0021`: a report of another head than the
      job's now judges none of its suggestions. -/
  head_sha : Option String
  deriving Repr

/-- A discovery rule of a repository (`0019`, `DiffReviewer.Discovery`): which open pull requests
    the platform reviews by itself, found by a GitHub search scoped to the repository. -/
@[model (dbName := "discovery_rule") (primaryKey := ["id"]) reviewdb]
structure RuleRow where
  id : String
  owner : String
  name : String
  /-- What the operator calls the rule. -/
  label : String
  /-- The operator's part of the search, in GitHub's syntax; the platform adds the scope. -/
  query : String
  /-- The most changed lines (additions and deletions) and files a pull request may have. -/
  max_lines : Option Int
  max_files : Option Int
  /-- New review jobs the rule makes in 24 hours. -/
  max_jobs_per_day : Int
  enabled : Bool
  /-- Whether its reviews fan out as their rubric says (`true`), or are run as one run. -/
  fanout : Bool
  /-- With a picker: how many pull requests it picks a run, what it picks by, and how many hours
      apart it runs at most. -/
  pick_n : Option Int
  criteria : String
  pick_every_hours : Int
  version : Int
  created_at : String
  updated_at : String
  /-- When the workers last ran it, and what that came to when it went wrong. -/
  ran_at : Option String
  error : Option String
  /-- Its place in filling the repository's ready target, lower first (`0027`); none takes no
      part in it. -/
  priority : Option Int
  deriving Repr

/-- What a picker job was given and what it picked (`0019`). -/
@[model (dbName := "picker_job") (primaryKey := ["job_id"]) reviewdb]
structure PickerRow where
  job_id : String
  owner : String
  name : String
  rule_id : String
  /-- The most picks, and the operator's criteria, as the rule said when the job was made. -/
  n : Int
  criteria : String
  /-- The candidates, a JSON array of `Discovery.Candidate`. -/
  candidates : String
  /-- What it is told beside them, a JSON object: what is under review, what was picked lately. -/
  context : String
  /-- Its picks once submitted, a JSON array of `Discovery.Pick`, each with what became of it. -/
  picks : Option String
  summary : Option String
  /-- When the picks were made into review jobs. -/
  settled_at : Option String
  created_at : String
  deriving Repr

/-- A pull request review of a registered repository, by anyone, as GitHub lists it (`0022`,
    `DiffReviewer.Stats`): what the statistics count. Kept by GitHub's id of the review, so that a
    review read twice is one row, its state as last read. One GitHub lists that the statistics do
    not count is kept with why (`excluded`): a bot's, one on the reviewer's own pull request, one
    that is only replies in threads, or one with nothing in it. -/
@[model (dbName := "pr_review") (primaryKey := ["owner", "name", "review_id"]) reviewdb]
structure PrReviewRow where
  owner : String
  name : String
  /-- GitHub's `databaseId` of the review. -/
  review_id : Int
  /-- The pull request's number. -/
  number : Int
  /-- The reviewer's login, in lower case; empty for a deleted account. -/
  reviewer : String
  /-- `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED` or `DISMISSED`. -/
  state : String
  submitted_at : String
  /-- The pull request's author, in lower case; empty for a deleted account. -/
  pr_author : String
  /-- `bot`, `ghost`, `own`, `reply` or `empty`: why it is not counted; none when it is. -/
  excluded : Option String
  /-- When it was last read. -/
  synced_at : String
  deriving Repr

/-- How far the statistics' sync has got with one registered repository (`0022`): the walk of its
    pull requests by `updatedAt`, newest first, under way (`cursor`, `walk_until`, `walk_top`),
    how far the first walk, the year's backfill, reached, every pull request updated up to
    `synced_through` read, and why the last pass stopped. -/
@[model (dbName := "stats_sync") (primaryKey := ["owner", "name"]) reviewdb]
structure StatsSyncRow where
  owner : String
  name : String
  /-- The walk under way, if any: where it goes on from (none: its first page), the pull requests
      updated before which it stops, and the `updatedAt` of the newest it read. -/
  cursor : Option String
  walk_until : Option String
  walk_top : Option String
  walk_started_at : Option String
  /-- Whether the first walk, back a year, is done, and the oldest `updatedAt` it reached. -/
  backfilled : Bool
  backfilled_through : Option String
  /-- Every pull request updated at or before this has been read since; and when the last walk
      ended. -/
  synced_through : Option String
  synced_at : Option String
  error : Option String
  /-- Whether the last failure was a refusal, GitHub's or the proxy's, rather than no answer. -/
  refused : Bool
  reset_at : Option String
  failures : Int
  retry_at : Option String
  /-- Whether a walk is wanted before its period is up: after the platform posted a review. -/
  due : Bool
  /-- The smaller page the walk goes on with after failures of a page: `0` reads one pull request
      without its reviews, to step past it; and how many pages of it are left before the full
      size again. -/
  page_size : Option Int
  page_size_left : Int
  /-- The pull requests stepped past so, a JSON array of `{"number", "updatedAt"}`, the latest
      100. -/
  skipped : Option String
  updated_at : String
  deriving Repr

/-- Calibration's jobs are found by their kind, among every review the platform has made. -/
def jobKindIndex : TableIndex String :=
  { name := "idx_review_job_kind", keys := [{ column := "kind" }] }

/-- A job's sub-runs are found by the job. -/
def subRunJobIndex : TableIndex String :=
  { name := "idx_fanout_run_job", keys := [{ column := "job_id" }] }

/-- A pull request's notes for the agent are found by the pull request. -/
def notePullIndex : TableIndex String :=
  { name := "idx_agent_note_pull"
  , keys := [{ column := "owner" }, { column := "name" }, { column := "pr_number" }] }

/-- The replies to a pull request's notes are found by the pull request. -/
def noteReplyPullIndex : TableIndex String :=
  { name := "idx_note_reply_pull"
  , keys := [{ column := "owner" }, { column := "name" }, { column := "pr_number" }] }

/-- The unread replies, of every job or of one: those without a `seen_at`. -/
def noteReplyUnreadIndex : TableIndex String :=
  { name := "idx_note_reply_unread"
  , keys := [{ column := "seen_at" }, { column := "job_id" }] }

/-- A job's reported check outcomes are found by the job. -/
def checkOutcomeJobIndex : TableIndex String :=
  { name := "idx_check_outcome_job", keys := [{ column := "job_id" }] }

/-- The jobs a discovery rule made, and its picker jobs, are found by the rule. -/
def jobRuleIndex : TableIndex String :=
  { name := "idx_review_job_rule", keys := [{ column := "rule_id" }] }

def pickerRuleIndex : TableIndex String :=
  { name := "idx_picker_job_rule", keys := [{ column := "rule_id" }] }

/-- The statistics read a repository's reviews by when they were submitted. -/
def prReviewWindowIndex : TableIndex String :=
  { name := "idx_pr_review_window"
  , keys := [{ column := "owner" }, { column := "name" }, { column := "submitted_at" }] }

def target : DatabaseRecipe :=
  (%database reviewdb).recipe.withIndexes "review_job" [jobKindIndex, jobRuleIndex]
    |>.withIndexes "picker_job" [pickerRuleIndex]
    |>.withIndexes "fanout_run" [subRunJobIndex]
    |>.withIndexes "agent_note" [notePullIndex]
    |>.withIndexes "note_reply" [noteReplyPullIndex, noteReplyUnreadIndex]
    |>.withIndexes "check_outcome" [checkOutcomeJobIndex]
    |>.withIndexes "pr_review" [prReviewWindowIndex]

/-- `0001_initial`: the repositories and the review jobs. -/
def migration0001 : Db.Migration.Migration where
  name := "0001_initial"
  steps := [
    .createTable "repo"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("mode", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name"] },
    .createTable "review_job"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("pr_number", { type := .int, nullable := false }),
           ("head_sha", { type := .text, nullable := true }),
           ("status", { type := .text, nullable := false }),
           ("queue_entry", { type := .text, nullable := true }),
           ("review", { type := .text, nullable := true }),
           ("version", { type := .int, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("updated_at", { type := .text, nullable := false })],
        primaryKey := ["id"] }]

/-- `0002_m1`: what queueing on orchestra and posting to GitHub keep — a repository's
    `auto_review`, a job's pull request metadata, last error, pull request type, attempts and
    posting record, and the diff cache. Every new column is nullable, so the rows `0001` wrote are
    valid as they are. -/
def migration0002 : Db.Migration.Migration where
  name := "0002_m1"
  steps := [
    .addColumn "repo" "auto_review" { type := .bool, nullable := true },
    .addColumn "review_job" "base_sha" { type := .text, nullable := true },
    .addColumn "review_job" "title" { type := .text, nullable := true },
    .addColumn "review_job" "pr_body" { type := .text, nullable := true },
    .addColumn "review_job" "error" { type := .text, nullable := true },
    .addColumn "review_job" "pr_type" { type := .text, nullable := true },
    .addColumn "review_job" "attempts" { type := .int, nullable := true },
    .addColumn "review_job" "post_started_at" { type := .text, nullable := true },
    .addColumn "review_job" "posted_url" { type := .text, nullable := true },
    .addColumn "review_job" "post_note" { type := .text, nullable := true },
    .addColumn "review_job" "posted_review" { type := .text, nullable := true },
    .createTable "pull_diff"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("base_sha", { type := .text, nullable := false }),
           ("head_sha", { type := .text, nullable := false }),
           ("diff", { type := .text, nullable := false }),
           ("fetched_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "base_sha", "head_sha"] }]

/-- `0003_m2`: rubrics, and the history of each job's review — the rubric versions of a repository,
    a job's revisions, the rubric version a job was reviewed against, and the platform's own posts
    of it. The new columns are nullable: `rubric_version` is null for a job written before rubrics
    existed (a job reviewed against no rubric has 0), and the posting columns read as none yet. -/
def migration0003 : Db.Migration.Migration where
  name := "0003_m2"
  steps := [
    .addColumn "review_job" "rubric_version" { type := .int, nullable := true },
    .addColumn "review_job" "direct_posts" { type := .int, nullable := true },
    .addColumn "review_job" "post_direct" { type := .bool, nullable := true },
    .createTable "repo_rubric"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("document", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "version"] },
    .createTable "review_revision"
      { columns := .ofList
          [("job_id", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("author", { type := .text, nullable := false }),
           ("review", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["job_id", "version"] }]

/-- `0004_m3`: calibration — a repository's trusted reviewers and the version of its settings, a
    job's kind with its sample and run (and an index on the kind), and the samples, the reviews
    imports have seen, imports, runs, charges on the daily cap and scores. The new columns
    are nullable: a repository written before has no trusted reviewers and is at version 1, and a
    job written before is a review. -/
def migration0004 : Db.Migration.Migration where
  name := "0004_m3"
  steps := [
    .addColumn "repo" "trusted_reviewers" { type := .text, nullable := true },
    .addColumn "repo" "version" { type := .int, nullable := true },
    .addColumn "review_job" "kind" { type := .text, nullable := true },
    .addColumn "review_job" "sample_id" { type := .text, nullable := true },
    .addColumn "review_job" "run_id" { type := .text, nullable := true },
    .createTable "calibration_sample"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("pr_number", { type := .int, nullable := false }),
           ("review_ids", { type := .text, nullable := false }),
           ("reviewer", { type := .text, nullable := false }),
           ("state", { type := .text, nullable := false }),
           ("body", { type := .text, nullable := false }),
           ("commit_id", { type := .text, nullable := false }),
           ("base_sha", { type := .text, nullable := false }),
           ("title", { type := .text, nullable := false }),
           ("pr_body", { type := .text, nullable := false }),
           ("comments", { type := .text, nullable := false }),
           ("dropped_left", { type := .int, nullable := false }),
           ("dropped_outdated", { type := .int, nullable := false }),
           ("dropped_replies", { type := .int, nullable := false }),
           ("scope", { type := .text, nullable := false }),
           ("submitted_at", { type := .text, nullable := true }),
           ("imported_at", { type := .text, nullable := false }),
           ("updated_at", { type := .text, nullable := false }),
           ("deleted_at", { type := .text, nullable := true })],
        primaryKey := ["id"] },
    .createTable "calibration_review"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("review_id", { type := .int, nullable := false }),
           ("outcome", { type := .text, nullable := false }),
           ("sample_id", { type := .text, nullable := true }),
           ("seen_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "review_id"] },
    .createTable "calibration_charge"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("charged_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createTable "calibration_import"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("pull_limit", { type := .int, nullable := false }),
           ("status", { type := .text, nullable := false }),
           ("pulls", { type := .text, nullable := true }),
           ("next_index", { type := .int, nullable := false }),
           ("failures", { type := .int, nullable := false }),
           ("stats", { type := .text, nullable := false }),
           ("error", { type := .text, nullable := true }),
           ("requested_at", { type := .text, nullable := false }),
           ("updated_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createTable "calibration_run"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("sample_ids", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createTable "calibration_score"
      { columns := .ofList
          [("job_id", { type := .text, nullable := false }),
           ("matcher_version", { type := .int, nullable := false }),
           ("run_id", { type := .text, nullable := true }),
           ("sample_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("rubric_version", { type := .int, nullable := true }),
           ("score", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("stale", { type := .bool, nullable := true })],
        primaryKey := ["job_id", "matcher_version"] },
    .createIndex "review_job" jobKindIndex]

/-- `0005_m4`: learned review style — a repository's style notes, their versions and the share
    of samples held out, each sample's split, the rubric proposals agents write from the
    calibration data with what each was given, the samples and pull requests each rubric version
    and notes version were derived from, and the notes version each job's agent was given — when
    the rate limit an import waits for resets, and the last settings version of each deleted
    repository, which registering it again goes on from. The new columns are nullable: a
    repository written before has no style notes and holds out half, a sample no split yet (it is
    given one when next read for a run, an example, a proposal or an aggregate), a rubric version
    is derived from nothing, a job was given no notes, and an import has no reset to wait for. -/
def migration0005 : Db.Migration.Migration where
  name := "0005_m4"
  steps := [
    .addColumn "repo" "style_notes" { type := .text, nullable := true },
    .addColumn "repo" "eval_share" { type := .int, nullable := true },
    .addColumn "repo" "style_notes_version" { type := .int, nullable := true },
    .addColumn "review_job" "notes_version" { type := .int, nullable := true },
    .addColumn "repo_rubric" "derived_samples" { type := .text, nullable := true },
    .addColumn "repo_rubric" "derived_prs" { type := .text, nullable := true },
    .addColumn "calibration_sample" "split" { type := .text, nullable := true },
    .addColumn "calibration_import" "reset_at" { type := .text, nullable := true },
    .createTable "proposal_context"
      { columns := .ofList
          [("job_id", { type := .text, nullable := false }),
           ("style_notes", { type := .text, nullable := false }),
           ("sample_ids", { type := .text, nullable := false }),
           ("prs", { type := .text, nullable := false }),
           ("read_at", { type := .text, nullable := false })],
        primaryKey := ["job_id"] },
    .createTable "repo_notes"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("notes", { type := .text, nullable := false }),
           ("derived_samples", { type := .text, nullable := false }),
           ("derived_prs", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "version"] },
    .createTable "repo_tombstone"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("deleted_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name"] },
    .createTable "rubric_proposal"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("base_version", { type := .int, nullable := false }),
           ("document", { type := .text, nullable := false }),
           ("style_notes", { type := .text, nullable := true }),
           ("base_style_notes", { type := .text, nullable := true }),
           ("context_samples", { type := .text, nullable := true }),
           ("context_prs", { type := .text, nullable := true }),
           ("rationale", { type := .text, nullable := false }),
           ("status", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("decided_at", { type := .text, nullable := true }),
           ("accepted_version", { type := .int, nullable := true })],
        primaryKey := ["id"] }]

/-- `0006_m5`: fan-out — a repository's fixed pull request type and its bound on sub-runs, the
    round of sub-runs a job is reviewed by, and the sub-runs of each fan-out review, found by
    their job. The new columns are nullable: a repository written before
    lets the agent pick its type and may fan out to 8 sub-runs. -/
def migration0006 : Db.Migration.Migration where
  name := "0006_m5"
  steps := [
    .addColumn "repo" "pr_type" { type := .text, nullable := true },
    .addColumn "repo" "max_fanout" { type := .int, nullable := true },
    .addColumn "review_job" "fanout_round" { type := .int, nullable := true },
    .createTable "fanout_run"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("round", { type := .int, nullable := false }),
           ("position", { type := .int, nullable := false }),
           ("key", { type := .text, nullable := false }),
           ("category", { type := .text, nullable := true }),
           ("status", { type := .text, nullable := false }),
           ("queue_entry", { type := .text, nullable := true }),
           ("attempts", { type := .int, nullable := false }),
           ("external_base", { type := .text, nullable := false }),
           ("review", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true }),
           ("created_at", { type := .text, nullable := false }),
           ("updated_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createIndex "fanout_run" subRunJobIndex]

/-- `0007_m6`: incremental re-review — a repository's switch for it, and a job's previous job, the
    head it reviews from with the commits since, and why it is a full review when it would have
    been incremental. The new columns are nullable: a repository written before reviews
    incrementally, and a job written before was a full review. -/
def migration0007 : Db.Migration.Migration where
  name := "0007_m6"
  steps := [
    .addColumn "repo" "incremental" { type := .bool, nullable := true },
    .addColumn "review_job" "previous_job" { type := .text, nullable := true },
    .addColumn "review_job" "incremental_since" { type := .text, nullable := true },
    .addColumn "review_job" "incremental_commits" { type := .text, nullable := true },
    .addColumn "review_job" "full_review_reason" { type := .text, nullable := true },
    .addColumn "review_job" "incremental_head" { type := .text, nullable := true }]

/-- `0008`: the split a calibration run is of, so that its scores say what was evaluated, and
    whether a calibration job's task was checked out isolated at its commit. The columns are
    nullable: a run written before is of the split its samples have, and a job run before was not
    isolated. -/
def migration0008 : Db.Migration.Migration where
  name := "0008_checkouts"
  steps := [.addColumn "calibration_run" "split" { type := .text, nullable := true },
            .addColumn "review_job" "isolated" { type := .bool, nullable := true }]

/-- `0009_rubrics_in_git`: rubrics live in a git repository — the commit each job, run and score
    reviewed by, a proposal's branch and pull request, what each commit of the rubrics repository
    holds for a repository, where each repository's rubric stands, the commits the old versions
    were exported as, what commits were derived from and how heads descend from each other. The
    new columns are nullable: a job before names its `rubric_version`, and a proposal before was
    decided on the platform — one still pending is rejected, with why, since there is no pull
    request to decide it by. The old
    tables, `repo_rubric` and `repo_notes`, are kept as they are: what the export reads, and what
    the jobs of before are judged by. -/
def migration0009 : Db.Migration.Migration where
  name := "0009_rubrics_in_git"
  steps := [
    .addColumn "review_job" "rubric_sha" { type := .text, nullable := true },
    .addColumn "calibration_run" "rubric_sha" { type := .text, nullable := true },
    .addColumn "calibration_score" "rubric_sha" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "base_sha" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "branch" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "pr_number" { type := .int, nullable := true },
    .addColumn "rubric_proposal" "pr_url" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "pr_state" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "merge_sha" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "pr_error" { type := .text, nullable := true },
    .addColumn "rubric_proposal" "commit_sha" { type := .text, nullable := true },
    .createTable "rubric_snapshot"
      { columns := .ofList
          [("commit_sha", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("tree_sha", { type := .text, nullable := true }),
           ("document", { type := .text, nullable := true }),
           ("style_notes", { type := .text, nullable := true }),
           ("errors", { type := .text, nullable := true }),
           ("fetched_at", { type := .text, nullable := false })],
        primaryKey := ["commit_sha", "owner", "name"] },
    .createTable "rubric_head"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("head_sha", { type := .text, nullable := true }),
           ("good_sha", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true }),
           ("checked_at", { type := .text, nullable := false }),
           ("read_at", { type := .text, nullable := true })],
        primaryKey := ["owner", "name"] },
    .createTable "rubric_lineage"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("commit_sha", { type := .text, nullable := false }),
           ("parent_sha", { type := .text, nullable := true }),
           ("commits", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "commit_sha"] },
    .createTable "rubric_mapping"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("kind", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("commit_sha", { type := .text, nullable := false }),
           ("imported_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "kind", "version"] },
    .createTable "rubric_provenance"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("commit_sha", { type := .text, nullable := false }),
           ("source", { type := .text, nullable := false }),
           ("samples", { type := .text, nullable := false }),
           ("prs", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "commit_sha", "source"] },
    -- A proposal waiting for a person's decision on the platform has nothing to follow now: it is
    -- decided, so that the repository may ask again.
    .sql "UPDATE rubric_proposal SET status = 'rejected', \
decided_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'), \
pr_error = 'superseded by rubrics in git; ask again' \
WHERE status = 'pending' AND base_sha IS NULL"]

/-- `0010_import_by_reviewer`: how an import finds its pull requests — the recent closed ones,
    or a search of each trusted reviewer's — each search so far, and the trusted reviewers it was
    asked with. The columns are nullable: an import written before is of the recent ones, and
    whom it trusted is not known. -/
def migration0010 : Db.Migration.Migration where
  name := "0010_import_by_reviewer"
  steps := [.addColumn "calibration_import" "mode" { type := .text, nullable := true },
            .addColumn "calibration_import" "walks" { type := .text, nullable := true },
            .addColumn "calibration_import" "trusted" { type := .text, nullable := true }]

/-- `0011_check_suggestions`: a repository's switch for asking the agent to check its code
    suggestions in a sandbox. The column is nullable: a repository written before does not. -/
def migration0011 : Db.Migration.Migration where
  name := "0011_check_suggestions"
  steps := [.addColumn "repo" "check_suggestions" { type := .bool, nullable := true }]

/-- `0012_pull_labels`: the labels of a job's pull request. The column is nullable: a job written
    before has none until the platform reads its pull request again. -/
def migration0012 : Db.Migration.Migration where
  name := "0012_pull_labels"
  steps := [.addColumn "review_job" "labels" { type := .text, nullable := true }]

/-- `0013_inbox`: the operator's inbox — a repository's re-review triggers, what the agent said of
    the operator's earlier comments on a job, the pull requests the operator is involved in with
    their lifecycle, and how far the sync has got with each repository. The columns are nullable:
    a repository written before has the default triggers, and a job written before said nothing of
    earlier comments. -/
def migration0013 : Db.Migration.Migration where
  name := "0013_inbox"
  steps := [
    .addColumn "repo" "re_review_triggers" { type := .text, nullable := true },
    .addColumn "review_job" "previous_comments" { type := .text, nullable := true },
    .addColumn "review_job" "previous_offered" { type := .text, nullable := true },
    .createTable "inbox_pull"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("number", { type := .int, nullable := false }),
           ("title", { type := .text, nullable := false }),
           ("author", { type := .text, nullable := false }),
           ("state", { type := .text, nullable := false }),
           ("draft", { type := .bool, nullable := false }),
           ("head_sha", { type := .text, nullable := true }),
           ("base_sha", { type := .text, nullable := true }),
           ("labels", { type := .text, nullable := false }),
           ("assignees", { type := .text, nullable := false }),
           ("requests", { type := .text, nullable := false }),
           ("ci_state", { type := .text, nullable := true }),
           ("opened_at", { type := .text, nullable := true }),
           ("updated_at", { type := .text, nullable := true }),
           ("closed_at", { type := .text, nullable := true }),
           ("events", { type := .text, nullable := false }),
           ("threads", { type := .text, nullable := false }),
           ("truncated", { type := .bool, nullable := false }),
           ("timeline_from", { type := .text, nullable := true }),
           ("involvement", { type := .text, nullable := false }),
           ("search_updated_at", { type := .text, nullable := true }),
           ("seen_at", { type := .text, nullable := true }),
           ("fetched_updated_at", { type := .text, nullable := true }),
           ("synced_at", { type := .text, nullable := true }),
           ("dirty", { type := .bool, nullable := false }),
           ("error", { type := .text, nullable := true }),
           ("thread_counts", { type := .text, nullable := true }),
           ("failures", { type := .int, nullable := true }),
           ("retry_at", { type := .text, nullable := true })],
        primaryKey := ["owner", "name", "number"] },
    .createTable "inbox_sync"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("searched_at", { type := .text, nullable := true }),
           ("teams", { type := .text, nullable := true }),
           ("teams_at", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true }),
           ("reset_at", { type := .text, nullable := true }),
           ("updated_at", { type := .text, nullable := false }),
           ("failures", { type := .int, nullable := true }),
           ("retry_at", { type := .text, nullable := true })],
        primaryKey := ["owner", "name"] }]

/-- `0014_agent_runs`: reviews a person starts without the agent — an agent run of such a job is a
    job of its own, naming the job its review goes into — and the operator's notes for the agent.
    The column is nullable: a job written before is no agent run of another. -/
def migration0014 : Db.Migration.Migration where
  name := "0014_agent_runs"
  steps := [
    .addColumn "review_job" "run_for" { type := .text, nullable := true },
    .addColumn "review_job" "started_by" { type := .text, nullable := true },
    .createTable "agent_note"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("pr_number", { type := .int, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("head_sha", { type := .text, nullable := true }),
           ("scope", { type := .text, nullable := false }),
           ("body", { type := .text, nullable := false }),
           ("file", { type := .text, nullable := true }),
           ("side", { type := .text, nullable := true }),
           ("start_line", { type := .int, nullable := true }),
           ("end_line", { type := .int, nullable := true }),
           ("code", { type := .text, nullable := true }),
           ("run_job", { type := .text, nullable := true }),
           ("created_at", { type := .text, nullable := false }),
           ("deleted_at", { type := .text, nullable := true })],
        primaryKey := ["id"] },
    .createIndex "agent_note" notePullIndex]

/-- Post-review actions: a repository's list, and a job's picked ones. -/
def migration0015 : Db.Migration.Migration where
  name := "0015_post_actions"
  steps := [
    .addColumn "repo" "post_actions" { type := .text, nullable := true },
    .addColumn "review_job" "post_actions" { type := .text, nullable := true }
  ]

/-- `0016_eval`: the eval set — what the pre-filter found of each sample, the items the curator
    proposed and a person decided, the frozen versions, what each curator job was given — and eval
    runs, their per-sample results and their charges on a daily cap of their own. New tables
    only. -/
def migration0016 : Db.Migration.Migration where
  name := "0016_eval"
  steps := [
    .createTable "eval_candidate"
      { columns := .ofList
          [("sample_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("assessment", { type := .text, nullable := false }),
           ("passed", { type := .bool, nullable := false }),
           ("score", { type := .int, nullable := false }),
           ("filter_version", { type := .int, nullable := false }),
           ("sample_updated_at", { type := .text, nullable := false }),
           ("assessed_at", { type := .text, nullable := false }),
           ("error", { type := .text, nullable := true })],
        primaryKey := ["sample_id"] },
    .createTable "eval_item"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("sample_id", { type := .text, nullable := false }),
           ("status", { type := .text, nullable := false }),
           ("source", { type := .text, nullable := false }),
           ("curation_job", { type := .text, nullable := true }),
           ("rationale", { type := .text, nullable := false }),
           ("potential", { type := .int, nullable := true }),
           ("facets", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("decided_at", { type := .text, nullable := true })],
        primaryKey := ["id"] },
    .createTable "eval_version"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("items", { type := .text, nullable := false }),
           ("note", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "version"] },
    .createTable "eval_curation"
      { columns := .ofList
          [("job_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("candidate_ids", { type := .text, nullable := false }),
           ("target", { type := .int, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("summary", { type := .text, nullable := true })],
        primaryKey := ["job_id"] },
    .createTable "eval_run"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("set_version", { type := .int, nullable := false }),
           ("rubric_sha", { type := .text, nullable := false }),
           ("sample_ids", { type := .text, nullable := false }),
           ("label", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createTable "eval_result"
      { columns := .ofList
          [("run_id", { type := .text, nullable := false }),
           ("sample_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("review_job", { type := .text, nullable := false }),
           ("judge_job", { type := .text, nullable := true }),
           ("judgement", { type := .text, nullable := true }),
           ("leak", { type := .text, nullable := true }),
           ("judged_at", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true })],
        primaryKey := ["run_id", "sample_id"] },
    .createTable "eval_charge"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("charged_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createTable "eval_label"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("sample_id", { type := .text, nullable := false }),
           ("comment_id", { type := .int, nullable := false }),
           ("category", { type := .text, nullable := false }),
           ("severity", { type := .text, nullable := false }),
           ("judge_job", { type := .text, nullable := false }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "version", "sample_id", "comment_id"] }]

/-- `0017_head_repo`: the repository of a job's head branch. The column is nullable: a job
    written before has none until it is queued again. -/
def migration0017 : Db.Migration.Migration where
  name := "0017_head_repo"
  steps := [.addColumn "review_job" "head_repo" { type := .text, nullable := true }]

/-- `0018_check_outcomes`: what `agent fetch-build` and `agent try-suggestion` reported of each
    run of them (`CheckOutcomeRow`). -/
def migration0018 : Db.Migration.Migration where
  name := "0018_check_outcomes"
  steps := [
    .createTable "check_outcome"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("sub_run", { type := .text, nullable := true }),
           ("kind", { type := .text, nullable := false }),
           ("exit_code", { type := .int, nullable := false }),
           ("duration_ms", { type := .int, nullable := false }),
           ("error_class", { type := .text, nullable := true }),
           ("lines", { type := .text, nullable := true }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["id"] },
    .createIndex "check_outcome" checkOutcomeJobIndex]

/-- `0019_discovery_rules`: a repository's discovery rules, its picker jobs, and on each job the
    rule that found it, why a picker chose it and whether it fans out. -/
def migration0019 : Db.Migration.Migration where
  name := "0019_discovery_rules"
  steps := [
    .addColumn "review_job" "rule_id" { type := .text, nullable := true },
    .addColumn "review_job" "pick_reason" { type := .text, nullable := true },
    .addColumn "review_job" "picker_job" { type := .text, nullable := true },
    .addColumn "review_job" "fanout_off" { type := .bool, nullable := true },
    .createTable "discovery_rule"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("label", { type := .text, nullable := false }),
           ("query", { type := .text, nullable := false }),
           ("max_lines", { type := .int, nullable := true }),
           ("max_files", { type := .int, nullable := true }),
           ("max_jobs_per_day", { type := .int, nullable := false }),
           ("enabled", { type := .bool, nullable := false }),
           ("fanout", { type := .bool, nullable := false }),
           ("pick_n", { type := .int, nullable := true }),
           ("criteria", { type := .text, nullable := false }),
           ("pick_every_hours", { type := .int, nullable := false }),
           ("version", { type := .int, nullable := false }),
           ("created_at", { type := .text, nullable := false }),
           ("updated_at", { type := .text, nullable := false }),
           ("ran_at", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true })],
        primaryKey := ["id"] },
    .createTable "picker_job"
      { columns := .ofList
          [("job_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("rule_id", { type := .text, nullable := false }),
           ("n", { type := .int, nullable := false }),
           ("criteria", { type := .text, nullable := false }),
           ("candidates", { type := .text, nullable := false }),
           ("context", { type := .text, nullable := false }),
           ("picks", { type := .text, nullable := true }),
           ("summary", { type := .text, nullable := true }),
           ("settled_at", { type := .text, nullable := true }),
           ("created_at", { type := .text, nullable := false })],
        primaryKey := ["job_id"] },
    .createIndex "review_job" jobRuleIndex,
    .createIndex "picker_job" pickerRuleIndex]

/-- `0020_suggestion_hashes`: what a check of a suggestion checked, and whether a fetch's CLI says
    it (`CheckOutcomeRow`). Both nullable: a report kept before, or sent by an older CLI, has
    neither. -/
def migration0020 : Db.Migration.Migration where
  name := "0020_suggestion_hashes"
  steps := [
    .addColumn "check_outcome" "suggestion_hash" { type := .text, nullable := true },
    .addColumn "check_outcome" "hashes_suggestions" { type := .bool, nullable := true }]

/-- `0021_check_scope`: the helper a check of a suggestion inserted above it
    (`try-suggestion --with`), and the head each report was kept at. -/
def migration0021 : Db.Migration.Migration where
  name := "0021_check_scope"
  steps := [.addColumn "check_outcome" "helper_hash" { type := .text, nullable := true },
            .addColumn "check_outcome" "head_sha" { type := .text, nullable := true }]

/-- `0022_review_stats`: every pull request review of the registered repositories, by anyone
    (`PrReviewRow`), and how far their sync has got (`StatsSyncRow`). -/
def migration0022 : Db.Migration.Migration where
  name := "0022_review_stats"
  steps := [
    .createTable "pr_review"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("review_id", { type := .int, nullable := false }),
           ("number", { type := .int, nullable := false }),
           ("reviewer", { type := .text, nullable := false }),
           ("state", { type := .text, nullable := false }),
           ("submitted_at", { type := .text, nullable := false }),
           ("pr_author", { type := .text, nullable := false }),
           ("excluded", { type := .text, nullable := true }),
           ("synced_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name", "review_id"] },
    .createIndex "pr_review" prReviewWindowIndex,
    .createTable "stats_sync"
      { columns := .ofList
          [("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("cursor", { type := .text, nullable := true }),
           ("walk_until", { type := .text, nullable := true }),
           ("walk_top", { type := .text, nullable := true }),
           ("walk_started_at", { type := .text, nullable := true }),
           ("backfilled", { type := .bool, nullable := false }),
           ("backfilled_through", { type := .text, nullable := true }),
           ("synced_through", { type := .text, nullable := true }),
           ("synced_at", { type := .text, nullable := true }),
           ("error", { type := .text, nullable := true }),
           ("refused", { type := .bool, nullable := false }),
           ("reset_at", { type := .text, nullable := true }),
           ("failures", { type := .int, nullable := false }),
           ("retry_at", { type := .text, nullable := true }),
           ("due", { type := .bool, nullable := false }),
           ("page_size", { type := .int, nullable := true }),
           ("page_size_left", { type := .int, nullable := false }),
           ("skipped", { type := .text, nullable := true }),
           ("updated_at", { type := .text, nullable := false })],
        primaryKey := ["owner", "name"] }]

/-- `0023_eval_labels`: what the comments of an eval item's sample are worth as ground truth, the
    split an item is of, and the split a run was of. -/
def migration0023 : Db.Migration.Migration where
  name := "0023_eval_labels"
  steps := [.addColumn "eval_item" "labels" { type := .text, nullable := true },
            .addColumn "eval_item" "split" { type := .text, nullable := true },
            .addColumn "eval_item" "version" { type := .int, nullable := true },
            .addColumn "eval_run" "split" { type := .text, nullable := true }]

/-- `0024_note_replies`: what agents and the operator say under a note for the agent, and whether an
    answer made a `run` note one for the next run again. -/
def migration0024 : Db.Migration.Migration where
  name := "0024_note_replies"
  steps := [
    .addColumn "agent_note" "reopened" { type := .bool, nullable := true },
    .createTable "note_reply"
      { columns := .ofList
          [("id", { type := .text, nullable := false }),
           ("note_id", { type := .text, nullable := false }),
           ("owner", { type := .text, nullable := false }),
           ("name", { type := .text, nullable := false }),
           ("pr_number", { type := .int, nullable := false }),
           ("author", { type := .text, nullable := false }),
           ("body", { type := .text, nullable := false }),
           ("job_id", { type := .text, nullable := false }),
           ("run_job", { type := .text, nullable := true }),
           ("part", { type := .text, nullable := true }),
           ("created_at", { type := .text, nullable := false }),
           ("seen_at", { type := .text, nullable := true })],
        primaryKey := ["id"] },
    .createIndex "note_reply" noteReplyPullIndex,
    .createIndex "note_reply" noteReplyUnreadIndex]

/-- `0025_inbox_found_sizes`: the size of a pull request the inbox keeps because discovery found
    it, by which its tab sorts. -/
def migration0025 : Db.Migration.Migration where
  name := "0025_inbox_found_sizes"
  steps := [
    .addColumn "inbox_pull" "additions" { type := .int, nullable := true },
    .addColumn "inbox_pull" "deletions" { type := .int, nullable := true },
    .addColumn "inbox_pull" "changed_files" { type := .int, nullable := true }]

/-- `0026_inbox_mergeable`: whether one of the operator's own pull requests merges without
    conflicts. -/
def migration0026 : Db.Migration.Migration where
  name := "0026_inbox_mergeable"
  steps := [.addColumn "inbox_pull" "mergeable" { type := .bool, nullable := true }]

/-- `0027_ready_target`: a repository's ready target, and a rule's priority in filling it. -/
def migration0027 : Db.Migration.Migration where
  name := "0027_ready_target"
  steps := [.addColumn "repo" "ready_target" { type := .int, nullable := true },
            .addColumn "discovery_rule" "priority" { type := .int, nullable := true }]

/-- `0028_job_verdicts`: when a person approved or rejected a job's review, which outlives the
    status: a push makes an approved job `stale`. The verdicts of the jobs approved, posted or
    rejected now are taken to be of their last write: a posted review was approved first. -/
def migration0028 : Db.Migration.Migration where
  name := "0028_job_verdicts"
  steps := [.addColumn "review_job" "approved_at" { type := .text, nullable := true },
            .addColumn "review_job" "rejected_at" { type := .text, nullable := true },
            .sql "UPDATE review_job SET approved_at = updated_at \
WHERE status IN ('approved', 'posted') AND approved_at IS NULL",
            .sql "UPDATE review_job SET rejected_at = updated_at \
WHERE status = 'rejected' AND rejected_at IS NULL"]

/-- `0029_agent_notes`: a note's author — an agent may write notes for the operator — with its run,
    its part of a fan-out, and whether the operator has seen it. -/
def migration0029 : Db.Migration.Migration where
  name := "0029_agent_notes"
  steps := [.addColumn "agent_note" "author" { type := .text, nullable := true },
            .addColumn "agent_note" "author_run" { type := .text, nullable := true },
            .addColumn "agent_note" "part" { type := .text, nullable := true },
            .addColumn "agent_note" "seen_at" { type := .text, nullable := true }]

/-- `0030_run_budgets`: whether a job's run reviews by subagents, the budget its runs were queued
    with, and what orchestra did with it. -/
def migration0030 : Db.Migration.Migration where
  name := "0030_run_budgets"
  steps := [.addColumn "review_job" "subagents" { type := .bool, nullable := true },
            .addColumn "review_job" "run_budget" { type := .int, nullable := true },
            .addColumn "review_job" "budget_note" { type := .text, nullable := true }]

/-- `0031_review_actions`: a repository's triage presets, and posting in place of approving. A
    review approved and not yet being posted is a draft again, its picked actions kept as the
    review's; one whose post is claimed, or posted by the platform on its own (`direct`), is left
    for the post to settle. `approved_at` is kept, so that the ready target counts it as done. -/
def migration0031 : Db.Migration.Migration where
  name := "0031_review_actions"
  steps := [.addColumn "repo" "presets" { type := .text, nullable := true },
            .addColumn "review_job" "post_actions_by_person" { type := .bool, nullable := true },
            .addColumn "review_job" "post_actions_seq" { type := .int, nullable := true },
            .sql "UPDATE review_job SET status = 'draft' WHERE status = 'approved' \
AND post_started_at IS NULL AND COALESCE(post_direct, 0) = 0",
            .sql "UPDATE review_job SET post_actions_by_person = 1 WHERE post_actions IS NOT NULL"]

/-- `0032_eval_models`: the model an eval run's reviews are queued with, and the model a job's runs
    were queued with. -/
def migration0032 : Db.Migration.Migration where
  name := "0032_eval_models"
  steps := [.addColumn "eval_run" "model" { type := .text, nullable := true },
            .addColumn "review_job" "model" { type := .text, nullable := true }]

/-- `0033_take_over`: when a person took the agent's review of a job over, making it an agent run
    of their draft. -/
def migration0033 : Db.Migration.Migration where
  name := "0033_take_over"
  steps := [.addColumn "review_job" "taken_over_at" { type := .text, nullable := true }]

/-- The migrations, in the order they are applied. Appended to, never edited. -/
def migrations : List Db.Migration.Migration :=
  [migration0001, migration0002, migration0003, migration0004, migration0005, migration0006,
   migration0007, migration0008, migration0009, migration0010, migration0011, migration0012,
   migration0013, migration0014, migration0015, migration0016, migration0017,
   migration0018, migration0019, migration0020, migration0021, migration0022,
   migration0023, migration0024, migration0025, migration0026, migration0027, migration0028,
   migration0029, migration0030, migration0031, migration0032, migration0033]

/-- Where the database is. Set once at start-up (`serve --db`), and by the tests. -/
initialize pathRef : IO.Ref System.FilePath ← IO.mkRef (System.FilePath.mk "diff-reviewer.db")

/-- The paths whose schema this process has already brought up to date. -/
private initialize migratedRef : IO.Ref (List System.FilePath) ← IO.mkRef []

/-- Serialises opening the database: the first use migrates it, and the HTTP server answers
    requests on several threads. -/
private initialize storeMutex : Std.BaseMutex ← Std.BaseMutex.new

def setPath (p : System.FilePath) : IO Unit := pathRef.set p

private def configure : Sqlite.M Unit := do
  let db ← read
  SQLite.exec db "PRAGMA busy_timeout = 5000; PRAGMA journal_mode = WAL"

/-- Run a database computation against the configured database, migrating it first if this
    process has not yet.

    Serialised: SQLite has one writer, and a connection per call under one lock is simpler than a
    pool for a platform whose traffic is one person and a handful of agents. Each connection uses
    WAL and waits for a lock rather than failing, so another process — a backup, a later worker —
    reading the file does not turn requests into `SQLITE_BUSY` errors. -/
def run {α : Type} (x : Sqlite.M α) : IO α := do
  storeMutex.lock
  try
    let p ← pathRef.get
    unless (← migratedRef.get).contains p do
      let now := (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val
      Sqlite.runDB p do
        configure
        let _ ← Db.Migration.migrate migrations now
      migratedRef.modify (p :: ·)
    Sqlite.runDB p do
      configure
      x
  finally
    storeMutex.unlock

/-- `run`, inside one transaction: for a read and the write that depends on it. The lock keeps the
    threads of this process apart, and the transaction keeps out a second process on the same file
    — a `serve` started twice by mistake, a repair by hand — which the lock knows nothing of.

    `BEGIN IMMEDIATE` rather than the default deferred `BEGIN`: it takes the write lock before the
    read, so two processes cannot both read a job and then both try to write it, which in SQLite
    ends with one of them failing `SQLITE_BUSY` without waiting. -/
def transact {α : Type} (x : Sqlite.M α) : IO α :=
  run do
    let db ← read
    SQLite.exec db "BEGIN IMMEDIATE"
    try
      let a ← x
      SQLite.exec db "COMMIT"
      return a
    catch e =>
      try SQLite.exec db "ROLLBACK" catch _ => pure ()
      throw e

end DiffReviewer.Store