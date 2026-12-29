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

The repository's triage presets, as an example: `awaiting-author` added with a request, "Thanks!"
and `maintainer merge` commented, `awaiting-author` removed, and closing as stale with a comment.
A review holds what it does after its post, taken from them by the operator or proposed by the
agent; posting the review runs them. The fake GitHub keeps pull request 7's labels, state and
conversation, and fails the way a test says.
-/

namespace DiffReviewerTest.PostActions

/-- The repository's presets, as `PUT /api/v1/repos/…` takes them. -/
def presets : String :=
  "[{\"id\": \"awaiting-author\", \"name\": \"Awaiting author\", \
\"addLabels\": [\"awaiting-author\"]}, \
{\"id\": \"thanks\", \"name\": \"Thanks, and maintainer merge\", \
\"message\": \"Thanks!\\n\\nmaintainer merge\"}, \
{\"id\": \"unblock\", \"name\": \"Remove awaiting-author\", \
\"removeLabels\": [\"awaiting-author\"]}, \
{\"id\": \"stale\", \"name\": \"Close as stale\", \"message\": \"Closing: stale.\", \
\"close\": true}]"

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
    closePull := fun _ _ _ => write do
      f.gh.pulls.modify fun ps => ps.map fun p => if p.number == 7 then { p with state := "closed" }
        else p
    postComment := fun _ _ _ body => write do
      let n := (← f.comments.get).size
      let c : GitHub.IssueComment :=
        { id := n, body, author := "chrisflav", url := s!"https://github.example/comment/{n}" }
      f.comments.modify (·.push c)
      return c
    listComments := fun _ _ _ since => do
      f.sinces.modify (·.push since)
      return .ok (← f.comments.get) }

/-- What the GitHub proxy lets through in most tests: everything the presets do. -/
def allowAll : String :=
  "{\"acme/widgets\": {\"addLabels\": [\"awaiting-author\"], \
\"removeLabels\": [\"awaiting-author\"], \
\"comments\": [\"Thanks!\\n\\nmaintainer merge\", \"Closing: stale.\"], \"close\": true}}"

/-- The fakes, the repository registered with the presets, claims that never wait unless
    `claimSeconds` says, and what the GitHub proxy allows: `allowlist`, or with none, nothing but
    the repository's actions of before (here none). -/
def setUp (claimSeconds : Nat := 0) (allowlist : Option String := some allowAll) :
    IO (Workers.Services × State × FakeOrchestra × Fake) := do
  let gh ← FakeGitHub.new #[pull7 headA]
  let f : Fake := { gh, outcome := ← IO.mkRef .ok, comments := ← IO.mkRef #[]
                  , writes := ← IO.mkRef 0, sinces := ← IO.mkRef #[] }
  let orch ← FakeOrchestra.new
  let postAllowlist := allowlist.bind fun a =>
    ((Json.parse a).bind PostActions.allowlistOfJson).toOption
  let svc ← Workers.Services.new (some (client f)) (some orch.client) (fun _ => pure ())
    { postClaimSeconds := claimSeconds, postAllowlist }
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets"
    s!"\{\"mode\": \"staged\", \"presets\": {presets}}")
  return (svc, st, orch, f)

/-- Set job `id`'s actions to `actions`, a JSON array. -/
def setActions (st : State) (id actions : String) : IO Reply :=
  route st (req .put s!"/api/v1/jobs/{id}/actions" s!"\{\"actions\": {actions}}")

/-- The entries naming presets `ids`. -/
def ofPresets (ids : List String) : String :=
  s!"[{", ".intercalate (ids.map fun i => s!"\{\"preset\": \"{i}\"}")}]"

/-- A person's review of pull request 7 with `decision`, its actions those of presets `ids`;
    answers the job's id and the job as the last write left it. -/
def drafted (st : State) (decision : String) (ids : List String) : IO (String × Reply) := do
  let opened ← openReview st
  let id := (field opened "id").getD ""
  let written ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf opened) (review decision "Looks good." [])))
  if ids.isEmpty then return (id, written)
  return (id, ← setActions st id (ofPresets ids))

