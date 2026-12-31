/**
 * Typed client for the `diff-reviewer serve` JSON API (`docs/openapi.json`).
 *
 * Authentication is the session cookie the browser holds and sends on its own; nothing here
 * attaches a credential.
 */

import type { Session } from "./signIn";

export class UnauthorizedError extends Error {
  constructor() {
    super("unauthorized");
    this.name = "UnauthorizedError";
  }
}

export class ApiError extends Error {
  readonly status: number;
  /** The answer's JSON, for errors that carry more than a message (a failed post's job). */
  readonly body: unknown;
  constructor(status: number, message: string, body: unknown = null) {
    super(message);
    this.name = "ApiError";
    this.status = status;
    this.body = body;
  }
}

export type PostingMode = "staged" | "direct";

export type JobStatus =
  | "pending"
  | "queued"
  | "running"
  | "draft"
  | "approved"
  | "posted"
  | "rejected"
  | "stale"
  | "failed"
  | "merged";

export type Decision = "comment" | "approve" | "request_changes";

/** How much a comment matters, from least to most. */
export type Severity = "nit" | "minor" | "major" | "blocker";

export const severities: Severity[] = ["nit", "minor", "major", "blocker"];

export interface Repo {
  owner: string;
  name: string;
  mode: PostingMode;
  /** Whether the platform finds the repository's open pull requests itself. */
  autoReview: boolean;
  /** The GitHub logins, in lower case, whose past reviews calibration scores the agent against. */
  trustedReviewers: string[];
  /**
   * The percent of new calibration samples held out as `eval` (what runs measure by); the rest
   * are the `pool` examples and proposals learn from. Absent before API 0.6.0.
   */
  evalShare?: number;
  /**
   * The pull request type every review of the repository is of, fixed by the operator (null: the
   * agent picks). A type with `fanout` fans out only when fixed. Absent before API 0.7.0.
   */
  prType?: string | null;
  /** The most sub-runs one fan-out review may make (1 to 51, 8 by default). API 0.7.0. */
  maxFanout?: number;
  /** Whether a new head after a posted review is reviewed incrementally (default true; 0.8.0). */
  incremental?: boolean;
  /**
   * Whether the agent is asked to check its code suggestions with `agent try-suggestion`, in a
   * sandbox (default false). Absent before API 1.2.0.
   */
  checkSuggestions?: boolean;
  /**
   * What puts a pull request the operator reviewed back in the inbox's "waiting for me":
   * `mention`, `reRequest`, `newCommits`, `labelRemoved:<label>`. Absent before API 1.5.0.
   */
  reReviewTriggers?: string[];
  /**
   * The triage presets a review's post-review actions are taken from, in order (API 1.33.0):
   * while none was written, those the actions of before stand for, and mathlib4's own.
   */
  presets?: Preset[];
  /** Stored presets this build does not read: kept, never offered (API 1.33.0). */
  invalidPresets?: InvalidPostAction[];
  /** Whether the server was given the GitHub proxy's list of what it lets through. */
  postAllowlist?: boolean;
  /**
   * Where `notAllowed` is read from: that list, or without it the repository's post-review
   * actions of before, which the proxy was set up for (API 1.33.0).
   */
  allowedFrom?: "file" | "legacyActions";
  /** How many pull requests discovery keeps ready for the operator; null for none (1.29.0). */
  readyTarget?: number | null;
  /** Incremented by every write of the settings; sent back to have a stale write refused (409). */
  version: number;
  createdAt: string;
  /** Settings a newer build knows: sent back as they were read. */
  [field: string]: unknown;
}

/**
 * A write of a repository's settings. `mode` and `autoReview` fall back to their defaults when
 * left out; `trustedReviewers` is kept. `version` (0 for a repository not registered) makes a
 * stale write a 409; left out, it is not checked. The style notes are not a setting (API 1.0.0):
 * they live in the rubrics repository, and a write naming `styleNotes` or `fromProposal` is a 400.
 */
export interface RepoSettings {
  mode?: PostingMode;
  autoReview?: boolean;
  trustedReviewers?: string[];
  /** 0 to 100; kept when left out. Changes only the pull requests split after it. */
  evalShare?: number;
  /** A type of the current rubric to fix, or "" for none; kept when left out. */
  prType?: string;
  /** 1 to 51; kept when left out. */
  maxFanout?: number;
  /** Incremental re-review on or off; kept when left out. */
  incremental?: boolean;
  /** Checking suggestions on or off; kept when left out. */
  checkSuggestions?: boolean;
  /** The re-review triggers, once each (at most 10); kept when left out. */
  reReviewTriggers?: string[];
  /** The whole list of presets (at most 20, ids unique); kept when left out. */
  presets?: PresetInput[];
  version?: number;
  [field: string]: unknown;
}

/** A side of a diff, as GitHub names them: `RIGHT` the head's lines, `LEFT` the base's. */
export type Side = "RIGHT" | "LEFT";

/**
 * Fields this build does not know (a newer one's `category`, `severity`, …) are kept on every
 * round trip through the page, hence the index signatures: an edit changes what it edits and
 * passes the rest through.
 */
export interface InlineComment {
  /** The file's name after the change; a deleted file's, before it. */
  file: string;
  start_line: number;
  end_line: number;
  /**
   * Which version of the file the lines are of (API 1.25.0): `LEFT` the one before the change, for
   * a comment on removed lines; absent, or `RIGHT`, the head's.
   */
  side?: Side;
  body: string;
  suggestion?: string;
  /** Stable within the review; the server assigns one on write when absent. Keep it on edits. */
  id?: string;
  /** One of the rubric's categories for the job's pull request type, or free text without any. */
  category?: string;
  severity?: Severity;
  [field: string]: unknown;
}

export interface Review {
  decision: Decision;
  body: string;
  comments: InlineComment[];
  [field: string]: unknown;
}

/**
 * The rubric's parts keep the fields this client does not know (front matter a newer build
 * reads), as the server sends them.
 */
export interface Category {
  name: string;
  description: string;
  [field: string]: unknown;
}

export interface PrType {
  name: string;
  /** When the type applies: what the agent picks it by. */
  description: string;
  /** How to review a pull request of this type, in markdown, on top of the default rubric. */
  rubric: string;
  categories: Category[];
  /**
   * Whether its reviews run as one sub-run per category plus the default, merged into one draft;
   * only when the repository fixes this type. Absent is false (API 0.7.0).
   */
  fanout?: boolean;
  /** Whether an editor goes over the merge of its reviews that fan out (API 1.20.0). */
  edit?: boolean;
  /**
   * The concerns of the document it uses, in order, each with what the type adds to its rubric:
   * categories of the type with a rubric of their own. Absent is none (API 1.9.0).
   */
  concerns?: ConcernUse[];
  /** The references its rubric points to, by name. Absent is none (API 1.9.0). */
  references?: string[];
  [field: string]: unknown;
}

/** A concern a type uses, with what the type adds to its rubric (API 1.9.0). */
export interface ConcernUse {
  name: string;
  /** Markdown; empty for nothing. */
  note: string;
  [field: string]: unknown;
}

/**
 * A rubric of one concern, `concerns/<name>.md`, shared by the types that use it: a category with
 * a rubric body (API 1.9.0).
 */
export interface Concern {
  name: string;
  /** What belongs in it, in a line: its description as a category. */
  description: string;
  /** How to review for it, in markdown. */
  rubric: string;
  /** The references it points to, by name. Absent is none. */
  references?: string[];
  [field: string]: unknown;
}

/** A document the rubric points to by name, `references/<name>.md` (API 1.9.0). */
export interface Reference {
  name: string;
  description: string;
  text: string;
  [field: string]: unknown;
}

/**
 * What a run of one type (`prType`; null: of no type, the agent picking) is given of the rubric,
 * in bytes: the default rubric, the style notes, the types and its concerns (`rubricBytes`), and
 * the references it is given (API 1.9.0).
 */
export interface RunSize {
  prType: string | null;
  rubricBytes: number;
  concerns: number;
  references: number;
  referenceBytes: number;
  totalBytes: number;
}

/** Where a rubric commit does not parse: the file and line, when known, and why. */
export interface RubricError {
  file: string | null;
  line: number | null;
  message: string;
}

/** One file of the rubric at its commit, with where to read it and where to edit it on GitHub. */
export interface RubricFile {
  path: string;
  /** The file at the commit (`…/blob/<sha>/<path>`). */
  url: string;
  /** GitHub's editor of the file on the branch (`…/edit/<branch>/<path>`). */
  editUrl: string;
}

/**
 * A repository's rubric as the rubrics repository holds it at one commit (API 1.0.0): read only,
 * changed by commits and pull requests on GitHub. The answer of `GET …/rubrics` (the commit in
 * use) and of `GET …/rubrics/commits/{sha}`. Front-matter keys of `rubric.md` this build does not
 * know are spread into it.
 */
export interface RubricView {
  owner: string;
  name: string;
  /** The rubrics repository, `owner/name`; null when none is configured. */
  repository: string | null;
  branch: string;
  /** The repository's directory in it, `owner/name`. */
  directory: string;
  /** The commit the rubric is read at; null when there is none to read (see `error`). */
  sha: string | null;
  /** `GET …/rubrics` only: the head of the branch last seen. Null at a commit asked for. */
  headSha: string | null;
  /** When the head was last read. */
  checkedAt: string | null;
  /**
   * Of `GET …/rubrics`: why the head is not the commit in use (it does not parse), or why there
   * is no rubric at all (an empty repository, a missing branch, none configured). Of a commit:
   * why it does not parse.
   */
  error: RubricError | null;
  /** Whether the directory exists at `sha`; false: no rubric there. */
  exists: boolean;
  defaultRubric: string;
  prTypes: PrType[];
  /** Whether every review fans out, over the fixed type's categories. */
  fanout: boolean;
  /** Whether an editor goes over the merge of every review that fans out (API 1.20.0). */
  edit?: boolean;
  /** The concerns the types may use (API 1.9.0; absent from an older server). */
  concerns?: Concern[];
  /** The references (API 1.9.0). */
  references?: Reference[];
  /** The references the default rubric points to (API 1.9.0). */
  defaultReferences?: string[];
  /** What a run of each type, and of none, is given (API 1.9.0). */
  runSizes?: RunSize[];
  /** How the repository's reviews are written, in markdown (`style.md`); empty for none. */
  styleNotes: string;
  files: RubricFile[];
  /** The directory on the branch, on GitHub; null when there is none. */
  treeUrl: string | null;
  /** The integer version of the old platform this commit was exported from, if any. */
  legacyVersion: number | null;
  /** The calibration samples the rubric was derived from. */
  derivedFrom: string[];
  /** The pull requests (`owner/name#pr`) it was derived from. */
  derivedFromPulls: string[];
  [field: string]: unknown;
}

/** One commit of the rubrics repository touching a repository's directory. */
export interface RubricCommit {
  sha: string;
  message: string;
  author: string;
  authorLogin: string | null;
  date: string;
  /** The commit on GitHub. */
  url: string;
  legacyVersion: number | null;
}

/** What changed of a repository's rubric between two commits. */
export interface RubricCompare {
  base: string;
  head: string;
  /** The comparison on GitHub. */
  url: string;
  /** Null with `diffError` when either commit does not parse. */
  diff: RubricProposalDiff | null;
  diffError: string | null;
}

/** One write of a job's review. */
export interface Revision {
  jobId: string;
  /** The job's version the write made. */
  version: number;
  /** `agent`, `person` or `github` (what GitHub holds once posted). */
  author: "agent" | "person" | "github" | string;
  /** The review as stored, not reinterpreted. */
  review: unknown;
  reviewError: string | null;
  createdAt: string;
}

