import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.FakeGit

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server

/-!
# The workers, the agent API and posting, against fakes

`FakeGitHub` and `FakeOrchestra` are `GitHub.Client` and `Orchestra.Client` over in-memory state,
recording what was asked of them, so that a review's whole life — discovered, queued, run,
submitted, approved, posted — is driven here without a request leaving the process.
-/

namespace DiffReviewerTest.Workers

/-- How the fake answers a post. -/
inductive PostOutcome where
  | ok
  /-- A `422`: nothing posted. -/
  | refused
  /-- Posted, and the answer lost on the way back. -/
  | lostAnswer
  /-- A `502`, and nothing posted. -/
  | failedUnposted
  /-- A `403` for the rate limit, and nothing posted. -/
  | rateLimited
  deriving BEq

structure FakeGitHub where
  pulls     : IO.Ref (Array GitHub.Pull)
  /-- Each posted review: the pull request, the review as posted, its commit and its event. -/
  posted    : IO.Ref (Array (Nat × Review × Option String × Option Decision))
  diffCalls : IO.Ref Nat
  outcome   : IO.Ref PostOutcome
  /-- Whether listing the reviews fails. -/
  listFails : IO.Ref Bool
  diffText  : IO.Ref String
  /-- The login the fake's own posts are by. -/
  reviewer  : IO.Ref String
  /-- Reviews by others on the pull requests, listed after the platform's. -/
  foreign   : IO.Ref (Array GitHub.PostedReview)

/-- A diff whose new side of `A.lean` is lines 1 to 20. -/
def sampleDiff : String :=
  "diff --git a/A.lean b/A.lean\n--- a/A.lean\n+++ b/A.lean\n@@ -1,3 +1,20 @@\n def x := 1\n"