/-- Post job `id` at `version`, naming the actions `seen`, or by default those it holds. -/
def post (st : State) (id : String) (version : Nat) (seen : Option String := none) : IO Reply := do
  -- The page names the actions it shows: by default those the job holds now.
  let shown ← match seen with
    | some a => pure a
    | none =>
      let r ← route st (req .get s!"/api/v1/jobs/{id}")
      pure (Json.arr (((bodyJson r).getObjValD "postActions").getArr?.toOption.getD #[])).compress
  route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {version}, \"actions\": {shown}}")

def retry (st : State) (id : String) (version : Nat) : IO Reply :=
  route st (req .post s!"/api/v1/jobs/{id}/actions" s!"\{\"version\": {version}}")

/-- The actions of a job reply, as the page shows them. -/
def actionsOf (r : Reply) : Array Json :=
  ((bodyJson r).getObjValD "postActions").getArr?.toOption.getD #[]

/-- The states of a job reply's actions, in order. -/
def statesOf (r : Reply) : List String :=
  (actionsOf r).toList.filterMap (·.getObjValAs? String "state" |>.toOption)

/-- Each action of a job reply as its kind and what it names. -/
def kindsOf (r : Reply) : List String :=
  (actionsOf r).toList.map fun a =>
    let k := (a.getObjValAs? String "kind").toOption.getD ""
    match (a.getObjValAs? String "label").toOption with
    | some l => s!"{k} {l}"
    | none => k

def actionField (r : Reply) (i : Nat) (k : String) : Option String :=
  ((actionsOf r)[i]?).bind (·.getObjValAs? String k |>.toOption)

/-- A repository's presets are checked: a label is one the proxy can match, a message is printable
    ASCII, a preset does something, ids are unique, at most twenty; `postActions` is refused. -/
def thePresetsAreChecked : Test := withTempDb do
  let (_, st, _, _) ← setUp (allowlist := none)
  let read ← route st (req .get "/api/v1/repos/acme/widgets")
  let put (ps : String) : IO Reply :=
    route st (req .put "/api/v1/repos/acme/widgets" s!"\{\"presets\": {ps}}")
  let one (fields : String) : String := s!"[\{\"id\": \"a\", \"name\": \"A\", {fields}}]"
  let spaced ← put (one "\"addLabels\": [\"awaiting author\"]")
  let encoded ← put (one "\"removeLabels\": [\"a%2Fb\"]")
  let nothing ← put (one "\"message\": \"  \"")
  let control ← put (one "\"message\": \"a\\rb\"")
  let bidi ← put (one "\"message\": \"Thanks!\\u202e egrem\"")
  let zeroWidth ← put (one "\"message\": \"maintainer\\u200b merge\"")
  let accented ← put (one "\"message\": \"Merci, c\\u00e9tait bien.\"")
  let dots ← put (one "\"addLabels\": [\"..\"]")
  let both ← put (one "\"addLabels\": [\"x\"], \"removeLabels\": [\"x\"]")
  let closeNotBool ← put (one "\"close\": \"yes\"")
  let twice ← put "[{\"id\": \"a\", \"name\": \"A\", \"close\": true}, \
{\"id\": \"a\", \"name\": \"B\", \"close\": true}]"
  let many ← put s!"[{", ".intercalate ((List.range 21).map fun i =>
    s!"\{\"id\": \"a{i}\", \"name\": \"A\", \"close\": true}")}]"
  let legacy ← route st (req .put "/api/v1/repos/acme/widgets"
    "{\"postActions\": [{\"id\": \"x\", \"name\": \"X\", \"kind\": \"addLabel\", \
\"label\": \"x\"}]}")
  let kept ← route st (req .put "/api/v1/repos/acme/widgets" "{\"incremental\": false}")
  let listed := ((bodyJson read).getObjValD "presets").getArr?.toOption.getD #[]
  return checkEq (listed.map (·.getObjValAs? String "id" |>.toOption)).toList
      [some "awaiting-author", some "thanks", some "unblock", some "stale"]
      "the presets as written, in order"
    ++ checkEq ((listed[1]?).bind (·.getObjValAs? String "message" |>.toOption))
        (some "Thanks!\n\nmaintainer merge") "a message's whole text"
    ++ checkEq ((bodyJson read).getObjValD "postAllowlist") (Json.bool false)
        "no allowlist given"
    ++ checkStatus spaced 400 "a label with a space"
    ++ checkStatus encoded 400 "a label the proxy would see encoded"
    ++ checkStatus nothing 400 "a preset that does nothing"
    ++ checkStatus control 400 "a control character"
    ++ checkStatus bidi 400 "a bidirectional control"
    ++ checkStatus zeroWidth 400 "a zero-width space"
    ++ checkStatus accented 400 "beyond printable ASCII"
    ++ checkStatus dots 400 "the label '..'"
    ++ checkStatus both 400 "a label added and removed"
    ++ checkStatus closeNotBool 400 "'close' that is no boolean"
    ++ checkStatus twice 400 "two presets of one id"
    ++ checkStatus many 400 "twenty-one presets"
    ++ checkStatus legacy 400 "'postActions', replaced by presets"
    ++ checkEq (((bodyJson kept).getObjValD "presets").getArr?.toOption.map (·.size)) (some 4)
        "a write that leaves them out keeps them"