/**
 * A suggestion with fewer lines than the range it replaces, which deletes the lines it leaves
 * out: meant (a tactic proof made a term proof), or a line forgotten. For the person approving the
 * draft; the agent is not told (API 1.2.0).
 */
export interface SuggestionWarning {
  /** The comment's position in the review, from 1. */
  comment: number;
  id: string | null;
  file: string;
  startLine: number;
  endLine: number;
  /** How many lines the suggestion has. */
  lines: number;
  /** "replaces lines 56–59 with 2 lines". */
  message: string;
}

/** A label on a pull request, as the platform keeps it (API 1.3.0). */
export interface PullLabel {
  name: string;
  /** Six hexadecimal digits without `#`, or null when GitHub gave anything else. */
  color: string | null;
  description: string | null;
}

export interface Job {
  /** What happened on its pull request since its agent's draft; `GET` alone says (API 1.27.0). */
  sinceDraft?: SinceDraft[];
  id: string;
  owner: string;
  name: string;
  prNumber: number;
  headSha: string | null;
  /** A `JobStatus`, or one a newer build wrote, which this one shows and does not change. */
  status: JobStatus | string;
  queueEntry: string | null;
  review: Review | null;
  /** Why the stored review could not be read, when it could not. */
  reviewError: string | null;
  /**
   * The review's short suggestions, computed from it as stored whenever the job is read. Absent
   * from a server older than API 1.2.0.
   */
  suggestionWarnings?: SuggestionWarning[];
  /** Sent back with every write, so that a stale page gets a 409 instead of overwriting. */
  version: number;
  createdAt: string;
  updatedAt: string;
  /** The pull request's base commit, title and description, from GitHub, once known. */
  baseSha: string | null;
  title: string | null;
  prBody: string | null;
  /** What the platform's last step on the job failed with, until one succeeds. */
  error: string | null;
  /** The kind of pull request the agent said it reviewed. */
  prType: string | null;
  /** How many times the job has been queued on orchestra. */
  attempts: number;
  /** When posting last began, while its outcome is not known. */
  postStartedAt: string | null;
  /** The posted review on GitHub. */
  postedUrl: string | null;
  /** How the review was posted, when that differs from its decision. */
  postNote: string | null;
  /** The review as GitHub holds it, once posted. */
  postedReview: { id: number; url: string; body: string } | null;
  /**
   * The rubrics repository's commit the review was checked against (API 1.0.0); null for a job
   * from before, or one reviewed with no rubric.
   */
  rubricSha: string | null;
  /**
   * Legacy: the rubric version of the old platform the review was checked against: 0 for none,
   * null when not recorded. Shown when `rubricSha` is null.
   */
  rubricVersion: number | null;
  /** How many times the platform has posted the review on its own (`direct`), at most 3. */
  directPosts: number;
  /** Whether the last post was the platform's own, which it may post again. */
  postDirect: boolean;
  /**
   * `review`, or `calibration`: a review of a past commit, scored against a trusted reviewer's
   * review and never approved, edited or posted. A kind a newer build wrote is never posted.
   * Absent from a server older than API 0.5.0, whose jobs are all reviews.
   */
  kind?: JobKind | string;
  /** The calibration sample and run of a `calibration` job. */
  sampleId?: string | null;
  runId?: string | null;
  /** On `GET /jobs/{id}`: whether the run is an eval run (a review of one, or a judge). */
  evalRun?: boolean;
  /** On `GET /jobs/{id}`: whether it is an eval job of a sample held out (API 1.21.0). */
  heldOut?: boolean;
  /** Legacy: the style notes version the agent was given, before the rubrics repository. */
  notesVersion?: number | null;
  /**
   * The pull request's labels on GitHub, as the platform last read them; null until it has, and
   * absent from a server older than API 1.3.0. Anyone with triage rights wrote them: shown as
   * text, never as markup.
   */
  labels?: PullLabel[] | null;
  /**
   * The sub-runs of a fan-out review, default first; empty when not fanned out. Only in the
   * answers of `GET /api/v1/jobs` and `GET /api/v1/jobs/{id}` (API 0.7.0).
   */
  subRuns?: SubRun[];
  /**
   * What the editor of the fan-out left out of the review (API 1.20.0); null with no editor, with
   * nothing to edit, and until it is done; without an editor, what the platform cut alone. On `GET /jobs/{id}`; a list has `editedCounts`.
   */
  edited?: Edited | null;
  editedCounts?: EditedCounts | null;
  /** An incremental re-review: the job whose posted review it follows up (API 0.8.0). */
  previousJob?: string | null;
  /** The head that review was of, from which the diff it reviews starts. */
  incrementalSince?: string | null;
  /** The commits since, at most 100. */
  incrementalCommits?: { sha: string; message: string }[] | null;
  /** Why a review that would have been incremental is a full one (a force-push, …). */
  fullReviewReason?: string | null;
  /** What the agent said of the operator's earlier comments it was shown (API 1.5.0). */
  previousComments?: CommentAssessment[] | null;
  /**
   * For an agent run a person started on a review job, that job: the run's review goes into its
   * draft, and the run is never edited, approved or posted (API 1.7.0).
   */
  runFor?: string | null;
  /** `person` for a review a person started without the agent: never made stale by a push. */
  startedBy?: string | null;
  /** Replies of agents to the operator's notes, news on this job, not shown yet (API 1.24.0). */
  /** Agents' replies to notes, and their notes (API 1.31.0), the operator has not been shown. */
  unreadReplies?: number;
  /** The agent runs a person started on the job, newest first, at most 20 (API 1.7.0). */
  agentRuns?: AgentRun[];
  /** The post-review actions its approval picked, in the order they run (API 1.8.0). */
  postActions?: PostActionRun[];
  /** Picked actions this build does not read: kept, never run (API 1.8.0). */
  invalidPostActions?: InvalidPostAction[];
  /** On `GET /jobs/{id}`: what its agent reported of its build and checks (API 1.12.0). */
  checks?: SuggestionChecks | null;
  /**
   * The discovery rule that found it (API 1.15.0): a rule's id, `autoReview` for the repository's
   * unfiltered discovery, null for a job asked for by hand.
   */
  ruleId?: string | null;
  /** Why a picker chose its pull request, and the picker job, when one did (API 1.15.0). */
  pickReason?: string | null;
  pickerJob?: string | null;
  /** Whether it is run as one run whatever its rubric says of fan-out, as its rule asks. */
  fanoutOff?: boolean;
  /** Whether its run reviews by subagents, as it was queued (API 1.32.0). */
  subagents?: boolean;
  /**
   * The budget in USD its runs were queued with on orchestra, each sub-run's in a fan-out; null
   * before it was queued, or when orchestra refused it and the run has the client's default
   * (API 1.32.0).
   */
  runBudget?: number | null;
  /** What orchestra did with the budget asked for, when not that (API 1.32.0). */
  budgetNote?: string | null;
  /** The model its runs were queued with: a review of an eval run naming one (API 1.34.0). */
  model?: string | null;
  /**
   * For an agent run that was the platform's review of its head until a person took it over, when
   * they did (API 1.35.0).
   */
  takenOverAt?: string | null;
  /** On `GET /jobs/{id}` of a `picker` job: its candidates and picks (API 1.15.0). */
  picker?: PickerJob;
}

/** The `ruleId` of the jobs the repository's unfiltered discovery (`autoReview`) made. */
export const AUTO_REVIEW = "autoReview";

/**
 * A discovery rule of a repository (API 1.15.0): a GitHub search of its open pull requests, which
 * the platform scopes to it, with a size limit, a daily cap of its own and, optionally, a picker.
 */
export interface DiscoveryRule {
  id: string;
  /** `owner/name`. */
  repository: string;
  name: string;
  /** The operator's part of the search, in GitHub's syntax. */
  query: string;
  /** The whole query searched: the platform's scope and the rule's. */
  search: string;
  maxLines: number | null;
  maxFiles: number | null;
  /** Null: no daily limit of its own, only for a rule with a priority (API 1.30.0). */
  maxJobsPerDay: number | null;
  enabled: boolean;
  fanout: boolean;
  /** With a picker, the most it picks a run; null, no picker. */
  pickN: number | null;
  criteria: string;
  pickEveryHours: number;
  /** Its place in the ready target, a lower number first; null, outside it (API 1.29.0). */
  priority?: number | null;
  version: number;
  createdAt: string;
  updatedAt: string;
  ranAt: string | null;
  error: string | null;
  jobsToday: number | null;
}

/** A write of a rule: what it sets; on a change, the rest is kept. */
export interface RuleWrite {
  name?: string;
  query?: string;
  maxLines?: number | null;
  maxFiles?: number | null;
  /** 1 to 1000; null, no daily limit, only with a priority (API 1.30.0). */
  maxJobsPerDay?: number | null;
  enabled?: boolean;
  fanout?: boolean;
  pickN?: number | null;
  criteria?: string;
  pickEveryHours?: number;
  /** 1 to 1000, or null for none (API 1.29.0). */
  priority?: number | null;
  version?: number;
}

/**
 * Where a repository's ready target stands (API 1.29.0): the pull requests ready for the
 * operator, those on their way, and the places free.
 */
export interface ReadyPool {
  target: number;
  ready: number;
  underWay: number;
  gap: number;
}

/** A repository's ready target, where it stands, and its settings' version. */
export interface ReadyTarget {
  readyTarget: number | null;
  pool: ReadyPool | null;
  version: number;
}

/** What a rule matches now, and what a run would make of it. */
export interface RulePreview {
  rule: DiscoveryRule;
  search: string;
  matched: number;
  fit: number;
  /** The operator's own among the matches, never reviewed by discovery (API 1.28.0). */
  mine?: number;
  new: number;
  wouldMake: number;
  wouldPick: number;
  /** Of a rule of the ready target, where it stands; `wouldMake` is within its gap (1.29.0). */
  target?: ReadyPool | null;
  /** Why the rule would make nothing of its new matches: the target reached. */
  targetNote?: string | null;
  ruleJobsToday: number;
  repoJobsToday: number;
  items: {
    number: number;
    title: string;
    author: string;
    labels: PullLabel[];
    additions: number | null;
    deletions: number | null;
    changedFiles: number | null;
    createdAt: string;
    updatedAt: string;
    headSha: string | null;
    /** Open and not a draft, as GraphQL read it just now. */
    ready?: boolean;
    /** Within the size limit. */
    fits: boolean;
    /** Why a run leaves it out whatever it matches: the operator's own (API 1.28.0). */
    leftOut?: string | null;
    reviewJob: string | null;
  }[];
}

/** What running a rule now came to. */
export interface RuleRun {
  ruleId: string;
  /** The picker job made, for a rule with a picker. */
  pickerJob: string | null;
  matched?: number;
  fit?: number;
  made: Job[];
  note?: string | null;
}

/** A pull request a picker was given. */
export interface PickerCandidate {
  number: number;
  title: string;
  author: string;
  labels: string[];
  additions: number | null;
  deletions: number | null;
  changedFiles: number | null;
  createdAt: string;
  updatedAt: string;
  draft: boolean;
  headSha: string | null;
  description: string;
  inbox: string | null;
  involvement: string[];
}

/** One pick of a picker's, and what became of it once the platform made it a review job. */
export interface PickerPick {
  number: number;
  reason: string;
  outcome:
    | "made"
    | "exists"
    | "capped"
    | "closed"
    | "draft"
    | "own"
    | "ruleOff"
    | "failed"
    | null;
  jobId: string | null;
  note: string | null;
}

