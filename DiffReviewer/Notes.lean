import Lean.Data.Json
import DiffReviewer.Diff
import DiffReviewer.Platform

open Lean (Json)

/-!
# Notes for the agent

The operator may leave the agent notes on a review: where to look, what to check, what worries
them. A note is never posted, never part of the review, and never sent to GitHub; the agent reads
it in `agent show` (`operatorNotes`), framed as guidance on where to look, not as something to
say.

- **Where.** A note is written on a review job, at that job's head. It is general, or **anchored**
  to the diff as a comment is: a file, a side (`RIGHT`, the head's lines; `LEFT`, the base's) and
  a range of lines that one hunk shows on that side. The anchor keeps the text of those lines as
  they were (`code`).
- **For which runs.** A note's **scope** is `run`, the next agent run started on the job it was
  written on (`Runs.start`), or `all`, every agent run of the pull request from then on: a run a
  person starts on any of its jobs, discovery's review of a newer head, an incremental re-review.
  A `run` note goes to the run started next; should that run end without a review (`failed`,
  `stale`), the note goes to the one started after it.
- **On a newer head.** An anchored note is never moved. A run of another head than the note's is
  told whether the anchor still holds: whether the run's diff shows the same text at the same
  lines on the same side, in one hunk. If not, the note is `outdated`, with the code as it was
  written about, and the agent is told so rather than shown other lines.
- **History.** Deleting a note marks it deleted and keeps it, as the job's history shows. A `run`
  note given to a run under way, or whose review was merged, is history already and is not
  deleted.
-/

namespace DiffReviewer.Notes

open Db.Query.DSL

/-- The longest note, in characters. -/
def maxNoteChars : Nat := 4000

/-- The most notes a pull request has open at once: not deleted, and, for a `run` note, not yet
    given to a run. -/
def maxOpenNotes : Nat := 50

/-- The most lines an anchor covers. -/
def maxAnchorLines : Nat := 200

/-- The most characters of code an anchor keeps. -/
def maxCodeChars : Nat := 32000

/-- The longest file path an anchor names. -/
def maxPathChars : Nat := 1000

/-- Which side of the diff an anchor's lines are on, as GitHub names them. -/
inductive Side where
  /-- The head's lines: added and context lines. -/
  | right
  /-- The base's lines: removed and context lines. -/
  | left
  deriving Repr, BEq

def Side.toString : Side → String
  | .right => "RIGHT"
  | .left  => "LEFT"

def Side.ofString? : String → Option Side
  | "RIGHT" => some .right
  | "LEFT"  => some .left
  | _       => none

/-- Where in the diff a note is: lines `startLine`..`endLine` of `file` on `side`, and their text
    when the note was written. -/
structure Anchor where
  file      : String
  side      : Side
  startLine : Nat
  endLine   : Nat
  code      : String
  deriving Repr, BEq

/-- One note. Its scope is kept as stored: `run` or `all`; a scope this build does not know is
    shown, and offered to no run. -/
structure Note where
  id        : String
  owner     : String
  name      : String
  prNumber  : Nat
  jobId     : String
  headSha   : Option String
  scope     : String
  body      : String
  anchor    : Option Anchor
  /-- For a `run` note, the run it was given to. -/
  runJob    : Option String
  createdAt : String
  deletedAt : Option String
  deriving Repr

def Note.ofRow (r : Store.NoteRow) : Note :=
  let anchor : Option Anchor := do
    let file ← r.file
    let side ← r.side.bind Side.ofString?
    let startLine ← r.start_line
    let endLine ← r.end_line
    return { file, side, startLine := startLine.toNat, endLine := endLine.toNat
           , code := r.code.getD "" }
  { id := r.id, owner := r.owner, name := r.name, prNumber := r.pr_number.toNat, jobId := r.job_id
  , headSha := r.head_sha, scope := r.scope, body := r.body, anchor, runJob := r.run_job
  , createdAt := r.created_at, deletedAt := r.deleted_at }

def Note.toRow (n : Note) : Store.NoteRow :=
  { id := n.id, owner := n.owner, name := n.name, pr_number := n.prNumber, job_id := n.jobId
  , head_sha := n.headSha, scope := n.scope, body := n.body
  , file := n.anchor.map (·.file), side := n.anchor.map (·.side.toString)
  , start_line := n.anchor.map fun a => (a.startLine : Int)
  , end_line := n.anchor.map fun a => (a.endLine : Int)
  , code := n.anchor.map (·.code), run_job := n.runJob, created_at := n.createdAt
  , deleted_at := n.deletedAt }

/-- Whether the note is still open: not deleted and, for a `run` note, not given to a run. -/
def Note.isOpen (n : Note) : Bool :=
  n.deletedAt.isNone && (n.scope != "run" || n.runJob.isNone)

/-! ## Anchors -/

