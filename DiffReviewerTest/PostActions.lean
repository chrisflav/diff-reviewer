import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Runs

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Runs (openReview review comment asRun runAgent has)

/-!
# Post-review actions, against fakes

The repository lists mathlib4's two, as an example: `awaiting-author` added after a request for
changes, and "Thanks!" and `maintainer merge` commented after an approval; and a third, removing
`awaiting-author`. The fake GitHub keeps pull request 7's labels and conversation, and fails the
way a test says.
-/

namespace DiffReviewerTest.PostActions

/-- The repository's actions, as `PUT /api/v1/repos/…` takes them. -/
def mathlibActions : String :=
  "[{\"id\": \"awaiting-author\", \"name\": \"Add awaiting-author\", \"kind\": \"addLabel\", \
\"label\": \"awaiting-author\", \"trigger\": \"request_changes\"}, \
{\"id\": \"thanks\", \"name\": \"Thanks, and maintainer merge\", \"kind\": \"comment\", \
\"body\": \"Thanks!\\n\\nmaintainer merge\"}, \
{\"id\": \"unblock\", \"name\": \"Remove awaiting-author\", \"kind\": \"removeLabel\", \
\"label\": \"awaiting-author\"}]"

/-- The actions named by `ids`, as the page showed them: the list's, or for an id it does not have,
    one made up. What an approval sends. -/
def seen (ids : List String) (list : String := mathlibActions) : String :=
  let all := ((Json.parse list).toOption.bind (·.getArr?.toOption)).getD #[]
  let one (i : String) : Json :=
    (all.find? fun a => (a.getObjValAs? String "id").toOption == some i).getD
      (.mkObj [("id", i), ("name", i), ("kind", "addLabel"), ("label", i)])
  (Json.arr (ids.map one).toArray).compress

/-- How the fake answers a write of an action. -/
inductive Outcome where
  | ok
  /-- The proxy refuses it, as kleis does: `403`, in plain text. -/
  | proxyRefuses
  /-- GitHub does it, but the answer is lost. -/
  | lostAnswer
  /-- No answer, and nothing done. -/
  | noAnswer
  deriving BEq

structure Fake where
  gh : FakeGitHub
  outcome : IO.Ref Outcome
  comments : IO.Ref (Array GitHub.IssueComment)
  /-- How many writes the fake was sent: labels added or removed, and comments. -/
  writes : IO.Ref Nat
  /-- The `since` of each listing of the conversation. -/
  sinces : IO.Ref (Array (Option String))

/-- The pull request's labels, as the fake holds them. -/
def labelsOf (f : Fake) : IO (List String) := do
  return (((← f.gh.pulls.get).find? (·.number == 7)).map
    (·.labels.toList.map (·.name))).getD []

private def setLabels (f : Fake) (g : List String → List String) : IO Unit :=
  f.gh.pulls.modify fun ps => ps.map fun p =>
    if p.number == 7 then { p with labels := ((g (p.labels.toList.map (·.name))).map fun n =>
      ({ name := n, color := none, description := none } : GitHub.Label)).toArray } else p

/-- `f`'s client: the fake GitHub's, with labels and comments, answering writes as `outcome`
    says. -/
def client (f : Fake) : GitHub.Client :=
  let write {α : Type} (act : IO α) : IO (Except GitHub.Error α) := do
    f.writes.modify (· + 1)
    match ← f.outcome.get with
    | .ok => return .ok (← act)
    | .proxyRefuses =>
      return .error (.definite (GitHub.errorOf { status := 403, body := "kleis: the request \
is not allowed by the grant: no check passed\n\nrequest r1\n" }))
    | .lostAnswer =>
      let _ ← act
      return .error (.indefinite "curl: (28) Operation timed out")
    | .noAnswer => return .error (.indefinite "GitHub answered 502")
  { f.gh.client with
    diff := fun _ _ _ head => return .ok (DiffReviewerTest.Runs.diffAt head)
    addLabel := fun _ _ _ l => write (setLabels f fun ls => if ls.contains l then ls else ls ++ [l])
    removeLabel := fun _ _ _ l => do
      unless (← labelsOf f).contains l do
        return .error (.definite "GitHub answered 404: Label does not exist")
      write (setLabels f (·.erase l))
    postComment := fun _ _ _ body => write do
      let n := (← f.comments.get).size
      let c : GitHub.IssueComment :=
        { id := n, body, author := "chrisflav", url := s!"https://github.example/comment/{n}" }
      f.comments.modify (·.push c)
      return c
    listComments := fun _ _ _ since => do
      f.sinces.modify (·.push since)
      return .ok (← f.comments.get) }

