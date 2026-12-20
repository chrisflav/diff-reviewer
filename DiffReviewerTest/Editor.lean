import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Fanout
import DiffReviewerTest.FakeGit

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Fanout (asJob commentJson reviewJson subRunsOf strOf has str?)

/-!
# The editor of a fan-out, against fakes

The repository of `DiffReviewerTest.Fanout`, whose `feature` type also sets `edit: true`: once its
three sub-runs are in, a fourth, the editor, is queued with their merge, and the draft is what it
keeps. What it may submit, each rule on its own; every way the sub-runs and the editor may end;
what it costs; whose checks a suggestion is judged by after an edit, and once a person put it
back; and what it is told.
-/

namespace DiffReviewerTest.Editor

/-- `Fanout.fanoutRubric`, whose `feature` type is edited too. -/
def editRubric : String :=
  DiffReviewerTest.Fanout.fanoutRubric.replace "\"fanout\": true" "\"fanout\": true, \"edit\": true"

/-- A repository under `editRubric`, and its job fanned out. -/
structure Setup where
  gh   : FakeGitHub
  orch : FakeOrchestra
  svc  : Workers.Services
  st   : State
  id   : String

/-- `repo` is what the repository is registered with, beside its mode and fixed type. -/
def setup (repo : String := "") (limits : Workers.Limits := {}) : IO Setup := do
  let gh ← FakeGitHub.new #[pull7 jobHead, { pull7 jobHead with number := 8 }]
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some gh.client) (some orch.client) (fun _ => pure ()) limits
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" editRubric
  let _ ← route st (req .put "/api/v1/repos/acme/widgets"
    s!"\{\"mode\": \"staged\", \"prType\": \"feature\"{repo}}")
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{jobHead}\"}")
  let id := (field job "id").getD ""
  Workers.queuePending svc
  return { gh, orch, svc, st, id }

/-- A request of the sub-run `key` of the job. -/
def Setup.as (s : Setup) (key : String) (r : Req) : IO Reply :=
  route s.st (asJob r s!"{s.id}.{key}")

/-- The sub-run `key` reads the job, and submits a review of `comments`. -/
def Setup.review (s : Setup) (key : String) (comments : List String)
    (decision := "comment") : IO Reply := do
  let _ ← s.as key (agentReq .get "")
  s.as key (agentReq .post "/review"
    (submission jobHead (reviewJson decision s!"Of {key}." comments) "\"feature\""))

/-- What the three sub-runs say: a comment on line 4 twice in other words, and two more. -/
def Setup.reviewAll (s : Setup) : IO Unit := do
  let _ ← s.review "default" [commentJson 4 4 "This is off by one." "naming" "minor"]
  let _ ← s.review "correctness" [
    commentJson 4 5 "The bound should be n + 1." "correctness" "major",
    commentJson 9 9 "Wrong." "correctness" "nit"]
  let _ ← s.review "naming" [commentJson 12 12 "Call it widget_comm." "naming" "nit"]

def Setup.job (s : Setup) : IO Json :=
  return bodyJson (← route s.st (req .get s!"/api/v1/jobs/{s.id}"))

/-- The editor's `agent show`. -/
def Setup.show (s : Setup) (key := "editor") : IO Json :=
  return bodyJson (← s.as key (agentReq .get ""))

