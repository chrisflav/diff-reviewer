import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Fanout
import DiffReviewerTest.Calibration

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers

/-!
# Evals on a client of their own

Calibration jobs and judges go through a third orchestra client when there is one, so that they
hold up no review: each client's room is its own, reviews are queued first, and entries queued
through one client are still followed and cancelled once the setting has changed.
-/

namespace DiffReviewerTest.EvalClient

/-- The two clients' fakes, whose entries are told apart, and services over them. -/
structure Setup where
  gh : FakeGitHub
  reviews : FakeOrchestra
  evals : FakeOrchestra
  logs : IO.Ref (Array String)

/-- The pull requests 1 to 9, all at `headA`. -/
def Setup.new : IO Setup := do
  let pulls := (List.range 9).toArray.map fun i => { pull7 with number := i + 1 }
  return { gh := ← FakeGitHub.new pulls, reviews := ← FakeOrchestra.new "r"
         , evals := ← FakeOrchestra.new "v", logs := ← IO.mkRef #[] }

/-- Services with the evals' client, or without. -/
def Setup.services (s : Setup) (own : Bool) (limits : Workers.Limits := {}) :
    IO Workers.Services :=
  Workers.Services.new (some s.gh.client) (some s.reviews.client)
    (fun m => s.logs.modify (·.push m)) limits (evals := if own then some s.evals.client else none)

/-- A pending job of pull request `n`, of `kind`; made after those of the lower ones, which jobs of
    one second would not say. -/
def job (st : State) (n : Nat) (kind : String := "review") : IO String := do
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let made ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": {n}, \"headSha\": \"{headA}\"}")
  let id := (field made "id").getD ""
  let _ ← Platform.updateJob id fun j =>
    return { j with createdAt := s!"2026-01-01T00:00:0{n}Z" }
  if kind != "review" then
    let _ ← Platform.updateJob id fun j =>
      return { j with kindRaw := some kind, baseSha := some base, title := some "Widgets"
                      prBody := some "", isolated := some false, rubricVersion := some 0 }
  return id

private def status (id : String) : IO String := do
  return ((← Platform.findJob id).map (·.statusRaw)).getD "gone"

private def error (id : String) : IO String := do
  return ((← Platform.findJob id).bind (·.error)).getD ""

private def queuedOn (f : FakeOrchestra) : IO (List String) := do
  return (← f.queued.get).toList.map (·.externalId)

private def has (s part : String) : Bool := (s.splitOn part).length > 1

/-- With a client of their own a calibration job and a judge are queued through it, and followed;
    without one, as before, through the reviews'. A review never is. -/
def evalsHaveAClient : Test := do
  let run (own : Bool) : IO (List String × List String × List String × String) := withTempDb do
    let s ← Setup.new
    let svc ← s.services own
    let st ← State.new cfg svc
    let review ← job st 1
    let calibration ← job st 2 "calibration"
    let judge ← job st 3 "judge"
    Workers.queuePending svc
    let f := if own then s.evals else s.reviews
    let some j ← Platform.findJob calibration | return ([], [], [], "gone")
    f.set (j.queueEntry.getD "") "running"
    Workers.follow svc
    return ([review, calibration, judge], ← queuedOn s.reviews, ← queuedOn s.evals
      , ← status calibration)
  let (ids, reviews, evals, followed) ← run true
  let (ids', reviews', evals', followed') ← run false
  return checkEq reviews (ids.take 1) "the review, through the reviews' client"
    ++ checkEq evals (ids.drop 1) "the evals, through theirs"
    ++ checkEq followed "running" "and followed through it"
    ++ checkEq reviews' ids' "without one, all through the reviews'"
    ++ checkEq evals' [] "and nothing through the other"
    ++ checkEq followed' "running" "followed there"