/-- The fakes, the repository registered with the actions, and claims that never wait unless
    `claimSeconds` says. -/
def setUp (claimSeconds : Nat := 0) :
    IO (Workers.Services × State × FakeOrchestra × Fake) := do
  let gh ← FakeGitHub.new #[pull7 headA]
  let f : Fake := { gh, outcome := ← IO.mkRef .ok, comments := ← IO.mkRef #[]
                  , writes := ← IO.mkRef 0, sinces := ← IO.mkRef #[] }
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some (client f)) (some orch.client) (fun _ => pure ())
    { postClaimSeconds := claimSeconds }
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets"
    s!"\{\"mode\": \"staged\", \"postActions\": {mathlibActions}}")
  return (svc, st, orch, f)

/-- A person's review of pull request 7 with `decision`, approved with the actions named by
    `ids`, as the page showed them; answers the job's id and the approval. -/
def approved (st : State) (decision : String) (ids : List String) : IO (String × Reply) := do
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review decision "Looks good." [])))
  let approval ← route st (req .post s!"/api/v1/jobs/{id}/status"
    s!"\{\"status\": \"approved\", \"version\": {versionOf written}, \
\"postActions\": {seen ids}}")
  return (id, approval)

def post (st : State) (id : String) (version : Nat) : IO Reply :=
  route st (req .post s!"/api/v1/jobs/{id}/post" s!"\{\"version\": {version}}")

def retry (st : State) (id : String) (version : Nat) : IO Reply :=
  route st (req .post s!"/api/v1/jobs/{id}/actions" s!"\{\"version\": {version}}")

/-- The states of a job reply's actions, in order. -/
def statesOf (r : Reply) : List String :=
  (((bodyJson r).getObjValD "postActions").getArr?.toOption.getD #[]).toList.filterMap
    (·.getObjValAs? String "state" |>.toOption)

def actionField (r : Reply) (i : Nat) (k : String) : Option String :=
  (((bodyJson r).getObjValD "postActions").getArr?.toOption.bind (·[i]?)).bind
    (·.getObjValAs? String k |>.toOption)

/-- A repository's list is checked: a label is one the proxy can match, a comment says something,
    ids are unique, and there are at most ten. -/
def theListIsChecked : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let read ← route st (req .get "/api/v1/repos/acme/widgets")
  let put (actions : String) : IO Reply :=
    route st (req .put "/api/v1/repos/acme/widgets" s!"\{\"postActions\": {actions}}")
  let one (fields : String) : String :=
    s!"[\{\"id\": \"a\", \"name\": \"A\", {fields}}]"
  let spaced ← put (one "\"kind\": \"addLabel\", \"label\": \"awaiting author\"")
  let encoded ← put (one "\"kind\": \"removeLabel\", \"label\": \"a%2Fb\"")
  let silent ← put (one "\"kind\": \"comment\", \"body\": \"  \"")
  let control ← put (one "\"kind\": \"comment\", \"body\": \"a\\rb\"")
  let unknown ← put (one "\"kind\": \"merge\"")
  let badTrigger ← put (one "\"kind\": \"addLabel\", \"label\": \"x\", \"trigger\": \"merge\"")
  let dot ← put (one "\"kind\": \"removeLabel\", \"label\": \".\"")
  let dots ← put (one "\"kind\": \"removeLabel\", \"label\": \"..\"")
  let bidi ← put (one "\"kind\": \"comment\", \"body\": \"Thanks!\\u202e egrem\"")
  let accented ← put (one "\"kind\": \"comment\", \"body\": \"Merci, c\\u00e9tait bien.\"")
  let zeroWidth ← put (one "\"kind\": \"comment\", \"body\": \"maintainer\\u200b merge\"")
  let commentTrigger ← put
    (one "\"kind\": \"comment\", \"body\": \"Thanks!\", \"trigger\": \"approve\"")
  let twice ← put "[{\"id\": \"a\", \"name\": \"A\", \"kind\": \"addLabel\", \"label\": \"x\"}, \
{\"id\": \"a\", \"name\": \"B\", \"kind\": \"addLabel\", \"label\": \"y\"}]"
  let many ← put s!"[{", ".intercalate ((List.range 11).map fun i =>
    s!"\{\"id\": \"a{i}\", \"name\": \"A\", \"kind\": \"addLabel\", \"label\": \"x\"}")}]"
  let kept ← route st (req .put "/api/v1/repos/acme/widgets" "{\"incremental\": false}")
  let listed := ((bodyJson read).getObjValD "postActions").getArr?.toOption.getD #[]
  return checkEq (listed.map (·.getObjValAs? String "id" |>.toOption)).toList
      [some "awaiting-author", some "thanks", some "unblock"] "the list as written, in order"
    ++ checkEq ((listed[1]?).bind (·.getObjValAs? String "body" |>.toOption))
        (some "Thanks!\n\nmaintainer merge") "a comment's whole text"
    ++ checkEq ((listed[0]?).bind (·.getObjValAs? String "trigger" |>.toOption))
        (some "request_changes") "its trigger"
    ++ checkStatus spaced 400 "a label with a space"
    ++ checkStatus encoded 400 "a label the proxy would see encoded"
    ++ checkStatus silent 400 "a comment that says nothing"
    ++ checkStatus control 400 "a control character"
    ++ checkStatus unknown 400 "a kind that is none"
    ++ checkStatus badTrigger 400 "a trigger that is no decision"
    ++ checkStatus dot 400 "the label '.'"
    ++ checkStatus dots 400 "the label '..'"
    ++ checkStatus bidi 400 "a comment with a bidirectional control"
    ++ checkStatus zeroWidth 400 "a comment with a zero-width space"
    ++ checkStatus accented 400 "a comment beyond printable ASCII"
    ++ checkStatus commentTrigger 400 "a comment preselected"
    ++ checkStatus twice 400 "two actions of one id"
    ++ checkStatus many 400 "eleven actions"
    ++ checkEq (((bodyJson kept).getObjValD "postActions").getArr?.toOption.map (·.size)) (some 3)
        "a write that leaves them out keeps them"