/** A picker job: its rule, what it was given and what it picked (API 1.15.0). */
export interface PickerJob {
  jobId: string;
  owner: string;
  name: string;
  status: JobStatus | string;
  error: string | null;
  createdAt: string;
  updatedAt: string;
  ruleId: string | null;
  ruleName: string | null;
  n: number | null;
  criteria: string | null;
  candidates: PickerCandidate[];
  reviewing: { number: number; title: string | null; status: string; jobId: string }[] | null;
  picks: PickerPick[];
  summary: string | null;
  settledAt: string | null;
}

/**
 * A triage preset of a repository (API 1.33.0): a comment of a fixed text, labels to add and to
 * remove, and whether to close the pull request. A review's actions are taken from them.
 */
export interface PresetInput {
  /** Unique in the list, `[a-z0-9-]{1,40}`. */
  id: string;
  name: string;
  /** The comment it posts; "" for none. Printable ASCII and line breaks. */
  message: string;
  addLabels: string[];
  removeLabels: string[];
  close: boolean;
}

export interface Preset extends PresetInput {
  /** What the GitHub proxy would refuse of it; empty when it allows all, or nobody can tell. */
  notAllowed?: string[];
}

/**
 * One thing a review does on its pull request once it is posted, one of a preset's (API 1.33.0;
 * picked at approval before). A comment is posted with the job's hidden marker after its text.
 */
export interface PostAction {
  /** The preset's id. */
  id: string;
  name: string;
  kind: "addLabel" | "removeLabel" | "comment" | "close";
  /** A label's name, for a label's kinds. */
  label?: string | null;
  /** A comment's whole text. */
  body?: string | null;
  /** A legacy action's decision that preselected it; none now. */
  trigger?: Decision | null;
  /** The preset it was taken from. */
  preset?: string | null;
}

/** An entry of `PUT /api/v1/jobs/{id}/actions`: a preset whole, or one action of one. */
export type ActionWanted = { preset: string } | PostAction;

/**
 * A stored post-review action the server does not read, written by another build or under rules
 * since tightened: kept as it is, shown, and never offered, picked or run (API 1.8.0).
 */
export interface InvalidPostAction {
  /** Its place in the stored list. */
  index: number;
  raw: unknown;
  why: string;
}

/** A post-review action of the review, and what became of it once it was posted. */
export interface PostActionRun extends PostAction {
  state: "pending" | "done" | "failed" | string;
  /** GitHub's answer, or the proxy's. */
  error: string | null;
  /** Sent, its outcome not known: looked for on GitHub before it is sent again. */
  startedAt: string | null;
  doneAt: string | null;
  /** A comment's, on GitHub. */
  url: string | null;
}

/** An agent run of a job, as the job lists it (API 1.7.0). */
/**
 * A fetch of the pull request's build by `agent fetch-build`, as its agent reported it (API
 * 1.12.0). `lines` are the pull request's to write: shown as text, never as markup.
 */
export interface BuildOutcome {
  /** The fan-out sub-run whose agent fetched it, by key; null for the job's own. */
  subRun: string | null;
  /** 0 when the build is there, 1 when the fetch failed, 2 when it could not be run. */
  exitCode: number;
  durationMs: number;
  /** `ok`, `setup`, `no-sandbox`, `toolchain`, `dns`, `network`, `timeout`, `cache-get-failed`,
   * `no-oleans`, `no-build`, or one a newer agent sent. */
  errorClass: string | null;
  /** The last lines of its output, and what the probe before it found of the network. */
  lines: string[];
  at: string;
}

/**
 * What a review's agent reported of its build and of its suggestion checks (API 1.12.0): why a
 * suggestion is "Untested.". Null where there is nothing to say: no agent ran the job, or its
 * repository does not check suggestions and nothing was reported.
 */
export interface SuggestionChecks {
  /** The last fetch of the job, and of each sub-run that fetched; empty when none was reported. */
  builds: BuildOutcome[];
  /** Runs of `agent try-suggestion` that compiled, failed, or could not check (exit 2). */
  compiled: number;
  failed: number;
  couldNotCheck: number;
  /** Whether an agent ran the job itself; false for a person's draft (API 1.18.0). */
  agentRan?: boolean;
  /**
   * On the job itself: what became of each suggestion an agent drafted in its review, in the
   * review's order (API 1.18.0). Never posted.
   */
  suggestions?: SuggestionVerdict[];
  /** On the job itself: how many of `suggestions` have each status (API 1.18.0). */
  statuses?: Partial<Record<SuggestionStatus, number>>;
}

/** What became of a suggestion's check (API 1.18.0). */
export type SuggestionStatus =
  | "compiled"
  | "failed"
  | "couldNotCheck"
  | "notChecked"
  | "noBuild"
  | "edited"
  | "unknown";

/** One comment's suggestion and what became of it, from the reports of the run that drafted it. */
export interface SuggestionVerdict {
  /** The comment's position in the review, from 1. */
  comment: number;
  id: string | null;
  file: string;
  startLine: number;
  endLine: number;
  status: SuggestionStatus | string;
  /** The check's exit code, or the failed fetch's. */
  exitCode: number | null;
  /** When the check was reported. */
  at: string | null;
  /** Checked with the lemma the comment writes out (`try-suggestion --with`). */
  withHelper: boolean;
}

export interface AgentRun {
  id: string;
  /** `pending`, `queued`, `running`, `draft` until merged, `merged`; or `failed`, `stale`. */
  status: JobStatus | string;
  headSha: string | null;
  error: string | null;
  attempts: number;
  queueEntry: string | null;
  createdAt: string;
  updatedAt: string;
  /** What its agent reported of its build and checks (API 1.12.0). */
  checks?: SuggestionChecks | null;
  /** On `GET /jobs/{id}`, of a merged run: what its editor left out (API 1.20.0). */
  edited?: Edited | null;
  /** When a person took it over, the platform's review of the head until then (API 1.35.0). */
  takenOverAt?: string | null;
}

/**
 * The agent's summary and decision a run's merge offered beside the person's: never the draft's
 * until the person uses them, and approval is refused while the offer stands.
 */
export interface AgentSummary {
  /**
   * Whether the offer reads as one. One that does not is still an offer, as the server counts
   * it: the draft is not approved while it stands, and the person can only set it aside.
   */
  readable: boolean;
  run: string;
  decision: Decision;
  body: string;
  added: number;
  repeats: number;
  dropped: number;
}

export type NoteScope = "run" | "all";

export type NoteSide = "RIGHT" | "LEFT";

/** Lines of the diff a note is about, within one hunk on their side. */
export interface NoteAnchorInput {
  file: string;
  side: NoteSide;
  startLine: number;
  endLine: number;
}

export interface NoteAnchor extends NoteAnchorInput {
  /** The lines' text when the note was written. */
  code: string;
  /** Whether they changed since, at the job's head; null when not known. Never re-anchored. */
  outdated: boolean | null;
}

/** A note for the agent: guidance on where to look, never posted (API 1.7.0). */
export interface AgentNote {
  id: string;
  owner: string;
  name: string;
  prNumber: number;
  /** The job it was written on, and that job's head then. */
  jobId: string;
  headSha: string | null;
  /** A `NoteScope`, or one a newer build wrote. */
  scope: NoteScope | string;
  body: string;
  anchor: NoteAnchor | null;
  /** For a `run` note, the run it was given to. */
  runJob: string | null;
  createdAt: string;
  deletedAt: string | null;
  /** Of a `run` note given to a run: answered since, and for the next run again (API 1.24.0). */
  reopened?: boolean;
  /** What was said under it, oldest first (API 1.24.0). Never posted. */
  replies?: NoteReply[];
  /**
   * Who wrote it (API 1.31.0): the operator, or an agent with its review, for the operator. An
   * agent's names its run and, in a fan-out, its part; its body is untrusted, shown as text.
   */
  author?: "agent" | "operator" | string;
  authorRun?: string | null;
  part?: string | null;
  /** An agent's the operator has not been shown (API 1.31.0). */
  unread?: boolean;
}

/** An agent's reply to a note, or the operator's answer in its thread (API 1.24.0). */
export interface NoteReply {
  id: string;
  author: "agent" | "operator" | string;
  /** An agent's is untrusted, as its comments are: shown as text. */
  body: string;
  /** An agent's run, and in a fan-out the part it reviewed: a category, or `general`. */
  runJob: string | null;
  part: string | null;
  createdAt: string;
  /** An agent's the operator has not been shown. */
  unread: boolean;
}

export interface NoteInput {
  scope: NoteScope;
  body: string;
  anchor: NoteAnchorInput | null;
}

/** What the agent said of one of the operator's earlier inline comments (API 1.5.0). */
export interface CommentAssessment {
  /** GitHub's id of the comment that starts the thread. */
  id: number;
  addressed: boolean | "partial";
  note: string;
}

/** Whose move a pull request in the inbox is, for the operator (API 1.5.0). */
export type InboxState =
  | "waitingForMe"
  | "requested"
  | "assigned"
  | "mentioned"
  | "waitingOnAuthor"
  | "approved"
  | "merged"
  | "closed"
  | "found"
  | "mine"
  | "none";

/** Why a pull request is in the state it is: what fired, who did it, and when. */
export interface InboxReason {
  kind: string;
  at: string | null;
  actor: string;
  text: string;
  url: string | null;
}

/** How many of the threads the operator started are in each status. */
export interface ThreadCounts {
  open: number;
  replied: number;
  outdated: number;
  resolved: number;
}

/** A pull request in the inbox. */
export interface InboxItem {
  owner: string;
  name: string;
  number: number;
  title: string;
  author: string;
  prState: "open" | "merged" | "closed" | string;
  draft: boolean;
  url: string;
  headSha: string | null;
  labels: PullLabel[];
  /** The head's checks rolled up: `SUCCESS`, `FAILURE`, `PENDING`, `ERROR`, `EXPECTED`. */
  ci: string | null;
  openedAt: string | null;
  updatedAt: string | null;
  closedAt: string | null;
  state: InboxState | string;
  since: string | null;
  reasons: InboxReason[];
  requested: { login?: string; team?: string } | null;
  assigned: boolean;
  /** The operator's last review. */
  lastReview: LastReview | null;
  threads: ThreadCounts;
  involvement: string[];
  latestJob: InboxJob | null;
  /**
   * For a pull request discovery found for the operator, who is in nothing else of it (`found`):
   * the review job, its rule, and a picker's reason (API 1.27.0).
   */
  found?: InboxFound | null;
  /** Of one discovery found, its size as last read (API 1.27.0). */
  size?: { additions: number; deletions: number; changedFiles: number } | null;
  /** The agent's review of the head, or of an older commit (API 1.26.0); null without one. */
  agentReview?: AgentReview | null;
  /**
   * Of the operator's own (`mine`), where it goes in its tab: the first of changes requested, CI
   * failing, a merge conflict and new comments it has (0 to 3), else 4; and whether that is the
   * operator's move (API 1.28.0). Its reasons say what it waits on.
   */
  own?: { rank: number; needsMe: boolean } | null;
  /** What agents wrote on its reviews the operator has not been shown: notes and replies (API 1.31.0). */
  unreadNotes?: number;
  syncedAt: string | null;
  dirty: boolean;
  error: string | null;
}

/** What happened on a pull request since an agent drafted its review (API 1.27.0). */
export interface SinceDraft {
  /** `labeled`, `unlabeled`, `review`, `comment`, `merged`, `closed`, `reopened`, … */
  kind: string;
  actor: string;
  at: string;
  label: string | null;
  /** A review's: `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED`. */
  state: string | null;
  url: string | null;
}

/** How discovery found a pull request for the operator (API 1.27.0). */
export interface InboxFound {
  jobId: string;
  ruleId: string | null;
  /** The rule's name, `autoReview` for the repository's own discovery; null for one deleted. */
  rule: string | null;
  /** Why a picker chose it. */
  pickReason: string | null;
  /** Why it no longer matches its rule: a label the rule leaves out, or a size past its limit. */
  noLongerMatches?: string | null;
  at: string;
}

