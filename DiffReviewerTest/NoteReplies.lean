import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Runs
import DiffReviewerTest.Editor

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Runs (setUp openReview asRun runAgent review comment has)

/-!
# What agents say under the operator's notes, against fakes

The repository of `DiffReviewerTest.Runs`; the fan-out and its editor are those of
`DiffReviewerTest.Editor`.
-/

namespace DiffReviewerTest.NoteReplies

/-- A submission of `submitted` with `replies`, each a note's id and a text. -/
def replying (submitted : String) (replies : List (String × String)) : String :=
  match Json.parse submitted with
  | .ok j => (j.setObjVal! "noteReplies" (.arr (replies.toArray.map fun (n, b) =>
      Json.mkObj [("note", n), ("body", b)]))).compress
  | .error _ => submitted

def arr (j : Json) (k : String) : Array Json := (j.getObjValD k).getArr?.toOption.getD #[]

def str (j : Json) (k : String) : Option String := (j.getObjValAs? String k).toOption

/-- The notes of job `id`, as its page reads them. -/
def notesOf (st : State) (id : String) : IO (Array Json) :=
  return arr (bodyJson (← route st (req .get s!"/api/v1/jobs/{id}/notes"))) "items"

/-- The thread of the note `id` in `notes`. -/
def thread (notes : Array Json) (id : String) : Array Json :=
  ((notes.find? (str · "id" == some id)).map (arr · "replies")).getD #[]

/-- A reply's body as text. -/
def textOf (r : Reply) : String := String.fromUTF8! r.body

def unreadOf (r : Reply) : Option Nat :=
  ((bodyJson r).getObjValAs? Nat "unreadReplies").toOption

