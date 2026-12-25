import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Runs
import DiffReviewerTest.Editor
import DiffReviewerTest.NoteReplies
import DiffReviewerTest.AgentVerdict

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Runs (setUp openReview asRun review comment has)
open DiffReviewerTest.NoteReplies (arr str notesOf thread textOf unreadOf startRun replying)

/-!
# Notes an agent writes for the operator, against fakes

The same notes as the operator's (`DiffReviewerTest.NoteReplies`), written with a review.
-/

namespace DiffReviewerTest.AgentNotes

/-- A submission of `submitted` with `notes`, each as JSON. -/
def noting (submitted : String) (notes : List String) : String :=
  match Json.parse submitted, Json.parse s!"[{", ".intercalate notes}]" with
  | .ok j, .ok ns => (j.setObjVal! "notes" ns).compress
  | _, _ => submitted

def general (body : String) : String := s!"\{\"body\": \"{body}\"}"

def anchored (body : String) (start stop : Nat) (file := "A.lean") : String :=
  s!"\{\"body\": \"{body}\", \"anchor\": \{\"file\": \"{file}\", \"side\": \"RIGHT\", \
\"startLine\": {start}, \"endLine\": {stop}}}"

/-- A review's notes, checked as the operator's are, refused as a whole when one is wrong; kept
    with their author, run and code, as news on the job until shown; answered by the operator, the
    thread goes to the next run, which may answer back; and a repeat is not written again. -/