private def arr (j : Json) (path : List String) : List Json :=
  let at_ := path.foldl (fun (j : Json) k => j.getObjValD k) j
  (at_.getArr?.toOption.getD #[]).toList

/-- The ids of the merged review `shown` has, by the first line of each comment. -/
private def idAt (shown : Json) (line : Nat) (key : String := "default") : String :=
  ((arr shown ["merged", "comments"]).find? fun c =>
    (c.getObjValAs? Nat "start_line").toOption == some line &&
      (line != 4 || strOf c "subRun" == some key)).bind (strOf · "id") |>.getD "?"

def entry (id action : String) (rest : String := "") : String :=
  s!"\{\"id\": \"{id}\", \"action\": \"{action}\"{rest}}"

def editBody (entries : List String) (decision := "comment") (summary := "One thing matters.") :
    String :=
  s!"\{\"headSha\": \"{jobHead}\", \"edit\": \{\"summary\": \"{summary}\", \"decision\": \
\"{decision}\", \"comments\": [{", ".intercalate entries}]}}"

/-- The edit of `Setup.reviewAll`: the default's comment merged into the correctness one, the
    comment that only says "Wrong." dropped, the other two kept. -/
def edit (shown : Json) : String :=
  editBody [entry (idAt shown 12) "keep",
    entry (idAt shown 4) "merge" s!", \"into\": \"{idAt shown 4 "correctness"}\", \"reason\": \
\"The same bound.\"",
    entry (idAt shown 4 "correctness") "keep",
    entry (idAt shown 9) "drop" ", \"reason\": \"It does not say what is wrong.\""]

def Setup.submit (s : Setup) (body : String) (key := "editor") : IO Reply :=
  s.as key (agentReq .post "/review" body)

private def statuses (job : Json) : List (Option String) :=
  (arr job ["subRuns"]).map (strOf · "status")

private def linesOf (job : Json) : List Nat :=
  (arr job ["review", "comments"]).filterMap fun c =>
    (c.getObjValAs? Nat "start_line").toOption

/-- `edit` is read, written and shown in a proposal's diff as `fanout` is, plans one run more, and
    does nothing on its own; its key is no category's; an unknown key is kept as it was, which is
    what an older platform does with `edit`. -/
def theEditorIsPlanned : Test := do
  let some doc := (Json.parse editRubric).toOption.bind (fun j => (Rubric.ofJson j).toOption)
    | return #["the rubric does not read"]
  let off := { doc with prTypes := doc.prTypes.map fun t => { t with edit := false } }
  let alone := { off with edit := true }
  let wide := { alone with fanout := true }
  let files := RubricFiles.parseDir (RubricFiles.render { doc with edit := true } "")
  let errorsOf (path content : String) := match RubricFiles.parseDir [{ path, content }] with
    | .error es => es.toList.map RubricFiles.FileError.render
    | .ok _ => []
  -- What an older platform makes of a key it does not know, on a key this one does not.
  let future := RubricFiles.parseDir
    [{ path := "types/x.md", content := "---\nlater: true\n---\n" }]
  let kept := (future.toOption.bind fun p => p.rubric.prTypes.head?).map (·.extra.map (·.1))
  let sizes := RubricCli.sizeLines "acme/widgets" doc (doc.runSizes "")
  let plan (d : Rubric) := (d.fanoutPlan (some "feature")).map fun p => (p.edit, p.reviews, p.size)
  return checkEq (plan doc) (some (true, 3, 4)) "three reviews and the editor"
    ++ checkEq (plan off) (some (false, 3, 3)) "without it, three"
    ++ checkEq (plan alone) (some (true, 3, 4)) "the document's, for a type that fans out"
    ++ check ((alone.fanoutPlan none).isNone) "on its own it fans nothing out"
    ++ checkEq ((wide.fanoutPlan none).map (·.size)) (some 5) "the document's fan-out, edited"
    ++ check ((Rubric.ofJson doc.toJson).toOption == some doc) "it survives a round trip"
    ++ check (!has off.toJson.compress "\"edit\"") "and is written only when on"
    ++ check ((files.toOption.map (·.rubric)) == some { doc with edit := true })
      "and through the files"
    ++ checkEq (errorsOf "rubric.md" "---\nedit: yes\n---\n")
      ["rubric.md:2: 'edit' must be true or false"] "checked in rubric.md"
    ++ checkEq (errorsOf "types/x.md" "---\nedit: 1\n---\n")
      ["types/x.md:2: 'edit' must be true or false"] "and in a type"
    ++ checkEq kept (some ["later"]) "a key not known is kept"
    ++ check (sizes.any (·.endsWith "; fans out to 3 runs, then 1 editor"))
      s!"rubrics check counts it: {sizes}"
    ++ checkEq (str? (diffJson off doc) ["typesChanged"]) (some "[{\"categoriesAdded\":[],\
\"categoriesChanged\":[],\"categoriesRemoved\":[],\"concerns\":null,\"description\":null,\
\"edit\":{\"after\":true,\"before\":false},\"fanout\":null,\"name\":\"feature\",\
\"references\":null,\"rubric\":null}]") "a type whose edit alone changed is changed"
    ++ checkEq (str? (diffJson off alone) ["edit", "after"]) (some "true") "and the document's"
    ++ checkEq (DiffReviewer.Fanout.keysOf ["Editor", "editor", "naming"])
      ["default", "editor-2", "editor-3", "naming"] "its key is no category's"

/-- What the editor may submit, each rule on its own. -/
def theEditIsChecked : Test := do
  let c (id file : String) (sev : Severity) : InlineComment :=
    { file, range := { startLine := 4, endLine := 4 }, body := "x", suggestion := none
    , id := some id, severity := some sev }
  let merged : Review := { decision := .requestChanges, body := "", comments :=
    [c "a" "A.lean" .major, c "b" "A.lean" .nit, c "z" "B.lean" .nit] }
  let state : Edit.State := { merged, origins := [("a", "naming")] }
  let sub (entries : List String) (decision := "comment") (summary := "S.") :
      Except String Review := do
    let j ← Json.parse (editBody entries decision summary)
    state.check (← Edit.Submission.ofJson (j.getObjValD "edit"))
  let because := ", \"reason\": \"why\""
  let (a, b, z) := (entry "a" "keep", entry "b" "keep", entry "z" "keep")
  let long (n : Nat) := s!", \"reason\": \"{String.ofList (List.replicate n 'x')}\""
  let refused (what words : String) (r : Except String Review) : Array String := match r with
    | .ok _ => #[s!"{what}: accepted"]
    | .error e => check (has e words) s!"{what}: refused with '{e}'"
  let ids (r : Except String Review) := r.toOption.map (·.comments.filterMap (·.id))
  let failed := { state with notReviewed := ["naming"] }
  let approving : Edit.Submission :=
    { summary := "", decision := .approve
    , entries := ["a", "b", "z"].map ({ id := ·, action := .keep }) }
  return checkEq (ids (sub [z, a, b])) (some ["a", "b", "z"]) "all kept, in the review's order"
    ++ check ((sub [a, b, z]).toOption.map (·.comments) == some merged.comments) "unchanged"
    ++ checkEq (ids (sub [a, entry "b" "merge" s!", \"into\": \"a\"{because}", z]))
      (some ["a", "z"]) "one merged"
    ++ checkEq (ids (sub [a, entry "b" "drop" (long 300), z])) (some ["a", "z"])
      "a reason of 300 characters"
    ++ refused "one left out" "no entry for 'b', 'z'" (sub [a])
    ++ refused "one twice" "'a': more than one entry" (sub [a, a, b, z])
    ++ refused "one that is not there" "no comment 'q'" (sub [a, b, z, entry "q" "keep"])
    ++ refused "an action not known" "unknown action 'edit'" (sub [a, b, entry "z" "edit"])
    ++ refused "a drop without a reason" "give a 'reason'" (sub [a, b, entry "z" "drop"])
    ++ refused "a blank one" "give a 'reason'"
      (sub [a, b, entry "z" "drop" ", \"reason\": \"  \""])
    ++ refused "a merge without a reason" "give a 'reason'"
      (sub [a, entry "b" "merge" ", \"into\": \"a\"", z])
    ++ refused "a reason too long" "at most 300" (sub [a, entry "b" "drop" (long 301), z])
    ++ refused "a merge into nothing" "'into'" (sub [a, entry "b" "merge" because, z])
    ++ refused "a merge into itself" "into itself"
      (sub [a, entry "b" "merge" s!", \"into\": \"b\"{because}", z])
    ++ refused "a merge into none of them" "no comment of the merged review"
      (sub [a, entry "b" "merge" s!", \"into\": \"q\"{because}", z])
    ++ refused "a merge into one dropped" "a comment you keep"
      (sub [entry "a" "drop" because, entry "b" "merge" s!", \"into\": \"a\"{because}", z])
    ++ refused "a merge across files" "another file"
      (sub [a, b, entry "z" "merge" s!", \"into\": \"a\"{because}"])
    ++ refused "a keep with 'into'" "'into' is for"
      (sub [a, entry "b" "keep" ", \"into\": \"a\"", z])
    ++ check (sub [a, b, z] "request_changes" matches .ok _) "a major supports requesting changes"
    ++ refused "a request for changes over nits" "no comment you keep is a major"
      (sub [entry "a" "drop" because, b, z] "request_changes")
    ++ check (sub [a, b, z] "approve" matches .ok _) "an approval"
    ++ refused "an approval, part unreviewed" "naming" (failed.check approving)
    ++ refused "a decision not known" "'decision' must be" (sub [a, b, z] "reject")
    ++ refused "a comment that says nothing" "says nothing"
      (sub [entry "a" "drop" because, entry "b" "drop" because, entry "z" "drop" because]
        (summary := " "))
    ++ check ((Edit.State.ofJsonString state.toJson.compress).toOption == some state)
      "what is kept of it reads back"
    ++ check (Agent.parseSubmission (editBody [a, b, z]) matches .ok _) "agent submit sends an edit"
    ++ check (Agent.parseSubmission s!"\{\"headSha\": \"{jobHead}\", \"edit\": \{}}"
      matches .error _) "and refuses one without a decision before it is sent"

/-- The whole way: the editor waits for the sub-runs, is queued once the last is in, reads their
    merge, and its edit is the job's draft — the agent's one revision — with what it left out kept
    beside it, and nothing posted. The steps between are in the database: a server started anew
    between any two goes on. -/
def anEditIsTheDraft : Test := withTempDb do
  let s ← setup
  let fanned ← s.job
  let early ← s.as "editor" (agentReq .get "")
  let _ ← s.review "default" [commentJson 4 4 "This is off by one." "naming" "minor"]
  let half ← s.job
  let s := { s with st := ← State.new cfg s.svc }
  s.reviewAll
  let ready ← s.job
  let queued ← s.orch.queued.get
  let some q := queued[3]? | return #["the editor was not queued"]
  let s := { s with st := ← State.new cfg s.svc }
  let given := ((← Fanout.current s.id).findSome? (·.edit?)).map
    (·.merged.comments.filterMap (·.id)) |>.getD []
  let before ← s.submit (editBody (given.map (entry · "keep")))
  let shown ← s.show
  let reading ← s.job
  let notAReview ← s.submit (submission jobHead (reviewJson "comment" "x" []) "\"feature\"")
  let partly ← s.submit (editBody [entry (idAt shown 4) "keep"])
  let otherHead ← s.submit ((edit shown).replace jobHead headB)
  let submitted ← s.submit (edit shown)
  let again ← s.submit (edit shown)
  let job ← s.job
  let revisions ← Platform.revisions s.id
  let comment (k : String) (i : Nat) := ((arr job ["edited", k])[i]?).getD .null
  let instructions := (strOf shown "instructions").getD ""
  return checkEq ((arr fanned ["subRuns"]).map fun r => (strOf r "key", strOf r "status"))
      [(some "default", some "queued"), (some "correctness", some "queued"),
       (some "naming", some "queued"), (some "editor", some "waiting")] "it waits"
    ++ checkStatus early 404 "and is not run yet"
    ++ checkEq ((statuses half).getLast?) (some (some "waiting")) "until every sub-run is in"
    ++ check (str? half ["edited"] == some "null" && str? ready ["edited"] == some "null")
      "nothing edited yet"
    ++ checkEq (strOf ready "status") (some "running") "the job has no draft before the edit"
    ++ checkEq ((statuses ready).getLast?) (some (some "queued")) "then it is queued"
    ++ checkEq queued.size 4 "once"
    ++ checkEq (q.externalId, q.issueNumber, q.checkout.map (·.commit))
      (s!"{s.id}.editor", some 7, some jobHead) "as the job's other runs are"
    ++ check (has q.prompt s!"agent show acme/widgets 7 --job {s.id}.editor" &&
        has q.prompt "Edit the review of pull request #7" && has q.prompt "keep it")
      "its prompt"
    ++ check (!has q.prompt "Pick the pull request type" && !has q.prompt "general review")
      "which asks for no review"
    ++ check (has q.goal "accepted the edit of a review") "its goal"
    ++ checkStatus before 409 "a submission before it read anything"
    ++ checkEq ((arr shown ["merged", "comments"]).map (strOf · "subRun"))
      [some "default", some "correctness", some "correctness", some "naming"]
      "each comment with the sub-run that wrote it"
    ++ check ((arr shown ["merged", "comments"]).all fun c => (strOf c "id").isSome &&
        (strOf c "severity").isSome && (strOf c "category").isSome && strOf c "check" == none)
      "its id, severity and category, and no check where none is made"
    ++ check (((str? shown ["merged", "summary"]).map (has · "**naming.** Of naming.")).getD false)
      "the summaries"
    ++ checkEq (str? shown ["merged", "notReviewed"]) (some "[]") "no sub-run missing"
    ++ checkEq (str? shown ["subRun", "key"]) (some "\"editor\"") "which run it is"
    ++ check (has instructions "# Editing a review" &&
        has instructions "When you are unsure whether a comment is right or useful, keep it." &&
        has instructions "Be careful.") "how to edit, with the repository's rubric"
    ++ check (!has instructions "# Reviewing a pull request" &&
        !has instructions "This review's scope" && !has instructions "try-lean")
      "not how to review, nor of builds where none is checked"
    ++ checkEq ((statuses reading).getLast?) (some (some "running")) "it runs once it reads"
    ++ checkStatus notAReview 400 "a review is no edit"
    ++ checkStatus partly 400 "an edit of one comment of four"
    ++ checkStatus otherHead 409 "an edit of another head"
    ++ checkStatus submitted 200 "the edit"
    ++ checkEq (field submitted "status") (some "draft") "makes the draft"
    ++ checkStatus again 404 "once"
    ++ checkEq (linesOf job) [4, 12] "the comments kept, in the merge's order"
    ++ checkEq ((arr job ["review", "comments"]).map (strOf · "id"))
      [some (idAt shown 4 "correctness"), some (idAt shown 12)] "under their ids"
    ++ checkEq ((arr job ["review", "comments"]).map (strOf · "body"))
      [some "The bound should be n + 1.", some "Call it widget_comm."] "as they were written"
    ++ checkEq (str? job ["review", "body"], str? job ["review", "decision"])
      (some "\"One thing matters.\"", some "\"comment\"") "its summary and decision"
    ++ checkEq (strOf (comment "dropped" 0) "action", strOf (comment "dropped" 0) "reason",
        strOf (comment "dropped" 0) "subRun", str? (comment "dropped" 0) ["comment", "body"])
      (some "drop", some "It does not say what is wrong.", some "correctness", some "\"Wrong.\"")
      "what it dropped, and why"
    ++ checkEq (strOf (comment "merged" 0) "into", str? (comment "merged" 0) ["comment", "body"])
      (some (idAt shown 4 "correctness"), some "\"This is off by one.\"")
      "what it merged, and where"
    ++ checkEq (str? job ["edited", "error"]) (some "null") "no failure"
    ++ checkEq ((arr job ["subRuns"]).getLast?.bind (str? · ["comments"])) (some "2") "two kept"
    ++ checkEq (revisions.map (·.author)) #["agent"] "the edited review is the agent's one revision"
    ++ checkEq (← s.gh.posted.get).size 0 "nothing posted"

/-- Let the runs of `entries` end without a submission, and what follows be done. -/
private def Setup.failRuns (s : Setup) (entries : List String) : IO Unit := do
  for e in entries do s.orch.set e "failed"
  Workers.followSubRuns s.svc
  Workers.queueRetries s.svc

/-- With a sub-run failed, the editor goes over the others' and is told which is missing: it may
    not approve. With all of them failed, or no comment among them, there is no editor. -/
def theEditorNeedsComments : Test := withTempDb do
  let one ← setup
  one.failRuns ["e1"]
  one.failRuns ["e3"]
  let _ ← one.review "default" [commentJson 4 4 "Off." "naming" "nit"] "approve"
  let _ ← one.review "naming" [] "approve"
  let shown ← one.show
  let keep := [entry (idAt shown 4) "keep"]
  let approve ← one.submit (editBody keep "approve")
  let comment ← one.submit (editBody keep)
  return checkEq (str? shown ["merged", "notReviewed"]) (some "[\"correctness\"]")
      "it is told which sub-run failed"
    ++ checkStatus approve 400 "and may not approve"
    ++ checkStatus comment 200 "but comment"
    ++ checkEq (field comment "status") (some "draft") "the draft, with a sub-run failed"
    ++ (← withTempDb do
      let all ← setup
      all.failRuns ["e0", "e1", "e2"]
      all.failRuns ["e3", "e4", "e5"]
      let job ← all.job
      return checkEq (strOf job "status") (some "failed") "every sub-run failed: so did the job"
        ++ checkEq ((statuses job).getLast?) (some (some "skipped")) "with no editor"
        ++ checkEq (← all.orch.queued.get).size 6 "which was not queued"
        ++ check (!has ((strOf job "error").getD "") "editor") "nor blamed")
    ++ (← withTempDb do
      let none_ ← setup
      let _ ← none_.review "default" [] "approve"
      let _ ← none_.review "correctness" [] "approve"
      let last ← none_.review "naming" [] "approve"
      let job ← none_.job
      return checkEq (field last "status") (some "draft") "no comment: the draft at once"
        ++ checkEq (str? job ["review", "decision"]) (some "\"approve\"") "the merge"
        ++ checkEq ((statuses job).getLast?) (some (some "skipped")) "with nothing to edit"
        ++ checkEq (str? job ["edited"]) (some "null") "and nothing edited"
        ++ checkEq (← none_.orch.queued.get).size 3 "no editor queued")

/-- An editor whose run ends without a submission is run once more; after that the merge is the
    draft, as it was shown, and the job says why. -/
def theEditorFails : Test := withTempDb do
  let s ← setup
  s.reviewAll
  let shown ← s.show
  s.failRuns ["e3"]
  let retried ← s.job
  let queued ← s.orch.queued.get
  let shownAgain ← s.show "editor.2"
  s.orch.set "e4" "done"
  Workers.followSubRuns s.svc
  let job ← s.job
  let late ← s.submit (edit shown)
  return checkEq (queued[4]?.map (·.externalId)) (some s!"{s.id}.editor.2") "run once more"
    ++ checkEq (strOf retried "status") (some "running") "the job waiting for it"
    ++ check ((arr retried ["subRuns"]).getLast?.any fun r => (strOf r "status") == some "queued")
      "queued again"
    ++ checkEq (str? shownAgain ["merged"]) (str? shown ["merged"]) "shown the same merge"
    ++ checkEq (strOf job "status") (some "draft") "then the merge is the draft"
    ++ checkEq (linesOf job) [4, 4, 9, 12] "every comment of it"
    ++ checkEq ((arr job ["review", "comments"]).map (strOf · "id"))
      ((arr shown ["merged", "comments"]).map (strOf · "id")) "under the ids it was shown"
    ++ check (((strOf (job.getObjValD "edited") "error").map
      (has · "without submitting an edit")).getD false) "the job says the editor failed"
    ++ checkEq (strOf job "error") none "which is no failure of the job's"
    ++ checkStatus late 404 "a submission after that is too late"

/-- The editor's first run, given up on, submits after the second was queued: its edit is taken, and
    the second cancelled. -/
def aReplacedEditorMaySubmit : Test := withTempDb do
  let s ← setup
  s.reviewAll
  let shown ← s.show
  s.failRuns ["e3"]
  let late ← s.submit (edit shown)
  let job ← s.job
  return checkStatus late 200 "the late edit"
    ++ checkEq (linesOf job) [4, 12] "is the draft"
    ++ checkEq (← s.orch.cancelled.get) #["e4"] "and the run that replaced it is cancelled"

/-- A job made stale while its editor waits, or runs, takes the editor with it; the edit is then
    refused. A checkout orchestra refuses the editor fails it alone, not the review. -/
def theEditorGoesWithItsJob : Test := withTempDb do
  let s ← setup ", \"autoReview\": true"
  s.reviewAll
  let shown ← s.show
  s.gh.pulls.set #[pull7 headB]
  Workers.discover s.svc
  let job ← s.job
  let late ← s.submit (edit shown)
  return checkEq (strOf job "status") (some "stale") "the pull request moved on"
    ++ checkEq ((statuses job).getLast?) (some (some "cancelled")) "its editor with it"
    ++ check ((← s.orch.cancelled.get).contains "e3") "and its run"
    ++ checkStatus late 404 "its edit is not taken"
    ++ checkEq (str? job ["review"]) (some "null") "nor anything drafted"
    ++ (← withTempDb do
      let s ← setup ", \"autoReview\": true"
      s.gh.pulls.set #[pull7 headB]
      Workers.discover s.svc
      return checkEq ((statuses (← s.job)).getLast?) (some (some "cancelled"))
        "an editor that waits, too")
    ++ (← withTempDb do
      let s ← setup
      let refusing : Orchestra.Client := { s.orch.client with
        queue := fun r => do
          if r.externalId.endsWith ".editor" then
            return .error (.refused s!"orchestra answered 400: {isolateRefusal}")
          s.orch.client.queue r }
      let svc : Workers.Services := { s.svc with orchestra := some refusing }
      let s := { s with svc, st := ← State.new cfg svc }
      s.reviewAll
      Workers.followSubRuns s.svc
      let job ← s.job
      return checkEq (strOf job "status") (some "draft") "a checkout refused the editor alone"
        ++ checkEq (linesOf job).length 4 "leaves the merge"
        ++ check (((strOf (job.getObjValD "edited") "error").map (has · "refused")).getD false)
          "and says so")

/-- An orchestra that does not answer when the last sub-run submits loses nothing: the editor is
    queued on a later pass. -/
def theEditorIsQueuedLater : Test := withTempDb do
  let s ← setup
  let down ← IO.mkRef true
  let flaky : Orchestra.Client := { s.orch.client with
    queue := fun r => do
      if ← down.get then return .error (.failed "orchestra is down")
      s.orch.client.queue r }
  let svc : Workers.Services := { s.svc with orchestra := some flaky }
  let s := { s with svc, st := ← State.new cfg svc }
  s.reviewAll
  let waiting ← s.job
  down.set false
  Workers.queueRetries s.svc
  let queued ← s.job
  return checkEq ((statuses waiting).getLast?) (some (some "pending")) "to be queued"
    ++ checkEq (strOf waiting "status") (some "running") "the job with it"
    ++ checkEq ((statuses queued).getLast?) (some (some "queued")) "and then queued"

/-- The editor is charged when the review fans out: it counts against the day's cap and
    `maxFanout` from then on, waiting or not, so its review never stops for want of it; its second
    run is charged as any, and past the cap the merge is the draft. -/
def theEditorIsCharged : Test := withTempDb do
  let s ← setup (limits := { maxJobsPerDay := 4 })
  let spend := Fanout.reviewSpend "acme" "widgets" "2000-01-01T00:00:00Z"
  let fanned ← spend
  let job8 ← route s.st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 8, \"headSha\": \"{jobHead}\"}")
  Workers.queuePending s.svc
  let some waiting ← Platform.findJob ((field job8 "id").getD "") | return #["no second job"]
  s.reviewAll
  let edited ← spend
  let _ ← s.show
  s.failRuns ["e3"]
  let job ← s.job
  return checkEq fanned 4 "three reviews and the editor, charged at once"
    ++ checkEq waiting.statusRaw "pending" "which leaves no room for another job"
    ++ checkEq edited 5 "queueing it costs nothing more (the second job counts one)"
    ++ checkEq (← s.orch.queued.get).size 4 "its second run, past the cap, is not made"
    ++ checkEq (strOf job "status", (linesOf job).length) (some "draft", 4) "the merge is the draft"
    ++ check (((strOf (job.getObjValD "edited") "error").map
      (has · "--max-jobs-per-day")).getD false) "and the job says why"
    ++ (← withTempDb do
      let s ← setup (limits := { maxJobsPerDay := 3 })
      return checkEq (strOf (← s.job) "status", (← s.orch.queued.get).size) (some "pending", 0)
        "a day with room for the reviews alone: the job waits, whole")
    ++ (← withTempDb do
      let s ← setup ", \"maxFanout\": 3"
      let job ← s.job
      return checkEq (strOf job "status") (some "failed") "a maxFanout of three"
        ++ check (((strOf job "error").map (has · "and the editor")).getD false) "and why")