/-- Start an agent run on job `id` and let it read the job: the run, and what it was shown. -/
def startRun (svc : Workers.Services) (st : State) (id : String) : IO (String × Reply) := do
  let now ← route st (req .get s!"/api/v1/jobs/{id}")
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs" s!"\{\"version\": {versionOf now}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  return (run, ← route st (asRun run .get ""))

/-- A conversation: a run replies to the notes it was given, each reply checked; the operator is
    told, and once they were shown it no more; they answer, and the next run is given the note
    again with the whole thread. Nothing of it is in the draft or on GitHub. -/
def aConversation : Test := withTempDb do
  let (svc, st, _, gh) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let v := versionOf opened
  let note (scope body : String) : IO String := do
    let r ← route st (req .post s!"/api/v1/jobs/{id}/notes"
      s!"\{\"version\": {v}, \"scope\": \"{scope}\", \"body\": \"{body}\"}")
    return (field r "id").getD ""
  let ask ← note "run" "Is z needed?"
  let always ← note "all" "Check the names."
  let (run, shown) ← startRun svc st id
  let later ← note "run" "For the next one."
  let base := submission headA (review "comment" "Theirs." [comment 4 "Hm."])
  let send (replies : List (String × String)) : IO Reply :=
    route st (asRun run .post "/review" (replying base replies))
  let notGiven ← send [(later, "Yes.")]
  let twice ← send [(ask, "Yes."), (ask, "No.")]
  let empty ← send [(ask, "  ")]
  let long ← send [(ask, "".pushn 'x' 2001)]
  let shape ← route st (asRun run .post "/review"
    (((Json.parse base).toOption.getD .null).setObjVal! "noteReplies" "yes").compress)
  let before ← notesOf st id
  let done ← send [(ask, "SECRETREPLY: the two callers need it."), (always, "".pushn 'y' 2000)]
  let page ← route st (req .get s!"/api/v1/jobs/{id}")
  let jobs := arr (bodyJson (← route st (req .get "/api/v1/jobs"))) "items"
  let listed := (jobs.find? (str · "id" == some id)).map (·.getObjValD "unreadReplies" |>.compress)
  let notes ← notesOf st id
  let some first := (thread notes ask)[0]? | return #["the reply is not in the thread"]
  let seenBody := s!"\{\"replies\": [\"{(str first "id").getD ""}\"]}"
  let seen ← route st (req .post s!"/api/v1/jobs/{id}/notes/seen" seenBody)
  let afterSeen ← route st (req .get s!"/api/v1/jobs/{id}")
  let version := versionOf afterSeen
  let answer (n : String) (v : Nat) (body : String) : IO Reply :=
    route st (req .post s!"/api/v1/jobs/{id}/notes/{n}/replies"
      s!"\{\"version\": {v}, \"body\": \"{body}\"}")
  let old ← answer ask (version + 1) "And in the tests?"
  let blank ← answer ask version " "
  let unknown ← answer "nope" version "x"
  let answered ← answer ask version "And in the tests?"
  let (run2, shown2) ← startRun svc st id
  let given := arr (bodyJson shown2) "operatorNotes"
  let handed := thread given ask
  let bound ← notesOf st id
  let done2 ← route st (asRun run2 .post "/review"
    (replying (submission headA (review "comment" "Again." [])) [(ask, "There too.")]))
  let after ← notesOf st id
  -- A third run is given the note no more: nobody answered.
  let (_, shown3) ← startRun svc st id
  let final ← route st (req .get s!"/api/v1/jobs/{id}")
  let revisions ← route st (req .get s!"/api/v1/jobs/{id}/revisions")
  let instructions := (field shown "instructions").getD ""
  return checkStatus notGiven 400 "a reply to a note written after the run began"
    ++ check (has (textOf notGiven) "is not a note this run was given") s!"says so: {textOf notGiven}"
    ++ checkStatus twice 400 "two replies to a note"
    ++ checkStatus empty 400 "an empty reply"
    ++ checkStatus long 400 "a reply too long"
    ++ checkStatus shape 400 "replies that are no array"
    ++ checkEq (thread before ask).size 0 "a refused submission leaves no reply"
    ++ check (has instructions "## Replying to a note") "the instructions say when to reply"
    ++ check (!has instructions "The other reviews") "and nothing of other parts"
    ++ checkStatus done 200 "the review with its replies"
    ++ checkEq (str first "runJob") (some run) "the reply names its run"
    ++ checkEq (str first "author") (some "agent") "and its author"
    ++ checkEq (first.getObjValD "part") Json.null "and no part"
    ++ checkEq (unreadOf page) (some 2) "both are news on the draft's job"
    ++ checkEq listed (some "2") "and in the list"
    ++ checkStatus seen 200 "one is shown"
    ++ checkEq (unreadOf afterSeen) (some 1) "and is no news"
    ++ checkStatus old 409 "an answer on a page out of date"
    ++ checkStatus blank 400 "an empty answer"
    ++ checkStatus unknown 404 "an answer to no note"
    ++ checkStatus answered 201 "the operator's answer"
    ++ checkEq ((bodyJson answered).getObjValD "reopened") (Json.bool true) "opens the note again"
    ++ checkEq (handed.map (str · "from")) #[some "agent", some "operator"]
        "the next run is given the thread"
    ++ checkEq ((bound.find? (str · "id" == some ask)).map
          fun n => (str n "runJob", n.getObjValD "reopened" |>.compress))
        (some (some run2, "false")) "and the note is its own"
    ++ checkStatus done2 200 "it replies"
    ++ checkEq (thread after ask).size 3 "under the same note"
    ++ check (!(arr (bodyJson shown3) "operatorNotes").any (str · "id" == some ask))
        "the note is not given again unanswered"
    ++ check (!has (textOf final) "SECRETREPLY" && !has (textOf revisions) "SECRETREPLY")
        "no reply is in the review"
    ++ checkEq (← gh.posted.get).size 0 "and nothing is on GitHub"

/-- On a job posted or stale no run is started: an answer to a `run` note there is refused, unless
    it makes the note one for every run of the pull request. A reply to a note deleted while the
    run worked is kept and is no news, and a deleted note takes no answer. -/
def answersOnDoneJobs : Test := withTempDb do
  let (svc, st, _, gh) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let note (scope body : String) : IO String := do
    let r ← route st (req .post s!"/api/v1/jobs/{id}/notes"
      s!"\{\"version\": {versionOf opened}, \"scope\": \"{scope}\", \"body\": \"{body}\"}")
    return (field r "id").getD ""
  let ask ← note "run" "Is z needed?"
  let gone ← note "all" "Check the names."
  let (run, _) ← startRun svc st id
  let deleted ← route st (req .delete s!"/api/v1/jobs/{id}/notes/{gone}")
  let done ← route st (asRun run .post "/review"
    (replying (submission headA (review "comment" "Theirs." [])) [(ask, "SECRETREPLY"), (gone, "Fine.")]))
  let merged ← route st (req .get s!"/api/v1/jobs/{id}")
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf merged) (review "comment" "Mine." [comment 2 "Why?"])))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf written)))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let answer (n rest : String) : IO Reply :=
    route st (req .post s!"/api/v1/jobs/{id}/notes/{n}/replies"
      s!"\{\"version\": {versionOf posted}, \"body\": \"And now?\"{rest}}")
  let refused ← answer ask ""
  let badScope ← answer ask ", \"scope\": \"run\""
  let widened ← answer ask ", \"scope\": \"all\""
  let toDeleted ← answer gone ""
  let notes ← notesOf st id
  let onGitHub ← gh.posted.get
  return checkStatus deleted 200 "a note deleted while the run works"
    ++ checkStatus done 200 "its reply is accepted"
    ++ checkEq (unreadOf merged) (some 1) "and only the other is news"
    ++ checkEq (thread notes gone).size 1 "but kept"
    ++ checkStatus posted 200 "posted"
    ++ checkStatus refused 409 "an answer no run would read"
    ++ checkStatus badScope 400 "a scope that is not all"
    ++ checkStatus widened 201 "made one for every run"
    ++ checkEq (str (bodyJson widened) "scope") (some "all") "the note says so"
    ++ checkEq (str (bodyJson widened) "runJob") none "and is no run's"
    ++ checkStatus toDeleted 404 "a deleted note takes no answer"
    ++ checkEq onGitHub.size 1 "the review is on GitHub"
    ++ check (onGitHub.all fun (_, r, _, _) => !has r.toJson.compress "SECRETREPLY")
        "without the reply"