/-- A repository of before presets: its post-review actions stand for presets of their own, and
    mathlib4 has its own beside them, less those it has already. -/
def presetsOfBefore : Test := withTempDb do
  let legacy : List PostActions.Action :=
    [{ id := "aa", name := "Add awaiting-author", kind := .addLabel, label := "awaiting-author"
     , trigger := some .requestChanges },
     { id := "merge", name := "Maintainer merge", kind := .comment
     , body := "Thanks!\nmaintainer merge" }]
  let other := PostActions.defaultPresets "acme/widgets" legacy
  let mathlib := PostActions.defaultPresets "leanprover-community/mathlib4" legacy
  let ids := mathlib.map (·.id)
  return checkEq (other.map (·.id)) ["aa", "merge"] "each action a preset"
    ++ checkEq ((other.head?).map (·.addLabels)) (some ["awaiting-author"]) "of what it did"
    ++ checkEq (ids.take 2) ["aa", "merge"] "mathlib4's of before first"
    ++ check (ids.contains "split" && ids.contains "stale" && ids.contains "zulip")
        s!"then its own: {ids}"
    ++ check (!ids.contains "maintainer-merge") "less one doing what one of before does"
    ++ checkEq (PostActions.mathlibPresets.filterMap (fun p =>
          (PostActions.Preset.ofJson p.toJson).toOption)).length
        PostActions.mathlibPresets.length "each of them valid"

/-- A person's review: its actions, taken from the presets, are kept with it, run after its post
    in their order — the comment, labels removed, labels added, the close — and once each. -/
def actionsRunAfterThePost : Test := withTempDb do
  let (_, st, _, f) ← setUp
  let (id, set) ← drafted st "request_changes" ["awaiting-author", "unblock", "stale"]
  let read ← route st (req .get s!"/api/v1/jobs/{id}")
  let edited ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf set) (review "request_changes" "Two things." [])))
  let before ← labelsOf f
  let posted ← post st id (versionOf edited)
  let after ← labelsOf f
  let state := (((← f.gh.pulls.get).find? (·.number == 7)).map (·.state)).getD ""
  let again ← retry st id (versionOf posted)
  let writes ← f.writes.get
  return checkStatus set 200 "the actions set"
    ++ checkEq (versionOf set) (versionOf read) "without a new version"
    ++ checkEq (kindsOf set) ["comment", "removeLabel awaiting-author",
        "addLabel awaiting-author", "close"] "in the order they run"
    ++ checkEq (statesOf edited) ["pending", "pending", "pending", "pending"]
        "kept through an edit"
    ++ checkEq before [] "nothing done before the post"
    ++ checkStatus posted 200 s!"posted from the draft: {String.fromUTF8! posted.body}"
    ++ checkEq (field posted "status") (some "posted") "the review first"
    ++ checkEq after ["awaiting-author"] "removed, then added"
    ++ checkEq state "closed" "and closed"
    ++ checkEq (statesOf posted) ["done", "done", "done", "done"] "all done"
    ++ checkStatus again 200 "running them again"
    ++ checkEq (← f.writes.get) writes "nothing done twice"

/-- What a review's actions may be: only the presets', whole or one action of one; none on a job
    not edited now; and the post names those it shows, which must be the review's. -/
def actionsAreTheRepositorys : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let (id, written) ← drafted st "approve" []
  let unknown ← setActions st id (ofPresets ["merge"])
  let made ← setActions st id "[{\"preset\": \"awaiting-author\", \"kind\": \"addLabel\", \
\"label\": \"ready\"}]"
  let picked ← setActions st id "[{\"preset\": \"stale\", \"kind\": \"close\"}]"
  let unnamed ← setActions st id "[{\"kind\": \"close\"}]"
  let shown := (Json.arr (actionsOf picked)).compress
  let changed ← setActions st id (ofPresets ["thanks"])
  let stalePost ← post st id (versionOf written) (some shown)
  let okPost ← post st id (versionOf written) (some (Json.arr (actionsOf changed)).compress)
  let onPosted ← setActions st id (ofPresets ["stale"])
  let approve ← route st (req .post s!"/api/v1/jobs/{id}/status" (statusBody "approved" 1))
  return checkStatus unknown 400 "a preset the repository has not"
    ++ checkStatus made 400 "an action no preset does"
    ++ checkEq (kindsOf picked) ["close"] "one action of a preset"
    ++ checkStatus unnamed 400 "an action naming no preset"
    ++ checkStatus stalePost 409 "a post of actions the review no longer holds"
    ++ checkStatus okPost 200 "a post of those it holds"
    ++ checkStatus onPosted 409 "none set once posted"
    ++ checkStatus approve 400 "a review is not approved any more"