private def sugg (line : Nat) (text category : String) (body := "Fix it.") : String :=
  s!"\{\"file\": \"A.lean\", \"start_line\": {line}, \"end_line\": {line}, \"body\": \"{body}\", \
\"suggestion\": \"{text}\", \"category\": \"{category}\", \"severity\": \"minor\"}"

private def fetched (code : Nat := 0) : Req :=
  agentReq .post "/outcomes" s!"\{\"kind\": \"fetch-build\", \"exitCode\": {code}, \
\"durationMs\": 1, \"errorClass\": \"ok\", \"hashesSuggestions\": true}"

private def tried (line : Nat) (text : String) (code : Nat) : Req :=
  agentReq .post "/outcomes" s!"\{\"kind\": \"try-suggestion\", \"exitCode\": {code}, \
\"durationMs\": 1, \"suggestionHash\": \"{Outcome.suggestionHash "A.lean" line line text}\"}"

/-- Each suggestion's status on the job, by its line. -/
private def verdicts (job : Json) : List (Nat × String) :=
  (arr job ["checks", "suggestions"]).map fun v =>
    ((v.getObjValAs? Nat "startLine").toOption.getD 0, (strOf v "status").getD "")

/-- The editor is shown what each suggestion's check came to; in its draft each is still judged by
    the checks of the sub-run that wrote it, whatever the editor ran itself; and one it dropped,
    put back by a person through the review's PUT, has its status again — unless they changed it. -/