/-- A person's review: the actions approving picks are copied onto the job and run after its post,
    in the list's order and once; a move away from approved drops them; an action the list does
    not have is refused. -/
def picksRunAfterThePost : Test := withTempDb do
  let (_, st, _, f) ← setUp
  let (id, approval) ← approved st "request_changes" ["unblock", "awaiting-author"]
  let before ← labelsOf f
  let posted ← post st id (versionOf approval)
  let after ← labelsOf f
  let again ← retry st id (versionOf posted)
  let (other, missing) ← approved st "approve" ["merge"]
  let back ← route st (req .post s!"/api/v1/jobs/{other}/status"
    (statusBody "draft" (versionOf missing)))
  let (third, picked) ← approved st "approve" ["thanks"]
  let undone ← route st (req .post s!"/api/v1/jobs/{third}/status"
    (statusBody "draft" (versionOf picked)))
  let (_, byIds) ← approved st "approve" []
  let ids ← route st (req .post s!"/api/v1/jobs/{(field byIds "id").getD ""}/status"
    s!"\{\"status\": \"approved\", \"version\": {versionOf byIds}, \"postActions\": [\"thanks\"]}")
  let onDraft ← route st (req .post s!"/api/v1/jobs/{third}/status"
    s!"\{\"status\": \"rejected\", \"version\": {versionOf undone}, \
\"postActions\": {seen ["thanks"]}}")
  return checkStatus approval 200 "approving with actions"
    ++ checkEq ((((bodyJson approval).getObjValD "postActions").getArr?.toOption.getD #[]).map
        (·.getObjValAs? String "id" |>.toOption)).toList
        [some "awaiting-author", some "unblock"] "picked, in the list's order"
    ++ checkEq (statesOf approval) ["pending", "pending"] "not run before the post"
    ++ checkEq before [] "nothing done at approval"
    ++ checkStatus posted 200 "posted"
    ++ checkEq (field posted "status") (some "posted") "the review first"
    ++ checkEq after [] "the label added, then removed, in that order"
    ++ checkEq (statesOf posted) ["done", "done"] "both done"
    ++ checkEq (← f.writes.get) 2 "one write each"
    ++ checkStatus again 200 "running them again"
    ++ checkEq (← f.writes.get) 2 "nothing done twice"
    ++ checkStatus missing 409 "an action the repository does not have"
    ++ checkStatus back 409 "and the job stays a draft"
    ++ checkEq (statesOf undone) [] "back to draft drops the picks"
    ++ checkStatus onDraft 400 "actions are picked by an approval only"
    ++ checkStatus ids 400 "actions named by their ids alone"

/-- An agent's review gets them too, and a comment carries the job's marker after its text. -/
def anAgentReviewComments : Test := withTempDb do
  let (svc, st, _, f) ← setUp
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun id .get "")
  let submitted ← route st
    (asRun id .post "/review" (submission headA (review "approve" "Fine." [])))
  let approval ← route st (req .post s!"/api/v1/jobs/{id}/status"
    s!"\{\"status\": \"approved\", \"version\": {versionOf submitted}, \
\"postActions\": {seen ["thanks"]}}")
  let posted ← post st id (versionOf approval)
  let cs ← f.comments.get
  return checkStatus posted 200 "posted"
    ++ checkEq (cs.map (·.body)).toList
        [s!"Thanks!\n\nmaintainer merge\n\n<!-- diff-reviewer job {id} -->"]
        "the text, then the marker, and nothing else"
    ++ checkEq (actionField posted 0 "url") (some "https://github.example/comment/0")
        "the comment's URL kept"
    ++ checkEq (statesOf posted) ["done"] "done"