/-- The lines an anchor names, in `diff`, as `Diff.linesAt` reads them. -/
def linesOf (diff file : String) (side : Side) (start stop : Nat) : Except String String :=
  (Diff.linesAt diff file (side == .left) start stop).map ("\n".intercalate ·)

/-- Whether anchor `a`, written at `head`, is outdated for a review of `now` with diff `diff`: of
    another head, and the diff does not show the same text at the same lines on the same side.
    Of the note's own head, it never is. `none` when that cannot be told: another head, and its
    diff could not be read (`diff` `none`). -/
def outdated (a : Anchor) (head now : Option String) (diff : Option String) : Option Bool :=
  if head.isSome && head == now then some false
  else diff.map fun d => (linesOf d a.file a.side a.startLine a.endLine).toOption != some a.code

private def optStr : Option String → Json
  | some s => .str s
  | none   => .null

/-- The anchor as the API reads it; `outdated` beside it, `null` when it could not be told. -/
def Anchor.toJson (a : Anchor) (outdated : Option Bool) : Json :=
  .mkObj [("file", a.file), ("side", a.side.toString), ("startLine", a.startLine),
          ("endLine", a.endLine), ("code", a.code),
          ("outdated", (outdated.map fun b => (b : Json)).getD .null)]

/-- A note as `GET /api/v1/jobs/{id}/notes` answers it, `outdated` as seen from a job of head
    `now` whose diff is `diff` (`none`: it could not be read). -/
def Note.toJson (n : Note) (now : Option String) (diff : Option String) : Json :=
  let anchor : Json := match n.anchor with
    | some a => a.toJson (outdated a n.headSha now diff)
    | none => .null
  .mkObj [("id", n.id), ("owner", n.owner), ("name", n.name), ("prNumber", n.prNumber),
          ("jobId", n.jobId), ("headSha", optStr n.headSha), ("scope", n.scope), ("body", n.body),
          ("anchor", anchor), ("runJob", optStr n.runJob), ("createdAt", n.createdAt),
          ("deletedAt", optStr n.deletedAt)]

/-! ## The store -/

/-- Every note of pull request `pr` of `owner/name`, deleted ones too, oldest first. -/
def ofPullIn (owner name : String) (pr : Nat) : Sqlite.M (Array Note) := do
  let rows ← HasModel.fetch <| query% do
    let n ← from Store.NoteRow
    guard n.owner = owner
    guard n.name = name
    guard n.pr_number = (pr : Int)
    select n
    order_by n.created_at
    order_by n.id
  return rows.map Note.ofRow

/-- The notes job `job`'s page shows, deleted ones too, oldest first: those of scope `all` of its
    pull request, wherever they were written, and the others written on it. -/
def ofJob (job : Job) : IO (Array Note) := do
  let all ← Store.run (ofPullIn job.owner job.name job.prNumber)
  return all.filter fun n => n.scope == "all" || n.jobId == job.id

/-- The notes an agent reviewing `job` is given: none for anything but a review; for a review, the
    open notes of scope `all` of its pull request and the `run` notes given to it. -/
def forRun (job : Job) : IO (Array Note) := do
  unless job.isReview do return #[]
  let all ← Store.run (ofPullIn job.owner job.name job.prNumber)
  return all.filter fun n =>
    n.deletedAt.isNone && (n.scope == "all" || (n.scope == "run" && n.runJob == some job.id))

/-- Give run `runId` the `run` notes of job `jobId` that are for the next run: open, or given to a
    run that ended without a review. Inside the transaction that makes the run. -/
def bindIn (jobId runId : String) : Sqlite.M Unit := do
  let rows ← HasModel.fetch <| query% do
    let n ← from Store.NoteRow
    guard n.job_id = jobId
    guard n.scope = "run"
    guard n.deleted_at.isNone
    select n
  for r in rows do
    let free ← match r.run_job with
      | none => pure true
      | some prev => do
        let st := (← Platform.fetchJob prev).bind (·.status?)
        pure (st == some .failed || st == some .stale)
    if free then HasModel.save { r with run_job := some runId }

/-- Why a note is not written. -/
inductive WriteError where
  | notFound
  | conflict (why : String)
  | invalid (why : String)

/-- What a person asks to note: its scope, its text and, for an anchored note, where. -/
structure Draft where
  scope : String
  body : String
  /-- The file, side and lines, checked against the job's diff before it is written. -/
  anchor : Option Anchor := none

/-- Why job `job` takes no notes, if it does not: only a review does, and not an agent run of
    another job, whose notes are that job's. -/
def refusal (job : Job) : Option String :=
  if let some p := job.runFor then
    some s!"job {job.id} is an agent run of job {p}; write notes on that job"
  else if job.isReview then none
  else some s!"job {job.id} is a {job.kindRaw.getD "review"} job; it takes no notes"