def checksSurviveTheEdit : Test := withTempDb do
  let s ← setup ", \"checkSuggestions\": true"
  for k in ["default", "correctness", "naming"] do let _ ← s.as k (agentReq .get "")
  let _ ← s.as "default" (fetched 1)
  for k in ["correctness", "naming"] do let _ ← s.as k fetched
  let _ ← s.as "correctness" (tried 4 "good" 0)
  let _ ← s.as "naming" (tried 8 "bad" 1)
  let _ ← s.review "default" [sugg 6 "third" "naming"]
  let _ ← s.review "correctness" [sugg 4 "good" "correctness"]
  let _ ← s.review "naming" [sugg 8 "bad" "naming", commentJson 10 10 "A name." "naming" "nit"]
  let shown ← s.show
  let _ ← s.as "editor" fetched
  let _ ← s.as "editor" (tried 8 "bad" 0)
  let because := ", \"reason\": \"why\""
  let done ← s.submit (editBody [entry (idAt shown 4 "correctness") "drop" because,
    entry (idAt shown 6) "keep", entry (idAt shown 8) "keep", entry (idAt shown 10) "keep"])
  let job ← s.job
  let back := (arr job ["edited", "dropped"]).head?.map (·.getObjValD "comment") |>.getD .null
  let put (version : Nat) (c : Json) := do
    let review := job.getObjValD "review"
    let comments := (arr review ["comments"]) ++ [c]
    route s.st (req .put s!"/api/v1/jobs/{s.id}/review" (Json.mkObj [("version", version),
      ("review", review.setObjVal! "comments" (.arr comments.toArray))]).compress)
  let version := (job.getObjValAs? Nat "version").toOption.getD 0
  let restored ← put version back
  let after ← s.job
  let changed ← put (versionOf restored) (back.setObjVal! "suggestion" "other")
  let last ← s.job
  return checkEq ((arr shown ["merged", "comments"]).map (strOf · "check"))
      [some "noBuild", some "compiled", some "failed", none]
      "each suggestion's check, as the platform has it"
    ++ check (has ((strOf shown "instructions").getD "") "agent try-lean")
      "and that it may check a claim"
    ++ checkStatus done 200 "the edit"
    ++ checkEq (verdicts job) [(6, "noBuild"), (8, "failed")] "by the sub-run that wrote each"
    ++ checkStatus restored 200 "a person puts the dropped one back"
    ++ checkEq (verdicts after) [(6, "noBuild"), (8, "failed"), (4, "compiled")] "with its status"
    ++ checkEq ((arr after ["edited", "dropped"]).length) 1 "the editor's reason is kept"
    ++ checkStatus changed 200 "and changes it"
    ++ checkEq (verdicts last) [(6, "noBuild"), (8, "failed"), (4, "edited")] "which shows"