/-- A refusal is recorded with what the proxy said, and a retry runs what failed and nothing done;
    a write whose answer is lost is found on GitHub rather than sent again; one not found waits out
    its claim, and is then sent once. -/
def failuresAreRetriedOnce : Test := withTempDb do
  let (_, st, _, f) ← setUp
  f.outcome.set .proxyRefuses
  let (id, approval) ← approved st "approve" ["awaiting-author", "thanks"]
  let posted ← post st id (versionOf approval)
  f.outcome.set .ok
  let stale ← retry st id (versionOf approval)
  let retried ← retry st id (versionOf posted)
  let writes ← f.writes.get
  -- A lost answer: the comment is there, found by its text and marker.
  let (lost, lostApproval) ← approved st "approve" ["thanks"]
  let commentsBefore := (← f.comments.get).size
  f.outcome.set .lostAnswer
  let lostPosted ← post st lost (versionOf lostApproval)
  let commentsAfter := (← f.comments.get).size
  return checkStatus posted 200 "the review is posted whatever its actions do"
    ++ checkEq (statesOf posted) ["failed", "failed"] "each failed"
    ++ check ((actionField posted 1 "error").any (has · "the GitHub proxy refused the request \
(403): kleis: the request is not allowed"))
        "with the proxy's own words, as the proxy's"
    ++ checkStatus stale 409 "a retry from a stale page"
    ++ checkEq (statesOf retried) ["done", "done"] "retried, done"
    ++ checkEq writes 4 "each sent once more"
    ++ checkEq (← labelsOf f) ["awaiting-author"] "the label"
    ++ checkEq (statesOf lostPosted) ["done"] "a lost answer, found on GitHub"
    ++ checkEq (commentsAfter - commentsBefore) 1 "and not posted again"

/-- A write that may or may not have reached GitHub keeps its claim: within the claim's window it
    is not run again, and after it, looked for first and sent once. -/
def anUnknownOutcomeWaits : Test := withTempDb do
  let (_, st, _, f) ← setUp (claimSeconds := 3600)
  f.outcome.set .noAnswer
  let (id, approval) ← approved st "approve" ["thanks"]
  let posted ← post st id (versionOf approval)
  f.outcome.set .ok
  let early ← retry st id (versionOf posted)
  let sentEarly := (← f.comments.get).size
  -- The claim's window passed: the stored claim is moved back an hour and more.
  let _ ← Platform.updateJob id fun j =>
    return { j with postActionsRaw := some (PostActions.runsToRaw (j.postActions.map fun r =>
      { r with startedAt := some "2000-01-01T00:00:00Z" })) }
  let some j ← Platform.findJob id | return #["the job is gone"]
  let late ← retry st id j.version
  let sinces ← f.sinces.get
  return checkEq (statesOf posted) ["failed"] "not known to be done"
    ++ check ((actionField posted 0 "startedAt").isSome) "the claim kept"
    ++ checkEq (statesOf early) ["failed"] "within the window, left alone"
    ++ checkEq sentEarly 0 "nothing sent"
    ++ checkEq (statesOf late) ["done"] "after it, sent"
    ++ checkEq (← f.comments.get).size 1 "once"
    ++ checkEq sinces.back? (some (some "1999-12-31T23:50:00Z"))
        "the conversation read from just before the claim, not whole"