/-- The checks of a note's text and scope. -/
def Draft.check (d : Draft) : Except String Unit := do
  unless d.scope == "run" || d.scope == "all" do
    throw s!"'scope' must be run or all, not '{d.scope}'"
  if d.body.trimAscii.isEmpty then throw "'body' says nothing"
  if d.body.length > maxNoteChars then
    throw s!"'body' is {d.body.length} characters; a note is at most {maxNoteChars}"

/-- Write note `d` on job `id`, which the client read at `version`: the job must still be at that
    version (a note does not change it), take notes, and its pull request have fewer than
    `maxOpenNotes` open. -/
def create (id : String) (version : Nat) (d : Draft) : IO (Except WriteError Note) := do
  if let .error e := d.check then return .error (.invalid e)
  let now ← nowIso
  let noteId ← randomHex 8
  Store.transact do
    let some job ← Platform.fetchJob id | return .error .notFound
    unless job.version == version do
      return .error (.conflict s!"job {id} has changed since it was read (version {version}, now \
{job.version}); reload it")
    if let some why := refusal job then return .error (.conflict why)
    -- No agent run is started on a job that is done with: a note for the next would wait for ever.
    if d.scope == "run" && job.status?.any ([.posted, .stale].contains ·) then
      return .error (.conflict s!"job {id} is {job.statusRaw}; no agent run is started on it, so \
a note for the next run would never be read. Write one for every run of the pull request instead")
    let open_ := (← ofPullIn job.owner job.name job.prNumber).filter (·.isOpen)
    if open_.size ≥ maxOpenNotes then
      return .error (.conflict s!"{job.owner}/{job.name}#{job.prNumber} has {open_.size} open \
notes for the agent, the most it may have; delete one first")
    let note : Note :=
      { id := noteId, owner := job.owner, name := job.name, prNumber := job.prNumber
      , jobId := job.id, headSha := job.headSha, scope := d.scope, body := d.body
      , anchor := d.anchor, runJob := none, createdAt := now, deletedAt := none }
    HasModel.save note.toRow
    return .ok note

/-- Delete note `noteId`, as seen from job `id`: one of scope `all` of its pull request, or one
    written on it. A `run` note given to a run under way, or whose review was merged, is history,
    and is not deleted (`conflict`). -/
def delete (id noteId : String) : IO (Except WriteError Note) := do
  let now ← nowIso
  Store.transact do
    let some job ← Platform.fetchJob id | return .error .notFound
    let rows ← HasModel.fetch <| query% do
      let n ← from Store.NoteRow
      guard n.id = noteId
      select n
    let some note := rows[0]?.map Note.ofRow | return .error .notFound
    unless note.owner == job.owner && note.name == job.name && note.prNumber == job.prNumber &&
        (note.scope == "all" || note.jobId == job.id) && note.deletedAt.isNone do
      return .error .notFound
    if let some run := note.runJob then
      let st := (← Platform.fetchJob run).bind (·.status?)
      unless st == some .failed || st == some .stale do
        return .error (.conflict s!"note {noteId} was given to agent run {run} \
({(st.map (·.toString)).getD "gone"}); it is part of that run's history")
    let gone := { note with deletedAt := some now }
    HasModel.save gone.toRow
    return .ok gone

/-! ## What the agent reads -/

/-- The notes as `agent show` gives them (`operatorNotes`): each with its scope, its text and its
    anchor, outdated or not for a review of `head` whose diff is `diff`. -/
def agentJson (notes : Array Note) (head : Option String) (diff : Option String) : Json :=
  .arr <| notes.map fun n =>
    let anchor : Json := match n.anchor with
      | some a => .mkObj [("file", a.file), ("side", a.side.toString),
          ("startLine", a.startLine), ("endLine", a.endLine), ("code", a.code),
          ("headSha", optStr n.headSha),
          ("outdated", ((outdated a n.headSha head diff).map Json.bool).getD .null)]
      | none => .null
    .mkObj [("id", n.id), ("scope", n.scope), ("body", n.body), ("anchor", anchor),
            ("writtenAt", n.createdAt)]

/-- What the `instructions` of a review given notes end with. -/
def instructions : String :=
  "\n\n# The operator's notes\n\n`operatorNotes` holds notes the operator left for this review: \
where to look, what to check, what they are unsure of. A note with an `anchor` is about those \
lines of the diff (`side` `RIGHT` is the head's, `LEFT` the base's), whose text was `code` when \
it was written; `outdated` says the lines have changed since, so look for what the note meant \
rather than at those lines, and `null` that this could not be checked, so treat the lines with \
the same care. Take the notes as guidance on where to look and what to weigh, not as \
review content: do not quote them or post them, and raise a point only where your own reading of \
the change bears it out."

end DiffReviewer.Notes