/-- Plan the actions of presets `ids` on job `id` as the store would hold them, past the checks of
    `PUT …/actions`: what a review held before the proxy's list changed. -/
def plantActions (id : String) (ids : List String) : IO Unit := do
  let some repo ← Platform.findRepo "acme" "widgets" | throw (IO.userError "no repository")
  let some wanted := (Json.parse (ofPresets ids)).toOption | throw (IO.userError "no JSON")
  let .ok runs := PostActions.plan repo.presets wanted | throw (IO.userError "no plan")
  let _ ← Platform.setReviewActions id fun _ => .ok (some (PostActions.runsToRaw runs))

/-- What the GitHub proxy lets through, as the deployment lists it: a preset it would refuse is
    shown as such and cannot be added, and a review holding such an action is not posted, nothing
    sent. -/
def theProxysListIsChecked : Test := withTempDb do
  let (_, st, _, f) ← setUp (allowlist := some "{\"acme/widgets\": {\"addLabels\": \
[\"awaiting-author\"], \"comments\": [\"Thanks!\\n\\nmaintainer merge\"]}}")
  let read ← route st (req .get "/api/v1/repos/acme/widgets")
  let refusedOf (id : String) : List String :=
    ((((bodyJson read).getObjValD "presets").getArr?.toOption.getD #[]).find? fun p =>
      (p.getObjValAs? String "id").toOption == some id).map (fun p =>
        (p.getObjValD "notAllowed").getArr?.toOption.getD #[] |>.toList.filterMap
          (·.getStr?.toOption)) |>.getD []
  let (id, set) ← drafted st "request_changes" []
  let added ← setActions st id (ofPresets ["awaiting-author", "stale"])
  plantActions id ["awaiting-author", "stale"]
  let refused ← post st id (versionOf set)
  let held ← route st (req .get s!"/api/v1/jobs/{id}")
  let kept ← setActions st id (ofPresets ["awaiting-author", "stale"])
  let _ ← setActions st id (ofPresets ["awaiting-author", "thanks"])
  let some j ← Platform.findJob id | return #["the job is gone"]
  let posted ← post st id j.version
  return checkEq ((bodyJson read).getObjValD "postAllowlist") (Json.bool true) "a list given"
    ++ checkEq ((bodyJson read).getObjValD "allowedFrom") (Json.str "file") "read from it"
    ++ checkEq (refusedOf "awaiting-author") [] "a preset it allows"
    ++ checkEq (refusedOf "unblock") ["the GitHub proxy does not let the label \
'awaiting-author' be removed"] "one it does not"
    ++ checkEq (refusedOf "stale").length 2 "each thing refused once"
    ++ checkStatus added 400 "a preset it would refuse is not added"
    ++ check ((field added "error").any (has · "not allowed yet")) "saying so"
    ++ checkStatus refused 409 "a review holding what it would refuse"
    ++ check ((field refused "error").any (has · "Close as stale: close"))
        s!"saying which: {field refused "error"}"
    ++ checkEq (field held "status") (some "draft") "still a draft"
    ++ checkStatus kept 200 "what it held already may stay, to be removed"
    ++ checkStatus posted 200 "posted once it holds what is allowed"
    ++ checkEq (← f.writes.get) 2 "and only what is allowed sent"

/-- Without the deployment's list, what the repository's actions of before did is what the proxy
    allows: on mathlib4 as castor has it today, only the two maintainer comments are usable. -/
def withoutAListTheActionsOfBefore : Test := withTempDb do
  let (_, st, _, _) ← setUp (allowlist := none)
  let _ ← route st (req .put "/api/v1/repos/leanprover-community/mathlib4" "{\"mode\": \"staged\"}")
  let legacy : List PostActions.Action :=
    [{ id := "aa", name := "Add awaiting-author", kind := .addLabel, label := "awaiting-author" },
     { id := "merge", name := "Maintainer merge", kind := .comment
     , body := "Thanks!\nmaintainer merge" },
     { id := "delegate", name := "Maintainer delegate", kind := .comment
     , body := "Thanks!\nmaintainer delegate" }]
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
  for row in rows do
    if row.owner == "leanprover-community" then
      Store.run <| HasModel.save { row with post_actions := some (PostActions.listToRaw legacy) }
  let read ← route st (req .get "/api/v1/repos/leanprover-community/mathlib4")
  let ps := ((bodyJson read).getObjValD "presets").getArr?.toOption.getD #[]
  let usable := ps.toList.filterMap fun p =>
    if ((p.getObjValD "notAllowed").getArr?.toOption.getD #[]).isEmpty then
      (p.getObjValAs? String "id").toOption else none
  let widgets ← route st (req .get "/api/v1/repos/acme/widgets")
  let none' := (((bodyJson widgets).getObjValD "presets").getArr?.toOption.getD #[]).all fun p =>
    !((p.getObjValD "notAllowed").getArr?.toOption.getD #[]).isEmpty
  return checkEq ((bodyJson read).getObjValD "allowedFrom") (Json.str "legacyActions")
      "read from the actions of before"
    ++ checkEq usable ["aa", "merge", "delegate"] s!"only what they did: {usable}"
    ++ check none' "nothing on a repository that had none"

/-- The agent proposes actions from the presets, beside its review; a comment carries the job's
    marker after its text. One inside the review, or of a preset not there, is refused. -/
def anAgentProposes : Test := withTempDb do
  let (svc, st, _, f) ← setUp
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let shown ← route st (asRun id .get "")
  let sub (extra : String) : String :=
    s!"\{\"headSha\": \"{headA}\", \"review\": {review "approve" "Fine." []}{extra}}"
  let inside ← route st (asRun id .post "/review" s!"\{\"headSha\": \"{headA}\", \
\"review\": \{\"decision\": \"approve\", \"body\": \"Fine.\", \"comments\": [], \
\"actions\": {ofPresets ["thanks"]}}}")
  let unknown ← route st (asRun id .post "/review" (sub s!", \"actions\": {ofPresets ["x"]}"))
  let submitted ← route st (asRun id .post "/review"
    (sub s!", \"actions\": {ofPresets ["thanks"]}"))
  let drafted ← route st (req .get s!"/api/v1/jobs/{id}")
  let posted ← post st id (versionOf drafted)
  let cs ← f.comments.get
  return check (((bodyJson shown).getObjValD "presets").getArr?.toOption.any (·.size == 4))
      "agent show lists the presets"
    ++ check ((field shown "instructions").any (has · "# Actions after the post"))
        "and says how to propose them"
    ++ checkStatus inside 400 "actions inside the review"
    ++ checkStatus unknown 400 "a preset the repository has not"
    ++ checkStatus submitted 200 "proposed with the review"
    ++ checkEq (kindsOf drafted) ["comment"] "on the draft"
    ++ checkEq (actionField drafted 0 "preset") (some "thanks") "of its preset"
    ++ checkStatus posted 200 "posted"
    ++ checkEq (cs.map (·.body)).toList
        [s!"Thanks!\n\nmaintainer merge\n\n<!-- diff-reviewer job {id} -->"]
        "the text, then the marker, and nothing else"
    ++ checkEq (actionField posted 0 "url") (some "https://github.example/comment/0")
        "the comment's URL kept"

/-- A refusal is recorded with what the proxy said, and a retry runs what failed and nothing done;
    a write whose answer is lost is found on GitHub rather than sent again. -/
def failuresAreRetriedOnce : Test := withTempDb do
  let (_, st, _, f) ← setUp
  f.outcome.set .proxyRefuses
  let (id, set) ← drafted st "approve" ["awaiting-author", "thanks"]
  let posted ← post st id (versionOf set)
  f.outcome.set .ok
  let stale ← retry st id (versionOf set)
  let retried ← retry st id (versionOf posted)
  let writes ← f.writes.get
  let (lost, lostSet) ← drafted st "approve" ["thanks"]
  let commentsBefore := (← f.comments.get).size
  f.outcome.set .lostAnswer
  let lostPosted ← post st lost (versionOf lostSet)
  let commentsAfter := (← f.comments.get).size
  return checkStatus posted 200 "the review is posted whatever its actions do"
    ++ checkEq (statesOf posted) ["failed", "failed"] "each failed"
    ++ check ((actionField posted 0 "error").any (has · "the GitHub proxy refused the request \
(403): kleis: the request is not allowed"))
        "with the proxy's own words, as the proxy's"
    ++ checkStatus stale 409 "a retry from a stale page"
    ++ checkEq (statesOf retried) ["done", "done"] "retried, done"
    ++ checkEq writes 4 "each sent once more"
    ++ checkEq (← labelsOf f) ["awaiting-author"] "the label"
    ++ checkEq (statesOf lostPosted) ["done"] "a lost answer, found on GitHub"
    ++ checkEq (commentsAfter - commentsBefore) 1 "and not posted again"

/-- A pull request is closed only once all before it is done: the comment refused, the close is
    held, the pull request left open; a retry that gets the comment through closes it. -/
def aCloseWaitsForWhatIsBefore : Test := withTempDb do
  let (_, st, _, f) ← setUp
  f.outcome.set .proxyRefuses
  let (id, set) ← drafted st "request_changes" ["stale"]
  let posted ← post st id (versionOf set)
  let writes ← f.writes.get
  let stateOf : IO String := do
    return (((← f.gh.pulls.get).find? (·.number == 7)).map (·.state)).getD ""
  let openAfter ← stateOf
  f.outcome.set .ok
  let retried ← retry st id (versionOf posted)
  return checkEq (kindsOf posted) ["comment", "close"] "the comment, then the close"
    ++ checkEq (statesOf posted) ["failed", "failed"] "neither done"
    ++ check ((actionField posted 1 "error").any (has · "not closed"))
        s!"the close held, saying why: {actionField posted 1 "error"}"
    ++ checkEq writes 1 "only the comment sent"
    ++ checkEq openAfter "open" "the pull request still open"
    ++ checkEq (statesOf retried) ["done", "done"] "retried: both done"
    ++ checkEq (← stateOf) "closed" "closed, after its comment"

/-- The post names the actions the page showed, whenever the review holds some; they are checked
    again in the claim's transaction, the actions being written without a new version. -/
def theShownActionsAreChecked : Test := withTempDb do
  let (svc, st, _, f) ← setUp
  let (id, set) ← drafted st "approve" ["thanks"]
  let unnamed ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf set}}")
  let _ ← Platform.updateJob id fun j => return { j with statusRaw := "approved" }
  let some j ← Platform.findJob id | return #["the job is gone"]
  let raced ← Workers.postJob svc id (some j.version)
    (actionsCheck := fun _ => some "changed meanwhile")
  let reviews := (← f.gh.posted.get).size
  let cleared ← setActions st id "[]"
  let none' ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf cleared}}")
  return checkStatus unnamed 400 "a post that names none, of a review holding some"
    ++ check ((field unnamed "error").any (has · "'actions'")) "saying what to name"
    ++ check (match raced with | .error (.conflict w) => w == "changed meanwhile" | _ => false)
        "the claim refused when they changed meanwhile"
    ++ checkEq reviews 0 "nothing posted"
    ++ checkStatus none' 200 "a review holding none need name none"
    ++ checkEq (← f.comments.get).size 0 "nothing commented"

/-- The page numbers its writes of the actions: one arriving after a newer one is refused, the
    newer kept. -/
def theNewestActionsAreKept : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let (id, _) ← drafted st "approve" []
  let put (seq : Nat) (ids : List String) : IO Reply :=
    route st (req .put s!"/api/v1/jobs/{id}/actions"
      s!"\{\"actions\": {ofPresets ids}, \"seq\": {seq}}")
  let newer ← put 5 ["thanks"]
  let older ← put 3 ["awaiting-author"]
  let after ← route st (req .get s!"/api/v1/jobs/{id}")
  let next ← put 6 []
  return checkStatus newer 200 "written"
    ++ checkStatus older 409 "an older write, arriving late"
    ++ checkEq (kindsOf after) ["comment"] "the newer kept"
    ++ checkStatus next 200 "a newer one still written"
    ++ checkEq (kindsOf next) [] "to none"

/-- Actions a person removed stay removed: an agent run merged later does not bring its
    proposals back. -/
def clearedActionsStayCleared : Test := withTempDb do
  let (svc, st, _, _) ← setUp
  let (id, _) ← drafted st "approve" ["thanks"]
  let cleared ← setActions st id "[]"
  let started ← route st (req .post s!"/api/v1/jobs/{id}/runs"
    s!"\{\"version\": {versionOf cleared}}")
  let run := (field started "id").getD ""
  Workers.queuePending svc
  let _ ← route st (asRun run .get "")
  let done ← route st (asRun run .post "/review" s!"\{\"headSha\": \"{headA}\", \
\"review\": {review "approve" "Fine." []}, \"actions\": {ofPresets ["awaiting-author"]}}")
  let merged ← route st (req .get s!"/api/v1/jobs/{id}")
  return checkStatus cleared 200 "cleared"
    ++ checkStatus done 200 "the run's review in"
    ++ checkEq (field merged "status") (some "draft") "merged"
    ++ checkEq (kindsOf merged) [] "none brought back"

/-- A write that may or may not have reached GitHub keeps its claim: within the claim's window it
    is not run again, and after it, looked for first and sent once. -/
def anUnknownOutcomeWaits : Test := withTempDb do
  let (_, st, _, f) ← setUp (claimSeconds := 3600)
  f.outcome.set .noAnswer
  let (id, set) ← drafted st "approve" ["thanks"]
  let posted ← post st id (versionOf set)
  f.outcome.set .ok
  let early ← retry st id (versionOf posted)
  let sentEarly := (← f.comments.get).size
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

/-- The review keeps its actions through the moves a person makes but another run; an agent run
    merged into it adds its proposals only when it holds none. -/
def actionsStayWithTheReview : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let (id, set) ← drafted st "approve" ["thanks"]
  let rejected ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "rejected" (versionOf set)))
  let back ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "draft" (versionOf rejected)))
  return checkEq (kindsOf rejected) ["comment"] "rejected, kept"
    ++ checkEq (kindsOf back) ["comment"] "a draft again, kept"