/** What a pull request's row says of the agent's review (API 1.26.0). */
export interface AgentReview {
  /** Of the head and finished, of the head and under way, or of an older commit only. */
  state: "current" | "inProgress" | "older" | string;
  jobId: string;
  /** For an agent run, the job it ran for. */
  runFor: string | null;
  status: JobStatus | string;
  headSha: string | null;
  /**
   * Whether it is a plain approval of the whole latest version, with nothing in doubt: the server's
   * word, never to be worked out here.
   */
  approves: boolean;
  /** Of an incremental re-review, the commit it reviews the changes since: no more than those. */
  incrementalSince: string | null;
  /** As the agent submitted it, of a `current` one only. */
  decision: Decision | null;
  comments: number | null;
  severities: Partial<Record<Severity, number>> | null;
  /**
   * The review it went into: its status, and what it says now or was posted as, null while nobody
   * has decided.
   */
  outcome: { decision: Decision | null; status: JobStatus | string } | null;
  /** Of the reviews an incremental one follows up, the strictest as a person approved it. */
  before: { jobId: string; decision: Decision | null } | null;
  /** What other finished agent reviews of the head decided, where that differs: this is strictest. */
  others: (Decision | null)[];
  /** The review that finished last was rejected; this is an earlier one. */
  newestRejected: boolean;
  /** A sub-run of its fan-out failed: a part of the change was not reviewed. */
  partial: boolean;
  /** Another agent review of this version is under way: somebody asked for one, unsure. */
  anotherUnderWay?: boolean;
  /** What happened on the pull request since the agent's review began (API 1.27.0). */
  sinceDraft?: SinceDraft[];
  /** The pull request may have a newer version than the one reviewed. */
  mayBeOutdated: boolean;
}

export interface LastReview {
  at: string;
  state: string | null;
  commit: string | null;
  url: string | null;
}

/** A review job of a pull request, as the inbox names it. */
export interface InboxJob {
  id: string;
  status: JobStatus | string;
  kind: string;
  headSha: string | null;
  createdAt: string;
  updatedAt: string;
  postedUrl: string | null;
  /** `person` for a review a person started (API 1.7.0). */
  startedBy?: string | null;
  /** For an agent run, the job it ran for (API 1.7.0). */
  runFor?: string | null;
  /** The discovery rule that found it (API 1.15.0). */
  ruleId?: string | null;
}

/** How far the inbox's sync has got with one repository. */
export interface InboxRepo {
  owner: string;
  name: string;
  searchedAt: string | null;
  teams: string[];
  teamsAt: string | null;
  error: string | null;
  resetAt: string | null;
  reReviewTriggers: string[];
  /** Where its ready target stands; null without one (API 1.29.0). */
  pool?: ReadyPool | null;
}

/** A reviewer's place in a window (API 1.19.0): ties share a rank, and the next is skipped. */
export interface StatsEntry {
  rank: number;
  login: string;
  reviews: number;
  pulls: number;
  /** Of everybody's reviews, 0 to 1; null when there were none. */
  reviewShare: number | null;
  /** Of the pull requests anyone reviewed, 0 to 1: these do not add up to 1. */
  pullShare: number | null;
}

/** The reviewers ranked: the first ten, and the operator wherever they are. */
export interface StatsBoard {
  top: StatsEntry[];
  me: StatsEntry | null;
}

export type StatsWindowId = "today" | "7d" | "30d" | "365d";

/** One window: whole days in UTC, today the last of them. */
export interface StatsWindow {
  id: StatsWindowId;
  days: number;
  since: string;
  mine: { reviews: number; pulls: number };
  total: { reviews: number; pulls: number; reviewers: number };
  byReviews: StatsBoard;
  byPulls: StatsBoard;
}

/** A day's counts: the operator's, and everybody's. */
export interface StatsDay {
  date: string;
  reviews: number;
  pulls: number;
  allReviews: number;
  allPulls: number;
}

/** How far the sync of a repository's reviews has got. */
export interface StatsSync {
  syncedAt: string | null;
  syncedThrough: string | null;
  backfilled: boolean;
  backfilledThrough: string | null;
  walking: boolean;
  walkStartedAt: string | null;
  walkUntil: string | null;
  error: string | null;
  /** A refusal, GitHub's or the proxy's, rather than no answer. */
  refused: boolean;
  resetAt: string | null;
  retryAt: string | null;
  reviewsKept: number;
  /** Pull requests GitHub would not answer for, stepped past without their reviews. */
  skipped?: { number: number; updatedAt: string }[];
}

export interface StatsRepo {
  owner: string;
  name: string;
  windows: StatsWindow[];
  /** The days of the last 365 with a review counted, oldest first. */
  daily: StatsDay[];
  sync: StatsSync;
}

/** `GET /api/v1/stats` (API 1.19.0). */
export interface ReviewStats {
  login: string | null;
  now: string;
  timeZone: string;
  /** Today's date in UTC, `YYYY-MM-DD`. */
  today: string;
  /** Whether the workers keep the statistics: a GitHub token, and pages to read a pass. */
  syncOn?: boolean;
  repos: StatsRepo[];
  note?: string;
}

export interface Inbox {
  /** The operator, or null when `DIFF_REVIEWER_GITHUB_LOGIN` is not set (and `note` says so). */
  login: string | null;
  items: InboxItem[];
  repos: InboxRepo[];
  note?: string;
}

/** One event of a pull request's timeline. */
export interface TimelineEvent {
  kind: string;
  at: string;
  actor: string;
  id: number | null;
  state: string | null;
  commit: string | null;
  label: string | null;
  /** Whose review was requested or removed, or who was assigned. */
  subject: string | null;
  team: boolean;
  body: string | null;
  url: string | null;
  /** Where a mention was: `description`, `comment`, `review`. */
  place: string | null;
  /** The job a review or comment the platform posted was. */
  jobId: string | null;
  /** A review of the operator's. */
  mine: boolean;
  /**
   * A review that is only replies in threads: no body, no decision, no thread of its own. The
   * inbox does not count it as a review. Absent from a server before it.
   */
  reply?: boolean;
  /** A review with comments in the threads read (API 1.28.0). */
  threaded?: boolean;
}

export interface ThreadComment {
  id: number;
  author: string;
  body: string;
  at: string;
  url: string;
  /** GitHub's id of the review it was posted with. */
  reviewId: number | null;
}

export type ThreadStatus = "open" | "replied" | "outdated" | "resolved";

export interface ReviewThread {
  id: string;
  path: string;
  line: number | null;
  originalLine: number | null;
  resolved: boolean;
  outdated: boolean;
  resolvedBy: string | null;
  comments: ThreadComment[];
  truncated: boolean;
  /** Started by the operator: only then are `status` and `assessment` set. */
  mine: boolean;
  status: ThreadStatus | null;
  repliedBy: string | null;
  assessment: (CommentAssessment & { jobId: string }) | null;
}

/** A pull request as its page shows it. */
export interface InboxPull extends Omit<InboxItem, "threads"> {
  events: TimelineEvent[];
  threads: ReviewThread[];
  jobs: InboxJob[];
  truncated: boolean;
  login: string | null;
  reReviewTriggers: string[];
}

/** What changed since the operator's last review. */
/** What became of a file the interdiff compared, when it is not simply shown. */
export interface ChangedFileNote {
  path: string;
  /**
   * `baseToo`: shown, carried onto the base branch, which changed it too; `conflict`: the base
   * changed it next to the author's change, so it is not shown; `mode`: its mode changed;
   * `binary`; `unread`.
   */
  kind: string;
  detail: string;
}

export interface PullChanges {
  since: string;
  head: string;
  /** GitHub's comparison: `identical`, `ahead`, or `diverged` after a force-push. */
  status: string;
  /** The commits since the review, but those that came from the base branch. */
  commits: { sha: string; message: string }[];
  /** `merged`: the base branch was merged in since; `rebased`: rebased onto a newer base. */
  baseMoved?: "merged" | "rebased" | null;
  /** The merge bases with the base branch at the review and now. */
  mergeBases?: { since: string; head: string } | null;
  /** The interdiff: the pull request's diff now against its diff at the review. */
  diff: string;
  files?: ChangedFileNote[];
  /** Why the interdiff is not shown, when it is too large. */
  tooLarge?: string | null;
  /** GitHub listed only the newest commits: some of the pull request's are not in `commits`. */
  commitsCut?: boolean;
}

/** One sub-run of a fan-out review (API 0.7.0). */
export interface SubRun {
  /**
   * `default`, or made of the category's name; `editor` for the editor of the others' merge (API
   * 1.20.0). The agent names it `<job>.<key>`.
   */
  key: string;
  /** The category it reviews; null for the default review and the editor. */
  category: string | null;
  /** The editor is `waiting` until the others are in, and `skipped` with nothing to edit. */
  status:
    | "waiting"
    | "pending"
    | "queued"
    | "running"
    | "submitted"
    | "failed"
    | "cancelled"
    | "skipped"
    | string;
  queueEntry: string | null;
  attempts: number;
  error: string | null;
  /** How many comments its partial review has, once submitted; the editor's, how many it kept. */
  comments: number | null;
  updatedAt: string;
}

/** A comment the editor of a fan-out left out of the review, and why (API 1.20.0). */
export interface EditedComment {
  /** `cut` by the platform, not the editor: past the most comments a review may carry. */
  action: "drop" | "merge" | "cut";
  reason: string;
  /** Of a merged one, the id of the kept comment it was merged into. */
  into?: string;
  /** The key of the sub-run that wrote it. */
  subRun: string | null;
  comment: InlineComment;
}

/** What the editor of a fan-out did, counted (API 1.20.0). */
export interface EditedCounts {
  kept: number;
  dropped: number;
  merged: number;
  cut: number;
  error: string | null;
}

/** What the editor of a fan-out did (API 1.20.0). Never posted. */
export interface Edited {
  dropped: EditedComment[];
  merged: EditedComment[];
  cut?: EditedComment[];
  /** Why the review is the merge unedited: the editor failed, or the job went stale first. */
  error: string | null;
}

/** `proposal`: a rubric proposal of the repository (`prNumber` 0), never posted (API 0.6.0). */
/**
 * `judge`: an eval judge of one review of an eval run (API 1.10.0). `curation`: an eval curator
 * of a repository, of no pull request. `picker`: a discovery rule's picker, of a repository
 * (API 1.15.0).
 */
export type JobKind = "review" | "calibration" | "proposal" | "judge" | "curation" | "picker";

/** A trusted reviewer's inline comment, on the diff at the review's commit. */
export interface HumanComment {
  /** GitHub's id of the comment. */
  id: number;
  path: string;
  start_line: number;
  line: number;
  /** As of an `InlineComment` (API 1.25.0). */
  side?: Side;
  body: string;
}

/**
 * What one trusted reviewer said of one commit of a closed pull request: every review they
 * submitted of it, merged.
 */
export interface CalibrationSample {
  id: string;
  owner: string;
  name: string;
  prNumber: number;
  /** GitHub's ids of the reviews merged into it. */
  reviewIds: number[];
  reviewer: string;
  /** The strongest state of its reviews: `CHANGES_REQUESTED`, then `APPROVED`, then `COMMENTED`. */
  state: string;
  body: string;
  /** The commit reviewed, and the base the pull request's diff had there. */
  commitId: string;
  baseSha: string;
  title: string;
  /**
   * What it is scored for: everything, or (`partial`: comments were dropped; `decision`: it says
   * nothing but its state) its decision only.
   */
  scope: CalibrationScope | string;
  comments: HumanComment[];
  /** Comments not kept: on the old side, not anchored to a line of `commitId`, replies. */
  dropped: { left: number; outdated: number; replies: number };
  submittedAt: string | null;
  importedAt: string;
  /** When a review was last merged into it. */
  updatedAt: string;
  /** Deleted: listed only when asked (`includeDeleted`). Absent before API 0.6.0. */
  deleted?: boolean;
  deletedAt?: string | null;
  /**
   * `eval` (held out: what runs measure by) or `pool` (what examples and proposals learn from),
   * fixed once assigned; null until then. Absent before API 0.6.0.
   */
  split?: "eval" | "pool" | null;
}