/-- An agent run on a person's draft that is edited: what the editor kept goes into the draft, and
    the run keeps what it left out. -/
def anEditedRunOnAPersonsDraft : Test := withTempDb do
  let s ← setup
  let opened ← route s.st (req .post "/api/v1/jobs" s!"\{\"owner\": \"acme\", \"name\": \
\"widgets\", \"prNumber\": 8, \"headSha\": \"{jobHead}\", \"agent\": false}")
  let id := (field opened "id").getD ""
  let started ← route s.st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending s.svc
  let a (key : String) (r : Req) := route s.st (asJob r s!"{run}.{key}")
  for (key, comments) in [("default", []), ("naming", []), ("correctness",
      [commentJson 4 4 "Off by one." "correctness" "major",
       commentJson 9 9 "Wrong." "correctness" "nit"])] do
    let _ ← a key (agentReq .get "" (pr := 8))
    let _ ← a key (agentReq .post "/review" (submission jobHead (reviewJson "comment" "x" comments)
      "\"feature\"") (pr := 8))
  let shown := bodyJson (← a "editor" (agentReq .get "" (pr := 8)))
  let done ← a "editor" (agentReq .post "/review" (editBody
    [entry (idAt shown 4 "correctness") "keep",
     entry (idAt shown 9) "drop" ", \"reason\": \"why\""]) (pr := 8))
  let draft := bodyJson (← route s.st (req .get s!"/api/v1/jobs/{id}"))
  let ran := bodyJson (← route s.st (req .get s!"/api/v1/jobs/{run}"))
  return checkStatus done 200 "the edit"
    ++ checkEq (linesOf draft) [4] "the comment kept, in the person's draft"
    ++ checkEq (strOf ran "status") (some "merged") "the run, merged"
    ++ checkEq ((arr ran ["edited", "dropped"]).length) 1 "with what its editor dropped"