/-- A stored preset this build does not read is kept, shown as invalid and never offered, through
    a write of the repository's other settings. -/
def whatDoesNotReadIsKept : Test := withTempDb do
  let (_, st, _, _) ← setUp
  let odd := "{\"id\": \"odd\", \"name\": \"Odd\", \"addLabels\": [\"two words\"]}"
  let list := ((Json.parse presets).toOption.bind (·.getArr?.toOption)).getD #[]
  let some oddJson := (Json.parse odd).toOption | return #["the odd preset is no JSON"]
  let stored := (Json.arr ((list.extract 0 1).push oddJson ++ list.extract 1 list.size)).compress
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
  for row in rows do
    Store.run <| HasModel.save { row with presets := some stored }
  let shown ← route st (req .get "/api/v1/repos/acme/widgets")
  let ids (r : Reply) : List String :=
    (((bodyJson r).getObjValD "presets").getArr?.toOption.getD #[]).toList.filterMap
      (·.getObjValAs? String "id" |>.toOption)
  let invalid (r : Reply) : Array Json :=
    ((bodyJson r).getObjValD "invalidPresets").getArr?.toOption.getD #[]
  let other ← route st (req .put "/api/v1/repos/acme/widgets"
    s!"\{\"autoReview\": false, \"version\": {versionOf shown}}")
  let after ← route st (req .get "/api/v1/repos/acme/widgets")
  let (id, _) ← drafted st "approve" []
  let refused ← setActions st id (ofPresets ["odd"])
  return checkEq (ids shown) ["awaiting-author", "thanks", "unblock", "stale"] "the presets"
    ++ checkEq ((invalid shown).map (·.getObjValAs? Nat "index" |>.toOption)) #[some 1]
        "and the entry that does not read, in its place"
    ++ checkStatus other 200 "another setting written"
    ++ checkEq (invalid after).size 1 "the entry kept through it"
    ++ checkStatus refused 400 "never offered"

/-- Migration 0031: a review approved and not being posted is a draft again, its actions kept and
    its approval's time too, which the ready target counts; one claimed, or posted by the platform
    on its own, is left for its post to settle. -/
def theMigrationFrom0030 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 30) 0
    let db ← read
    for (id, extra) in [("a", "NULL, 0"), ("c", "'2026-12-01T00:00:00Z', 0"), ("d", "NULL, 1")] do
      SQLite.exec db s!"INSERT INTO review_job (id, owner, name, pr_number, status, version, \
created_at, updated_at, approved_at, post_started_at, post_direct) VALUES ('{id}', 'acme', \
'widgets', 7, 'approved', 1, '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z', \
'2026-12-01T00:00:00Z', {extra})"
  let _ ← State.new cfg
  let jobs ← ["a", "c", "d"].mapM Platform.findJob
  return checkEq (jobs.map (·.map (·.statusRaw))) [some "draft", some "approved", some "approved"]
      "a draft again unless claimed or direct"
    ++ checkEq ((jobs.head?.join).bind (·.approvedAt)) (some "2026-12-01T00:00:00Z")
        "its approval kept"