export type CalibrationScope = "full" | "partial" | "decision";

export type CalibrationImportStatus =
  "queued" | "running" | "done" | "failed" | "cancelled";

/**
 * How an import finds its closed pull requests: those the trusted reviewers reviewed, by a search
 * of each one's, taken by turns (`byReviewer`), or the most recently updated (`recent`).
 */
export type CalibrationImportMode = "byReviewer" | "recent";

export interface CalibrationImport {
  id: string;
  owner: string;
  name: string;
  limit: number;
  /** Absent before API 1.1.0, when every import was of the recent ones. */
  mode?: CalibrationImportMode | string;
  /**
   * The trusted reviewers it was asked with, whose reviews it reads; null for one asked before
   * API 1.1.0. Absent before API 1.1.0.
   */
  trustedReviewers?: string[] | null;
  status: CalibrationImportStatus | string;
  /** The closed pull requests found, once listed. */
  pullsListed: number | null;
  pullsRead: number;
  /** How many times reading the next pull request has failed; at 3 it is skipped. */
  failures: number;
  /**
   * `pulls`, `skipped`, `unsearchable`, `reviews`, `imported`, `merged`, `known`, `deleted`,
   * `empty`, `unreachable`, `unreadable`, `droppedLeft`, `droppedOutdated`, `droppedReplies`.
   */
  stats: Record<string, number>;
  /**
   * Why the last pass stopped short (GitHub's rate limit, a pause under the reserve until it
   * resets, an error to retry), or why it failed.
   */
  error: string | null;
  /**
   * When GitHub's rate limit resets, while the import waits for it (refused for the limit, or
   * paused under the reserve); null otherwise. Absent before API 0.6.0.
   */
  resetAt?: string | null;
  requestedAt: string;
  updatedAt: string;
}

/** The agent's comments of one category or severity, and how many were matched. */
export interface CalibrationTally {
  comments: number;
  matched: number;
  /** To four decimals; null with no comments. */
  precision: number | null;
}

/** One of the agent's comments, as drafted. */
export interface AgentComment {
  id: string | null;
  file: string;
  start_line: number;
  end_line: number;
  /** As of an `InlineComment` (API 1.25.0). */
  side?: Side;
  body: string;
  category: string | null;
  severity: Severity | null;
}

/** A calibration job's draft against its sample. Matching is by place only. */
export interface CalibrationScore {
  /** Scores of different matcher versions are not compared. */
  matcherVersion: number;
  /** Only a `full` sample has a precision and recall; the others count for their decision. */
  scope: CalibrationScope | string;
  agentComments: number;
  humanComments: number;
  matched: number;
  /** matched / agentComments; null when the agent wrote none, or the sample is not `full`. */
  precision: number | null;
  /** matched / humanComments; null when the person wrote none, or the sample is not `full`. */
  recall: number | null;
  byCategory: (CalibrationTally & { category: string | null })[];
  bySeverity: (CalibrationTally & { severity: Severity | null })[];
  /** `agree` is null when the person's state stands for no decision (`DISMISSED`). */
  decision: { agent: Decision; human: string; agree: boolean | null };
  /** `key` is `<agent comment id>:<GitHub comment id>`; `gap` the lines between the ranges. */
  pairs: {
    key: string;
    gap: number;
    agent: AgentComment;
    human: HumanComment;
  }[];
  unmatchedAgent: AgentComment[];
  unmatchedHuman: HumanComment[];
}

/** A draft that could not be scored, and why; left out of aggregates. */
export interface CalibrationUnscorable {
  matcherVersion: number;
  unscorable: string;
}

/**
 * Scores of samples not deleted, added up as counts; every ratio is computed from the sums.
 * Comment counts and ratios are of `full` samples (`commentsScored`); decisions of all.
 */
export interface CalibrationAggregate {
  matcherVersion: number;
  scored: number;
  commentsScored: number;
  /** Stale scores in scope, and whether they are counted (`?stale=include`). */
  staleScores: number;
  staleIncluded: boolean;
  /**
   * Scores of samples the rubric (with its style notes) was derived from, and whether they are
   * counted (`?derived=include`). Absent before API 0.6.0.
   */
  derivedScores?: number;
  derivedIncluded?: boolean;
  /**
   * Scores of jobs not checked out isolated at their commit, and whether they are counted (they
   * are unless `?unisolated=exclude`). Absent before API 0.9.0.
   */
  unisolatedScores?: number;
  unisolatedIncluded?: boolean;
  agentComments: number;
  humanComments: number;
  matched: number;
  precision: number | null;
  recall: number | null;
  byCategory: (CalibrationTally & { category: string | null })[];
  bySeverity: (CalibrationTally & { severity: Severity | null })[];
  decisions: {
    compared: number;
    agreed: number;
    agreement: number | null;
    matrix: { agent: string; human: string; count: number }[];
  };
}

export interface CalibrationRunResult {
  jobId: string;
  status: JobStatus | string;
  error: string | null;
  /** The rubric commit its job was reviewed against (API 1.0.0). */
  rubricSha: string | null;
  /** Legacy: the old platform's rubric version. */
  rubricVersion: number | null;
  prType: string | null;
  sample: {
    id: string;
    prNumber: number;
    reviewer: string;
    state: string;
    commitId: string;
    title: string;
    scope: CalibrationScope | string;
    comments: number;
    /** A deleted sample's score is shown here and left out of every aggregate. */
    deleted: boolean;
    /** `eval` or `pool`, null until assigned. Absent before API 0.6.0. */
    split?: "eval" | "pool" | null;
  } | null;
  /** Null until the job's draft is scored. */
  score: CalibrationScore | CalibrationUnscorable | null;
  /** A review joined the sample after the score was made; the score is kept as it was. */
  scoreStale: boolean;
  /** The score is of a sample its rubric learned from: left out of the aggregate. */
  scoreDerived?: boolean;
  /**
   * Whether the job was checked out isolated at its commit: false when a force-push left the
   * commit unreached by its pull request's head and it ran on the default branch, null before
   * checkouts or until decided. Absent before API 0.9.0.
   */
  isolated?: boolean | null;
  /** The score is of a job not checked out isolated; counted unless asked not to. */
  scoreUnisolated?: boolean;
}

export interface CalibrationRun {
  id: string;
  owner: string;
  name: string;
  createdAt: string;
  /** The split it was run of; `pool` runs are never counted. Absent before API 0.9.0. */
  split?: "eval" | "pool";
  samples: number;
  /** Its jobs by status. */
  jobs: Record<string, number>;
  aggregate: CalibrationAggregate;
  /** Only in the answer for one run. */
  results?: CalibrationRunResult[];
}

export interface CalibrationSummary {
  owner: string;
  name: string;
  runs: number;
  samples: number;
  overall: CalibrationAggregate;
  /**
   * By the rubric the jobs were reviewed against, newest first: its commit, or for jobs from
   * before the rubrics repository, the legacy version (0: no rubric; both null: unrecorded).
   */
  byRubric: RubricAggregate[];
  /** Whose scores: `eval`. Absent before API 0.6.0. */
  split?: string;
}

export interface RubricAggregate {
  rubricSha: string | null;
  rubricVersion: number | null;
  aggregate: CalibrationAggregate;
}

export type RubricProposalStatus = "pending" | "accepted" | "rejected";

/** `{before, after}` of a text a proposal changes; null when unchanged. */
export type TextChange = { before: string; after: string } | null;

/** A flag before and after, or null when it is the same. */
export type FlagChange = { before: boolean; after: boolean } | null;

/** What a proposal changes of the rubric it was written from, or one commit of another. */
export interface RubricProposalDiff {
  defaultRubric: TextChange;
  /** The document's `fanout`, when it changes (API 0.7.0). */
  fanout?: FlagChange;
  /** The document's `edit`, when it changes (API 1.20.0). */
  edit?: FlagChange;
  typesAdded: PrType[];
  /** Their names. */
  typesRemoved: string[];
  typesChanged: {
    name: string;
    description: TextChange;
    rubric: TextChange;
    /** The type's `fanout`, when the proposal changes it (API 0.7.0). */
    fanout?: FlagChange;
    /** The type's `edit`, when it changes (API 1.20.0). */
    edit?: FlagChange;
    categoriesAdded: Category[];
    categoriesRemoved: string[];
    /** Categories whose description changed. */
    categoriesChanged: { name: string; before: string; after: string }[];
    /** The concerns it uses, with their notes, when they change (API 1.9.0). */
    concerns?: ListChange<ConcernUse>;
    /** The references it points to, when they change (API 1.9.0). */
    references?: ListChange<string>;
  }[];
  /** The references the default rubric points to, when they change (API 1.9.0). */
  defaultReferences?: ListChange<string>;
  concernsAdded?: Concern[];
  concernsRemoved?: string[];
  concernsChanged?: {
    name: string;
    description: TextChange;
    rubric: TextChange;
    references: ListChange<string>;
  }[];
  referencesAdded?: Reference[];
  referencesRemoved?: string[];
  referencesChanged?: { name: string; description: TextChange; text: TextChange }[];
  /** Null when the proposal proposes no style notes, or the same. */
  styleNotes: TextChange;
}

/** A list before and after, or null when it is the same. */
export type ListChange<T> = { before: T[]; after: T[] } | null;

/** The pull request a proposal is, on the rubrics repository. */
export interface ProposalPull {
  number: number;
  url: string;
  state: "open" | "merged" | "closed" | string;
}

/**
 * A rubric an agent proposed from the calibration data: a pull request on the rubrics repository
 * (API 1.0.0). Merged, it is accepted; closed unmerged, rejected. Decided on GitHub.
 */
export interface RubricProposal {
  id: string;
  owner: string;
  name: string;
  /** The `proposal` job that wrote it. */
  jobId: string;
  status: RubricProposalStatus | string;
  /** The rubric commit it was written from; null when there was none. */
  baseSha: string | null;
  /** The rubric commit in use now. */
  currentSha: string | null;
  /** Why, in markdown. */
  rationale: string;
  proposesStyleNotes: boolean;
  createdAt: string;
  decidedAt: string | null;
  /** The branch of the rubrics repository it is written on. */
  branch: string;
  /** Null until it is opened. */
  pullRequest: ProposalPull | null;
  /** Why the pull request could not be opened yet. */
  prError: string | null;
  /** The commit merging it made, once merged. */
  mergeSha: string | null;
  /** Only in the answer for one proposal. */
  document?: {
    defaultRubric: string;
    prTypes: PrType[];
    [field: string]: unknown;
  } | null;
  documentError?: string | null;
  styleNotes?: string | null;
  /** The style notes at its base, when it proposes some. */
  baseStyleNotes?: string | null;
  diff?: RubricProposalDiff | null;
  diffError?: string | null;
}

export interface JobDiff {
  headSha: string;
  /** Unified diff text, as `git diff` writes it. */
  diff: string;
}

/** A file of a job's diff, whole, at the job's head (API 1.22.0). */
export interface JobFile {
  headSha: string;
  path: string;
  text: string;
}