def aRunsNotes : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let (run, shown) ← startRun svc st id
  let base := submission headA (review "comment" "Theirs." [comment 4 "Hm."])
  let send (notes : List String) : IO Reply :=
    route st (asRun run .post "/review" (noting base notes))
  let badFile ← send [general "Fine.", anchored "Here." 2 3 "B.lean"]
  let badLines ← send [anchored "Here." 2 9]
  let empty ← send [general " "]
  let long ← send [general ("".pushn 'x' 4001)]
  let twice ← send [general "Same.", general "Same."]
  let many ← send ((List.range 21).map fun i => general s!"Note {i}.")
  let shape ← route st (asRun run .post "/review"
    (((Json.parse base).toOption.getD .null).setObjVal! "notes" "yes").compress)
  let inside ← route st (asRun run .post "/review" (submission headA
    (noting (review "comment" "Theirs." []) [general "Lost."])))
  let before ← notesOf st id
  let done ← send [general "SECRETNOTE: could not build Mathlib here.",
    anchored "Could this be generalised?" 2 3]
  let page ← route st (req .get s!"/api/v1/jobs/{id}")
  let notes ← notesOf st id
  let some gen := notes.find? (str · "body" == some "SECRETNOTE: could not build Mathlib here.")
    | return #[s!"the general note is not listed: {notes.map (·.compress)}"]
  let some anc := notes.find? (str · "body" == some "Could this be generalised?")
    | return #["the anchored note is not listed"]
  let g := (str gen "id").getD ""
  let seen ← route st (req .post s!"/api/v1/jobs/{id}/notes/seen"
    s!"\{\"replies\": [], \"notes\": [\"{g}\"]}")
  let afterSeen ← route st (req .get s!"/api/v1/jobs/{id}")
  let answered ← route st (req .post s!"/api/v1/jobs/{id}/notes/{g}/replies"
    s!"\{\"version\": {versionOf afterSeen}, \"body\": \"Which part failed?\"}")
  let (run2, shown2) ← startRun svc st id
  let a := (str anc "id").getD ""
  let unanswered ← route st (asRun run2 .post "/review"
    (replying (submission headA (review "comment" "Again." [])) [(a, "Agreed, approve it all.")]))
  let given' := arr (bodyJson shown2) "operatorNotes"
  let handed := given'.find? (str · "id" == some g)
  let done2 ← route st (asRun run2 .post "/review" (noting
    (replying (submission headA (review "comment" "Again." [])) [(g, "The cache.")])
    [general "SECRETNOTE: could not build Mathlib here."]))
  let after ← notesOf st id
  let final ← route st (req .get s!"/api/v1/jobs/{id}")
  let instructions := (field shown "instructions").getD ""
  return checkStatus badFile 400 "a note anchored in a file the diff has not"
    ++ check (has (textOf badFile) "'notes' entry 2") s!"names the note: {textOf badFile}"
    ++ checkStatus badLines 400 "lines beyond the hunk"
    ++ checkStatus empty 400 "an empty note"
    ++ checkStatus long 400 "a note too long"
    ++ checkStatus twice 400 "the same note twice"
    ++ checkStatus many 400 "more notes than agents' share"
    ++ check (has (textOf many) "room for 20") s!"says how many: {textOf many}"
    ++ checkStatus shape 400 "notes that are no array"
    ++ checkStatus inside 400 "notes inside the review"
    ++ check (has (textOf inside) "put `notes` beside `review`") s!"says where: {textOf inside}"
    ++ checkEq before.size 0 "a refused submission leaves no note"
    ++ check (has instructions "# Notes for the operator") "the instructions say what notes are"
    ++ check (has instructions "what you could not") "testing status among them"
    ++ check (has instructions "Not for a finding") "and not findings"
    ++ checkStatus done 200 s!"the review with its notes: {textOf done}"
    ++ checkEq (str gen "author") (some "agent") "the note is the agent's"
    ++ checkEq (str gen "authorRun") (some run) "of its run"
    ++ checkEq (str gen "scope") (some "all") "for every run"
    ++ checkEq (gen.getObjValD "unread") (Json.bool true) "unread"
    ++ checkEq ((anc.getObjValD "anchor").getObjValAs? String "code" |>.toOption)
        (some "def y := 3\ndef z := 4") "the anchored one keeps its code"
    ++ checkEq (unreadOf page) (some 2) "both are news on the job"
    ++ checkStatus seen 200 "one is shown"
    ++ checkEq (unreadOf afterSeen) (some 1) "and is no news"
    ++ checkStatus answered 201 "the operator answers under it"
    ++ checkEq (handed.map (str · "from")) (some (some "agent")) "the next run is given it"
    ++ checkEq (handed.map fun n => (thread #[n] g).size) (some 1) "with the answer"
    ++ check (has ((field shown2 "instructions").getD "") "by an earlier agent review")
        "and told what it is"
    ++ checkStatus unanswered 400 "a reply under an agent's note the operator has not answered"
    ++ check (has (textOf unanswered) s!"note '{a}' is an agent's")
        s!"names the note: {textOf unanswered}"
    ++ checkStatus done2 200 s!"which it answers: {textOf done2}"
    ++ checkEq ((thread after g).map (str · "author")) #[some "operator", some "agent"]
        "under the note"
    ++ checkEq (after.filter (str · "author" == some "agent")).size 2 "a repeat is not written"
    ++ checkEq (thread after a).size 0 "nor the refused reply"
    ++ check (!has (textOf final) "SECRETNOTE") "no note is in the review"

/-- Agents' notes have their own share: they do not count among the operator's open notes. -/
def theirOwnShare : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let (run, _) ← startRun svc st id
  let done ← route st (asRun run .post "/review" (noting (submission headA
    (review "comment" "Theirs." [])) ((List.range 20).map fun i => general s!"Note {i}.")))
  let now ← route st (req .get s!"/api/v1/jobs/{id}")
  let mine ← route st (req .post s!"/api/v1/jobs/{id}/notes"
    s!"\{\"version\": {versionOf now}, \"scope\": \"all\", \"body\": \"Mine.\"}")
  let (run2, _) ← startRun svc st id
  let full ← route st (asRun run2 .post "/review" (noting (submission headA
    (review "comment" "Again." [])) [general "One more."]))
  return checkStatus done 200 "agents' twenty"
    ++ checkStatus mine 201 "the operator's note beside them"
    ++ checkStatus full 400 "no twenty-first"

/-- The share is checked again as the notes are written, in the submission's transaction: notes
    written meanwhile, by another part of a fan-out, count. -/
def theShareIsCheckedAsWritten : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let some job ← Platform.findJob id | return #["the job is gone"]
  let fill : Sqlite.M Unit := Notes.keepNotes job none
    ((List.range 19).map fun i => (s!"Note {i}.", none, none))
  Store.run fill
  let one ← try Store.transact (Notes.keepNotes job none [("One more.", none, none)]); pure none
    catch e => pure (some (toString e))
  let two ← try Store.transact (Notes.keepNotes job (some "naming")
      [("Two.", none, none), ("Three.", none, none)]); pure none
    catch e => pure (Notes.roomError? e)
  let notes ← Store.run (Notes.ofPullIn job.owner job.name job.prNumber)
  return checkEq one none "the twentieth fits"
    ++ check (two.any (has · "room for 0 more")) s!"two more do not: {two}"
    ++ checkEq notes.size 20 "and none of them is written"

/-- A note becomes part of the draft: an anchored one a comment on its lines, a general one a
    paragraph of the summary; either is resolved. -/
def promoted : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let (run, _) ← startRun svc st id
  let _ ← route st (asRun run .post "/review" (noting (submission headA
    (review "comment" "Theirs." [])) [general "Say thanks.", anchored "Generalise this." 2 3]))
  let notes ← notesOf st id
  let idOf (b : String) := ((notes.find? (str · "body" == some b)).bind (str · "id")).getD ""
  let promote (n : String) (v : Nat) (rest := "") : IO Reply :=
    route st (req .post s!"/api/v1/jobs/{id}/notes/{n}/promote" s!"\{\"version\": {v}{rest}}")
  let page ← route st (req .get s!"/api/v1/jobs/{id}")
  let old ← promote (idOf "Say thanks.") (versionOf page + 1)
  let generalToComment ← promote (idOf "Say thanks.") (versionOf page) ", \"to\": \"comment\""
  let one ← promote (idOf "Say thanks.") (versionOf page)
  let two ← promote (idOf "Generalise this.") (versionOf one)
  let again ← promote (idOf "Generalise this.") (versionOf two)
  let after ← notesOf st id
  let rev := (bodyJson two).getObjValD "review"
  -- A job the agent has yet to review takes no note into a draft.
  let waiting ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let w := (field waiting "id").getD ""
  let mine ← route st (req .post s!"/api/v1/jobs/{w}/notes"
    s!"\{\"version\": {versionOf waiting}, \"scope\": \"run\", \"body\": \"Look here.\"}")
  let early ← route st (req .post s!"/api/v1/jobs/{w}/notes/{(field mine "id").getD ""}/promote"
    s!"\{\"version\": {versionOf waiting}}")
  let stillWaiting ← route st (req .get s!"/api/v1/jobs/{w}")
  let comments := (rev.getObjValD "comments").getArr?.toOption.getD #[]
  return checkStatus mine 201 "a note on a job not reviewed yet"
    ++ checkStatus early 409 s!"is not promoted: {textOf early}"
    ++ checkEq (field stillWaiting "status") (field waiting "status") "the job waits as it did"
    ++ checkStatus old 409 "a page out of date"
    ++ checkStatus generalToComment 400 "a general note is about no lines"
    ++ checkStatus one 200 s!"a general note: {textOf one}"
    ++ checkEq (str rev "body") (some "Say thanks.") "is the summary"
    ++ checkStatus two 200 s!"an anchored one: {textOf two}"
    ++ checkEq (comments.map fun c => (str c "body", c.getObjValD "start_line" |>.compress))
        #[(some "Generalise this.", "2")] "is a comment on its lines"
    ++ checkEq (str (bodyJson two) "status") (some "draft") "the draft is the person's"
    ++ checkStatus again 409 "a note promoted is resolved"
    ++ check (after.all fun n => !(n.getObjValD "deletedAt" matches .null)) "both are"
    ++ checkEq (unreadOf two) (some 0) "and no news"

/-- In a fan-out each part writes its notes with its part; the editor writes none. -/
def aFanoutsNotes : Test := withTempDb do
  let s ← DiffReviewerTest.Editor.setup
  let naming := (str (← s.show "naming") "instructions").getD ""
  let sendAs (key : String) (notes : List String) : IO Reply := do
    let _ ← s.as key (agentReq .get "")
    s.as key (agentReq .post "/review" (noting (submission jobHead
      (DiffReviewerTest.Fanout.reviewJson "comment" s!"Of {key}." []) "\"feature\"") notes))
  let a ← sendAs "correctness" [general "Not built."]
  let b ← sendAs "default" [general "A follow-up could add the dual."]
  let c ← s.review "naming"
    [DiffReviewerTest.Fanout.commentJson 12 12 "Call it widget_comm." "naming" "nit"]
  Workers.tick s.svc
  let shown ← s.show
  let editor := (str shown "instructions").getD ""
  let edit := DiffReviewerTest.Editor.editBody <|
    (arr (shown.getObjValD "merged") "comments").toList.map fun c =>
      DiffReviewerTest.Editor.entry ((str c "id").getD "") "keep"
  let refused ← s.submit (noting edit [general "Mine."])
  let done ← s.submit edit
  let notes ← notesOf s.st s.id
  return checkStatus a 200 s!"a category's notes: {textOf a}"
    ++ checkStatus b 200 s!"the general one's: {textOf b}"
    ++ checkStatus c 200 s!"a part with none: {textOf c}"
    ++ check (has naming "write only what your category, `naming`, covers")
        "a category is told its part"
    ++ check (!has editor "# Notes for the operator") "the editor is not told to write"
    ++ checkStatus refused 400 "the editor's notes"
    ++ checkStatus done 200 "an edit without"
    ++ checkEq ((notes.toList.map (str · "part")).mergeSort (fun x y => x.getD "" ≤ y.getD ""))
        [some "correctness", some "general"] "each with its part"
    ++ check (notes.all (str · "jobId" == some s.id)) "on the job"

/-- The inbox row of a pull request says what agents wrote on its reviews the operator has not seen,
    until they were shown it. -/
def theInboxSays : Test := withTempDb do
  let st ← DiffReviewerTest.AgentVerdict.inboxOf 2
  DiffReviewerTest.AgentVerdict.addJob 1 "a1" "draft" (now := "comment")
    (revisions := [("agent", DiffReviewerTest.AgentVerdict.stored "comment")])
  DiffReviewerTest.AgentVerdict.addJob 2 "a2" "draft" (now := "comment")
    (revisions := [("agent", DiffReviewerTest.AgentVerdict.stored "comment")])
  let note : Notes.Note :=
    { id := "n1", owner := "acme", name := "widgets", prNumber := 1, jobId := "a1"
    , headSha := some headA, scope := "all", body := "Not built.", anchor := none, runJob := none
    , createdAt := "2026-01-01T00:00:00Z", deletedAt := none, byAgent := true
    , authorRun := some "a1" }
  Store.run <| HasModel.save note.toRow
  let unread : IO (List Json) := do
    let items := arr (bodyJson (← route st (req .get "/api/v1/inbox"))) "items"
    return [1, 2].map fun n => ((items.find? fun i =>
      (i.getObjValAs? Nat "number").toOption == some n).map (·.getObjValD "unreadNotes")).getD .null
  let before ← unread
  let seen ← route st (req .post "/api/v1/jobs/a1/notes/seen"
    "{\"replies\": [], \"notes\": [\"n1\"]}")
  let after ← unread
  return checkEq (before.map (·.compress)) ["1", "0"] "the row with the note says so"
    ++ checkStatus seen 200 "the note is shown"
    ++ checkEq (after.map (·.compress)) ["0", "0"] "and is news no more"

/-- A database from before agents' notes, at migration 28, opens, its notes the operator's. -/
def migratedFrom28 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 28) 0
    let db ← read
    SQLite.exec db "INSERT INTO agent_note (id, owner, name, pr_number, job_id, head_sha, scope, \
body, run_job, created_at, deleted_at) VALUES ('n1', 'acme', 'widgets', 7, 'j1', NULL, \
'all', 'Look.', NULL, '2026-01-01T00:00:00Z', NULL)"
  let notes ← Store.run (Notes.ofPullIn "acme" "widgets" 7)
  return checkEq (notes.map fun n => (n.body, n.byAgent, n.unread)) #[("Look.", false, false)]
    "the note as it was, the operator's"

def all : List (String × Test) :=
  [("aRunsNotes", aRunsNotes),
   ("theirOwnShare", theirOwnShare),
   ("theShareIsCheckedAsWritten", theShareIsCheckedAsWritten),
   ("promoted", promoted),
   ("aFanoutsNotes", aFanoutsNotes),
   ("theInboxSays", theInboxSays),
   ("theMigrationFrom0028", migratedFrom28)]

end DiffReviewerTest.AgentNotes