/-- An approval sends the actions as the page showed them: one changed or gone since is refused,
    and nothing is copied onto the job that the operator did not see. -/
def aStaleListIsRefused : Test := withTempDb do
  let (_, st, _, f) ← setUp
  let shown := mathlibActions
  -- Between the page's load and the approval, the comment's text changes.
  let changed := mathlibActions.replace "maintainer merge" "maintainer merge\\nbors r+"
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" s!"\{\"postActions\": {changed}}")
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review "approve" "Fine." [])))
  let approve (picked : String) : IO Reply := route st (req .post s!"/api/v1/jobs/{id}/status"
    s!"\{\"status\": \"approved\", \"version\": {versionOf written}, \"postActions\": {picked}}")
  let stale ← approve (seen ["thanks"] shown)
  let gone ← approve (seen ["unknown"] shown)
  let fresh ← approve (seen ["thanks"] changed)
  let posted ← post st id (versionOf fresh)
  return checkStatus stale 409 "the text the page showed is not the list's any more"
    ++ check (has ((field stale "error").getD (bodyJson stale).compress) "changed since")
        "saying so"
    ++ checkStatus gone 409 "an action the list does not have"
    ++ checkStatus fresh 200 "as the list is now"
    ++ checkEq ((← f.comments.get).map (·.body)).toList
        [s!"Thanks!\n\nmaintainer merge\nbors r+\n\n<!-- diff-reviewer job {id} -->"]
        "what was approved is what was posted"
    ++ checkEq (statesOf posted) ["done"] "done"

/-- The picks are the approval's: a person's edit drops them, and an agent run merged into the
    draft after it was approved; a `direct` repository's post, which nobody approved, runs none. -/