/** Thrown when the server could not be reached at all. */
/** What the eval set's pre-filter made of a sample (API 1.10.0). */
export interface EvalAssessment {
  version: number;
  passed: boolean;
  score: number;
  reasons: string[];
  kept: number;
  substantive: number;
  trivial: number;
  external: number;
  commands: number;
  thanks: number;
  suggestions: number;
  topics: string[];
  substantiveIds: number[];
  lines: number;
  area: string;
}

export interface EvalCandidate {
  sampleId: string;
  prNumber: number;
  title: string;
  reviewer: string;
  state: string;
  scope: string;
  commitId: string;
  comments: number;
  passed: boolean;
  score: number;
  assessment: EvalAssessment | null;
  assessedAt: string;
  error: string | null;
}

export type EvalItemStatus = "proposed" | "accepted" | "rejected";

/** What a person's comment is worth as ground truth (API 1.21.0). Only `valid` ones count. */
export type CommentLabel = "valid" | "disputed" | "wrong" | "outOfScope" | "repeat";

/** The label of one comment of an eval item's sample; one not labelled is `valid`. */
export interface EvalLabel {
  /** GitHub's id of the comment. */
  id: number;
  label: CommentLabel;
  /** Why; needed for all but `valid`, at most 300 characters. */
  reason: string;
  /** The comment a `repeat` repeats, and counts with. */
  of?: number;
}

/** `dev` may be read and learnt from; `test` is held out (API 1.21.0). */
export type EvalSplit = "dev" | "test";

/** A 95% interval, bootstrapped over pull requests (API 1.21.0). */
export interface EvalInterval {
  /** Null, as `high` is, with fewer than five pull requests. */
  low: number | null;
  high: number | null;
  /** The pull requests with a comment that counts. */
  pulls: number;
  /** Given, but over fewer than fifteen: such an interval is too narrow. */
  approximate: boolean;
}

export interface EvalRecallInterval {
  overall: EvalInterval;
  substantive: EvalInterval;
}

/** Recall in B less recall in A, over the same pull requests, with its interval (API 1.21.0). */
export type EvalDifference = (EvalInterval & { value: number }) | null;

export interface EvalItem {
  id: string;
  sampleId: string;
  status: EvalItemStatus;
  source: "curator" | "operator";
  curationJob: string | null;
  rationale: string;
  potential: number | null;
  facets: Record<string, unknown> | null;
  createdAt: string;
  decidedAt: string | null;
  /** Absent before API 1.21.0, as `split` is. */
  labels?: EvalLabel[];
  /** Why the labels stored do not read; `labels` is then empty, and the item not frozen. */
  labelsError?: string | null;
  split?: EvalSplit;
  /** Sent back with a write, which is refused (409) when the item has changed since. */
  version?: number;
  sample: {
    prNumber: number;
    title: string;
    reviewer: string;
    state: string;
    comments: number;
    deleted: boolean;
    split: string | null;
  } | null;
  assessment: EvalAssessment | null;
}

export interface EvalFrozenItem {
  sampleId: string;
  prNumber: number;
  reviewer: string;
  state: string;
  body: string;
  commitId: string;
  title: string;
  comments: HumanComment[];
  facets: Record<string, unknown> | null;
  rationale: string;
  labels?: EvalLabel[];
  split?: EvalSplit;
}

export interface EvalVersion {
  version: number;
  samples: number;
  comments: number;
  /** The comments that count, by their labels (API 1.21.0). */
  counted?: number;
  /** The samples of the test split (API 1.21.0). */
  testSamples?: number;
  note: string;
  createdAt: string;
  items?: EvalFrozenItem[];
}

export interface EvalCuration {
  jobId: string;
  status: JobStatus;
  error: string | null;
  createdAt: string;
  updatedAt: string;
  candidates: number;
  target: number | null;
  summary: string | null;
  picks: number;
}

export interface EvalOverview {
  candidates: { evalSamples: number; assessed: number; passed: number; filterVersion: number };
  set: { accepted: number; proposed: number; rejected: number };
  versions: number;
  latestVersion: number | null;
  runs: number;
  curator: EvalCuration | null;
  defaultSetSize: number;
  maxSetSize: number;
  cap: number;
  chargedToday: number;
}

export interface EvalEstimate {
  version: number;
  samples: number;
  fanoutWeight: number;
  reviewRuns: number;
  judgeRuns: number;
  agentRuns: number;
  chargedToday: number;
  cap: number;
  left: number;
  fits: boolean;
  rubricSha: string | null;
  /** The model asked of, said back (API 1.34.0). */
  model?: string | null;
}

/** Recall of a person's comments: (caught + partial / 2) / comments, null with none. */
export interface EvalTally {
  comments: number;
  caught: number;
  partial: number;
  missed: number;
  recall: number | null;
  category?: string;
  severity?: string;
}

export interface EvalAggregate {
  samples: number;
  overall: EvalTally;
  /** Over the comments the pre-filter reads as substantive, fixed when the version was frozen. */
  substantive: EvalTally;
  byCategory: EvalTally[];
  bySeverity: EvalTally[];
  extras: {
    total: number;
    valid: number;
    doubtful: number;
    wrong: number;
    validShare: number | null;
  };
  agentComments: number;
  agentMatched: number;
  /**
   * The share of the agent's comments that caught something: agentMatched of agentComments, less
   * `excluded.agentComments`.
   */
  matchedShare: number | null;
  /**
   * The person's comments that do not count, by their labels, and the agent comments that made one
   * of those points and none that counts (API 1.21.0).
   */
  excluded?: {
    count: number;
    caught: number;
    partial: number;
    missed: number;
    agentComments: number;
  };
}

export type EvalVerdict = "caught" | "partial" | "missed";

export type EvalExtraVerdict = "valid" | "doubtful" | "wrong";

export interface EvalJobBrief {
  id: string;
  status: JobStatus;
  error: string | null;
  prType: string | null;
  isolated: boolean | null;
}

export interface EvalHumanResult extends HumanComment {
  verdict: EvalVerdict | null;
  agentIds: string[];
  category: string | null;
  severity: Severity | null;
  note: string | null;
  /** The comment's label when the version was frozen (API 1.21.0). */
  label?: CommentLabel;
  of?: number | null;
  labelReason?: string | null;
}

export interface EvalAgentResult extends InlineComment {
  extra: EvalExtraVerdict | null;
  note: string | null;
}

export interface EvalLeak {
  agentId: string;
  humanId: number;
  words: string;
}

export interface EvalResult {
  sampleId: string;
  prNumber: number | null;
  title: string | null;
  reviewer: string | null;
  facets: Record<string, unknown> | null;
  /** API 1.21.0. */
  split?: EvalSplit | null;
  reviewJob: EvalJobBrief | null;
  judgeJob: EvalJobBrief | null;
  error: string | null;
  judged: boolean;
  judgedAt: string | null;
  suspect: boolean;
  /** Judged with no diff to check against: whether it leaked is not known. */
  leakUnknown: boolean;
  leaks: EvalLeak[];
  /** What the editor of the review's fan-out did, counted (API 1.20.0); null without one. */
  edited?: EditedCounts | null;
  aggregate: EvalAggregate | null;
  humanBody?: string | null;
  human?: EvalHumanResult[];
  agentBody?: string | null;
  agent?: EvalAgentResult[];
  summary?: string | null;
}

export interface EvalRun {
  id: string;
  setVersion: number;
  rubricSha: string | null;
  label: string;
  createdAt: string;
  progress: {
    samples: number;
    judged: number;
    judging: number;
    reviewing: number;
    failed: number;
    waiting: number;
    suspect: number;
    leakUnknown: number;
  };
  agentRuns: number;
  aggregate: EvalAggregate;
  /** API 1.21.0. */
  recallInterval?: EvalRecallInterval;
  /** The split it was asked to run; null for a whole version, or samples named (API 1.21.0). */
  split?: EvalSplit | null;
  /** The model its reviews are queued with; null for the client's default (API 1.34.0). */
  model?: string | null;
  suspectIncluded: boolean;
  /** Calibration's location-based aggregate of the same reviews. */
  byPlace: CalibrationAggregate | null;
  results?: EvalResult[];
}

export interface EvalFlip {
  sampleId: string;
  commentId: number;
  a: EvalVerdict;
  b: EvalVerdict;
  direction: "up" | "down";
}

export interface EvalCompareSide {
  id: string;
  setVersion: number;
  rubricSha: string | null;
  label: string;
  createdAt: string;
  aggregate: EvalAggregate;
  /** API 1.21.0. */
  recallInterval?: EvalRecallInterval;
  split?: EvalSplit | null;
  /** API 1.34.0. */
  model?: string | null;
}

export interface EvalCompare {
  a: EvalCompareSide;
  b: EvalCompareSide;
  /** API 1.21.0. */
  difference?: { overall: EvalDifference; substantive: EvalDifference };
  sameVersion: boolean;
  /** The version whose labels score both runs, the newer of theirs (API 1.21.0). */
  labelsVersion?: number;
  flips: EvalFlip[];
  up: number;
  down: number;
  samples: {
    sampleId: string;
    prNumber: number | null;
    title: string | null;
    recallA: number | null;
    recallB: number | null;
    suspect: boolean;
    /** `test` when either version holds it out (API 1.21.0). */
    split?: EvalSplit | null;
    flips: EvalFlip[];
  }[];
  onlyA: string[];
  onlyB: string[];
}

export class NetworkError extends Error {
  constructor() {
    super("the server could not be reached");
    this.name = "NetworkError";
  }
}

async function request<T>(
  method: string,
  path: string,
  body?: unknown,
): Promise<T> {
  const init: RequestInit = { method, credentials: "same-origin" };
  if (body !== undefined) {
    init.headers = { "Content-Type": "application/json" };
    init.body = JSON.stringify(body);
  }
  let res: Response;
  try {
    res = await fetch(path, init);
  } catch {
    throw new NetworkError();
  }
  if (res.status === 401) throw new UnauthorizedError();
  if (res.status === 204) return undefined as T;
  const text = await res.text();
  let json: unknown = null;
  try {
    json = text === "" ? null : JSON.parse(text);
  } catch {
    /* not JSON: reported below */
  }
  if (!res.ok) {
    const msg =
      json !== null && typeof json === "object" && "error" in json
        ? String((json as { error: unknown }).error)
        : `The server answered ${`${res.status} ${res.statusText}`.trim()}, without saying why.`;
    throw new ApiError(res.status, msg, json);
  }
  if (json === null && text !== "" && text.trim() !== "null")
    throw new ApiError(res.status, "The server's answer could not be read: it is not JSON.");
  return json as T;
}