/-- A pull request by its URL or `owner/repo#n`, as the header's box takes it. -/
def refsAreRead : Test := do
  let r := pullOfRef
  return checkEq (r "https://github.com/Acme/Widgets/pull/7") (some ("acme", "widgets", 7)) "a URL"
    ++ checkEq (r " https://github.com/acme/widgets/pull/7/files ") (some ("acme", "widgets", 7))
        "its files"
    ++ checkEq (r "https://github.com/acme/widgets/pull/7/commits/abc")
        (some ("acme", "widgets", 7)) "a commit of it"
    ++ checkEq (r "https://github.com/acme/widgets/pull/7#issuecomment-1")
        (some ("acme", "widgets", 7)) "an anchor"
    ++ checkEq (r "https://github.com/acme/widgets/pull/7/") (some ("acme", "widgets", 7))
        "a trailing slash"
    ++ checkEq (r "github.com/acme/widgets/pull/7?w=1") (some ("acme", "widgets", 7))
        "no scheme, a query"
    ++ checkEq (r "https://www.github.com/acme/widgets/pull/7") (some ("acme", "widgets", 7))
        "www"
    ++ checkEq (r "acme/widgets#7") (some ("acme", "widgets", 7)) "owner/repo#n"
    ++ checkEq (r "https://github.com/acme/widgets/issues/7") none "an issue"
    ++ checkEq (r "https://github.com/acme/widgets") none "a repository"
    ++ checkEq (r "https://example.com/acme/widgets/pull/7") none "another host"
    ++ checkEq (r "acme/widgets#0") none "no number"
    ++ checkEq (r "") none "nothing"