def FakeGitHub.new (pulls : Array GitHub.Pull := #[]) : IO FakeGitHub := do
  return { pulls := ← IO.mkRef pulls, posted := ← IO.mkRef #[], diffCalls := ← IO.mkRef 0
         , outcome := ← IO.mkRef .ok, listFails := ← IO.mkRef false
         , diffText := ← IO.mkRef sampleDiff, reviewer := ← IO.mkRef "chrisflav"
         , foreign := ← IO.mkRef #[] }

/-- The `state` GitHub gives a review submitted as `event`. -/
def stateOf : Option Decision → String
  | some .approve => "APPROVED"
  | some .requestChanges => "CHANGES_REQUESTED"
  | some .comment => "COMMENTED"
  | none => "PENDING"

def FakeGitHub.client (f : FakeGitHub) : GitHub.Client where
  listOpenPulls _ _ := return .ok (← f.pulls.get)
  getPull _ _ n := do
    match (← f.pulls.get).find? (·.number == n) with
    | some p => return .ok p
    | none => return .error (.definite "GitHub answered 404: Not Found")
  diff _ _ _ _ := do
    f.diffCalls.modify (· + 1)
    return .ok (← f.diffText.get)
  listReviews _ _ n := do
    if ← f.listFails.get then return .error (.indefinite "GitHub answered 503")
    let author ← f.reviewer.get
    let own := ((← f.posted.get).filter (·.1 == n)).mapIdx fun i (_, r, _, ev) =>
      { id := i, body := r.body, url := s!"https://github.example/review/{i}", author
      , state := stateOf ev }
    return .ok (own ++ (← f.foreign.get))
  postReview _ _ n review commit event := do
    let record := do
      f.posted.modify (·.push (n, review, commit, event))
      return ((← f.posted.get).size - 1)
    match ← f.outcome.get with
    | .refused => return .error (.definite "GitHub answered 422: Unprocessable Entity")
    | .failedUnposted => return .error (.indefinite "GitHub answered 502")
    | .rateLimited =>
      return .error (.rateLimited "GitHub answered 403: API rate limit exceeded for user ID 1.")
    | .lostAnswer =>
      let _ ← record
      return .error (.indefinite "curl: (28) Operation timed out")
    | .ok =>
      let i ← record
      return .ok { id := i, body := review.body, url := s!"https://github.example/review/{i}"
                 , state := stateOf event }

structure FakeOrchestra where
  queued    : IO.Ref (Array Orchestra.QueueRequest)
  entries   : IO.Ref (Array Orchestra.Entry)
  cancelled : IO.Ref (Array String)
  /-- The client's `max_active`, if it has one here. -/
  room      : IO.Ref (Option Nat)
  /-- How many times a task was asked for, queued or not. -/
  asked     : IO.Ref Nat
  /-- What its entries' ids start with: another client's are others. -/
  ids       : String := "e"

def FakeOrchestra.new (ids := "e") : IO FakeOrchestra := do
  return { queued := ← IO.mkRef #[], entries := ← IO.mkRef #[], cancelled := ← IO.mkRef #[]
         , room := ← IO.mkRef none, asked := ← IO.mkRef 0, ids }

/-- Set entry `id`'s status and successor. -/
def FakeOrchestra.set (f : FakeOrchestra) (id status : String)
    (continuedBy : Option String := none) : IO Unit := do
  f.entries.modify fun es =>
    let es := es.filter (·.id != id)
    es.push { id, status, continuedBy }

/-- Like orchestra: an `external_id` seen before answers the entry it made, before the client's
    tasks pending or running are counted; an entry the client did not queue is not there. -/
def FakeOrchestra.client (f : FakeOrchestra) : Orchestra.Client where
  queue req := do
    f.asked.modify (· + 1)
    let qs ← f.queued.get
    if let some i := qs.findIdx? (·.externalId == req.externalId) then
      return .ok { id := s!"{f.ids}{i}", status := "pending" }
    let active := ((← f.entries.get).filter (!Orchestra.terminal ·.status)).size
    if (← f.room.get).any (· ≤ active) then
      return .error (.full s!"orchestra answered 429: already {active} task(s)")
    f.queued.set (qs.push req)
    let e : Orchestra.Entry := { id := s!"{f.ids}{qs.size}", status := "pending" }
    f.entries.modify (·.push e)
    return .ok e
  entry id := do
    match (← f.entries.get).find? (·.id == id) with
    | some e => return .ok e
    | none => return .error "orchestra answered 404"
  cancel id := do
    unless (← f.entries.get).any (·.id == id) do return .error "orchestra answered 404"
    f.cancelled.modify (·.push id)
    f.set id "cancelled"
    return .ok ()

def headA : String := "aaaaaaaa11111111aaaaaaaa11111111aaaaaaaa"

def headB : String := "bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb"

def base : String := "cccccccc33333333cccccccc33333333cccccccc"

def pull7 (head : String := headA) (draft := false) : GitHub.Pull :=
  { number := 7, title := "Add widgets", body := "Widgets.", headSha := head, baseSha := base
  , draft }

/-- Services over fresh fakes, logging into a list. -/
def services (gh : Option FakeGitHub) (orch : Option FakeOrchestra) (logs : IO.Ref (Array String)) :
    IO Workers.Services :=
  Workers.Services.new (gh.map (·.client)) (orch.map (·.client)) (fun m => logs.modify (·.push m))

def agentReq (method : Std.Http.Method) (suffix : String) (body : String := "")
    (pr : Nat := 7) : Req :=
  req method s!"/api/agent/v1/repos/acme/widgets/pulls/{pr}{suffix}" body (token := agentToken)

/-- `route`, for an agent's request about a pull request that names no job: named, as the
    agent's `--job` names it, by the one review or calibration job of the pull request being run;
    with none, by a job that is not one (`404`), and with two, not at all (`400`). -/
def routeAgent (st : State) (r : Req) : IO Reply := do
  if (r.header "x-diff-reviewer-job").isSome then return ← route st r
  match r.path.splitOn "/" with
  | _ :: _ :: _ :: _ :: "repos" :: o :: n :: "pulls" :: pr :: _ =>
    let jobs := (← Platform.jobsOfPull o n (pr.toNat?.getD 0)).filter fun j =>
      (j.status? == some .queued || j.status? == some .running) && j.kind? != some .proposal
    let named (id : String) : Req :=
      { r with header := fun k => if k == "x-diff-reviewer-job" then some id else r.header k }
    match jobs.toList with
    | [j] => route st (named j.id)
    | [] => route st (named "none")
    | _ => route st r
  | _ => route st r

/-- A submission of `review` at `head`; `prType` is JSON, `null` for a repository without pull
    request types. -/
def submission (head : String) (review : String := fine) (prType : String := "null") : String :=
  s!"\{\"headSha\": \"{head}\", \"prType\": {prType}, \"review\": {review}}"

private def putRepo (st : State) (body : String) : IO Unit := do
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" body)

private def onlyJob : IO (Option Job) := do
  return (← Platform.jobsOfPull "acme" "widgets" 7)[0]?

/-- Discovery makes one job per head commit, leaves GitHub drafts alone, and makes the review of a
    head the pull request has moved on from `stale`. -/
def discoveryFindsNewHeads : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7, { pull7 with number := 8, draft := true }]
  let logs ← IO.mkRef #[]
  let svc ← services gh none logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  Workers.discover svc
  if (← onlyJob).isSome then return #["a repository without autoReview was searched"]
  putRepo st "{\"mode\": \"staged\", \"autoReview\": true}"
  Workers.discover svc
  Workers.discover svc
  let jobs ← Platform.jobsOfPull "acme" "widgets" 7
  let drafts ← Platform.jobsOfPull "acme" "widgets" 8
  let some first := jobs[0]? | return #["no job was made for the open pull request"]
  let reviewed ← route st (req .put s!"/api/v1/jobs/{first.id}/review" (reviewBody 1 fine))
  gh.pulls.set #[pull7 headB]
  Workers.discover svc
  let jobs' ← Platform.jobsOfPull "acme" "widgets" 7
  let some old ← Platform.findJob first.id | return #["the first job is gone"]
  return checkEq jobs.size 1 "jobs for one head, after two passes"
    ++ checkEq first.headSha (some headA) "the job's head"
    ++ checkEq first.title (some "Add widgets") "the job's title"
    ++ checkEq first.baseSha (some base) "the job's base"
    ++ checkEq drafts.size 0 "jobs for a GitHub draft"
    ++ checkStatus reviewed 200 "a review of the first head"
    ++ checkEq jobs'.size 2 "jobs once the head moved"
    ++ checkEq old.statusRaw "stale" "the review of the old head"
    ++ check (jobs'.any (·.headSha == some headB)) "a job for the new head"

/-- A job's labels are its pull request's: recorded when discovery makes it, followed when the
    pull request is read again, filled in for a job made without them, and answered by the API. -/
def labelsFollowThePullRequest : Test := withTempDb do
  let wip : GitHub.Label := { name := "WIP", color := some "ededed", description := some "Not yet" }
  let ready : GitHub.Label := { name := "ready-to-merge", color := some "0e8a16" }
  let gh ← FakeGitHub.new #[{ pull7 with labels := #[wip] }]
  let logs ← IO.mkRef #[]
  let svc ← services gh none logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\", \"autoReview\": true}"
  Workers.discover svc
  let some first ← onlyJob | return #["no job was made"]
  gh.pulls.set #[{ pull7 with labels := #[wip, ready] }]
  Workers.discover svc
  let some moved ← Platform.findJob first.id | return #["the job is gone"]
  let read ← route st (req .get s!"/api/v1/jobs/{first.id}")
  let listed ← route st (req .get "/api/v1/jobs")
  let names (j : Json) : List String :=
    ((j.getArr?.toOption.getD #[]).filterMap (·.getObjValAs? String "name" |>.toOption)).toList
  let listedJob := ((bodyJson listed).getObjValD "items").getArrVal? 0 |>.toOption
  -- A job made without them, by hand: filled in by the next pass, once.
  let made ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7}")
  let id := (field made "id").getD ""
  let some unfilled ← Platform.findJob id | return #["the new job is gone"]
  Workers.fillLabels svc
  let some filled ← Platform.findJob id | return #["the new job is gone"]
  return checkEq ((Json.parse (first.labelsRaw.getD "")).toOption.map names) (some ["WIP"])
        "labels on a discovered job"
    ++ checkEq (names ((bodyJson read).getObjValD "labels")) ["WIP", "ready-to-merge"]
        "the labels the API answers, after the pull request changed"
    ++ checkEq moved.version first.version "the version, after the labels changed"
    ++ checkEq (listedJob.map fun j => names (j.getObjValD "labels"))
        (some ["WIP", "ready-to-merge"]) "the labels in the job list"
    ++ checkEq unfilled.labelsRaw none "a job made by hand has no labels yet"
    ++ checkEq ((Json.parse (filled.labelsRaw.getD "")).toOption.map names)
        (some ["WIP", "ready-to-merge"]) "the labels filled in"

/-- A diff of a file renamed and changed, one deleted, a binary one and one git quotes. -/
def filesDiff : String :=
  "diff --git a/Old.lean b/New.lean
similarity index 90%
rename from Old.lean
rename to New.lean
--- a/Old.lean
+++ b/New.lean
@@ -5,2 +5,2 @@
 ctx
-a
+b
diff --git a/Gone.lean b/Gone.lean
deleted file mode 100644
--- a/Gone.lean
+++ /dev/null
@@ -1 +0,0 @@
-x
diff --git a/x.png b/x.png
Binary files a/x.png and b/x.png differ
diff --git \"a/caf\\303\\251.lean\" \"b/caf\\303\\251.lean\"
--- \"a/caf\\303\\251.lean\"
+++ \"b/caf\\303\\251.lean\"
@@ -1 +1 @@
-x
+y
"

/-- A file of a job's diff, whole, at the job's head: only a path the diff has on its new side,
    asked of GitHub once, bounded, and each way it cannot be had said with a status of its own. -/
def aFileOfTheDiffIsRead : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  gh.diffText.set filesDiff
  let reads ← IO.mkRef (#[] : Array (String × String × String))
  let answer ← IO.mkRef (Except.ok (some "line 1\n") : Except GitHub.Error (Option String))
  let client : GitHub.Client := { gh.client with
    fileAt := fun o n path ref => do
      reads.modify (·.push (s!"{o}/{n}", path, ref))
      answer.get }
  let time ← IO.mkRef (1000 : Int)
  let st ← State.new cfg (← Workers.Services.new (some client) none (fun _ => pure ()))
    (clock := time.get)
  let job ← newJob st
  let id := (field job "id").getD ""
  let _ ← Platform.updateJob id fun j =>
    return { j with headSha := some headA, baseSha := some base }
  let get (q : String) : IO Reply :=
    route st { req .get s!"/api/v1/jobs/{id}/file" with query := q }
  let file ← get "path=New.lean"
  let again ← get "path=New.lean"
  let quoted ← get "path=caf%C3%A9.lean"
  let asked ← reads.get
  -- Refused before GitHub is asked.
  let refused ← ["lakefile.lean", "..%2FNew.lean", ".%2FNew.lean", "%2FNew.lean", "Old.lean",
    "Gone.lean"].mapM fun p => get s!"path={p}"
  let binary ← get "path=x.png"
  let malformed ← ["", "path=%zz", "path=New.lean&path=Old.lean"].mapM get
  let noJob ← route st { req .get "/api/v1/jobs/nope/file" with query := "path=New.lean" }
  let post ← route st (req .post s!"/api/v1/jobs/{id}/file" "{}")
  let noCredential ← route st { req .get s!"/api/v1/jobs/{id}/file" (token := "wrong") with
    query := "path=New.lean" }
  let askedAfter ← reads.get
  -- What GitHub may answer, for a file not kept.
  let fresh (a : Except GitHub.Error (Option String)) : IO Reply := do
    Platform.cacheFile "acme" "widgets" headB "none" "" (keep := 0)
    time.modify (· + fileRefusalSeconds)
    answer.set a
    get "path=New.lean"
  let gone ← fresh (.ok none)
  let limited ← fresh (.error (.rateLimited "GitHub answered 429"))
  let down ← fresh (.error (.indefinite "GitHub answered 502"))
  let large ← fresh (.ok (some ("".pushn 'x' (maxFileBytes + 1))))
  let larger ← fresh (.error (.tooLarge 5))
  let nul ← fresh (.ok (some "a\x00b"))
  let latin ← fresh (.error (.notText "not UTF-8"))
  -- Such an answer is remembered for a while; one that may be other the next time is not.
  let before := (← reads.get).size
  let latinAgain ← get "path=New.lean"
  let notAsked := (← reads.get).size - before
  let _ ← fresh (.error (.rateLimited "GitHub answered 429"))
  let _ ← get "path=New.lean"
  let askedAgain := (← reads.get).size - before
  -- Kept as the diffs are: while a live job is at the head, and only the newest.
  let _ ← fresh (.ok (some "kept\n"))
  Platform.cacheFile "acme" "widgets" headB "Other.lean" "x"
  let _ ← Platform.pruneDiffs "2000-01-01T00:00:00Z"
  let live ← Platform.cachedFile "acme" "widgets" headA "New.lean"
  let orphan ← Platform.cachedFile "acme" "widgets" headB "Other.lean"
  for i in [0:4] do
    Platform.cacheFile "acme" "widgets" headA s!"{i}.lean" "x" (keep := 2)
  let newest ← (List.range 4).filterM fun i =>
    return (← Platform.cachedFile "acme" "widgets" headA s!"{i}.lean").isSome
  -- Of `3.lean`, `2.lean` and one of 5 bytes, in at most 6 bytes: the two newest.
  Platform.cacheFile "acme" "widgets" headA "big.lean" "ααx" (keepBytes := 6)
  let inBytes ← ["2.lean", "3.lean", "big.lean"].filterM fun p =>
    return (← Platform.cachedFile "acme" "widgets" headA p).isSome
  let diffKept ← Platform.cachedDiff "acme" "widgets" base headA
  return checkStatus file 200 "a file of the diff"
    ++ checkEq (field file "text") (some "line 1\n") "its text"
    ++ checkEq (field file "headSha") (some headA) "the job's head"
    ++ check (file.body == again.body) "asked again: the same"
    ++ checkStatus quoted 200 "a name git quotes"
    ++ checkEq asked.toList [("acme/widgets", "New.lean", headA),
        ("acme/widgets", "café.lean", headA)] "GitHub asked once a file, at the job's head"
    ++ checkEq (refused.map (·.status.toCode)) (List.replicate 6 404)
        "paths the diff's new side does not name"
    ++ checkStatus binary 415 "a binary file"
    ++ checkEq (malformed.map (·.status.toCode)) [400, 400, 400] "malformed queries"
    ++ checkStatus noJob 404 "no such job"
    ++ checkStatus post 405 "a write"
    ++ checkStatus noCredential 401 "without the credential"
    ++ checkEq askedAfter.size asked.size "none of them asked of GitHub"
    ++ checkStatus gone 404 "a file or commit GitHub no longer has"
    ++ checkStatus limited 503 "the rate limit"
    ++ check ((field limited "error").any fun e => (e.splitOn "rate limit").length > 1) "and why"
    ++ checkStatus down 502 "GitHub failing"
    ++ checkStatus large 413 "a file past the limit"
    ++ checkStatus larger 413 "one past what is read at all"
    ++ checkStatus nul 415 "a file holding a NUL"
    ++ checkStatus latin 415 "a file that is not UTF-8"
    ++ check (latinAgain.body == latin.body) "asked again: the same"
    ++ checkEq notAsked 0 "without asking GitHub"
    ++ checkEq askedAgain 2 "which is asked again after a rate limit"
    ++ checkEq live (some "kept\n") "a live job's file is kept"
    ++ checkEq orphan none "one no live job is at is dropped"
    ++ checkEq newest [2, 3] "only the newest are kept"
    ++ checkEq inBytes ["3.lean", "big.lean"] "and only so many bytes of them"
    ++ check diffKept.isSome "and no diff is dropped for them"

/-- Without orchestra, jobs stay pending and that is said once. -/
def withoutOrchestraJobsWait : Test := withTempDb do
  let logs ← IO.mkRef #[]
  let svc ← services none none logs
  let st ← State.new cfg svc
  let job ← newJob st
  Workers.tick svc
  Workers.tick svc
  let some j ← Platform.findJob ((field job "id").getD "") | return #["the job is gone"]
  let said := (← logs.get).filter (·.startsWith "orchestra is not configured")
  return checkEq j.statusRaw "pending" "the job"
    ++ checkEq said.size 1 "the message, after two passes"

/-- A review's life over the agent API: queued, read (now running), its diff, a submission of the
    wrong head refused, the right one a draft; then approved and posted, pinned to the head. -/
def anAgentReviewsAndItIsPosted : Test := withTempDb do
  let gh ← FakeGitHub.new #[{ pull7 with body := "Widgets.\n<!-- the template -->" }]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← DiffReviewerTest.FakeGit.withGit (← services gh orch logs)
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    "{\"prTypes\": [{\"name\": \"feature\"}]}"
  -- A job asked for without a head: queueing reads it from GitHub.
  let created ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7}")
  let id := (field created "id").getD ""
  let beforeQueue ← routeAgent st (agentReq .get "")
  Workers.queuePending svc
  let queued ← orch.queued.get
  let some q := queued[0]? | return #["nothing was queued"]
  let feature := "\"feature\""
  let early ← routeAgent st (agentReq .post "/review" (submission headA (prType := feature)))
  let shown ← routeAgent st (agentReq .get "")
  let diff ← routeAgent st (agentReq .get "/diff")
  let diff2 ← routeAgent st (agentReq .get "/diff")
  let other ← routeAgent st (agentReq .get "" (pr := 8))
  let wrongHead ← routeAgent st (agentReq .post "/review" (submission headB (prType := feature)))
  let invalid ← routeAgent st (agentReq .post "/review" (submission headA
    "{\"decision\": \"comment\", \"body\": \"\", \"comments\": [{\"file\": \"A.lean\", \"start_line\": 0, \"end_line\": 0, \"body\": \"x\"}]}"))
  let submitted ← routeAgent st (agentReq .post "/review" (submission headA (prType := feature)))
  let again ← routeAgent st (agentReq .post "/review" (submission headA (prType := feature)))
  let afterSubmit ← routeAgent st (agentReq .get "")
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf job)))
  let staleVersion ← route st (req .post s!"/api/v1/jobs/{id}/post" (statusBody "x" 1))
  let posted ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let postedTwice ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf posted}}")
  let jobDiff ← route st (req .get s!"/api/v1/jobs/{id}/diff")
  let postedReviews ← gh.posted.get
  return checkStatus beforeQueue 404 "the agent API before the job is queued"
    ++ checkEq q.externalId id "the external id is the job's"
    ++ checkEq q.upstream "acme/widgets" "the upstream"
    ++ checkEq q.issueNumber (some 7) "the pull request"
    ++ checkEq q.kleisNarrow [] "a review's token is not narrowed"
    ++ check (!(q.toJson.getObjVal? "kleis_narrow" |>.isOk)) "nor does its request say so"
    ++ check ((q.prompt.splitOn "diff-reviewer agent show acme/widgets 7").length > 1)
      "the prompt says to run agent show"
    ++ checkStatus early 409 "a submission before the first read"
    ++ checkStatus shown 200 "the agent's first read"
    ++ checkEq (field shown "status") (some "running") "the job after the first read"
    ++ checkEq (field shown "headSha") (some headA) "the head, read from GitHub at queueing"
    ++ checkEq (field shown "title") (some "Add widgets") "the title"
    ++ checkEq (field shown "jobId") (some id) "the job id"
    ++ check (field shown "instructions" |>.isSome) "the instructions"
    ++ checkStatus diff 200 "the diff"
    ++ checkEq diff.contentType "text/plain; charset=utf-8" "the diff is text"
    ++ checkEq (← gh.diffCalls.get) 1 "GitHub asked for the diff once, then the cache"
    ++ check (diff.body == diff2.body) "the cached diff is the diff"
    ++ checkStatus other 404 "another pull request"
    ++ checkStatus wrongHead 409 "a review of another head"
    ++ checkStatus invalid 400 "a review GitHub would refuse"
    ++ checkStatus submitted 200 "the submission"
    ++ checkEq (field submitted "status") (some "draft") "the job after the submission"
    ++ checkEq (field submitted "message") (some s!"Accepted as a draft (job {id}, version \
{versionOf submitted}): a person reads it, may edit it, and approves it before it is posted to \
GitHub.") "the answer says it waits for a person"
    ++ checkEq (versionOf submitted) (versionOf job) "the job's version, in the answer"
    ++ check (((bodyJson submitted).getObjVal? "warnings").toOption.isNone)
      "the answer warns of nothing: the agent cannot submit again"
    ++ checkEq (field shown "body") (some "Widgets.") "the description, without its comments"
    ++ checkEq (field job "prBody") (some "Widgets.\n<!-- the template -->")
      "the job keeps it as GitHub gave it"
    ++ checkStatus again 404 "a second submission, with no review running"
    ++ checkStatus afterSubmit 404 "the agent API once the review is a draft"
    ++ checkEq (field job "prType") (some "feature") "the pull request type"
    ++ checkStatus approved 200 "the approval"
    ++ checkStatus staleVersion 409 "posting a version that is not current"
    ++ checkStatus posted 200 "posting"
    ++ checkEq (field posted "status") (some "posted") "the job after posting"
    ++ checkStatus postedTwice 409 "posting a posted review"
    ++ checkEq postedReviews.size 1 "reviews on GitHub"
    ++ checkEq (postedReviews.map (·.2.2.1)) #[some headA] "the commit the review is pinned to"
    ++ checkStatus jobDiff 200 "the job's diff for the front-end"
    ++ checkEq (field jobDiff "headSha") (some headA) "the diff's head"