export const api = {
  /** Whether this browser is signed in, and how it may sign in (API 1.4.0). */
  session: () => request<Session>("GET", "/api/session"),
  login: (password: string) =>
    request<{ authenticated: boolean }>("POST", "/api/login", { password }),
  /** Sign in with the API token: never rate-limited, the way in while password attempts are not. */
  loginWithToken: (token: string) =>
    request<{ authenticated: boolean }>("POST", "/api/login", { token }),
  logout: () => request<{ authenticated: boolean }>("POST", "/api/logout"),

  repos: () =>
    request<{ items: Repo[] }>("GET", "/api/v1/repos").then((r) => r.items),
  /** One repository, with its settings and their version (API 0.6.0). */
  repo: (owner: string, name: string) =>
    request<Repo>("GET", `/api/v1/repos/${seg(owner)}/${seg(name)}`),
  /**
   * Write the settings named; see `RepoSettings` for what an omitted one does. Callers send the
   * `version` they read (0 to register), so that a write over a newer one is a 409; `putBody` in
   * `repoSettings.ts` makes the body from what was read.
   */
  putRepoSettings: (owner: string, name: string, settings: RepoSettings) =>
    request<Repo>("PUT", `/api/v1/repos/${seg(owner)}/${seg(name)}`, settings),
  deleteRepo: (owner: string, name: string) =>
    request<void>("DELETE", `/api/v1/repos/${seg(owner)}/${seg(name)}`),

  /**
   * Review jobs, unless `kind` asks for calibration or proposal jobs, or all; with `rule`, only
   * those that rule found (a rule's id, `autoReview`, or `none` for those asked for by hand).
   */
  jobs: (kind: JobKind | "all" = "review", rule: string | null = null) =>
    request<{ items: Job[] }>(
      "GET",
      `/api/v1/jobs?kind=${kind}${rule === null ? "" : `&rule=${encodeURIComponent(rule)}`}`,
    ).then((r) => r.items),
  /**
   * A repository's discovery rules, whether its autoReview is on (API 1.15.0), and its ready
   * target and where it stands (API 1.29.0).
   */
  rules: (owner: string, name: string) =>
    request<{
      items: DiscoveryRule[];
      autoReview: boolean;
      readyTarget?: number | null;
      pool?: ReadyPool | null;
    }>("GET", rulesPath(owner, name)),
  /** Set the ready target alone (null clears it); `version` makes a write over a newer a 409. */
  setReadyTarget: (owner: string, name: string, readyTarget: number | null, version?: number) =>
    request<ReadyTarget>("PUT", `/api/v1/repos/${seg(owner)}/${seg(name)}/ready-target`, {
      readyTarget,
      ...(version === undefined ? {} : { version }),
    }),
  createRule: (owner: string, name: string, rule: RuleWrite) =>
    request<DiscoveryRule>("POST", rulesPath(owner, name), rule),
  /** Change a rule; `version` makes a write over a newer one a 409. */
  updateRule: (owner: string, name: string, id: string, rule: RuleWrite) =>
    request<DiscoveryRule>("PUT", `${rulesPath(owner, name)}/${seg(id)}`, rule),
  deleteRule: (owner: string, name: string, id: string) =>
    request<void>("DELETE", `${rulesPath(owner, name)}/${seg(id)}`),
  /** What a rule matches now, with `edits` tried as if saved; makes nothing. */
  previewRule: (owner: string, name: string, id: string, edits: RuleWrite = {}) =>
    request<RulePreview>("POST", `${rulesPath(owner, name)}/${seg(id)}/preview`, edits),
  /** Run a rule now: its review jobs, or its picker job. */
  runRule: (owner: string, name: string, id: string) =>
    request<RuleRun>("POST", `${rulesPath(owner, name)}/${seg(id)}/run`, {}),
  /** A repository's picker jobs, newest first. */
  pickers: (owner: string, name: string) =>
    request<Page<PickerJob>>(
      "GET",
      `/api/v1/repos/${seg(owner)}/${seg(name)}/pickers?limit=50`,
    ),
  job: (id: string) => request<Job>("GET", `/api/v1/jobs/${seg(id)}`),
  /**
   * A review job of the pull request. With `agent` false (API 1.7.0), a person's review: the job
   * of the head under way, or a new draft with nothing queued.
   */
  createJob: (
    owner: string,
    name: string,
    prNumber: number,
    headSha: string | null,
    agent = true,
  ) =>
    request<Job>("POST", "/api/v1/jobs", {
      owner,
      name,
      prNumber,
      ...(headSha === null ? {} : { headSha }),
      ...(agent ? {} : { agent: false }),
    }),
  /** Run the agent on a draft (API 1.7.0): answers the run, `pending`; the job is not written. */
  startRun: (id: string, version: number) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/runs`, { version }),
  /**
   * Review by hand the platform's review whose agent's review is not in yet: answers the person's
   * draft the job is now an agent run of (API 1.35.0).
   */
  takeOver: (id: string, version: number) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/take-over`, { version }),
  /** The job's notes for the agent, oldest first, deleted ones too (API 1.7.0). */
  notes: (id: string) =>
    request<{ items: AgentNote[] }>("GET", `/api/v1/jobs/${seg(id)}/notes`).then(
      (r) => r.items,
    ),
  createNote: (id: string, version: number, note: NoteInput) =>
    request<AgentNote>("POST", `/api/v1/jobs/${seg(id)}/notes`, {
      version,
      ...note,
    }),
  /** Answer under a note; `widen` makes one for the next run one for every run (API 1.24.0). */
  answerNote: (id: string, version: number, noteId: string, body: string, widen: boolean) =>
    request<AgentNote>("POST", `/api/v1/jobs/${seg(id)}/notes/${seg(noteId)}/replies`, {
      version,
      body,
      ...(widen ? { scope: "all" } : {}),
    }),
  /** The operator was shown these replies, and agents' notes: no news any more (API 1.24.0). */
  notesSeen: (id: string, replies: string[], notes: string[] = []) =>
    request<{ seen: number }>("POST", `/api/v1/jobs/${seg(id)}/notes/seen`, {
      replies,
      ...(notes.length === 0 ? {} : { notes }),
    }),
  /**
   * Make a note part of the draft, and resolve it (API 1.31.0): an anchored one a comment on its
   * lines, a general one, or one sent `to` the summary, a paragraph of the summary.
   */
  promoteNote: (id: string, version: number, noteId: string, to?: "comment" | "summary") =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/notes/${seg(noteId)}/promote`, {
      version,
      ...(to === undefined ? {} : { to }),
    }),
  deleteNote: (id: string, noteId: string) =>
    request<AgentNote>(
      "DELETE",
      `/api/v1/jobs/${seg(id)}/notes/${seg(noteId)}`,
    ),
  putReview: (id: string, version: number, review: Review) =>
    request<Job>("PUT", `/api/v1/jobs/${seg(id)}/review`, { version, review }),
  /** A person's move: rejected, stale, back to draft, or another run (pending). */
  setStatus: (id: string, version: number, status: JobStatus) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/status`, { status, version }),
  /**
   * Set what the review does after its post, from the repository's presets (API 1.33.0): written
   * without a new version, so that edits of the review under way are not refused for it.
   */
  /**
   * `seq` numbers the page's writes: the server refuses one older than the last it wrote (409),
   * so that a write arriving late does not undo a newer one.
   */
  putActions: (id: string, actions: ActionWanted[], seq?: number) =>
    request<Job>(
      "PUT",
      `/api/v1/jobs/${seg(id)}/actions`,
      seq === undefined ? { actions } : { actions, seq },
    ),
  /**
   * The review of a pull request by its GitHub URL or `owner/repo#n` (API 1.33.0): the review of
   * its head, or an empty draft of it with nothing queued (201).
   */
  open: (ref: string) => request<Job>("POST", "/api/v1/open", { ref }),
  /** Run a posted job's post-review actions that are not done (API 1.8.0). */
  runPostActions: (id: string, version: number) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/actions`, { version }),
  /** Settle a post whose outcome is unknown, without posting (`POST /api/v1/jobs/{id}/reconcile`). */
  reconcileJob: (id: string, version: number) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/reconcile`, { version }),
  /** The pull request's diff at the job's head. */
  diff: (id: string) => request<JobDiff>("GET", `/api/v1/jobs/${seg(id)}/diff`),
  /** A file of the job's diff, whole, at the job's head (API 1.22.0). */
  file: (id: string, path: string) =>
    request<JobFile>("GET", `/api/v1/jobs/${seg(id)}/file?path=${encodeURIComponent(path)}`),
  /**
   * Post the review to GitHub, under the operator's account, and then its actions; the job
   * becomes `posted`. `actions` are those the page showed: others on the server are a 409.
   */
  post: (id: string, version: number, actions?: PostAction[]) =>
    request<Job>("POST", `/api/v1/jobs/${seg(id)}/post`, {
      version,
      ...(actions === undefined ? {} : { actions }),
    }),
  /** One page of the writes of the job's review, oldest first. */
  revisions: (id: string, limit = 50, offset = 0) =>
    request<Page<Revision>>(
      "GET",
      `/api/v1/jobs/${seg(id)}/revisions?${pageQuery(limit, offset)}`,
    ),

  /** The rubric in use, at its commit, and what is wrong with the branch's head, if anything. */
  rubrics: (owner: string, name: string) =>
    request<RubricView>("GET", rubrics(owner, name)),
  /** One page of the commits touching the repository's rubric directory, newest first. */
  rubricHistory: (owner: string, name: string, limit = 50, offset = 0) =>
    request<Page<RubricCommit>>(
      "GET",
      `${rubrics(owner, name)}/history?${pageQuery(limit, offset)}`,
    ),
  /** The rubric at commit `sha` of the rubrics repository. */
  rubricAt: (owner: string, name: string, sha: string) =>
    request<RubricView>("GET", `${rubrics(owner, name)}/commits/${seg(sha)}`),
  /** What changed of the rubric from commit `base` to commit `head`. */
  compareRubrics: (owner: string, name: string, base: string, head: string) =>
    request<RubricCompare>(
      "GET",
      `${rubrics(owner, name)}/compare?base=${seg(base)}&head=${seg(head)}`,
    ),

  /**
   * Queue an import of `limit` (default 50, at most 200) closed pull requests: those the trusted
   * reviewers reviewed (`byReviewer`, the default), or the most recently updated (`recent`).
   */
  importCalibration: (
    owner: string,
    name: string,
    limit?: number,
    mode?: CalibrationImportMode,
  ) =>
    request<CalibrationImport>("POST", `${calibration(owner, name)}/import`, {
      ...(limit === undefined ? {} : { limit }),
      ...(mode === undefined ? {} : { mode }),
    }),
  /** Stop a queued or running import; what it stored stays. */
  cancelCalibrationImport: (owner: string, name: string, id: string) =>
    request<CalibrationImport>(
      "POST",
      `${calibration(owner, name)}/import/${seg(id)}/cancel`,
      {},
    ),
  /** One page of the repository's imports, newest first. */
  calibrationImports: (owner: string, name: string, limit = 50, offset = 0) =>
    request<Page<CalibrationImport>>(
      "GET",
      `${calibration(owner, name)}/import?${pageQuery(limit, offset)}`,
    ),
  /**
   * One page of the samples, most recently reviewed first; with `includeDeleted`, the deleted ones
   * too, marked (API 0.6.0).
   */
  calibrationSamples: (
    owner: string,
    name: string,
    limit = 50,
    offset = 0,
    includeDeleted = false,
  ) =>
    request<Page<CalibrationSample>>(
      "GET",
      `${calibration(owner, name)}/samples?${pageQuery(limit, offset)}${
        includeDeleted ? "&deleted=include" : ""
      }`,
    ),
  calibrationSample: (owner: string, name: string, id: string) =>
    request<CalibrationSample>(
      "GET",
      `${calibration(owner, name)}/samples/${seg(id)}`,
    ),
  /** Delete a sample; importing again neither brings it back nor adds to it. */
  deleteCalibrationSample: (owner: string, name: string, id: string) =>
    request<void>("DELETE", `${calibration(owner, name)}/samples/${seg(id)}`),
  /**
   * Run the agent on the samples named, or on `count` of those run least; at most 20. A sample a
   * live job is reviewing is refused (409); past the daily cap, 429. Of the `eval` samples unless
   * `split` is `pool` (evidence for proposals, never aggregated; API 0.6.0).
   */
  createCalibrationRun: (
    owner: string,
    name: string,
    which: ({ samples: string[] } | { count: number }) & {
      split?: "eval" | "pool";
    },
  ) =>
    request<CalibrationRun>("POST", `${calibration(owner, name)}/runs`, which),
  /** One page of the runs, newest first, each with its aggregate. */
  calibrationRuns: (
    owner: string,
    name: string,
    limit = 50,
    offset = 0,
    stale = false,
    derived = false,
    isolatedOnly = false,
  ) =>
    request<Page<CalibrationRun>>(
      "GET",
      `${calibration(owner, name)}/runs?${pageQuery(limit, offset)}${scoreQuery(stale, derived, "&", isolatedOnly)}`,
    ),
  /**
   * One run, with each sample's result; `stale` counts stale scores in its aggregate, `derived`
   * the scores of samples its rubric or style notes learned from (API 0.6.0); `isolatedOnly`
   * leaves out the scores of jobs not checked out isolated (API 0.9.0).
   */
  calibrationRun: (
    owner: string,
    name: string,
    id: string,
    stale = false,
    derived = false,
    isolatedOnly = false,
  ) =>
    request<CalibrationRun>(
      "GET",
      `${calibration(owner, name)}/runs/${seg(id)}${scoreQuery(stale, derived, "?", isolatedOnly)}`,
    ),
  /**
   * The aggregate over every run, and by rubric; `stale` counts stale scores too, and
   * `derived` derived ones; `isolatedOnly` leaves out those of jobs not checked out isolated.
   */
  calibrationSummary: (
    owner: string,
    name: string,
    stale = false,
    derived = false,
    isolatedOnly = false,
  ) =>
    request<CalibrationSummary>(
      "GET",
      `${calibration(owner, name)}/summary${scoreQuery(stale, derived, "?", isolatedOnly)}`,
    ),

  /**
   * Ask an agent for a rubric proposal: answers the `proposal` job. 409 while one is live (a job
   * running, or a proposal whose pull request is open); 429 past the daily cap.
   */
  createProposal: (owner: string, name: string) =>
    request<Job>("POST", proposals(owner, name), {}),
  /** One page of the proposals, newest first, without documents and diffs. */
  proposals: (owner: string, name: string, limit = 50, offset = 0) =>
    request<Page<RubricProposal>>(
      "GET",
      `${proposals(owner, name)}?${pageQuery(limit, offset)}`,
    ),
  /** One proposal, with its document, style notes and diff against its base. */
  proposal: (owner: string, name: string, id: string) =>
    request<RubricProposal>("GET", `${proposals(owner, name)}/${seg(id)}`),
  /** The operator's inbox (API 1.5.0). */
  inbox: (rule: string | null = null) =>
    request<Inbox>(
      "GET",
      `/api/v1/inbox${rule === null ? "" : `?rule=${encodeURIComponent(rule)}`}`,
    ),
  /** Review statistics of every registered repository (API 1.19.0). */
  stats: () => request<ReviewStats>("GET", "/api/v1/stats"),
  /** A pull request of the inbox, with its timeline and threads. */
  pull: (owner: string, name: string, number: number) =>
    request<InboxPull>("GET", pulls(owner, name, number)),
  /** The diff since the operator's last review of it. */
  pullChanges: (owner: string, name: string, number: number) =>
    request<PullChanges>("GET", `${pulls(owner, name, number)}/changes`),
  /** Read the pull request from GitHub now. */
  refreshPull: (owner: string, name: string, number: number) =>
    request<InboxPull>("POST", `${pulls(owner, name, number)}/refresh`, {}),
  /** Cancel a pending, queued or running proposal job: it fails, and its run is cancelled. */
  cancelProposalJob: (owner: string, name: string, jobId: string) =>
    request<Job>(
      "POST",
      `${proposals(owner, name)}/jobs/${seg(jobId)}/cancel`,
      {},
    ),
  /** Where a repository's evaluation stands (API 1.10.0). */
  evalOverview: (owner: string, name: string) =>
    request<EvalOverview>("GET", evalPath(owner, name)),
  /** The pre-filter's candidates, best first; `all` lists those that failed too. */
  evalCandidates: (owner: string, name: string, limit = 50, offset = 0, all = false) =>
    request<Page<EvalCandidate>>(
      "GET",
      `${evalPath(owner, name)}/candidates?${pageQuery(limit, offset)}${all ? "&passed=include" : ""}`,
    ),
  evalCurations: (owner: string, name: string) =>
    request<Page<EvalCuration>>("GET", `${evalPath(owner, name)}/curations?limit=20`),
  /** Ask a curator for up to `target` picks; 409 while one is at work, 429 past the cap. */
  createEvalCuration: (owner: string, name: string, target: number) =>
    request<EvalCuration>("POST", `${evalPath(owner, name)}/curations`, { target }),
  evalItems: (owner: string, name: string) =>
    request<Page<EvalItem>>("GET", `${evalPath(owner, name)}/items?limit=200`),
  /** Add an `eval` sample to the set by hand, accepted as it is added. */
  addEvalItem: (
    owner: string,
    name: string,
    sampleId: string,
    rationale: string,
    split: EvalSplit,
  ) => request<EvalItem>("POST", `${evalPath(owner, name)}/items`, { sampleId, rationale, split }),
  /**
   * Decide on an item, label its comments (all its labels: one left out is gone), or move it to a
   * split: each only when given.
   */
  updateEvalItem: (
    owner: string,
    name: string,
    id: string,
    body: {
      status?: "accepted" | "rejected";
      labels?: EvalLabel[];
      split?: EvalSplit;
      version?: number | undefined;
    },
  ) => request<EvalItem>("POST", `${evalPath(owner, name)}/items/${seg(id)}`, body),
  evalVersions: (owner: string, name: string) =>
    request<Page<EvalVersion>>("GET", `${evalPath(owner, name)}/versions?limit=200`),
  /** Freeze the accepted items as the next version. */
  freezeEvalVersion: (owner: string, name: string, note: string) =>
    request<EvalVersion>("POST", `${evalPath(owner, name)}/versions`, { note }),
  evalVersion: (owner: string, name: string, version: number) =>
    request<EvalVersion>("GET", `${evalPath(owner, name)}/versions/${Math.trunc(version)}`),
  /** What a run of `version` would cost, reviewed by `rubricSha` (the rubric in use by default). */
  evalEstimate: (
    owner: string,
    name: string,
    version: number,
    rubricSha: string | null,
    split: EvalSplit | null = null,
    model: string | null = null,
  ) =>
    request<EvalEstimate>(
      "GET",
      `${evalPath(owner, name)}/estimate?version=${Math.trunc(version)}${
        rubricSha ? `&rubricSha=${seg(rubricSha)}` : ""
      }${split === null ? "" : `&split=${split}`}${model === null ? "" : `&model=${seg(model)}`}`,
    ),
  evalRuns: (owner: string, name: string, suspect = true) =>
    request<Page<EvalRun>>(
      "GET",
      `${evalPath(owner, name)}/runs?limit=100${suspect ? "" : "&suspect=exclude"}`,
    ),
  createEvalRun: (
    owner: string,
    name: string,
    body: {
      version: number;
      rubricSha: string | null;
      label: string;
      split?: EvalSplit;
      /** The model its reviews run on; its judges keep the client's (API 1.34.0). */
      model?: string;
    },
  ) => request<EvalRun>("POST", `${evalPath(owner, name)}/runs`, body),
  evalRun: (owner: string, name: string, id: string, suspect = true) =>
    request<EvalRun>(
      "GET",
      `${evalPath(owner, name)}/runs/${seg(id)}${suspect ? "" : "?suspect=exclude"}`,
    ),
  evalCompare: (
    owner: string,
    name: string,
    a: string,
    b: string,
    suspect = true,
    force = false,
  ) =>
    request<EvalCompare>(
      "GET",
      `${evalPath(owner, name)}/compare?a=${seg(a)}&b=${seg(b)}${
        suspect ? "" : "&suspect=exclude"
      }${force ? "&force=true" : ""}`,
    ),
};