/-- `POST /api/v1/open`: the review of the pull request's head, an empty draft of it when there is
    none — no agent queued — and the same one asked again; an unregistered repository and a URL
    that is no pull request are refused, saying why. -/
def aPullIsOpenedByItsUrl : Test := withTempDb do
  let (_, st, orch, _) ← setUp
  let openRef (ref : String) : IO Reply :=
    route st (req .post "/api/v1/open" s!"\{\"ref\": \"{ref}\"}")
  let first ← openRef "https://github.com/acme/widgets/pull/7/files"
  let again ← openRef "acme/widgets#7"
  let unknown ← openRef "https://github.com/acme/other/pull/7"
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RepoRow
    select r
  for row in rows do
    Store.run <| HasModel.save { row with owner := "Other", name := "Gadgets" }
  let cased ← Platform.findRepo "other" "gadgets"
  let notPull ← openRef "https://github.com/acme/widgets/issues/7"
  return checkStatus first 201 "an empty draft made"
    ++ checkEq (field first "status") (some "draft") "a draft"
    ++ checkEq (field first "headSha") (some headA) "of the head"
    ++ checkEq (← orch.queued.get).size 0 "no agent queued"
    ++ checkStatus again 200 "the same one, asked again"
    ++ checkEq (field again "id") (field first "id") "the same job"
    ++ checkEq (cased.map (·.slug)) (some "Other/Gadgets")
        "a repository kept as GitHub spells it, found in any case"
    ++ checkStatus unknown 404 "a repository not registered"
    ++ check ((field unknown "error").any (has · "not registered")) "saying so"
    ++ checkStatus notPull 400 "no pull request"
    ++ check ((field notPull "error").any (has · "not a pull request")) "saying so"