def picksGoWithTheApproval : Test := withTempDb do
  let (svc, st, _, f) ← setUp
  let (id, approval) ← approved st "approve" ["thanks"]
  let edited ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf approval) (review "approve" "Edited." [])))
  -- A run started on the draft, the draft approved with an action, then the run's review in.
  let opened ← openReview st
  let other := (field opened "id").getD ""
  let started ← route st (req .post s!"/api/v1/jobs/{other}/runs"
    s!"\{\"version\": {versionOf opened}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun run .get "")
  let written ← route st (req .get s!"/api/v1/jobs/{other}")
  let picked ← route st (req .post s!"/api/v1/jobs/{other}/status"
    s!"\{\"status\": \"approved\", \"version\": {versionOf written}, \
\"postActions\": {seen ["thanks"]}}")
  let submitted ← route st
    (asRun run .post "/review" (submission headA (review "comment" "Hm." [])))
  let merged ← route st (req .get s!"/api/v1/jobs/{other}")
  -- Direct mode: the agent's review posted as it is in, with no action.
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"direct\"}")
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let direct := (field job "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun direct .get "")
  let _ ← route st (asRun direct .post "/review" (submission headA (review "approve" "Fine." [])))
  let directJob ← route st (req .get s!"/api/v1/jobs/{direct}")
  return checkEq (statesOf approval) ["pending"] "picked"
    ++ checkStatus edited 200 "edited after approval"
    ++ checkEq (field edited "status") (some "draft") "a draft again"
    ++ checkEq (statesOf edited) [] "the picks dropped"
    ++ checkStatus picked 200 "approved while the run works"
    ++ checkStatus submitted 200 "the run's review"
    ++ checkEq (field merged "status") (some "draft") "the merge makes it a draft"
    ++ checkEq (statesOf merged) [] "and drops the picks"
    ++ checkEq (field directJob "status") (some "posted") "a direct post"
    ++ checkEq (statesOf directJob) [] "with no action"
    ++ checkEq (← f.writes.get) 0 "nothing sent but the reviews"

/-- A stored action this build does not read is kept, shown as invalid and never run: in the
    repository's list, through a write of its other settings; on a job, through the run of the
    actions around it. -/
def whatDoesNotReadIsKept : Test := withTempDb do
  let (_, st, _, f) ← setUp
  let odd := "{\"id\": \"odd\", \"name\": \"Odd\", \"kind\": \"addLabel\", \
\"label\": \"two words\"}"
  let list := ((Json.parse mathlibActions).toOption.bind (·.getArr?.toOption)).getD #[]
  let some oddJson := (Json.parse odd).toOption | return #["the odd action is no JSON"]
  let stored := (Json.arr ((list.extract 0 1).push oddJson ++ list.extract 1 list.size)).compress
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
  for row in rows do
    Store.run <| HasModel.save { row with post_actions := some stored }
  let shown ← route st (req .get "/api/v1/repos/acme/widgets")
  let ids (r : Reply) : List String :=
    (((bodyJson r).getObjValD "postActions").getArr?.toOption.getD #[]).toList.filterMap
      (·.getObjValAs? String "id" |>.toOption)
  let invalid (r : Reply) : Array Json :=
    ((bodyJson r).getObjValD "invalidPostActions").getArr?.toOption.getD #[]
  let other ← route st (req .put "/api/v1/repos/acme/widgets"
    s!"\{\"autoReview\": false, \"version\": {versionOf shown}}")
  let after ← route st (req .get "/api/v1/repos/acme/widgets")
  let refused ← approved st "request_changes" ["odd"]
  -- On a job: an entry this build does not read, among the actions approved.
  let (id, approval) ← approved st "request_changes" ["awaiting-author"]
  let oddRun := "{\"id\": \"later\", \"kind\": \"reaction\", \"state\": \"pending\"}"
  let some oddRunJson := (Json.parse oddRun).toOption | return #["the odd run is no JSON"]
  let _ ← Platform.updateJob id fun j =>
    let runs := ((j.postActionsRaw.bind (Json.parse · |>.toOption)).bind
      (·.getArr?.toOption)).getD #[]
    return { j with postActionsRaw := some (Json.arr (#[oddRunJson] ++ runs)).compress }
  let some j ← Platform.findJob id | return #["the job is gone"]
  let posted ← post st id j.version
  let some kept ← Platform.findJob id | return #["the job is gone"]
  let retried ← retry st id kept.version
  return checkEq (ids shown) ["awaiting-author", "thanks", "unblock"] "the repository's list"
    ++ checkEq ((invalid shown).map (·.getObjValAs? Nat "index" |>.toOption)) #[some 1]
        "and the entry that does not read, in its place"
    ++ checkStatus other 200 "another setting written"
    ++ checkEq (invalid after).size 1 "the entry kept through it"
    ++ checkStatus refused.2 409 "never picked"
    ++ checkStatus approval 200 "an approval"
    ++ checkStatus posted 200 "posted"
    ++ checkEq (statesOf posted) ["done"] "the action that reads, run"
    ++ checkEq ((invalid posted).map (·.getObjValAs? Nat "index" |>.toOption)) #[some 0]
        "the other shown as invalid"
    ++ check (kept.postActionsRaw.any (has · "reaction")) "and kept as it was"
    ++ checkEq (← f.writes.get) 1 "nothing sent for it"
    ++ checkEq (statesOf retried) ["done"] "nor on a retry"
    ++ checkEq (← f.writes.get) 1 "still nothing"

def all : List (String × Test) :=
  [("theListIsChecked", theListIsChecked),
   ("picksRunAfterThePost", picksRunAfterThePost),
   ("anAgentReviewComments", anAgentReviewComments),
   ("failuresAreRetriedOnce", failuresAreRetriedOnce),
   ("anUnknownOutcomeWaits", anUnknownOutcomeWaits),
   ("aStaleListIsRefused", aStaleListIsRefused),
   ("picksGoWithTheApproval", picksGoWithTheApproval),
   ("whatDoesNotReadIsKept", whatDoesNotReadIsKept)]

end DiffReviewerTest.PostActions