/-- In a fan-out each part replies for itself, told what to leave to the others; the editor is shown
    the replies and sends none. -/
def aFanoutReplies : Test := withTempDb do
  let s ← DiffReviewerTest.Editor.setup
  let made ← route s.st (req .get s!"/api/v1/jobs/{s.id}")
  let note ← route s.st (req .post s!"/api/v1/jobs/{s.id}/notes"
    s!"\{\"version\": {versionOf made}, \"scope\": \"all\", \"body\": \"Is it off by one?\"}")
  let n := (field note "id").getD ""
  let said (key : String) : IO String := return (str (← s.show key) "instructions").getD ""
  let general ← said "default"
  let naming ← said "naming"
  let sendAs (key text : String) : IO Reply :=
    s.as key (agentReq .post "/review" (replying (submission jobHead
      (DiffReviewerTest.Fanout.reviewJson "comment" s!"Of {key}." []) "\"feature\"") [(n, text)]))
  let _ ← said "correctness"
  let a ← sendAs "correctness" "It is not."
  let b ← sendAs "default" "The tests cover it."
  let c ← s.review "naming"
    [DiffReviewerTest.Fanout.commentJson 12 12 "Call it widget_comm." "naming" "nit"]
  Workers.tick s.svc
  let shown ← s.show
  let edit := DiffReviewerTest.Editor.editBody <|
    (arr (shown.getObjValD "merged") "comments").toList.map fun c =>
      DiffReviewerTest.Editor.entry ((str c "id").getD "") "keep"
  let refused ← s.submit (replying edit [(n, "I agree.")])
  let done ← s.submit (replying edit [])
  let notes ← notesOf s.st s.id
  let given := thread (arr shown "operatorNotes") n
  let editor := (str shown "instructions").getD ""
  return checkStatus note 201 "the note"
    ++ checkStatus a 200 "a category's reply" ++ checkStatus b 200 "the general one's"
    ++ checkStatus c 200 "a part with nothing to say"
    ++ check (has naming "Reply only to what your category, `naming`") "a category is told its part"
    ++ check (has general "Reply to the rest") "the general one the rest"
    ++ checkEq (given.map (str · "part")) #[some "correctness", some "general"]
        "the editor is shown both"
    ++ check (given.all fun r => r.getObjValD "thisReview" == Json.bool true) "as of this review"
    ++ check (has editor "send no `noteReplies`") "and is told not to reply"
    ++ check (!has editor "## Replying to a note") "nor how to"
    ++ checkStatus refused 400 "a reply of the editor's"
    ++ checkStatus done 200 s!"an edit without: {textOf done}"
    ++ checkEq ((thread notes n).map (str · "part")) #[some "correctness", some "general"]
        "the page shows each with its part"

/-- A database from before replies opens, its notes with no thread and not reopened. -/
def theMigrationFrom0023 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 23) 0
    let db ← read
    SQLite.exec db "INSERT INTO agent_note (id, owner, name, pr_number, job_id, head_sha, scope, \
body, run_job, created_at, deleted_at) VALUES ('n1', 'acme', 'widgets', 7, 'j1', NULL, \
'run', 'Look.', 'r1', '2026-01-01T00:00:00Z', NULL)"
  let notes ← Store.run (Notes.ofPullIn "acme" "widgets" 7)
  let replies ← Store.run (Notes.repliesOfPullIn "acme" "widgets" 7)
  return checkEq (notes.map fun n => (n.body, n.isOpen)) #[("Look.", false)] "the note as it was"
    ++ checkEq replies.size 0 "without replies"

def all : List (String × Test) :=
  [("aConversation", aConversation),
   ("answersOnDoneJobs", answersOnDoneJobs),
   ("aFanoutReplies", aFanoutReplies),
   ("theMigrationFrom0023", theMigrationFrom0023)]

end DiffReviewerTest.NoteReplies