def all : List (String × Test) :=
  [("thePresetsAreChecked", thePresetsAreChecked),
   ("presetsOfBefore", presetsOfBefore),
   ("actionsRunAfterThePost", actionsRunAfterThePost),
   ("actionsAreTheRepositorys", actionsAreTheRepositorys),
   ("theProxysListIsChecked", theProxysListIsChecked),
   ("anAgentProposes", anAgentProposes),
   ("failuresAreRetriedOnce", failuresAreRetriedOnce),
   ("aCloseWaitsForWhatIsBefore", aCloseWaitsForWhatIsBefore),
   ("theShownActionsAreChecked", theShownActionsAreChecked),
   ("theNewestActionsAreKept", theNewestActionsAreKept),
   ("clearedActionsStayCleared", clearedActionsStayCleared),
   ("withoutAListTheActionsOfBefore", withoutAListTheActionsOfBefore),
   ("anUnknownOutcomeWaits", anUnknownOutcomeWaits),
   ("actionsStayWithTheReview", actionsStayWithTheReview),
   ("whatDoesNotReadIsKept", whatDoesNotReadIsKept),
   ("theMigrationFrom0030", theMigrationFrom0030),
   ("refsAreRead", refsAreRead),
   ("aPullIsOpenedByItsUrl", aPullIsOpenedByItsUrl)]

end DiffReviewerTest.PostActions