/-- A fan-out with no editor, as every one made before there were editors, is as it was. -/
def withoutAnEditor : Test := withTempDb do
  let s ← setup
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    DiffReviewerTest.Fanout.fanoutRubric
  let job8 ← route s.st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 8, \"headSha\": \"{jobHead}\"}")
  Workers.queuePending s.svc
  let job := bodyJson (← route s.st (req .get s!"/api/v1/jobs/{(field job8 "id").getD ""}"))
  return checkEq ((arr job ["subRuns"]).map (strOf · "key"))
      [some "default", some "correctness", some "naming"] "three sub-runs"
    ++ checkEq (str? job ["edited"]) (some "null") "nothing edited"

def all : List (String × Test) :=
  [("theEditorIsPlanned", theEditorIsPlanned),
   ("theEditIsChecked", theEditIsChecked),
   ("anEditIsTheDraft", anEditIsTheDraft),
   ("theEditorNeedsComments", theEditorNeedsComments),
   ("theEditorFails", theEditorFails),
   ("aReplacedEditorMaySubmit", aReplacedEditorMaySubmit),
   ("theEditorGoesWithItsJob", theEditorGoesWithItsJob),
   ("theEditorIsQueuedLater", theEditorIsQueuedLater),
   ("theEditorIsCharged", theEditorIsCharged),
   ("checksSurviveTheEdit", checksSurviveTheEdit),
   ("anEditedRunOnAPersonsDraft", anEditedRunOnAPersonsDraft),
   ("withoutAnEditor", withoutAnEditor)]

end DiffReviewerTest.Editor