/-- GitHub refusing leaves the job approved with the reason; without GitHub, a 503. -/
def aFailedPostStaysApproved : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let logs ← IO.mkRef #[]
  let svc ← services gh none logs
  let st ← State.new cfg svc
  let job ← newJob st
  let id := (field job "id").getD ""
  let drafted ← route st (req .put s!"/api/v1/jobs/{id}/review" (reviewBody 1 fine))
  let approved ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "approved" (versionOf drafted)))
  gh.outcome.set .refused
  let refused ← route st (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {versionOf approved}}")
  let some after ← Platform.findJob id | return #["the job is gone"]
  let noGitHub ← State.new cfg (← services none none logs)
  let unavailable ← route noGitHub (req .post s!"/api/v1/jobs/{id}/post"
    s!"\{\"version\": {after.version}}")
  gh.outcome.set .ok
  let retried ← route st (req .post s!"/api/v1/jobs/{id}/post" s!"\{\"version\": {after.version}}")
  return checkStatus refused 502 "GitHub refusing"
    ++ checkEq after.statusRaw "approved" "the job after the refusal"
    ++ check (after.error.any (·.startsWith "posting failed")) "the reason is recorded"
    ++ check (((bodyJson refused).getObjVal? "job").isOk) "the job is in the answer"
    ++ checkStatus unavailable 503 "posting without GitHub"
    ++ checkStatus retried 200 "posting again"
    ++ checkEq (field retried "error") none "the error, once posted"

/-- A `direct` repository's review is posted on submission. -/
def aDirectReviewIsPostedOnSubmission : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"direct\"}"
  let _ ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  Workers.queuePending svc
  let _ ← routeAgent st (agentReq .get "")
  let submitted ← routeAgent st (agentReq .post "/review" (submission headA))
  return checkEq (field submitted "status") (some "posted") "the job after the submission"
    ++ checkEq (← gh.posted.get).size 1 "reviews on GitHub"
    ++ check (field submitted "message" |>.any (·.startsWith "Accepted and posted to GitHub"))
      "the answer says it was posted"
    ++ check (field submitted "postedUrl" |>.any (·.startsWith "https://github.example/review/"))
      "and where"

/-- Following the queue entry: running when it runs, through `continuedBy`, and failed when the run
    ends without a submission; a person's retry queues a new attempt under a new external id. -/
def followingMovesTheJob : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  let job ← newJob st
  let id := (field job "id").getD ""
  Workers.tick svc
  let some queued ← Platform.findJob id | return #["the job is gone"]
  Workers.follow svc
  let some stillQueued ← Platform.findJob id | return #["the job is gone"]
  orch.set "e0" "unfinished" (continuedBy := some "e9")
  orch.set "e9" "running"
  Workers.follow svc
  let some running ← Platform.findJob id | return #["the job is gone"]
  Workers.follow svc
  let some unchanged ← Platform.findJob id | return #["the job is gone"]
  orch.set "e9" "done"
  Workers.follow svc
  let some failed ← Platform.findJob id | return #["the job is gone"]
  let retry ← route st (req .post s!"/api/v1/jobs/{id}/status"
    (statusBody "pending" failed.version))
  Workers.tick svc
  let some requeued ← Platform.findJob id | return #["the job is gone"]
  let ids := (← orch.queued.get).map (·.externalId)
  return checkEq queued.statusRaw "queued" "the job once queued"
    ++ checkEq queued.queueEntry (some "e0") "its entry"
    ++ checkEq stillQueued.version queued.version "a pending entry changes nothing"
    ++ checkEq running.statusRaw "running" "the job once its continuation runs"
    ++ checkEq running.queueEntry (some "e9") "the entry followed"
    ++ checkEq unchanged.version running.version "nothing new, nothing written"
    ++ checkEq failed.statusRaw "failed" "the job once the run ended without a review"
    ++ check failed.error.isSome "why it failed"
    ++ checkStatus retry 200 "the retry"
    ++ checkEq (field retry "queueEntry") none "the old entry, after a retry"
    ++ checkEq requeued.statusRaw "queued" "the job, queued again"
    ++ checkEq ids #[id, s!"{id}.2"] "the external ids of the two attempts"

/-- A repeated failure to queue is recorded once, not on every pass. -/
def aRepeatedFailureIsRecordedOnce : Test := withTempDb do
  let logs ← IO.mkRef #[]
  let failing : Orchestra.Client :=
    { queue := fun _ => return .error (.failed "orchestra answered 429")
      entry := fun _ => return .error ""
      cancel := fun _ => return .ok () }
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let svc ← Workers.Services.new (some gh.client) (some failing) (fun m => logs.modify (·.push m))
  let st ← State.new cfg svc
  let job ← newJob st
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let some once ← Platform.findJob id | return #["the job is gone"]
  Workers.queuePending svc
  let some twice ← Platform.findJob id | return #["the job is gone"]
  return checkEq once.statusRaw "pending" "the job"
    ++ check (once.error.any (·.endsWith "429")) "the reason"
    ++ checkEq twice.version once.version "the version, after the second failure"

/-- Orchestra's refusals of a checkout, word for word (`ExecutionConfig.checkoutRefusal?`). -/
def hostRefusal : String :=
  "a task checked out at a commit runs its repository's hooks in that commit's tree, and the \
'landrun' execution backend runs them on this machine outside any sandbox; a commit someone else \
named would run its own code (a lakefile, package scripts) there. Use the kubernetes backend, or \
set execution.allow_checkout_hooks_on_host if everyone who can name a commit is trusted"

def isolateRefusal : String :=
  "'isolate' is refused on the 'local' execution backend, which confines nothing: the agent \
could read past the isolated checkout to everything the daemon can"

def mergerRefusal : String :=
  "the 'merger' backend runs no agent on a checkout; 'checkout' is for tasks that do"

/-- A refusal is of the checkout only in orchestra's own words: a repository or a field with
    "checkout" in its name is another refusal. -/
def checkoutRefusalsAreOrchestras : Test := do
  let refused (t : String) := Orchestra.refusesCheckout s!"orchestra answered 400: {t}"
  return check (refused hostRefusal) "hooks on the host"
    ++ check (refused isolateRefusal) "isolate on local"
    ++ check (refused mergerRefusal) "the merger backend"
    ++ check (!refused "'upstream' acme/checkout-service is not in queue_policy.repos")
      "a repository named for checkouts"
    ++ check (!refused "'checkout' must be an object") "a malformed field"

/-- A review's task is checked out at the job's head, by its pull request's head ref, and not
    isolated; a checkout orchestra refuses (`400`, one its backend does not make) fails the job
    with orchestra's reason rather than being asked again on every pass, while any other refusal
    leaves it waiting; and a run that fails says its checkout may be why. -/