/-- A client with no room holds back its own jobs alone, and is asked once in a pass. -/
def roomIsEachClientsOwn : Test := do
  let run (full : Setup → FakeOrchestra) : IO (List String × List String × Nat × List String) :=
    withTempDb do
      let s ← Setup.new
      (full s).room.set (some 1)
      let svc ← s.services true
      let st ← State.new cfg svc
      let evals ← [1, 2, 3, 4].mapM (job st · "calibration")
      let reviews ← [5, 6, 7, 8].mapM (job st ·)
      Workers.queuePending svc
      let waiting ← (evals ++ reviews).filterM fun id => return (← status id) == "pending"
      let whys ← waiting.mapM error
      return (← evals.mapM status, ← reviews.mapM status, ← (full s).asked.get, whys)
  let (evals, reviews, asked, whys) ← run (·.evals)
  let (evals', reviews', asked', _) ← run (·.reviews)
  let one := ["queued", "pending", "pending", "pending"]
  let all := List.replicate 4 "queued"
  return checkEq evals one "one eval has room"
    ++ checkEq reviews all "and every review is queued"
    ++ checkEq asked 2 "the evals' client is asked no more once it has none"
    ++ check (whys.length == 3 && whys.all (has · "orchestra answered 429")) "each eval says why"
    ++ checkEq reviews' one "the reviews' client without room"
    ++ checkEq evals' all "holds up no eval"
    ++ checkEq asked' 2 "nor is it asked again"

/-- A fan-out's sub-runs are queued through the evals' client as far as it has room, the rest once
    it has; and cancelled there. -/
def aFanoutKeepsToTheRoom : Test := withTempDb do
  let f ← DiffReviewerTest.Calibration.FakeHistory.new
  let reviews ← FakeOrchestra.new "r"
  let evals ← FakeOrchestra.new "v"
  evals.room.set (some 1)
  let svc ← DiffReviewerTest.FakeGit.withGit
    { (← DiffReviewerTest.Calibration.services f reviews) with evals := some evals.client }
  let st ← State.new cfg svc
  let _ ← DiffReviewerTest.Calibration.imported st svc f
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    "{\"fanout\": true, \"prTypes\": [{\"name\": \"feature\", \"categories\": [\
{\"name\": \"naming\"}, {\"name\": \"docs\"}]}]}"
  let sample ← DiffReviewerTest.Calibration.sampleId st 301
  let made ← DiffReviewerTest.Calibration.runOf st [sample]
  let id := (((DiffReviewerTest.Calibration.resultsOf made).head?).bind
    (DiffReviewerTest.Calibration.str · ["jobId"])).getD ""
  let subs : IO (List (String × Bool)) := do
    return (← Fanout.current id).toList.map fun u =>
      (u.status, u.error.any (has · "orchestra answered 429"))
  Workers.queuePending svc
  let first ← subs
  let asked ← evals.asked.get
  evals.room.set none
  Workers.queueRetries svc
  let then_ ← subs
  if let some j ← Platform.findJob id then Workers.retire svc j .failed "not wanted"
  return checkEq first [("queued", false), ("pending", true), ("pending", true)]
      "one sub-run has room, the others say why they wait"
    ++ checkEq asked 2 "the client is asked no more once it has none"
    ++ checkEq then_ (List.replicate 3 ("queued", false)) "the rest, once there is room"
    ++ checkEq (← queuedOn reviews) [] "none through the reviews' client"
    ++ checkEq (← evals.cancelled.get).size 3 "cancelled through their own"
    ++ checkEq (← reviews.cancelled.get).size 0 "and no other"

/-- Whichever was made first, reviews are queued before evals: the last room of a client they share
    is a review's. -/
def reviewsComeFirst : Test := withTempDb do
  let s ← Setup.new
  s.reviews.room.set (some 1)
  let svc ← s.services false
  let st ← State.new cfg svc
  let evals ← [1, 2, 3].mapM (job st · "calibration")
  let review ← job st 5
  Workers.tick svc
  let first ← queuedOn s.reviews
  -- Room again: the evals in their order.
  s.reviews.room.set none
  Workers.tick svc
  return checkEq first [review] "the review, though made last"
    ++ checkEq (← queuedOn s.reviews) (review :: evals) "then the evals, as they were made"

/-- A job whose request was answered by nobody may be on orchestra already: it is asked for again
    of a client with no room, which answers with the entry it has. -/
def aLostAnswerIsAskedAgain : Test := withTempDb do
  let s ← Setup.new
  let lose ← IO.mkRef true
  let losing : Orchestra.Client := { s.evals.client with
    queue := fun r => do
      let e ← s.evals.client.queue r
      if ← lose.modifyGet (·, false) then return .error (.failed "curl: (28) timed out")
      return e }
  let svc : Workers.Services := { (← s.services true) with evals := some losing }
  let st ← State.new cfg svc
  s.evals.room.set (some 1)
  let a ← job st 1 "calibration"
  Workers.queuePending svc
  let lost ← error a
  -- Now another comes first, and is told that there is no room.
  let b ← job st 2 "calibration"
  let _ ← Platform.updateJob b fun j => return { j with createdAt := "2020-01-01T00:00:00Z" }
  Workers.queuePending svc
  return check (has lost "timed out") "the first pass: the answer is lost"
    ++ checkEq (← status a) "queued" "found on orchestra"
    ++ checkEq (← status b) "pending" "the other waits"
    ++ checkEq (← queuedOn s.evals) [a] "and nothing is queued twice"

/-- Evals queued through the reviews' client before they had their own are followed and cancelled
    through it. -/
def aClientAppears : Test := withTempDb do
  let s ← Setup.new
  let before ← s.services false
  let st ← State.new cfg before
  let runs ← job st 1 "calibration"
  let ends ← job st 2 "judge"
  let stops ← job st 3 "calibration"
  Workers.queuePending before
  let after ← s.services true
  let entry (id : String) : IO String := do
    return ((← Platform.findJob id).bind (·.queueEntry)).getD ""
  s.reviews.set (← entry runs) "running"
  s.reviews.set (← entry ends) "failed"
  let stopped ← entry stops
  Workers.follow after
  if let some j ← Platform.findJob stops then Workers.retire after j .failed "not wanted"
  let next ← job st 4 "calibration"
  Workers.queuePending after
  return checkEq (← status runs) "running" "one that starts"
    ++ checkEq (← status ends) "failed" "one that ends"
    ++ checkEq (← s.reviews.cancelled.get) #[stopped] "one cancelled, on the client that has it"
    ++ checkEq (← s.evals.cancelled.get) #[] "and not on the other"
    ++ checkEq (← queuedOn s.evals) [next] "the next goes through their own"

/-- Evals queued through a client whose token is gone cannot be asked after: they are waited for,
    since their runs may still submit, and given up on when they do not. A review's entry that is
    not known stays as it was before. -/
def aClientGoes : Test := withTempDb do
  let s ← Setup.new
  let before ← s.services true
  let st ← State.new cfg before
  let eval ← job st 1 "calibration"
  let review ← job st 2
  Workers.queuePending before
  -- It waited long behind the reviews, as evals may.
  let _ ← Platform.updateJob eval fun j => return { j with updatedAt := "2020-01-01T00:00:00Z" }
  s.reviews.entries.set #[]
  let after ← s.services false
  let st ← State.new cfg after
  Workers.follow after
  let waited ← status eval
  -- The run was started all the same, and its agent reads the job.
  let read ← route st { agentReq .get "" (pr := 1) with
    header := fun k => if k == "x-diff-reviewer-job" then some eval
      else (agentReq .get "" (pr := 1)).header k }
  let running ← status eval
  let later ← s.services false { lostEntrySeconds := 1 }
  IO.sleep 1100
  Workers.follow later
  let next ← job st 3 "calibration"
  Workers.queuePending after
  return checkEq waited "queued" "waited for"
    ++ checkStatus read 200 "its agent is still answered"
    ++ checkEq running "running" "and moves it on"
    ++ checkEq (← status eval) "failed" "given up on, once the process has waited long enough"
    ++ check (has (← error eval) "no token of any more") "saying why"
    ++ checkEq (← status review) "queued" "a review is left as before"
    ++ check ((← queuedOn s.reviews).contains next) "the next goes through the reviews' client"

/-- An eval is given up on only once orchestra has said nothing of it for long enough: counted from
    its last answer, or from the process's start, not from the job's last change. -/
def lostIsCountedFromTheLastAnswer : Test := withTempDb do
  let s ← Setup.new
  let svc : Workers.Services :=
    { (← s.services true { lostEntrySeconds := 3 }) with startedAt := 0 }
  let st ← State.new cfg svc
  let heard ← job st 1 "calibration"
  let never ← job st 2 "calibration"
  Workers.queuePending svc
  let entry (id : String) : IO String := do
    return ((← Platform.findJob id).bind (·.queueEntry)).getD ""
  -- Only the first is answered for, then neither.
  let other ← entry never
  s.evals.entries.modify (·.filter (·.id != other))
  Workers.follow svc
  let neverAfter ← status never
  s.evals.entries.set #[]
  IO.sleep 1100
  Workers.follow svc
  let soon ← status heard
  -- Whole seconds: three after the answer at the latest.
  IO.sleep 2100
  Workers.follow svc
  return checkEq neverAfter "failed" "one never answered for, past the wait since the start"
    ++ checkEq soon "queued" "one answered for a second or two ago is still waited for"
    ++ checkEq (← status heard) "failed" "and given up on once the wait is over"

/-- An eval whose request to the reviews' client may have reached orchestra, before the evals had a
    client, is asked for there again: it is not made a second time under the same `external_id`. -/
def aLostAnswerStaysWhereItWas : Test := withTempDb do
  let s ← Setup.new
  let losing : Orchestra.Client := { s.reviews.client with
    queue := fun r => do
      let _ ← s.reviews.client.queue r
      return .error (.failed "curl: (28) timed out") }
  let before : Workers.Services := { (← s.services false) with orchestra := some losing }
  let st ← State.new cfg before
  let lost ← job st 1 "calibration"
  Workers.queuePending before
  let why ← error lost
  let after ← s.services true
  Workers.queuePending after
  -- The next one's request is lost on the evals' client: asked of it again.
  let losingEvals : Orchestra.Client := { s.evals.client with
    queue := fun r => do
      let _ ← s.evals.client.queue r
      return .error (.failed "curl: (28) timed out") }
  let next ← job st 2 "calibration"
  Workers.queuePending { after with evals := some losingEvals }
  let whyNext ← error next
  Workers.queuePending after
  return check (has why "queueing on orchestra: curl") "the first: its answer lost on the reviews'"
    ++ checkEq (← status lost) "queued" "found there"
    ++ checkEq (← queuedOn s.reviews) [lost] "once"
    ++ check (has whyNext "by the evals' client") "the next: lost on the evals' client"
    ++ checkEq (← queuedOn s.evals) [next] "found there, once"
    ++ checkEq (← status next) "queued" "and queued"

/-- What orchestra answers, told apart as the real client tells it. -/
def answersAreToldApart : Test := do
  let of (status : Nat) (body : String := "{\"error\": \"why\"}") : Http.Response :=
    { status, body }
  let own ← FakeOrchestra.new "v"
  let other ← FakeOrchestra.new "r"
  own.set "v0" "running"
  other.set "r0" "running"
  let both := own.client.orElse other.client
  let down : Orchestra.Client := { own.client with
    entry := fun _ => return .error "orchestra answered 500", cancel := fun _ =>
      return .error "orchestra answered 409: not running" }
  let hidden ← (down.orElse other.client).entry "r0"
  let refused ← (down.orElse other.client).cancel "r0"
  let state (r : Except String Orchestra.Entry) := r.toOption.map (·.status)
  return checkEq (Orchestra.refusalOf (of 429)) (some (.full "orchestra answered 429: why"))
      "no room"
    ++ checkEq (Orchestra.refusalOf (of 400)) (some (.refused "orchestra answered 400: why"))
      "refused"
    ++ checkEq (Orchestra.refusalOf (of 409)) (some (.failed "orchestra answered 409: why"))
      "anything else"
    ++ checkEq (Orchestra.refusalOf (of 201)) none "queued"
    ++ checkEq (state (← both.entry "v0")) (some "running") "its own entry"
    ++ checkEq (state (← both.entry "r0")) (some "running") "the other's"
    ++ check ((← both.entry "x0").toOption.isNone) "nobody's"
    ++ check (state hidden).isNone "an error that is not of the entry is not hidden"
    ++ check refused.toOption.isNone "nor a refusal to cancel"
    ++ checkEq (← other.cancelled.get) #[] "and nothing was cancelled elsewhere"

/-- The third token is a credential of its own. -/
def theTokenIsChecked : Test := do
  let tok (c : Char) := String.ofList (List.replicate 32 c)
  let c := { cfg with orchestraToken := some (tok 'o'), evalToken := some (tok 'v') }
  let why (c : Config) : String := match c.check with
    | .ok () => ""
    | .error e => e
  return checkEq (why c) "" "one of its own"
    ++ check (has (why { c with evalToken := c.orchestraToken }) "are the same") "a shared one"
    ++ check (has (why { c with evalToken := some "short" }) "the orchestra eval token is shorter")
      "a short one"

def all : List (String × Test) :=
  [("evalsHaveAClient", evalsHaveAClient),
   ("roomIsEachClientsOwn", roomIsEachClientsOwn),
   ("aFanoutKeepsToTheRoom", aFanoutKeepsToTheRoom),
   ("reviewsComeFirst", reviewsComeFirst),
   ("aLostAnswerIsAskedAgain", aLostAnswerIsAskedAgain),
   ("aClientAppears", aClientAppears),
   ("aClientGoes", aClientGoes),
   ("lostIsCountedFromTheLastAnswer", lostIsCountedFromTheLastAnswer),
   ("aLostAnswerStaysWhereItWas", aLostAnswerStaysWhereItWas),
   ("answersAreToldApart", answersAreToldApart),
   ("theTokenIsChecked", theTokenIsChecked)]

end DiffReviewerTest.EvalClient