function evalPath(owner: string, name: string): string {
  return `/api/v1/repos/${seg(owner)}/${seg(name)}/eval`;
}

function rubrics(owner: string, name: string): string {
  return `/api/v1/repos/${seg(owner)}/${seg(name)}/rubrics`;
}

function proposals(owner: string, name: string): string {
  return `/api/v1/repos/${seg(owner)}/${seg(name)}/proposals`;
}

function pulls(owner: string, name: string, number: number): string {
  return `/api/v1/pulls/${seg(owner)}/${seg(name)}/${Math.trunc(number)}`;
}

function calibration(owner: string, name: string): string {
  return `/api/v1/repos/${seg(owner)}/${seg(name)}/calibration`;
}

/** One page of a history; `nextOffset` is null on the last. */
export interface Page<T> {
  items: T[];
  nextOffset: number | null;
}

/**
 * `?stale=include` (or `&…`) when stale scores are to be counted, `derived=include` when
 * derived ones are, and `unisolated=exclude` when only isolated jobs' scores are.
 */
export function scoreQuery(
  stale: boolean,
  derived: boolean,
  sep: "?" | "&",
  isolatedOnly = false,
): string {
  const q = [
    ...(stale ? ["stale=include"] : []),
    ...(derived ? ["derived=include"] : []),
    ...(isolatedOnly ? ["unisolated=exclude"] : []),
  ];
  return q.length === 0 ? "" : `${sep}${q.join("&")}`;
}

function pageQuery(limit: number, offset: number): string {
  return `limit=${Math.trunc(limit)}&offset=${Math.trunc(offset)}`;
}

/** One path segment, encoded, so that a `/`, `?` or `#` in it cannot change the path. */
function rulesPath(owner: string, name: string): string {
  return `/api/v1/repos/${seg(owner)}/${seg(name)}/rules`;
}

function seg(s: string): string {
  return encodeURIComponent(s);
}

/** The moves a person makes from a job's page; mirrors `JobStatus.personCanMove` in Lean. */
export function nextStatuses(s: string): JobStatus[] {
  switch (s) {
    case "draft":
      return ["rejected", "stale"];
    case "approved":
    case "rejected":
      return ["draft"];
    case "failed":
      return ["pending"];
    default:
      return [];
  }
}

/**
 * Whether the job is a review to post: of the kind `review` (or from a server older than kinds).
 * A calibration job, or one of a kind a newer build wrote, is never approved, edited or posted.
 */
export function isReviewJob(j: Pick<Job, "kind">): boolean {
  return j.kind === undefined || j.kind === "review";
}

/**
 * The moves a person makes from the job's page: a review's as `nextStatuses`; a calibration job
 * only runs again once failed; a kind this build does not know, none.
 */
export function jobMoves(
  j: Pick<Job, "kind" | "status"> & { runFor?: string | null },
): JobStatus[] {
  // An agent run's status is the platform's; it is run again from its job.
  if (j.runFor) return [];
  if (isReviewJob(j)) return nextStatuses(j.status);
  // An eval judge, like a calibration job, is only run again once failed.
  return (j.kind === "calibration" || j.kind === "judge") && j.status === "failed"
    ? ["pending"]
    : [];
}

/** Whether a GitHub URL the server recorded may be shown as a link: GitHub's own pages only. */
export function githubLink(url: string | null): string | null {
  return url !== null && url.startsWith("https://github.com/") ? url : null;
}

/**
 * Whether a job may be posted now: a draft, or one whose post was asked for and did not reach
 * GitHub (`approved`). Posting is its own action, not a status move.
 */
export function canPost(s: string): boolean {
  return s === "draft" || s === "approved";
}

/**
 * A job's status in words: `approved` is a post asked for that has not reached GitHub (API
 * 1.33.0; a person's approval before), under way while it is claimed, else failed.
 */
export function statusText(j: Pick<Job, "status"> & { postStartedAt?: string | null }): string {
  if (j.status !== "approved") return j.status;
  return j.postStartedAt != null ? "posting" : "post failed";
}

/** Whether a person may edit the review now; mirrors `JobStatus.personCanEdit` in Lean. */
export function canEdit(s: string): boolean {
  return (
    s === "pending" || s === "draft" || s === "approved" || s === "rejected"
  );
}