def checkoutsAreSentAndRefusalsFail : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let svc ← services gh orch (← IO.mkRef #[])
  let st ← State.new cfg svc
  let id := (field (← newJob st) "id").getD ""
  Workers.queuePending svc
  let queued ← orch.queued.get
  let sent := queued[0]?.map (·.toJson.getObjValD "checkout")
  orch.set "e0" "failed"
  Workers.follow svc
  let some failed ← Platform.findJob id | return #["the job is gone"]
  let why := s!"orchestra answered 400: {hostRefusal}"
  let attempts ← IO.mkRef 0
  let refusing : Orchestra.Client :=
    { orch.client with queue := fun _ => do
        attempts.modify (· + 1)
        return .error (.refused why) }
  let svc' ← Workers.Services.new (some gh.client) (some refusing) (fun _ => pure ())
  let _ ← Platform.updateJob id fun j =>
    return { j with statusRaw := "pending", queueEntry := none }
  -- A refusal of anything but the checkout is of the client file: the job waits.
  let unlisted : Orchestra.Client :=
    { orch.client with queue := fun _ => return .error (.refused
        "orchestra answered 400: 'upstream' acme/checkout-service is not in queue_policy.repos") }
  let svcU ← Workers.Services.new (some gh.client) (some unlisted) (fun _ => pure ())
  Workers.queuePending svcU
  let some waiting ← Platform.findJob id | return #["the job is gone"]
  Workers.queuePending svc'
  Workers.queuePending svc'
  let some refused ← Platform.findJob id | return #["the job is gone"]
  return checkEq (queued.map (·.checkout))
      #[some { commit := jobHead, fetchRef := some "refs/pull/7/head" }]
      "the review is checked out at its head"
    ++ checkEq (sent.map (·.compress))
      (some s!"\{\"commit\":\"{jobHead}\",\"fetch_ref\":\"refs/pull/7/head\"}")
      "as orchestra is sent it"
    ++ checkEq failed.statusRaw "failed" "a run that failed"
    ++ check (failed.error.any (·.contains jobHead)) "says what it was to be checked out at"
    ++ checkEq waiting.statusRaw "pending" "a repository orchestra does not list waits"
    ++ check (waiting.error.any (·.endsWith "queue_policy.repos")) "saying why"
    ++ checkEq refused.statusRaw "failed" "a refused checkout fails the job"
    ++ checkEq refused.error (some s!"orchestra refused the task: {why}") "with orchestra's reason"
    ++ checkEq (← attempts.get) 1 "asked once"

/-- The agent CLI's configuration and its local check of a submission. -/
def theAgentCliChecksItsInput : Test := do
  let file := (Json.parse "{\"url\": \"https://reviews.example/\", \"token\": \"kleis\"}").toOption
  let fromFile := Agent.resolve file none none
  let overridden := Agent.resolve file (some "http://127.0.0.1:1") (some "t")
  let missing := Agent.resolve none none (some "t")
  return check (fromFile matches .ok { url := "https://reviews.example", token := "kleis" })
      "the file, its trailing slash dropped"
    ++ check (overridden matches .ok { url := "http://127.0.0.1:1", token := "t" })
      "the environment overrides"
    ++ check (missing matches .error _) "no URL"
    ++ check (Agent.parseSubmission (submission headA) matches .ok _) "a good submission"
    ++ check (Agent.parseSubmission (submission headA
        "{\"decision\": \"comment\", \"body\": \"x\", \"comments\": [], \"noteReplies\": []}")
      matches .error _) "replies to notes inside the review"
    ++ check (Agent.parseSubmission "{\"review\": {}}" matches .error _) "no head"
    ++ check (Agent.parseSubmission (submission headA
      "{\"decision\": \"comment\", \"body\": \"\", \"comments\": [{\"file\": \"\", \"start_line\": 1, \"end_line\": 1, \"body\": \"x\"}]}")
      matches .error _) "a comment on no file"
    ++ checkEq (Agent.splitSlug "acme/widgets") (some ("acme", "widgets")) "a slug"
    ++ checkEq (Agent.splitSlug "acme") none "half a slug"

/-- The description as the agent reads it: the HTML comments of a pull request template gone and
    the blank lines they leave collapsed; one in code, escaped or unclosed kept. -/
def theAgentReadsTheDescriptionWithoutComments : Test := do
  let mathlib := "Adds `Foo.bar` and its simp lemmas.\r\n\r\n---\r\n<!-- The text above the \
`---` will become the commit message when your\r\nPR is merged. Please leave a blank newline \
before the `---`, otherwise\r\nGitHub will format the text above it as a title.\r\n\r\n\
If this PR depends on other PRs, please list them below this comment,\r\nusing the following \
format:\r\n- [ ] depends on: #abc [optional extra text]\r\n\r\n-->\r\n\r\n\
- [ ] depends on: #123\r\n\r\n<!-- ```\r\nnot a fence -->\r\n"
  let fenced := "Before <!-- gone -->\n\n```html\n<!-- kept -->\n\n\n```\n<!-- gone -->\n\n\
~~~~\n<!-- kept\n~~~\n-->\n~~~~\nAfter"
  let strip := Workers.stripHtmlComments
  return checkEq (strip mathlib)
      "Adds `Foo.bar` and its simp lemmas.\n\n---\n\n- [ ] depends on: #123"
      "mathlib's template, unfilled"
    ++ checkEq (strip fenced)
      "Before\n\n```html\n<!-- kept -->\n\n\n```\n\n~~~~\n<!-- kept\n~~~\n-->\n~~~~\nAfter"
      "comments in fenced code blocks"
    ++ checkEq (strip "Use `<!-- x -->` or ``a ` <!-- y --> b``, not \\<!-- z -->.")
      "Use `<!-- x -->` or ``a ` <!-- y --> b``, not \\<!-- z -->." "inline code, and an escape"
    ++ checkEq (strip "Fixes #1.\n\n<!-- left open\n\nmore") "Fixes #1.\n\n<!-- left open\n\nmore"
      "an unclosed comment"
    ++ checkEq (strip "a <!-- b --> c <!-- d") "a  c <!-- d"
      "a closed comment, then an unclosed one"
    ++ checkEq (strip "<!-- all\r\nof it -->\r\n") "" "a description that is all comment"
    ++ checkEq (strip "<!---->x<!-->y") "xy" "empty comments"
    ++ checkEq (strip "Two\n\n\nblank lines.") "Two\n\n\nblank lines." "nothing to strip"

/-- A suggestion with fewer lines than its range is warned of, and accepted. -/
def shortSuggestionsAreWarnedOf : Test := do
  let c (s e : Nat) (sg : Option String) : InlineComment :=
    { file := "A.lean", range := { startLine := s, endLine := e }, body := "x", suggestion := sg }
  let r : Review := { decision := .comment, body := "b"
                    , comments := [c 3 5 (some "a\nb\nc"), c 3 5 (some "a"), c 3 5 (some ""),
                                   c 4 4 (some "a\nb"), c 4 4 none,
                                   { c 56 59 (some "a\nb") with id := some "k" }] }
  let ws := r.suggestionWarnings
  return checkEq (ws.map (·.message)) ["replaces lines 3–5 with 1 line",
      "replaces lines 56–59 with 2 lines"] "the warnings, in words"
    ++ checkEq (ws.map (·.index)) [2, 6] "the comments they are of"
    ++ checkEq (ws.map (·.id)) [none, some "k"] "and their ids"
    ++ check r.validate.isOk "accepted all the same"
    ++ checkEq (Agent.submittedLines (Json.mkObj [("message", "Accepted."),
        ("warnings", Json.arr #["w"])])) ["Accepted."] "what submit says on stderr: no warning"

/-- The agent's answer warns of no short suggestion; the job, as a person reads it, does, for the
    review as it stands: an edit that gives the suggestion its lines back takes the warning away. -/
def shortSuggestionsAreShownToThePerson : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  let created ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7}")
  let id := (field created "id").getD ""
  Workers.queuePending svc
  let _ ← routeAgent st (agentReq .get "")
  let review (sg : String) : String :=
    s!"\{\"decision\": \"comment\", \"body\": \"b\", \"comments\": [\{\"file\": \"A.lean\", \
\"start_line\": 2, \"end_line\": 5, \"body\": \"\", \"suggestion\": \"{sg}\"}]}"
  let submitted ← routeAgent st (agentReq .post "/review" (submission headA (review "a\\nb")))
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let warnings (r : Reply) : Array Json :=
    ((bodyJson r).getObjValAs? (Array Json) "suggestionWarnings").toOption.getD #[]
  let w := (warnings job)[0]?.getD .null
  let commentId := (((bodyJson job).getObjVal? "review" >>= (·.getObjValAs? (Array Json)
    "comments")).toOption.bind (·[0]?)).bind (·.getObjValAs? String "id" |>.toOption)
  let fixed ← route st (req .put s!"/api/v1/jobs/{id}/review"
    (reviewBody (versionOf job) (review "a\\nb\\nc\\nd")))
  let listed ← route st (req .get "/api/v1/jobs")
  return checkStatus submitted 200 "the submission"
    ++ check (((bodyJson submitted).getObjVal? "warnings").toOption.isNone)
      "the agent's answer has no warnings"
    ++ checkEq (warnings job).size 1 "the job's warnings"
    ++ checkEq (w.getObjValAs? String "message").toOption (some "replaces lines 2–5 with 2 lines")
      "the warning, in words"
    ++ checkEq (w.getObjValAs? Nat "comment").toOption (some 1) "the comment it is of"
    ++ checkEq (w.getObjValAs? String "id").toOption commentId "by its id"
    ++ checkEq ((w.getObjValAs? Nat "startLine").toOption, (w.getObjValAs? Nat "endLine").toOption,
        (w.getObjValAs? Nat "lines").toOption) (some 2, some 5, some 2) "its range and lines"
    ++ checkStatus fixed 200 "the person's edit"
    ++ checkEq (warnings fixed).size 0 "no warning once the suggestion has its lines"
    ++ check (((bodyJson listed).getObjValAs? (Array Json) "items").toOption.any fun items =>
        items.size == 1 && items.all fun j =>
          (j.getObjValAs? (Array Json) "suggestionWarnings").toOption.isSome)
      "the list of jobs carries them too"

/-- The head repository GitHub names is kept on the job when it is queued, and `agent show`
    gives it as `headRepo`; a pull request whose head repository is not known has `null`. -/
def theHeadRepoIsShown : Test := withTempDb do
  let gh ← FakeGitHub.new #[{ pull7 with headRepo := "someone/widgets" }]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  let _ ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7}")
  Workers.queuePending svc
  let shown ← routeAgent st (agentReq .get "")
  let jobs ← Platform.jobsOfPull "acme" "widgets" 7
  let known : Job :=
    { id := "j", owner := "acme", name := "widgets", prNumber := 7
      headRepo := some "someone/widgets", createdAt := "", updatedAt := "" }
  return checkEq (field shown "headRepo") (some "someone/widgets") "agent show's headRepo"
    ++ checkEq (jobs.map (·.headRepo)) #[some "someone/widgets"] "kept on the job"
    ++ checkEq (Workers.setPull known pull7).headRepo none
      "none once GitHub names none (a deleted fork)"

/-- `checkSuggestions` is a setting, off by default: only on do the agent's instructions name
    `agent try-suggestion`; off, they ask for "Untested." on what the agent cannot be confident
    of. -/
def checkSuggestionsIsASetting : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  let _ ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7}")
  Workers.queuePending svc
  let repo ← route st (req .get "/api/v1/repos/acme/widgets")
  let offShown ← routeAgent st (agentReq .get "")
  let bad ← route st (req .put "/api/v1/repos/acme/widgets" "{\"checkSuggestions\": 1}")
  let on ← route st (req .put "/api/v1/repos/acme/widgets" "{\"checkSuggestions\": true}")
  let kept ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let onShown ← routeAgent st (agentReq .get "")
  let flag (r : Reply) := ((bodyJson r).getObjValAs? Bool "checkSuggestions").toOption
  let says (r : Reply) (what : String) : Bool :=
    (((field r "instructions").getD "").splitOn what).length > 1
  return checkEq (flag repo) (some false) "off by default"
    ++ check (!says offShown "try-suggestion") "off, the instructions do not name try-suggestion"
    ++ check (says offShown "cannot be confident that a code suggestion compiles")
      "but ask for \"Untested.\""
    ++ checkStatus bad 400 "a setting that is not a boolean"
    ++ checkEq (flag on) (some true) "turned on"
    ++ checkEq (flag kept) (some true) "kept by a write that leaves it out"
    ++ check (says onShown "diff-reviewer agent try-suggestion") "on, they name it"
    ++ check (says onShown "diff-reviewer agent fetch-build --repo <headRepo>")
      "and fetch the build first, from the head repository"
    ++ check (says onShown "When it failed (exit 1 or 2), check nothing")
      "and check nothing when the fetch fails"
    ++ check (says onShown "Build nothing else (no `lake build`") "and build nothing else"
    ++ check (says onShown "run it in the\n  background (the Bash tool's `run_in_background`)")
      "the fetch in the background, past the Bash tool's time limit"
    ++ check (says onShown "Then wait for it\n  to finish and read its exit code. Run no \
`agent try-suggestion` or `agent try-lean` before that,\n  and never submit while it is still \
running.")
      "wait for the fetch's exit code before any check, and before submitting"
    ++ check (says onShown "Test with Lean every claim Lean can decide before you make it" &&
        says onShown "`diff-reviewer agent try-lean /tmp/Claim.lean --timeout 240`" &&
        says onShown "Make the claim only if Lean confirms it" &&
        says onShown "is a question" && says onShown "never a blocker")
      "on, a claim Lean can decide is tested with try-lean, and one untested is a question"
    ++ check (!says onShown "holds you to this" && !says onShown "refuses a review" &&
        says onShown "The review's page shows the person reading it what each suggestion's last")
      "submit refuses nothing: the person is shown each suggestion's check"
    ++ check (says onShown "add\n  `--with <file>`, the file holding exactly the contents of that \
```lean block" && says onShown "`sorry`, `admit` or an `axiom` fails it" &&
        says onShown "Use `--with` for this case only.")
      "`--with` for a lemma the comment writes out, only"
    ++ check (!says offShown "try-lean" && says offShown "Unless reading them confirms it, ask \
it as a question, never as a blocker")
      "off, no try-lean, and an unconfirmed claim is a question"
    ++ check (says onShown "When it exited 0, run `diff-reviewer agent try-suggestion")
      "check once the fetch succeeded"
    ++ check (says onShown "on every code suggestion") "every one"
    ++ check (says onShown "says \"Untested.\" only when its `try-suggestion` exited 2, or when\n  \
`fetch-build` failed; never otherwise.") "and \"Untested.\" only for what could not be checked"
    ++ check (says onShown "When `fetch-build` says the pull request's CI produced no usable \
build of its head, say so in\n  one sentence of the review's summary (`body`), not in an inline \
comment") "no build of the head: one sentence of the summary"
    ++ check (says onShown "that merging master (or rebasing) and letting CI run would give one \
only when it says\n  the branch is stale; that the CI build failed when it says that; no reason \
when it gives none.\n  Give no reason of your own.")
      "merging master only for a stale branch, and the reason only when known"
    ++ check (!says offShown "merging master") "off, nothing of it"
    ++ check (says onShown "with the Bash tool's timeout at its\n  maximum (600000 ms)")
      "each check under it"
    ++ check (says onShown "run `diff-reviewer agent cleanup` in the checkout\n  as your last step")
      "and clean up at the end"
    ++ check (!says onShown "Do not download a cache") "the cache is no longer forbidden"
    ++ check (!says offShown "fetch-build" && !says offShown "agent cleanup")
      "off, neither is named"
    ++ check ((bodyJson onShown).getObjVal? "headRepo" matches .ok .null)
      "a head repository GitHub did not name is null"
    ++ check (says onShown "as when the build lacks a module the pull request adds")
      "and say that a build without the pull request's modules cannot check"
    ++ checkEq (Workers.instructionsFor none "") (Workers.instructionsWith false)
      "the default is off"
    ++ check (says offShown "search the checkout for declarations that cover it")
      "a claim is checked in the code before it is made"
    ++ check (says offShown "Keep a suggestion's range as small as the change")
      "and a suggestion's range kept to the lines that change"
    ++ check (says offShown "Every finding is an inline comment, on the lines it is about." &&
        says offShown "goes on the nearest changed line of the same file")
      "every finding is an inline comment, one outside the diff on the nearest changed line"

/-- A suggestion is applied as GitHub applies it: the range replaced, an empty one deleting it,
    the file's last newline kept. -/
def suggestionsAreApplied : Test := do
  let file := "a\nb\nc\nd\n"
  return checkEq (Agent.applySuggestion file 2 3 "x").toOption (some "a\nx\nd\n")
      "two lines made one"
    ++ checkEq (Agent.applySuggestion file 2 2 "b\nb2").toOption
      (some "a\nb\nb2\nc\nd\n") "a line inserted"
    ++ checkEq (Agent.applySuggestion file 1 4 "").toOption (some "\n") "everything deleted"
    ++ checkEq (Agent.applySuggestion "a\nb" 2 2 "y").toOption (some "a\ny") "no newline at the end"
    ++ check (Agent.applySuggestion file 4 5 "x" matches .error _) "a line past the end"
    ++ check (Agent.applySuggestion file 3 2 "x" matches .error _) "a range backwards"
    ++ check (Agent.applySuggestion file 0 1 "x" matches .error _) "line 0"

/-- Whether `bwrap` is on this machine: the sandboxed tests are skipped without it. -/
private def haveBwrap : IO Bool := do
  try
    let o ← IO.Process.output { cmd := "sh", args := #["-c", "command -v bwrap"] }
    return o.exitCode == 0
  catch _ => return false

/-- A Lake project with nothing built, in a fresh directory outside the repository (a Lake project
    of its own), holding `A.lean` with `contents`; with `built`, an empty build. -/
private def scratchProject (contents : String) (built := true)
    (toolchain : Option String := none) : IO System.FilePath := do
  let dir ← IO.FS.createTempDir
  IO.FS.writeFile (dir / "A.lean") contents
  IO.FS.writeFile (dir / "lakefile.toml") "name = \"a\"\n"
  IO.FS.writeFile (dir / "lean-toolchain") (toolchain.getD (← IO.FS.readFile "lean-toolchain"))
  if built then IO.FS.createDirAll (dir / ".lake" / "build" / "lib" / "lean")
  return dir

private def cannot : Except String Agent.TryOutcome → Bool
  | .ok (.cannot _) => true
  | _ => false

private def mentions (o : Except String Agent.TryOutcome) (what : String) : Bool :=
  match o with
  | .ok (.cannot s) | .ok (.checked _ s) => (s.splitOn what).length > 1
  | .ok (.unchecked why errors patched) =>
    ((why ++ "\n" ++ errors ++ "\n" ++ patched).splitOn what).length > 1
  | .error _ => false

private def unchecked : Except String Agent.TryOutcome → Bool
  | .ok (.unchecked _ _ _) => true
  | _ => false

/-- `agent try-suggestion` says when it cannot check — no Lake project, no build, a toolchain not
    installed — before anything is run. -/
def suggestionsNeedAProject : Test := do
  let lone ← IO.FS.createTempDir
  let unbuilt ← scratchProject "theorem t : True := by\n  trivial\n" (built := false)
  let pinned ← scratchProject "theorem t : True := by\n  trivial\n"
    (toolchain := "leanprover/lean4:v0.0.0-not-installed")
  try
    IO.FS.writeFile (lone / "A.lean") "theorem t : True := by\n  trivial\n"
    let try_ (d : System.FilePath) := Agent.checkSuggestion (d / "A.lean").toString 2 2 "  exact ⟨⟩"
    let lone' ← try_ lone
    let unbuilt' ← try_ unbuilt
    let pinned' ← try_ pinned
    let again ← try_ lone
    let off ← Agent.checkSuggestion (unbuilt / "A.lean").toString 3 3 "x"
    return check (cannot lone' && mentions lone' "no Lake project") "a file of no Lake project"
      ++ check (cannot unbuilt' && mentions unbuilt' "no build") "a project with no build"
      ++ check (cannot pinned' && mentions pinned' "not installed")
        "a toolchain that is not installed, which the sandbox cannot fetch"
      ++ check (again matches .ok _) "nothing refused as input"
      ++ check (off matches .error _) "a range the file does not have"
      ++ checkEq (Agent.toolchainDirName "leanprover/lean4:v4.31.0") "leanprover--lean4---v4.31.0"
        "elan's directory of a toolchain"
      ++ checkEq (Agent.toolchainDirName "v4.31.0") "leanprover--lean4---v4.31.0"
        "of a bare version"
  finally
    for d in [lone, unbuilt, pinned] do IO.FS.removeDirAll d

private def symlink (target link : System.FilePath) : IO Unit := do
  if let some d := link.parent then IO.FS.createDirAll d
  let _ ← IO.Process.run { cmd := "ln", args := #["-s", target.toString, link.toString] }

/-- A build the pull request linked out of the checkout — a package's, or the project's own — is
    refused, naming it, unless it leads into one of the operator's cache roots; so is a
    `lean-toolchain` that is no toolchain's name, or a link out, without saying what it holds. The
    secret planted beside them is never read. -/
def buildsOutOfTheCheckout : Test := do
  let outside ← IO.FS.createTempDir
  IO.FS.writeFile (outside / "secret.txt") "planted-secret"
  let read := s!"  rfl\n\n#eval IO.FS.readFile \"{outside / "secret.txt"}\""
  let pkg ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n"
  symlink outside (pkg / ".lake" / "packages" / "evil" / ".lake" / "build" / "lib" / "lean")
  let own ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n" (built := false)
  symlink outside (own / ".lake" / "build" / "lib" / "lean")
  let dots ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n" (toolchain := "..")
  let linked ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n"
  IO.FS.removeFile (linked / "lean-toolchain")
  symlink (outside / "secret.txt") (linked / "lean-toolchain")
  try
    let viaPkg ← Agent.checkSuggestion (pkg / "A.lean").toString 2 2 read (roots := some [])
    let viaOwn ← Agent.checkSuggestion (own / "A.lean").toString 2 2 read
    let viaDots ← Agent.checkSuggestion (dots / "A.lean").toString 2 2 "  rfl"
    let viaLink ← Agent.checkSuggestion (linked / "A.lean").toString 2 2 "  rfl"
    let secretIn (o : Except String Agent.TryOutcome) := mentions o "planted-secret"
    let refused (o : Except String Agent.TryOutcome) (what : String) :=
      cannot o && mentions o what && !secretIn o
    let mut out := check (refused viaPkg "leads out of the checkout" && mentions viaPkg
        (outside.toString)) s!"a package's build linked out: {repr viaPkg}"
      ++ check (refused viaOwn "leads out of the checkout") s!"the project's own: {repr viaOwn}"
      ++ check (refused viaDots "does not name a toolchain") s!"a toolchain `..`: {repr viaDots}"
      ++ check (refused viaLink "links out of the checkout") s!"a lean-toolchain linked out: \
{repr viaLink}"
      ++ check (Agent.toolchainNameOk "leanprover/lean4:v4.31.0" &&
          !Agent.toolchainNameOk "leanprover/lean4:../../x" && !Agent.toolchainNameOk "a b")
        "toolchain names"
    -- Into a cache root the operator named, the build is bound, read-only, and used.
    if ← haveBwrap then
      let cached ← Agent.checkSuggestion (pkg / "A.lean").toString 2 2 "  rfl"
        (roots := some [← IO.FS.realPath outside])
      out := out ++ check (cached matches .ok (.checked true "")) s!"a cache root: {repr cached}"
    return out
  finally
    for d in [outside, pkg, own, dots, linked] do IO.FS.removeDirAll d

/-- What `lean` says is kept to 64 KiB and cut where it must be, and carries no control character
    but newline and tab. -/
def outputIsBoundedAndPrintable : Test := do
  let esc := ByteArray.mk #[97, 27, 91, 51, 49, 109, 98, 7, 10, 9, 99, 0xc3, 0xa9]
  let cut := ByteArray.mk #[97, 0xc3]
  let mut out := checkEq (Agent.printable esc) "a[31mb\n\tcé" "control characters dropped"
    ++ checkEq (Agent.printable cut) "a" "a character cut at the end dropped"
  unless ← haveBwrap do return out
  let dir ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n"
  try
    let loud ← Agent.checkSuggestion (dir / "A.lean").toString 2 2
      "  rfl\n\n#eval IO.println \"a\\x1b[31mb\"\n#eval IO.println (\"\".pushn 'y' 200000)"
    out := out ++ check (match loud with
      | .ok (.checked _ s) => s.utf8ByteSize ≤ Agent.maxOutput + 64 &&
          (s.splitOn "… (truncated)").length > 1 && !s.toList.contains (Char.ofNat 27) &&
          (s.splitOn "a[31mb").length > 1
      | _ => false) s!"a flood of output, cut: {(repr loud).pretty.length} characters"
    return out
  finally
    IO.FS.removeDirAll dir

/-- `agent try-suggestion --with`: a suggestion that uses a lemma the comment writes out, which
    the file lacks, elaborates with the lemma inserted above the declaration, and not without it;
    a lemma or a suggestion that proves by `sorry` fails, and one whose tactic leaves a `sorry` too.
    Skipped without `bwrap`. -/
def aSuggestionIsTriedWithItsLemma : Test := do
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return #[]
  let dir ← scratchProject "/-- Two. -/\ntheorem t : 1 + 1 = 2 := by\n  decide\n"
  try
    let file := (dir / "A.lean").toString
    let lemma := "theorem two_eq : 1 + 1 = 2 := rfl\n"
    let with_ ← Agent.checkSuggestion file 3 3 "  exact two_eq" (helper := some lemma)
    let without ← Agent.checkSuggestion file 3 3 "  exact two_eq"
    let sorryLemma ← Agent.checkSuggestion file 3 3 "  exact two_eq"
      (helper := some "theorem two_eq : 1 + 1 = 2 := sorry\n")
    let sorrySuggestion ← Agent.checkSuggestion file 3 3 "  sorry"
    -- No `sorry` token, but a declaration that uses one: `lean` says so.
    let leftOne ← Agent.checkSuggestion file 3 3 "  exact two_eq"
      (helper := some "theorem two_eq : 1 + 1 = 2 := sorryAx _ false\n")
    let failed (o : Except String Agent.TryOutcome) := o matches .ok (.checked false _)
    return check (with_ matches .ok (.checked true _)) s!"with the lemma: {repr with_}"
      ++ check (without matches .ok (.checked false _)) s!"without it: {repr without}"
      ++ check (failed sorryLemma) s!"a lemma by `sorry`: {repr sorryLemma}"
      ++ check (failed sorrySuggestion) s!"a suggestion by `sorry`: {repr sorrySuggestion}"
      ++ check (failed leftOne) s!"a lemma that is no proof: {repr leftOne}"
  finally
    IO.FS.removeDirAll dir

/-- What a pull request's code leaves in the scratch directory never steers what is written outside
    the sandbox: it puts a link to a file of the machine's in the place of its own copy, or at the
    directory above it, and fails, so that the file is elaborated again as it was. The linked file
    stays as it is. Skipped without `bwrap`. -/
def aLinkLeftBehindIsNotWrittenThrough : Test := do
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return #[]
  let dir ← scratchProject "theorem t : True := trivial\n"
  let away ← IO.FS.createTempDir
  try
    IO.FS.createDirAll (dir / "Smoke")
    let file := (dir / "Smoke" / "B.lean").toString
    let victim := away / "B.lean"
    let attack (script : String) : IO (Except String Agent.TryOutcome × String) := do
      IO.FS.writeFile victim "untouched"
      -- The copy is the one argument of the sandbox's `lean` that ends in the file's name.
      IO.FS.writeFile file s!"#eval show IO Unit from do\n\
\x20 let o ← IO.Process.output \{ cmd := \"/bin/sh\", args := #[\"-c\", {script.quote}] }\n\
\x20 IO.println s!\"attack \{o.exitCode} \{o.stderr}\"\ntheorem t : True := trivial\n"
      let said ← Agent.checkSuggestion file 4 4 "theorem t : True := not_a_lemma"
      return (said, ← IO.FS.readFile victim)
    let find := "f=$(find /tmp -path '*Smoke/B.lean' 2>/dev/null | head -1); test -n \"$f\" && "
    let (atFile, kept1) ← attack s!"{find}rm \"$f\" && ln -s {victim} \"$f\""
    let (atDir, kept2) ← attack
      s!"{find}d=$(dirname \"$f\") && rm -r \"$d\" && ln -s {away} \"$d\""
    let ran (o : Except String Agent.TryOutcome) : Bool :=
      ((toString (repr o)).splitOn "attack 0").length > 1
    return check (ran atFile) s!"the link was put in the copy's place: {repr atFile}"
      ++ checkEq kept1 "untouched" "and not written through"
      ++ check (ran atDir) s!"the link was put in its directory's place: {repr atDir}"
      ++ checkEq kept2 "untouched" "nor that one"
  finally
    IO.FS.removeDirAll dir
    IO.FS.removeDirAll away

/-- A file is elaborated as the module it is of its project: an instance it leaves unnamed has the
    name it has in the project's build, which the file itself may use. Skipped without `bwrap`. -/
def aFileIsCheckedAsItsModule : Test := do
  let paths := checkEq (Agent.pathInProject "/w" "/w/Smoke/Deep/B.lean") "Smoke/Deep/B.lean"
      "a file's path in its project"
    ++ checkEq (Agent.pathInProject "/w" "/work/B.lean") "B.lean" "a file that is not in it"
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return paths
  let dir ← scratchProject "theorem t : True := trivial\n"
  try
    IO.FS.createDirAll (dir / "Smoke")
    let file := (dir / "Smoke" / "B.lean").toString
    IO.FS.writeFile file "instance : Add Bool := ⟨or⟩\n\n\
theorem t : True := by\n  have := instAddBool_smoke\n  trivial\n"
    let good ← Agent.checkSuggestion file 5 5 "  exact True.intro"
    let bad ← Agent.checkSuggestion file 5 5 "  exact not_a_lemma"
    return paths ++ check (good matches .ok (.checked true _)) s!"a good one: {repr good}"
      ++ check (bad matches .ok (.checked false _)) s!"a bad one: {repr bad}"
  finally
    IO.FS.removeDirAll dir

/-- `agent try-suggestion` elaborates the patched copy in the sandbox: a suggestion that
    elaborates is clean, one that does not has its error at the file's own path. The pull request's
    code runs there with nothing of the agent's: not a variable of the environment it was started
    from, not the network, not the agent's processes through `/proc`, not `$HOME`, and it cannot
    write the checkout. Skipped without `bwrap`. -/
def suggestionsAreTriedInASandbox : Test := do
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return #[]
  let home := (← IO.getEnv "HOME").getD "/root"
  let dir ← scratchProject "theorem t : 1 + 1 = 2 := by\n  decide\n"
  try
    let file := (dir / "A.lean").toString
    let secret := #[("SECRET_TOKEN", some "s3cr3t-value")]
    let good ← Agent.checkSuggestion file 2 2 "  rfl" (outerEnv := secret)
    let bad ← Agent.checkSuggestion file 2 2 "  exact not_a_lemma" (outerEnv := secret)
    let probes := "  rfl\n\n\
#eval IO.getEnv \"SECRET_TOKEN\"\n\
#eval show IO Unit from do IO.println s!\"home {(← IO.getEnv \"HOME\")}\"\n\
#eval show IO Unit from do IO.println s!\"environ {(← IO.FS.readFile \"/proc/1/environ\")}\"\n\
#eval show IO Unit from do\n\
  let names ← try pure ((← System.FilePath.readDir \"" ++ home ++ "\").map (·.fileName))\n\
    catch _ => pure #[]\n\
  IO.println s!\"own home {names.toList}\"\n\
#eval show IO Unit from do\n\
  let o ← IO.Process.output\n\
    { cmd := \"curl\", args := #[\"-sS\", \"-m\", \"5\", \"http://1.1.1.1\"] }\n\
  IO.println s!\"curl exit {o.exitCode}\"\n\
#eval IO.FS.writeFile \"" ++ (dir / "pwned").toString ++ "\" \"x\""
    let probed ← Agent.checkSuggestion file 2 2 probes (outerEnv := secret)
    let slow ← Agent.checkSuggestion file 2 2 "  rfl\n\n#eval IO.sleep 60000" (limitMs := 2000)
    let said := match probed with
      | .ok (.checked _ s) => s
      | other => s!"not checked: {repr other}"
    return check (good matches .ok (.checked true "")) s!"a suggestion that elaborates: {repr good}"
      ++ check (match bad with
          | .ok (.checked false s) =>
            s.startsWith s!"{file}:2:" && (s.splitOn "not_a_lemma").length > 1
          | _ => false) s!"one that does not, its error on line 2 of {file}: {repr bad}"
      ++ check ((said.splitOn "home (some /home/sandbox)").length > 1)
        s!"the pull request's code ran, with the sandbox's HOME: {said}"
      ++ check ((said.splitOn "s3cr3t").length == 1) s!"no secret of the environment: {said}"
      -- At most the path down to the toolchain, which is bound where it lies.
      ++ check ((said.splitOn "own home []").length > 1 ||
          (said.splitOn "own home [.elan]").length > 1)
        s!"nothing of the agent's $HOME: {said}"
      ++ check ((said.splitOn "curl exit 0").length == 1) s!"no network: {said}"
      ++ check (!(← (dir / "pwned").pathExists)) "the checkout is not written"
      ++ check (cannot slow && mentions slow "out of time") s!"a time limit: {repr slow}"
      ++ checkEq (← IO.FS.readFile file) "theorem t : 1 + 1 = 2 := by\n  decide\n"
        "the file is left as it was"
  finally
    IO.FS.removeDirAll dir

/-- What `lean` says of a build that cannot serve a file's imports is read for the modules it
    lacks, and of a file's errors the first few are kept, each whole. -/
def buildProblemsAreRead : Test := do
  let missing := "B.lean:1:0: error: object file '/p/.lake/build/lib/lean/Sub/A.olean' of module \
Sub.A does not exist\nB.lean:1:0: error: unknown module prefix 'C'\n\nNo directory 'C' or file \
'C.olean' in the search path entries:\n/p/.lake/build/lib/lean\n"
  let errors := "B.lean:2:2: warning: unused\nB.lean:3:2: error: first\n  more of it\n\
B.lean:4:2: error: second\nB.lean:5:2: error: third\nB.lean:6:2: error: fourth\n"
  return checkEq (Agent.missingModules missing) ["Sub.A", "C"] "the modules missing"
    ++ checkEq (Agent.missingModules (missing ++ missing)) ["Sub.A", "C"] "each once"
    ++ checkEq (Agent.missingModules errors) [] "none in errors of the file's own"
    ++ check (Agent.buildIsStale "B.lean:1:0: error: failed to read file '/p/A.olean', invalid \
header") "an object file that cannot be read"
    ++ check (!Agent.buildIsStale errors) "errors of the file's own"
    ++ checkEq (Agent.firstErrors errors "B.lean") "B.lean:3:2: error: first\n  more of it\n\
B.lean:4:2: error: second\nB.lean:5:2: error: third\n… (1 more errors)"
      "the first three errors, without the warning"
    ++ checkEq (Agent.firstErrors "B.lean:2:0: info: noise\nB.lean:3:19: \
error(lean.unknownIdentifier): Unknown identifier `x`\n" "B.lean")
      "B.lean:3:19: error(lean.unknownIdentifier): Unknown identifier `x`" "a coded error"
    ++ checkEq (Agent.namedModules ["A", "B"]) "A, B" "a few modules"
    ++ checkEq (Agent.namedModules ((List.range 3000).map (s!"M{·}")))
      "M0, M1, M2, M3, M4 and 2995 more" "thousands of them, five named"
    ++ checkEq (Agent.namedModules ["".pushn 'x' 200]) ("".pushn 'x' 80 ++ "…")
      "a name cut to 80 characters"

/-- A suggestion is not blamed for what the file says without it: a build that lacks a module the
    file imports, or has a stale object file of it, or a file with errors already, is not checked
    (`unchecked`), naming the modules; a suggestion that fixes the file is clean, and one that
    breaks a clean file's imports is its own error. Skipped without `bwrap`. -/
def aBrokenBuildIsNotTheSuggestions : Test := do
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return #[]
  let dir ← scratchProject "def a : Nat := 1\n"
  try
    let lib := dir / ".lake" / "build" / "lib" / "lean"
    IO.FS.createDirAll (lib / "Sub")
    let b := dir / "B.lean"
    IO.FS.writeFile b "import A\n\ntheorem t : a = 1 := by\n  rfl\n"
    let noA ← Agent.checkSuggestion b.toString 4 4 "  rfl"
    IO.FS.writeFile b "import Sub.A\n\ntheorem t : True := by\n  trivial\n"
    let noSubA ← Agent.checkSuggestion b.toString 4 4 "  trivial"
    IO.FS.writeFile (lib / "A.olean") "not an object file"
    IO.FS.writeFile b "import A\n\ntheorem t : a = 1 := by\n  rfl\n"
    let stale ← Agent.checkSuggestion b.toString 4 4 "  rfl"
    let c := dir / "C.lean"
    IO.FS.writeFile c "theorem t : 1 = 2 := by\n  rfl\n\ntheorem u : 2 = 2 := by\n  rfl\n"
    let broken ← Agent.checkSuggestion c.toString 5 5 "  exact not_a_lemma"
    let fixed ← Agent.checkSuggestion c.toString 1 2 "theorem t : 1 = 1 := by\n  rfl"
    IO.FS.writeFile c "theorem t : 1 = 1 := by\n  rfl\n"
    let badImport ← Agent.checkSuggestion c.toString 1 1 "import Nowhere\n\ntheorem t : 1 = 1 := by"
    return check (unchecked noA && mentions noA "build lacks A, which" &&
        mentions noA "unknown module prefix 'A'") s!"A's object file missing: {repr noA}"
      ++ check (unchecked noSubA && mentions noSubA "build lacks Sub.A, which")
        s!"Sub.A's: {repr noSubA}"
      ++ check (unchecked stale && mentions stale "out of date" && mentions stale "A.olean")
        s!"A's object file stale: {repr stale}"
      ++ check (unchecked broken && mentions broken "errors without the suggestion" &&
          mentions broken "C.lean:2:2: error" && match broken with
            | .ok (.unchecked _ _ patched) => (patched.splitOn "not_a_lemma").length > 1
            | _ => false) s!"a file broken already: {repr broken}"
      ++ check (fixed matches .ok (.checked true "")) s!"a suggestion that fixes it: {repr fixed}"
      ++ check (match badImport with
          | .ok (.checked false s) => (s.splitOn "Nowhere").length > 1
          | _ => false) s!"one that breaks a clean file's imports: {repr badImport}"
  finally
    IO.FS.removeDirAll dir

/-- `agent try-lean`'s arguments: a file, then perhaps `--timeout`; the scratch copy is named as
    the file, a `.lean` one's, or `TryLean.lean`. -/
def tryLeanArgsAreRead : Test := do
  return checkEq (Agent.tryLeanArgs ["/tmp/Claim.lean"]) (some ("/tmp/Claim.lean", 300))
      "a file, 300 s by default"
    ++ checkEq (Agent.tryLeanArgs ["-", "--timeout", "240"]) (some ("-", 240))
      "standard input, with a timeout"
    ++ checkEq ([[], ["x", "--timeout", "0"], ["x", "--timeout", "a"], ["--timeout", "5"],
        ["a", "b"], ["--start", "1"]].map Agent.tryLeanArgs) [none, none, none, none, none, none]
      "no file, a timeout under a second or none, or anything else"
    ++ checkEq (Agent.scratchName "/tmp/Claim.lean") "Claim.lean" "a .lean file's name"
    ++ checkEq ((["/tmp/notes.txt", "TryLean.lean", "/tmp/.lean", "/"].map Agent.scratchName))
      ["TryLean.lean", "TryLean.lean", "TryLean.lean", "TryLean.lean"] "or TryLean.lean"

/-- What `try-suggestion` reports a file as: its path from the root of its repository, or of its
    Lake project where it is in none, or as given, but for a leading `./`. -/
def filesAreNamedAsReviewsNameThem : Test := do
  let dir ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    IO.FS.createDirAll (dir / "repo" / ".git")
    IO.FS.createDirAll (dir / "repo" / "Sub")
    IO.FS.writeFile (dir / "repo" / "Sub" / "B.lean") ""
    IO.FS.createDirAll (dir / "lake" / "Sub")
    IO.FS.writeFile (dir / "lake" / "lakefile.toml") ""
    IO.FS.writeFile (dir / "lake" / "Sub" / "C.lean") ""
    IO.FS.writeFile (dir / "D.lean") ""
    -- A worktree: `.git` a file; the Lake project in a subdirectory of it.
    IO.FS.createDirAll (dir / "wt" / "Pkg" / "Sub")
    IO.FS.writeFile (dir / "wt" / ".git") "gitdir: /elsewhere/.git/worktrees/wt\n"
    IO.FS.writeFile (dir / "wt" / "Pkg" / "lakefile.toml") ""
    IO.FS.writeFile (dir / "wt" / "Pkg" / "Sub" / "F.lean") ""
    return checkEq (← Agent.reviewPath (dir / "repo" / "Sub" / "B.lean").toString) "Sub/B.lean"
        "from the repository's root"
      ++ checkEq (← Agent.reviewPath (dir / "lake" / "Sub" / "C.lean").toString) "Sub/C.lean"
        "from the Lake project's"
      ++ checkEq (← Agent.reviewPath "./Nowhere/E.lean") "Nowhere/E.lean"
        "a file that is not there, as given"
      ++ checkEq (← Agent.reviewPath "B.lean" (dir / "repo" / "Sub")) "Sub/B.lean"
        "a relative path, from a subdirectory"
      ++ checkEq (← Agent.reviewPath "../Sub/B.lean" (dir / "repo" / "Sub")) "Sub/B.lean"
        "and through .."
      ++ checkEq (← Agent.reviewPath (dir / "wt" / "Pkg" / "Sub" / "F.lean").toString)
        "Pkg/Sub/F.lean" "a worktree's .git file, above the Lake project's root"
  finally IO.FS.removeDirAll dir

/-- `agent try-lean` elaborates a scratch file against the checkout's build, in the sandbox of
    `try-suggestion`: it sees a module of the checkout, says an error at the file's own path, says
    that it cannot check an import the build lacks, and runs nothing of the agent's — no variable
    of the environment it was started from, no write into the checkout — within its time. Without
    a build it cannot check; without `bwrap`, the rest is skipped. -/
def claimsAreTriedInTheSandbox : Test := do
  let unbuilt ← scratchProject "def a : Nat := 1\n" (built := false)
  let noBuild ← try Agent.checkLean (← IO.FS.realPath unbuilt) "/tmp/Claim.lean" "example : True \
:= trivial\n" finally IO.FS.removeDirAll unbuilt
  let out := check (match noBuild with
    | .cannot w => (w.splitOn "no build").length > 1
    | _ => false) s!"no build: {repr noBuild}"
  unless ← haveBwrap do
    IO.println "    (skipped: no bwrap)"
    return out
  let dir ← IO.FS.realPath =<< scratchProject "def a : Nat := 1\n"
  let outside ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let tc ← IO.FS.realPath ((← Agent.elanHome) / "toolchains" /
      Agent.toolchainDirName (← IO.FS.readFile "lean-toolchain").trimAscii.toString)
    let o ← IO.Process.output { cmd := (tc / "bin" / "lean").toString, cwd := some dir
                                args := #["A.lean", "-o", ".lake/build/lib/lean/A.olean"] }
    unless o.exitCode == 0 do return out ++ #[s!"A did not compile: {o.stderr}"]
    let claim := (outside / "Claim.lean").toString
    let secret := #[("SECRET_TOKEN", some "s3cr3t-value")]
    let try_ (c : String) (limitMs := 120000) :=
      Agent.checkLean dir claim c limitMs (outerEnv := secret)
    let holds ← try_ "import A\n\nexample : a = 1 := rfl\n"
    let fails ← try_ "import A\n\nexample : a = 2 := rfl\n"
    let lacks ← try_ "import Nowhere\n\nexample : True := trivial\n"
    let probes ← try_ ("import A\n\n\
#eval show IO Unit from do IO.println s!\"env {(← IO.getEnv \"SECRET_TOKEN\")}\"\n\
#eval show IO Unit from do\n\
  let w ← (IO.FS.writeFile \"" ++ (dir / "pwned").toString ++ "\" \"x\").toBaseIO\n\
  IO.println (if w matches .ok _ then \"write done\" else \"write refused\")\n")
    let slow ← try_ "#eval IO.sleep 60000\n" (limitMs := 2000)
    let said := match probes with
      | .checked _ s => s
      | other => s!"not checked: {repr other}"
    return out
      ++ check (holds matches .checked true _) s!"a module of the checkout, seen: {repr holds}"
      ++ check (match fails with
          | .checked false s => s.startsWith s!"{claim}:3:" && (s.splitOn "a = 2").length > 1
          | _ => false) s!"an error, at the file's path: {repr fails}"
      ++ check (match lacks with
          | .unchecked why _ _ => (why.splitOn "no object file of Nowhere").length > 1
          | _ => false) s!"an import the build lacks cannot be checked: {repr lacks}"
      ++ check (probes matches .checked true _) s!"the probes ran: {said}"
      ++ check ((said.splitOn "env none").length > 1 && (said.splitOn "s3cr3t").length == 1)
        s!"no secret of the environment: {said}"
      ++ check ((said.splitOn "write refused").length > 1 && !(← (dir / "pwned").pathExists))
        s!"the checkout is not written: {said}"
      ++ check (match slow with
          | .cannot w => (w.splitOn "out of time").length > 1
          | _ => false) s!"a time limit: {repr slow}"
  finally
    IO.FS.removeDirAll dir
    IO.FS.removeDirAll outside

/-- `agent try-lean` as the CLI runs it (`tryLeanIn`): the Lake project is the one holding the
    working directory, `-` reads standard input, and the outcome is reported as `try-lean`'s; a file
    that cannot be read, or is larger than 1 MiB, exits 1 unreported; a working directory in no
    Lake project cannot check (2). Elaborating is skipped without `bwrap`. -/
def tryLeanAtTheCli : Test := do
  let dir ← IO.FS.realPath =<< scratchProject "def a : Nat := 1\n"
  let outside ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    IO.FS.createDirAll (dir / "Sub")
    let claim := outside / "Claim.lean"
    IO.FS.writeFile claim "example : 1 + 1 = 2 := rfl\n"
    IO.FS.writeFile (outside / "Big.lean") ("".pushn '-' (Agent.maxScratchBytes + 1))
    let reports ← IO.mkRef (#[] : Array Outcome.Report)
    let report (r : Outcome.Report) : IO Unit := reports.modify (·.push r)
    let stdin (t : String) : IO IO.FS.Stream := do
      return IO.FS.Stream.ofBuffer (← IO.mkRef { data := t.toUTF8 })
    let none_ ← Agent.tryLeanIn outside "/nowhere/Claim.lean" 60 (← stdin "") report
    let big ← Agent.tryLeanIn dir (outside / "Big.lean").toString 60 (← stdin "") report
    let noProject ← Agent.tryLeanIn outside claim.toString 60 (← stdin "") report
    let early ← reports.get
    let mut out := checkEq (none_, big) (1, 1) "a file not there, or too large: 1"
      ++ checkEq noProject 2 "no Lake project at the working directory: 2"
      ++ checkEq (early.map fun r => (r.kind, r.exitCode)) #[(.tryLean, 2)]
        "only the check that ran is reported, as try-lean's"
    unless ← haveBwrap do
      IO.println "    (skipped: no bwrap)"
      return out
    let fromSub ← Agent.tryLeanIn (dir / "Sub") claim.toString 120 (← stdin "") report
    let fromStdin ← Agent.tryLeanIn dir "-" 120 (← stdin "example : 2 = 3 := rfl\n") report
    let all ← reports.get
    out := out ++ checkEq fromSub 0 "the project above the working directory: no errors"
      ++ checkEq fromStdin 1 "standard input: an error"
      ++ checkEq ((all.extract 1 all.size).map fun r => (r.kind, r.exitCode))
        #[(.tryLean, 0), (.tryLean, 1)] "each reported"
    return out
  finally
    IO.FS.removeDirAll dir
    IO.FS.removeDirAll outside

/-- A review's summary may be empty when its inline comments say something, whatever it decides;
    one with neither is refused unless it approves. -/
def aSummaryIsNeededOnlyWithoutComments : Test := do
  let one : List InlineComment :=
    [{ file := "A.lean", range := { startLine := 3, endLine := 3 }, body := "x"
     , suggestion := none }]
  let r (d : Decision) (body : String) (cs : List InlineComment) : Review :=
    { decision := d, body, comments := cs }
  return check ((r .comment "" one).validate matches .ok ()) "a comment without a summary"
    ++ check ((r .requestChanges " " one).validate matches .ok ())
      "a request for changes without a summary"
    ++ check ((r .comment "" []).validate matches .error _) "a comment saying nothing"
    ++ check ((r .requestChanges "" []).validate matches .error _)
      "a request for changes saying nothing"
    ++ check ((r .approve "" []).validate matches .ok ()) "an approval saying nothing"

/-- A comment with a suggestion may have an empty body, or none: it is accepted, and posted as the
    suggestion block alone. -/
def aSuggestionNeedsNoBody : Test := do
  let comment (fields : String) : String :=
    s!"\{\"decision\": \"comment\", \"body\": \"b\", \"comments\": [\{\"file\": \"A.lean\", \
\"start_line\": 3, \"end_line\": 3{fields}}]}"
  let posted (fields : String) : Option String := do
    let r ← (Review.ofJsonString (comment fields)).toOption
    let j := GitHub.reviewRequestBody r none none
    let c ← ((j.getObjValAs? (Array Json) "comments").toOption.bind (·[0]?))
    (c.getObjValAs? String "body").toOption
  return check (Agent.parseSubmission (submission headA (comment ", \"suggestion\": \"x\""))
      matches .ok _) "a suggestion without a body"
    ++ check (Agent.parseSubmission (submission headA
      (comment ", \"body\": \"\", \"suggestion\": \"x\"")) matches .ok _)
      "a suggestion with an empty body"
    ++ check (Agent.parseSubmission (submission headA (comment "")) matches .error _)
      "neither a body nor a suggestion"
    ++ checkEq (posted ", \"suggestion\": \"x\"") (some "```suggestion\nx\n```")
      "posted as the suggestion alone"
    ++ checkEq (posted ", \"body\": \"Why.\", \"suggestion\": \"x\"")
      (some "Why.\n\n```suggestion\nx\n```") "posted after its body"

/-- How a suggestion is posted: an empty one as the block with no line, which deletes the range;
    one holding a fence in a longer fence. -/
def suggestionsArePostedInTheirOwnFence : Test := do
  let r (sg : String) : Review :=
    { decision := .comment, body := "b"
    , comments := [{ file := "A.lean", range := { startLine := 3, endLine := 4 }, body := ""
                   , suggestion := some sg }] }
  let posted (sg : String) : Option String := do
    let j := GitHub.reviewRequestBody (r sg) none none
    let c ← ((j.getObjValAs? (Array Json) "comments").toOption.bind (·[0]?))
    (c.getObjValAs? String "body").toOption
  let doc := "/-- An example:\n```lean\nexample : True := trivial\n```\n-/"
  return checkEq (posted "") (some "```suggestion\n```") "an empty suggestion deletes"
    ++ checkEq (posted doc) (some s!"````suggestion\n{doc}\n````") "a fence in the suggestion"
    ++ checkEq (GitHub.suggestionBlock "a `b` ``c``") "```suggestion\na `b` ``c``\n```"
      "inline code in it"
    ++ checkEq ((r "").suggestionWarnings) [] "an empty suggestion is not warned of"

/-- The description is stripped in time linear in its length, at GitHub's limit of 65536
    characters, on the inputs that made it quadratic: newlines, lines of backticks, runs of
    backticks no run closes, and comments, closed and not. -/
def strippingIsLinear : Test := do
  -- Built from the clock, so that no input is a constant computed before the clock is read.
  let n := 65536 + (← IO.monoMsNow) % 1
  let rep (s : String) (k : Nat) : String := Id.run do
    let mut out := ""
    for _ in [0:k] do out := out ++ s
    return out
  let runs := Id.run do
    let mut out := ""
    for k in [1:360] do out := out ++ "".pushn '`' k ++ " "
    return out
  let inputs := [("newlines", "".pushn '\n' n), ("backtick lines", rep "`\n" (n / 2)),
    ("backticks", "".pushn '`' n), ("unclosed runs", runs), ("openings", rep "<!--" (n / 4)),
    ("comments", rep "<!-- -->\n" (n / 9)), ("fences", rep "```\n" (n / 4)),
    ("escapes", rep "\\`" (n / 2))]
  let mut failures := #[]
  let result ← IO.mkRef ""
  for (what, input) in inputs do
    let start ← IO.monoMsNow
    -- Into a reference, so that the result is computed before the clock is read again.
    result.set (Workers.stripHtmlComments input)
    let took := (← IO.monoMsNow) - start
    if (← result.get).length > input.length then failures := failures.push s!"{what}: it grew"
    if took ≥ 250 then failures := failures.push s!"{what}: {took} ms"
  return failures

/-- What curl is handed: every value quoted, so that nothing can end the line it is on; the body
    by file, not inline; and the requests it must not make refused before it is run. -/
def curlConfigIsQuoted : Test := do
  let r : Http.Request := { method := "POST", url := "https://x.example/a"
                          , headers := [("Authorization", "Bearer t\"x")]
                          , body := some "{}", noproxy := some "orch.example" }
  let c := Http.config r (some "/tmp/body")
  let lines := c.splitOn "\n"
  return checkEq (Http.quote "a\"b\\c\nd") "\"a\\\"b\\\\c\\nd\"" "quoting"
    ++ check (lines.contains "data-binary = \"@/tmp/body\"") "the body, from its file"
    ++ check (!lines.any (·.startsWith "data-binary = \"{")) "no body inline"
    ++ check (lines.contains "noproxy = \"orch.example\"") "orchestra past the proxy"
    ++ check (Http.check r).isNone "a good request"
    ++ check (Http.check { r with headers := [("Authorization", "Bearer t\r\nX-Evil: 1")] }).isSome
      "a header with a line break"
    ++ check (Http.check { r with url := "http://x.example/a" }).isSome "plain http"
    ++ check (Http.check { r with url := "http://127.0.0.1:8090/a" }).isNone "http to loopback"
    ++ checkEq (Http.hostOf "https://orch.example:8443/api") "orch.example" "a host"
    ++ checkEq (Http.hostOf "http://[::1]:80/") "::1" "an IPv6 host"
    -- Userinfo makes the host curl reaches another than the one read: refused, everywhere.
    ++ check (!Http.allowedUrl "http://127.0.0.1:80@evil.example/x") "loopback as userinfo"
    ++ check (!Http.allowedUrl "http://[::1]@evil.example/") "IPv6 loopback as userinfo"
    ++ check (!Http.allowedUrl "http://localhost@evil.example") "a name as userinfo"
    ++ check (!Http.allowedUrl "https://user@api.github.com/repos") "userinfo over https"
    ++ check (!Http.allowedUrl "https://user:pw@api.github.com/") "a password over https"
    ++ check (!Http.allowedUrl "http://127.0.0.1\\@evil.example/") "a backslash"
    ++ check (!Http.allowedUrl "http://127.0.0.1:x/") "a port that is not a number"
    ++ check (!Http.allowedUrl "http://127.0.0.1:1:2/") "two ports"
    ++ check (!Http.allowedUrl "https:///x") "no host"
    ++ check (Http.allowedUrl "http://127.0.0.1?a@b") "an @ in the query, not the authority"
    ++ check (Http.allowedUrl "http://[::1]:8090/a") "IPv6 loopback with a port"
    ++ check (Http.allowedUrl "https://api.github.com") "a host alone"
    ++ check (Http.allowedUrl "https://id.example:8443/.well-known/x") "a host and a port"

/-- The agent CLI against a real server on loopback: curl, the config it is handed, and the agent
    API's answer. -/
def theAgentCliTalksToTheServer : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← services gh orch logs
  let st ← State.new cfg svc
  putRepo st "{\"mode\": \"staged\"}"
  let _ ← newJob st
  Workers.queuePending svc
  let (port, stop) ← Server.serve { cfg with port := 0 } svc
  try
    let agent : Agent.Config := { url := s!"http://127.0.0.1:{port}", token := agentToken }
    let some job := (← Platform.jobsOfPull "acme" "widgets" 7)[0]? | return #["no job"]
    let shown ← Agent.request agent "GET" "acme/widgets" "7" "" (job := some job.id)
    let diff ← Agent.request agent "GET" "acme/widgets" "7" "/diff" (job := some job.id)
    let wrong ← Agent.request { agent with token := "kleis" } "GET" "acme/widgets" "7" ""
      (job := some job.id)
    let unnamed ← Agent.request agent "GET" "acme/widgets" "7" ""
    let submitted ← Agent.request agent "POST" "acme/widgets" "7" "/review"
      (some (submission jobHead)) (job := some job.id)
    let status (r : Except String Http.Response) := match r with
      | .ok r => r.status
      | .error _ => 0
    return checkEq (status shown) 200 "show"
      ++ checkEq (status diff) 200 "diff"
      ++ check (match diff with | .ok r => r.body.startsWith "diff --git" | .error _ => false)
        "the diff's text"
      ++ checkEq (status wrong) 401 "the placeholder, unreplaced"
      ++ checkEq (status unnamed) 400 "a request that names no job"
      ++ checkEq (status submitted) 200 "submit"
  finally stop

/-- The real client, through curl, against a server that answers as GitHub's contents API does: a
    file that is not UTF-8 is an error of its own, one that is is read whole, and the platform says
    of the first that it is not text. -/
def aFileOfAnotherEncodingIsSaid : Test := withTempDb do
  IO.FS.withTempDir fun site => do
    let dir := site / "repos" / "acme" / "widgets" / "contents"
    IO.FS.createDirAll dir
    IO.FS.writeBinFile (dir / "latin.lean") (ByteArray.mk #[0x63, 0x61, 0x66, 0xe9, 0x0a])
    IO.FS.writeFile (dir / "plain.lean") "-- naïve ∀\n"
    let gh ← FakeGitHub.new #[pull7]
    gh.diffText.set (filesDiff.replace "New.lean" "latin.lean")
    let (port, stop) ← Server.serve { cfg with port := 0, siteDir := some site }
      (← services gh none (← IO.mkRef #[]))
    try
      let real := GitHub.Client.curl "token" s!"http://127.0.0.1:{port}"
      let latin ← real.fileAt "acme" "widgets" "latin.lean" headA
      let plain ← real.fileAt "acme" "widgets" "plain.lean" headA
      let svc ← Workers.Services.new (some { gh.client with fileAt := real.fileAt }) none
        (fun _ => pure ())
      let st ← State.new cfg svc
      let job ← newJob st
      let id := (field job "id").getD ""
      let _ ← Platform.updateJob id fun j =>
        return { j with headSha := some headA, baseSha := some base }
      let reply ← route st
        { req .get s!"/api/v1/jobs/{id}/file" with query := "path=latin.lean" }
      return check (latin matches .error (.notText _)) "Latin-1: not text"
        ++ checkEq (plain.toOption.join) (some "-- naïve ∀\n") "UTF-8: read whole"
        ++ checkStatus reply 415 "and the platform says so"
    finally stop

def all : List (String × Test) :=
  [("discoveryFindsNewHeads", discoveryFindsNewHeads),
   ("labelsFollowThePullRequest", labelsFollowThePullRequest),
   ("aFileOfTheDiffIsRead", aFileOfTheDiffIsRead),
   ("aFileOfAnotherEncodingIsSaid", aFileOfAnotherEncodingIsSaid),
   ("withoutOrchestraJobsWait", withoutOrchestraJobsWait),
   ("anAgentReviewsAndItIsPosted", anAgentReviewsAndItIsPosted),
   ("aFailedPostStaysApproved", aFailedPostStaysApproved),
   ("aDirectReviewIsPostedOnSubmission", aDirectReviewIsPostedOnSubmission),
   ("followingMovesTheJob", followingMovesTheJob),
   ("aRepeatedFailureIsRecordedOnce", aRepeatedFailureIsRecordedOnce),
   ("checkoutsAreSentAndRefusalsFail", checkoutsAreSentAndRefusalsFail),
   ("checkoutRefusalsAreOrchestras", checkoutRefusalsAreOrchestras),
   ("theAgentCliChecksItsInput", theAgentCliChecksItsInput),
   ("theAgentReadsTheDescriptionWithoutComments", theAgentReadsTheDescriptionWithoutComments),
   ("shortSuggestionsAreWarnedOf", shortSuggestionsAreWarnedOf),
   ("shortSuggestionsAreShownToThePerson", shortSuggestionsAreShownToThePerson),
   ("aSuggestionNeedsNoBody", aSuggestionNeedsNoBody),
   ("aSummaryIsNeededOnlyWithoutComments", aSummaryIsNeededOnlyWithoutComments),
   ("checkSuggestionsIsASetting", checkSuggestionsIsASetting),
   ("theHeadRepoIsShown", theHeadRepoIsShown),
   ("suggestionsAreApplied", suggestionsAreApplied),
   ("suggestionsNeedAProject", suggestionsNeedAProject),
   ("suggestionsAreTriedInASandbox", suggestionsAreTriedInASandbox),
   ("aSuggestionIsTriedWithItsLemma", aSuggestionIsTriedWithItsLemma),
   ("aFileIsCheckedAsItsModule", aFileIsCheckedAsItsModule),
   ("aLinkLeftBehindIsNotWrittenThrough", aLinkLeftBehindIsNotWrittenThrough),
   ("tryLeanArgsAreRead", tryLeanArgsAreRead),
   ("filesAreNamedAsReviewsNameThem", filesAreNamedAsReviewsNameThem),
   ("claimsAreTriedInTheSandbox", claimsAreTriedInTheSandbox),
   ("tryLeanAtTheCli", tryLeanAtTheCli),
   ("buildsOutOfTheCheckout", buildsOutOfTheCheckout),
   ("outputIsBoundedAndPrintable", outputIsBoundedAndPrintable),
   ("buildProblemsAreRead", buildProblemsAreRead),
   ("aBrokenBuildIsNotTheSuggestions", aBrokenBuildIsNotTheSuggestions),
   ("suggestionsArePostedInTheirOwnFence", suggestionsArePostedInTheirOwnFence),
   ("strippingIsLinear", strippingIsLinear),
   ("curlConfigIsQuoted", curlConfigIsQuoted),
   ("theAgentCliTalksToTheServer", theAgentCliTalksToTheServer)]

end DiffReviewerTest.Workers