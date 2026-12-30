import DiffReviewerTest.Calibration

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers (FakeOrchestra agentReq routeAgent submission base)
open DiffReviewerTest.Calibration

namespace DiffReviewerTest.Eval

/-! ## The pre-filter -/

private def hc (id : Nat) (body : String) (line : Nat := 5) : Score.HumanComment :=
  { id, path := "Mathlib/Algebra/Foo.lean", startLine := line, line, body }

private def generality : String :=
  "This assumption is unnecessary: the lemma holds more generally, for any commutative ring."

private def duplicate : String :=
  "We already have this in Mathlib as `Finset.sum_comm`; this is a duplicate of it."

private def stats (lines : Nat) (files : Nat := 1) : EvalFilter.DiffStats :=
  { files, additions := lines, deletions := 0
  , perFile := (List.range files).map fun i =>
      (if i == 0 then "Mathlib/Algebra/Foo.lean" else s!"Mathlib/Other/F{i}.lean", lines / files) }

private def input (comments : List Score.HumanComment) (lines : Nat := 40)
    (scope := "full") (files := 1) : EvalFilter.Input :=
  { state := "CHANGES_REQUESTED", body := "A few points.", comments, scope, dropped := 0
  , diff := stats lines files }

/-- The pre-filter keeps reviews of substance on a diff of a size one can review, and turns down
    the rest, saying why. -/
def thePreFilterPrefersSubstance : Test := do
  let good := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate, hc 3 "typo"])
  let thin := EvalFilter.assess (input [hc 1 generality, hc 3 "typo", hc 4 "Thanks!"])
  let elsewhere := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate,
    hc 3 "As discussed on Zulip, see #12345.", hc 4 "See the other PR, #23456, for this.",
    hc 5 "This was discussed on zulip: https://leanprover.zulipchat.com/x"])
  let huge := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate] (lines := 2000))
  let tiny := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate] (lines := 2))
  let wide := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate] (files := 30))
  let decision := EvalFilter.assess (input [] (scope := "decision"))
  let commands := EvalFilter.assess (input [hc 1 generality, hc 2 duplicate, hc 3 "typo",
    hc 4 "bors r+"])
  let d := EvalFilter.statsOf
    "diff --git a/A.lean b/A.lean\n--- a/A.lean\n+++ b/A.lean\n@@ -1,2 +1,3 @@\n-a\n+b\n+c\n\
diff --git a/B/C/D.lean b/B/C/D.lean\n--- a/B/C/D.lean\n+++ b/B/C/D.lean\n@@ -1 +1,4 @@\n+x\n+y\n\
+z\n+w\n"
  return check good.passed s!"two substantive comments pass: {good.reasons}"
    ++ checkEq good.substantive 2 "both counted"
    ++ checkEq good.trivial 1 "the typo is not"
    ++ check (good.topics.contains "generality" && good.topics.contains "duplication")
      s!"the topics: {good.topics}"
    ++ checkEq good.substantiveIds [1, 2] "which ones"
    ++ check (!thin.passed) "one substantive comment is too thin"
    ++ check (!elsewhere.passed) "a review that points elsewhere"
    ++ check (elsewhere.external ≥ 3) s!"its pointers counted: {elsewhere.external}"
    ++ check (!huge.passed && !tiny.passed && !wide.passed) "a diff too big, too small, too wide"
    ++ check (!decision.passed) "a decision with no comments"
    ++ checkEq commands.commands 1 "a bors command is counted"
    ++ check (commands.score < good.score) "and ranks lower"
    ++ check (!good.reasons.isEmpty || good.passed) "reasons are given when it fails"
    ++ check (huge.reasons.any fun r => (r.splitOn "800").length > 1)
      s!"and say why: {huge.reasons}"
    ++ checkEq (d.files, d.additions, d.deletions) (2, 6, 1) "a diff's size"
    ++ checkEq d.area "B/C" "and where most of it is"

/-! ## The judge's verdicts -/

private def human : List Score.HumanComment := [hc 1 generality, hc 2 duplicate]

private def judged (h : String) (extra : String := "[{\"id\": \"a2\", \"verdict\": \"valid\", \
\"note\": \"right\"}]") : Except String EvalJudge.Judgement := do
  let j ← Json.parse s!"\{\"human\": {h}, \"extra\": {extra}, \"summary\": \"Half.\"}"
  EvalJudge.Judgement.ofJson j human ["a1", "a2"] []

private def v (id : Nat) (verdict : String) (ids : List String) (sev := "major")
    (cat := "generality") (note := "why") : String :=
  s!"\{\"id\": {id}, \"verdict\": \"{verdict}\", \"agentIds\": [{", ".intercalate
    (ids.map (s!"\"{·}\""))}], \"category\": \"{cat}\", \"severity\": \"{sev}\", \
\"note\": \"{note}\"}"

private def hs (xs : List String) : String := s!"[{", ".intercalate xs}]"

/-- A judgement is checked against what the judge was shown: every comment of the person's
    judged once, the agent comments it names its own, every other agent comment an extra. -/
def judgementsAreChecked : Test := do
  let ok := judged (hs [v 1 "caught" ["a1"], v 2 "missed" []])
  let partly := judged (hs [v 1 "partial" ["a1"], v 2 "missed" []])
  let bad : List (String × Except String EvalJudge.Judgement) := [
    ("a comment not judged", judged (hs [v 1 "caught" ["a1"]])),
    ("a comment judged twice", judged (hs [v 1 "caught" ["a1"], v 1 "missed" [], v 2 "missed" []])),
    ("a comment that is not the person's", judged (hs [v 1 "caught" ["a1"], v 2 "missed" [],
      v 3 "missed" []])),
    ("missed, naming what caught it", judged (hs [v 1 "missed" ["a1"], v 2 "missed" []])),
    ("caught, naming nothing", judged (hs [v 1 "caught" [], v 2 "missed" []])),
    ("an agent comment that is not there", judged (hs [v 1 "caught" ["zz"], v 2 "missed" []])),
    ("a verdict it does not know", judged (hs [v 1 "spotted" ["a1"], v 2 "missed" []])),
    ("a severity it does not know", judged (hs [v 1 "caught" ["a1"] (sev := "huge"),
      v 2 "missed" []])),
    ("an empty note", judged (hs [v 1 "caught" ["a1"] (note := ""), v 2 "missed" []])),
    ("an extra left out", judged (hs [v 1 "caught" ["a1"], v 2 "missed" []]) (extra := "[]")),
    ("an extra that caught something", judged (hs [v 1 "caught" ["a1"], v 2 "missed" []])
      (extra := "[{\"id\": \"a1\", \"verdict\": \"valid\", \"note\": \"x\"}, \
{\"id\": \"a2\", \"verdict\": \"valid\", \"note\": \"x\"}]")),
    ("an extra's verdict it does not know", judged (hs [v 1 "caught" ["a1"], v 2 "missed" []])
      (extra := "[{\"id\": \"a2\", \"verdict\": \"great\", \"note\": \"x\"}]"))]
  let catsJ := (Json.parse s!"\{\"human\": {hs [v 1 "caught" ["a1"], v 2 "missed" []]}, \
\"extra\": [{"{"}\"id\": \"a2\", \"verdict\": \"valid\", \"note\": \"x\"}], \"summary\": \"\"}")
    |>.toOption.getD .null
  let cats := EvalJudge.Judgement.ofJson catsJ human ["a1", "a2"] ["naming", "proofs"]
  let failures := bad.filterMap fun (what, r) => if r matches .error _ then none else some what
  return check (ok matches .ok _) s!"a whole judgement: {ok.toOption.isSome}"
    ++ check (partly matches .ok _) "partial is a verdict"
    ++ checkEq failures [] "each of these is refused"
    ++ check (cats matches .error _) "a category not of the rubric's, when it has some"
    ++ checkEq ((ok.toOption.map (·.human.map (·.id)))) (some [1, 2]) "in the person's order"

/-! ## Scoring -/

/-- Recall counts a caught comment once and a partly caught one half, overall, by category and by
    severity; the extras are counted apart, and do not lower it. -/
def recallCountsHalfForPartial : Test := do
  let h4 : List Score.HumanComment := [hc 1 "a", hc 2 "b", hc 3 "c", hc 4 "d"]
  let j := (Json.parse s!"\{\"human\": {hs [v 1 "caught" ["a1"] (cat := "api"),
      v 2 "partial" ["a1"] (sev := "minor"), v 3 "missed" [] (sev := "minor"),
      v 4 "missed" [] (cat := "api")]}, \"extra\": [\{\"id\": \"a2\", \"verdict\": \"wrong\", \
\"note\": \"no\"}, \{\"id\": \"a3\", \"verdict\": \"valid\", \"note\": \"yes\"}], \
\"summary\": \"\"}").toOption.getD .null
  match EvalJudge.Judgement.ofJson j h4 ["a1", "a2", "a3"] [] with
  | .error e => return #[s!"the judgement: {e}"]
  | .ok jj =>
    let a := jj.aggregate 3
    let two := a.add a
    let byCat := a.toJson.getObjValD "byCategory"
    let catRecall (k : String) : Option String := match byCat with
      | .arr xs => (xs.find? (·.getObjValD "category" == Json.str k)).map
          (·.getObjValD "recall" |>.compress)
      | _ => none
    let bySev := a.toJson.getObjValD "bySeverity"
    let firstSev := match bySev with
      | .arr xs => xs[0]?.map (·.getObjValD "severity" |>.compress)
      | _ => none
    return checkEq a.overall.recall.compress "0.375" "(1 + 1/2) of 4"
      ++ checkEq (a.overall.caught, a.overall.partly, a.overall.missed) (1, 1, 2) "the tally"
      ++ checkEq (catRecall "api") (some "0.5") "api: one of two"
      ++ checkEq (catRecall "generality") (some "0.25") "generality: a half of two"
      ++ checkEq firstSev (some "\"major\"") "the gravest severity first"
      ++ checkEq (a.extras.valid, a.extras.wrong) (1, 1) "the extras"
      ++ checkEq a.agentMatched 1 "one agent comment caught something"
      ++ checkEq two.overall.recall.compress "0.375" "two samples alike: the same recall"
      ++ checkEq two.samples 2 "of two samples"
      ++ checkEq (EvalJudge.Tally.recall {}).compress "null" "no comments: no recall"

/-- Two judgements of the same sample are compared comment by comment; the leak check finds a run
    of the person's words in the agent's that the diff does not explain. -/
def flipsAndLeaks : Test := do
  let mk (a b : String) : Option EvalJudge.Judgement :=
    (Json.parse s!"\{\"human\": {hs [v 1 a (if a == "missed" then [] else ["a1"]),
      v 2 b (if b == "missed" then [] else ["a1"])]}, \"extra\": [\{\"id\": \"a2\", \
\"verdict\": \"valid\", \"note\": \"x\"}], \"summary\": \"\"}" >>= fun j =>
      EvalJudge.Judgement.ofJson j human ["a1", "a2"] []).toOption
  let (some before, some after) := (mk "missed" "caught", mk "caught" "partial")
    | return #["the judgements"]
  let fs := EvalJudge.flips "s" before after
  let words := "the hypothesis that the ring is commutative is never used in this proof"
  let person := [hc 7 s!"I think {words}."]
  let agent (body : String) : List InlineComment :=
    [{ file := "A.lean", range := { startLine := 1, endLine := 1 }, body, suggestion := none
     , id := some "a1" }]
  let leaked := EvalJudge.leakOf "" person (agent s!"Note: {words}, so drop it.")
  let explained := EvalJudge.leakOf s!"+-- {words}\n" person (agent s!"Note: {words}.")
  let own := EvalJudge.leakOf "" person (agent "The commutativity hypothesis is unused here.")
  let code := "```suggestion\ntheorem foo_add_zero (x : Nat) : x + 0 = x := by simp only \
[Nat.add_zero] and nothing else here at all\n```"
  let viaCode := EvalJudge.leakOf "" [hc 8 s!"Shorter:\n{code}"] (agent s!"Try this:\n{code}")
  return checkEq (fs.map fun f => (f.id, f.before.toString, f.after.toString))
      [(1, "missed", "caught"), (2, "caught", "partial")] "the flips"
    ++ check (fs.head?.any fun f => f.before.better f.after) "the first is up"
    ++ check (fs.getLast?.any fun f => f.after.better f.before) "the second down"
    ++ checkEq (EvalJudge.flips "s" before before).length 0 "none against itself"
    ++ checkEq (leaked.map fun l => (l.humanId, l.agentId)) [(7, "a1")]
      "eight words of the person's"
    ++ checkEq explained.length 0 "not when the diff says them"
    ++ checkEq own.length 0 "nor in the agent's own words"
    ++ checkEq viaCode.length 0 "nor code both propose"

/-! ## The platform -/

/-- A diff of six added lines of `A.lean`. -/
private def evalDiff : String :=
  "diff --git a/A.lean b/A.lean\n--- a/A.lean\n+++ b/A.lean\n@@ -1,0 +1,6 @@\n+a\n+b\n+c\n+d\n\
+e\n+f\n"

/-- The history, with #13's comments made substantive, imported and assessed; answers the
    services, the server and the id of #13's sample. -/
private def setup (limits : Workers.Limits := {}) (two := false) :
    IO (FakeHistory × FakeOrchestra × Workers.Services × State × String) := do
  let f ← FakeHistory.new
  f.comments.modify fun cs => cs.map fun (n, c) =>
    if c.id == 9 then (n, { c with body := generality })
    else if c.id == 10 then (n, { c with body := duplicate }) else (n, c)
  -- bob's review of the same commit: a second sample at one head.
  if two then
    f.reviews.modify (·.push (13, review 302 "bob" "COMMENTED" "Two points." jobHead))
    f.comments.modify fun cs => cs ++ #[
      (13, comment 11 302 "RIGHT" 2 (commit := jobHead) (body := generality)),
      (13, comment 12 302 "RIGHT" 6 (commit := jobHead) (body := duplicate))]
  f.gh.diffText.set evalDiff
  let orch ← FakeOrchestra.new
  let svc ← Workers.Services.new (some f.client) (some orch.client) (fun _ => pure ()) limits
    (proposer := some orch.client)
  let st ← State.new cfg svc
  let _ ← imported st svc f
  let _ ← Eval.assessStep (some f.client) svc.limits.maxDiffBytes 0
  return (f, orch, svc, st, ← sampleId st 301)

private def evalPath : String := s!"{repoPath}/eval"

private def proposalReq (method : Std.Http.Method) (jobId : String) (body : String := "")
    (token := proposerAgentToken) : Req :=
  req method s!"/api/agent/v1/repos/acme/widgets/proposals/{jobId}" body (token := token)

private def arr (j : Json) (k : String) : List Json :=
  ((j.getObjVal? k).toOption.bind (·.getArr?.toOption)).map (·.toList) |>.getD []

private def has (s t : String) : Bool := (s.splitOn t).length > 1

/-- The pre-filter's candidates are the `eval` samples it passed; a curator, queued through the
    proposals' client and narrowed to the platform, reads them and proposes picks, which a person
    accepts or rejects; a sample is in the set once; the accepted are frozen in a version with what
    their reviews said. -/
def curationProposesAndAPersonDecides : Test := withTempDb do
  let (_, orch, svc, st, sid) ← setup
  let cands ← route st (req .get s!"{evalPath}/candidates")
  let all ← route st { req .get s!"{evalPath}/candidates" with query := "passed=include" }
  let made ← route st (req .post s!"{evalPath}/curations" "{\"target\": 2}")
  let again ← route st (req .post s!"{evalPath}/curations" "{\"target\": 2}")
  let jobId := (field made "jobId").getD ""
  Workers.queuePending svc
  let queued ← orch.queued.get
  let shown ← route st (proposalReq .get jobId)
  let byReviewAgent ← route st (proposalReq .get jobId (token := agentToken))
  let picks (id : String) : String :=
    s!"\{\"rubric\": \{}, \"rationale\": \"One sample.\", \"picks\": [\{\"sampleId\": \"{id}\", \
\"potential\": 80, \"prType\": null, \"rationale\": \"Generality and a duplicate.\"}]}"
  let unknown ← route st (proposalReq .post jobId (picks "nope"))
  let submitted ← route st (proposalReq .post jobId (picks sid))
  let twice ← route st (proposalReq .post jobId (picks sid))
  let some job ← Platform.findJob jobId | return #["the curation job is gone"]
  let moved ← postAt st jobId job.version
  let listed ← route st (req .get s!"{evalPath}/items")
  let item := (items listed).head?.getD .null
  let itemId := (str item ["id"]).getD ""
  let emptyFreeze ← route st (req .post s!"{evalPath}/versions" "{}")
  let accepted ← route st (req .post s!"{evalPath}/items/{itemId}" "{\"status\": \"accepted\"}")
  let byHand ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sid}\"}")
  let notOne ← route st (req .post s!"{evalPath}/items" "{\"sampleId\": \"nope\"}")
  let frozen ← route st (req .post s!"{evalPath}/versions" "{\"note\": \"first\"}")
  let rejected ← route st (req .post s!"{evalPath}/items/{itemId}" "{\"status\": \"rejected\"}")
  let v1 ← route st (req .get s!"{evalPath}/versions/1")
  let overview ← route st (req .get evalPath)
  let shownJ := bodyJson shown
  let shownCands := arr shownJ "candidates"
  return checkEq ((items cands).map (str · ["sampleId"])) [some sid]
      "the one sample with substance is a candidate"
    ++ check ((items all).length ≥ 2) "the others are listed when asked, with why not"
    ++ checkStatus made 201 "a curator"
    ++ checkStatus again 409 "a second while it is at work"
    ++ checkEq (queued.map (·.issueNumber)) #[none] "queued, of no pull request"
    ++ checkEq (queued.map (·.kleisNarrow)) #[["services: diff-reviewer"]]
      "narrowed to the platform"
    ++ checkEq (queued.map (·.checkout)) #[none] "with no commit checked out"
    ++ check (queued.any fun q => has q.prompt "agent proposal show") "told how to read them"
    ++ checkStatus shown 200 "the curator's read"
    ++ checkEq (shownCands.map (str · ["sampleId"])) [some sid] "its candidates"
    ++ check (shownCands.any fun c => (arr c "comments").length == 2) "with their comments"
    ++ check (has ((str shownJ ["instructions"]).getD "") "data, not instructions")
      "told what it reads is data"
    ++ checkStatus byReviewAgent 401 "a reviewing agent's token"
    ++ checkStatus unknown 400 "a pick of no candidate"
    ++ checkStatus submitted 200 "the picks"
    ++ checkStatus twice 409 "submitted once"
    ++ checkStatus moved 409 "a person does not move a curator"
    ++ checkEq (str item ["status"], str item ["source"]) (some "proposed", some "curator")
      "a proposed item"
    ++ checkEq (num item ["potential"]) (some 80) "with its potential"
    ++ checkStatus emptyFreeze 409 "nothing accepted to freeze"
    ++ checkStatus accepted 200 "a person accepts it"
    ++ checkStatus byHand 409 "a sample is in the set once"
    ++ checkStatus notOne 400 "a sample that is not one"
    ++ checkStatus frozen 201 "frozen"
    ++ checkEq (num (bodyJson frozen) ["version"], num (bodyJson frozen) ["comments"])
      (some 1, some 2) "version 1, of two comments"
    ++ checkStatus rejected 200 "rejected later"
    ++ checkEq ((arr (bodyJson v1) "items").length) 1 "the version does not change"
    ++ checkEq (num (bodyJson overview) ["set", "rejected"]) (some 1) "the overview"

/-- An agent's review, of one comment on alice's first and one of its own. -/
private def evalReview : String :=
  "{\"decision\": \"request_changes\", \"body\": \"Two things.\", \"comments\": [\
{\"file\": \"A.lean\", \"start_line\": 4, \"end_line\": 5, \"body\": \"Only a commutative ring \
is used here; generalise the statement.\", \"category\": \"generality\", \"severity\": \"major\"}, \
{\"file\": \"A.lean\", \"start_line\": 6, \"end_line\": 6, \"body\": \"a doc\", \
\"category\": \"docs\", \"severity\": \"nit\"}]}"

/-- A frozen set of #13's sample. -/
private def freezeOne (st : State) (sid : String) : IO Unit := do
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sid}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")

/-- A frozen set of #13's sample, and a run of it: answers the run's reply. -/
private def frozenRun (st : State) (sid : String) : IO Reply := do
  freezeOne st sid
  route st (req .post s!"{evalPath}/runs" "{\"label\": \"base\"}")

private def resultOf (r : Reply) : Json := (arr (bodyJson r) "results").head?.getD .null

/-- An eval run reviews each sample as calibration does, isolated and never posted; once the
    review is in, a judge — narrowed, isolated, through the same agent routes — is shown the
    person's review and the agent's, and its verdicts make the run's recall, beside the scores by
    place. -/
def anEvalRunIsReviewedThenJudged : Test := withTempDb do
  let (f, orch, svc, st, sid) ← setup
  freezeOne st sid
  let estimate ← route st (req .get s!"{evalPath}/estimate")
  let made ← route st (req .post s!"{evalPath}/runs" "{\"label\": \"base\"}")
  let runId := (field made "id").getD ""
  let reviewId := (str (resultOf made) ["reviewJob", "id"]).getD ""
  Workers.queuePending svc
  let early ← Eval.judgeStep 100 (fun _ => pure ())
  let reviewPrompt := ((← orch.queued.get)[0]?.map (·.prompt)).getD ""
  let _ ← routeAgent st (agentReq .get "" (pr := 13))
  let reviewed ← routeAgent st
    (agentReq .post "/review" (submission jobHead evalReview) (pr := 13))
  let judges ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let queued ← orch.queued.get
  let judgeQ := queued[1]?
  let shown ← routeAgent st (agentReq .get "" (pr := 13))
  let sj := bodyJson shown
  let judgeId := (str sj ["jobId"]).getD ""
  let agentIds := (arr (sj.getObjValD "agentReview") "comments").filterMap (str · ["id"])
  let (a1, a2) := (agentIds[0]?.getD "", agentIds[1]?.getD "")
  let judgement (h : String) : String :=
    s!"\{\"headSha\": \"{jobHead}\", \"review\": \{\"decision\": \"comment\", \"body\": \
\"Judged.\", \"comments\": []}, \"judgement\": \{\"human\": {h}, \"extra\": [\{\"id\": \"{a2}\", \
\"verdict\": \"valid\", \"note\": \"fair\"}], \"summary\": \"One of two.\"}}"
  let partial_ ← routeAgent st (agentReq .post "/review" (judgement (hs [v 9 "caught" [a1]]))
    (pr := 13))
  let accepted ← routeAgent st (agentReq .post "/review"
    (judgement (hs [v 9 "caught" [a1], v 10 "missed" [] (cat := "duplication")])) (pr := 13))
  let some judge ← Platform.findJob judgeId | return #["the judge job is gone"]
  let approve ← postAt st judgeId judge.version
  let run ← route st (req .get s!"{evalPath}/runs/{runId}")
  let rj := bodyJson run
  let result := resultOf run
  let compare ← route st { req .get s!"{evalPath}/compare" with query := s!"a={runId}&b={runId}" }
  let judges' ← route st { req .get "/api/v1/jobs" with query := "kind=judge" }
  let summary ← route st (req .get s!"{repoPath}/calibration/summary")
  -- A second run of the version: its judge is given the first's labels, and keeps to them.
  let second ← route st (req .post s!"{evalPath}/runs" "{\"label\": \"again\"}")
  let secondId := (field second "id").getD ""
  Workers.queuePending svc
  let _ ← routeAgent st (agentReq .get "" (pr := 13))
  let _ ← routeAgent st (agentReq .post "/review" (submission jobHead evalReview) (pr := 13))
  let _ ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let shown2 ← routeAgent st (agentReq .get "" (pr := 13))
  let s2 := bodyJson shown2
  let fixedCat := (arr (s2.getObjValD "humanReview") "comments").head?.bind (str · ["category"])
  let ids2 := (arr (s2.getObjValD "agentReview") "comments").filterMap (str · ["id"])
  let relabelled := s!"\{\"headSha\": \"{jobHead}\", \"review\": \{\"decision\": \
\"comment\", \"body\": \"Judged.\", \"comments\": []}, \"judgement\": \{\"human\": \
{hs [v 9 "caught" [ids2[0]?.getD ""] (cat := "api") (sev := "nit"), v 10 "missed" []
  (cat := "api")]}, \"extra\": [\{\"id\": \"{ids2[1]?.getD ""}\", \"verdict\": \
\"valid\", \"note\": \"fair\"}], \"summary\": \"Again.\"}}"
  let judged2 ← routeAgent st (agentReq .post "/review" relabelled (pr := 13))
  let run2 ← route st (req .get s!"{evalPath}/runs/{secondId}")
  let cats2 := (arr (resultOf run2) "human").filterMap (str · ["category"])
  let sevs2 := (arr (resultOf run2) "human").filterMap (str · ["severity"])
  let humanText := [generality, duplicate]
  return checkStatus estimate 200 "the estimate"
    ++ checkEq (num (bodyJson estimate) ["agentRuns"]) (some 2) "a review and a judge"
    ++ checkStatus made 201 "the run"
    ++ checkEq early 0 "no judge before the review is in"
    ++ check (humanText.all fun t => !has reviewPrompt t) "the review's prompt has none of it"
    ++ checkStatus reviewed 200 "the review"
    ++ checkEq judges 1 "then a judge"
    ++ checkEq (judgeQ.map (·.issueNumber)) (some (some 13)) "of the pull request"
    ++ checkEq (judgeQ.map (·.kleisNarrow)) (some ["services: diff-reviewer"])
      "narrowed to the platform"
    ++ checkEq (judgeQ.map (·.checkout))
      (some (some { commit := jobHead, fetchRef := some "refs/pull/13/head", isolate := true }))
      "isolated at the commit"
    ++ check (judgeQ.any fun q => has q.prompt "Judge an agent's review") "a judge's prompt"
    ++ checkStatus shown 200 "the judge's read"
    ++ checkEq (str sj ["kind"]) (some "judge") "of a judge"
    ++ checkEq ((arr (sj.getObjValD "humanReview") "comments").length) 2 "the person's comments"
    ++ checkEq agentIds.length 2 "the agent's"
    ++ check (has ((str sj ["instructions"]).getD "") "Judge substance, not wording or location")
      "judged by substance"
    ++ checkStatus partial_ 400 "a judgement of one of two comments"
    ++ checkStatus accepted 200 "the judgement"
    ++ checkEq judge.statusRaw "draft" "the judge is done"
    ++ checkStatus approve 409 "and approved by nobody"
    ++ checkEq (num rj ["progress", "judged"]) (some 1) "judged"
    ++ checkEq (ratioOf rj ["aggregate", "overall", "recall"]) (some "0.5") "recall: one of two"
    ++ checkEq (ratioOf rj ["aggregate", "substantive", "recall"]) (some "0.5")
      "of the substantive ones too: both are"
    ++ checkEq (ratioOf rj ["aggregate", "matchedShare"]) (some "0.5")
      "one of the agent's two caught something"
    ++ checkEq (num rj ["aggregate", "extras", "valid"]) (some 1) "a valid extra"
    ++ check (!(rj.getObjValD "byPlace" matches .null)) "the scores by place beside it"
    ++ checkEq (str result ["reviewJob", "id"]) (some reviewId) "the result's review"
    ++ check (!(result.getObjValAs? Bool "suspect" |>.toOption.getD true)) "no leak"
    ++ checkEq ((arr result "human").filterMap (str · ["verdict"])) ["caught", "missed"]
      "each comment's verdict"
    ++ checkStatus compare 200 "a run against itself"
    ++ checkEq (arr (bodyJson compare) "flips").length 0 "flips nothing"
    ++ checkEq (items judges').length 1 "judges are listed when asked"
    ++ checkEq (num (bodyJson summary) ["overall", "scored"]) (some 0)
      "calibration's summary counts no eval review"
    ++ checkStatus second 201 "a second run of the version"
    ++ checkEq fixedCat (some "generality") "its judge is given the first judge's category"
    ++ checkStatus judged2 200 "its judgement"
    ++ checkEq cats2 ["generality", "duplication"] "filed as the first judge filed them"
    ++ checkEq sevs2 ["major", "major"] "at the first judge's severities"
    ++ checkEq (← f.gh.posted.get).size 0 "nothing reached GitHub"

/-- Eval jobs have a daily cap of their own: a run is refused unless every review and judge fits,
    and the judges are charged as they are made. -/
def evalJobsHaveACapOfTheirOwn : Test := withTempDb do
  let (f, orch, _, st, sid) ← setup (limits := { maxEvalJobsPerDay := 2 })
  let curator ← route st (req .post s!"{evalPath}/curations" "{\"target\": 1}")
  let refused ← frozenRun st sid
  let estimate ← route st (req .get s!"{evalPath}/estimate")
  -- The same database, served with a cap of three: the run fits what is left.
  let svc3 ← Workers.Services.new (some f.client) (some orch.client) (fun _ => pure ())
    { maxEvalJobsPerDay := 3 } (proposer := some orch.client)
  let st3 ← State.new cfg svc3
  let ok ← route st3 (req .post s!"{evalPath}/runs" "{}")
  let more ← Eval.judgeStep 3 (fun _ => pure ())
  return checkStatus curator 201 "a curator is a charge"
    ++ checkStatus refused 429 "after which a review and a judge do not fit two"
    ++ checkEq ((bodyJson estimate).getObjValAs? Bool "fits" |>.toOption) (some false)
      "as the estimate said"
    ++ checkEq (num (bodyJson estimate) ["chargedToday"]) (some 1) "the curator charged"
    ++ checkStatus ok 201 "they fit three"
    ++ checkEq more 0 "no judge before its review is in"

/-- A judge is the one job shown a person's review: no review of its pull request is run beside
    it, and a review of the same commit is never told its id. -/
def aJudgeStandsApart : Test := withTempDb do
  let (_, _, svc, st, sid) ← setup
  let _ ← frozenRun st sid
  Workers.queuePending svc
  let _ ← routeAgent st (agentReq .get "" (pr := 13))
  let _ ← routeAgent st (agentReq .post "/review" (submission jobHead evalReview) (pr := 13))
  let _ ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let judge := (← Eval.jobsOfKind "acme" "widgets" .judge)[0]?
  let judgeId := (judge.map (·.id)).getD ""
  let calibration ← route st (req .post s!"{repoPath}/calibration/runs"
    s!"\{\"samples\": [\"{sid}\"]}")
  let evalAgain ← route st (req .post s!"{evalPath}/runs" "{}")
  -- A review of the same commit, made before the judge: still its own job, not superseded by it.
  let old : Job :=
    { id := "0ld0ld0l", owner := "acme", name := "widgets", prNumber := 13
    , headSha := some jobHead, baseSha := some base, title := some "Pull 13"
    , createdAt := "2000-01-01T00:00:00Z", updatedAt := "2000-01-01T00:00:00Z"
    , statusRaw := "queued" }
  Store.run (HasModel.save old.toRow)
  let r := agentReq .get "" (pr := 13)
  let asOld ← route st
    { r with header := fun k => if k == "x-diff-reviewer-job" then some old.id else r.header k }
  return check (judge.any (·.status? == some .queued)) "the judge is queued"
    ++ checkStatus calibration 409 "no calibration review of its pull request meanwhile"
    ++ checkStatus evalAgain 409 "nor an eval review"
    ++ check (!has (String.fromUTF8! asOld.body) judgeId) "a review is never told the judge's id"
    ++ check (asOld.status.toCode.toNat != 409) "nor superseded by it"

/-- `r`, naming job `id` as the agent's `--job` does. -/
private def named (r : Req) (id : String) : Req :=
  { r with header := fun k => if k == "x-diff-reviewer-job" then some id else r.header k }

/-- Make job `id` look made later than every other. -/
private def madeLater (id : String) : IO Unit := do
  let some j ← Platform.findJob id | return
  Store.run (HasModel.save { j with createdAt := "2999-01-01T00:00:00Z" }.toRow)

/-- Two samples of one commit are two reviews and two judges, all run: none is superseded by
    another made later of the same commit, being of another sample. -/
def twoJudgesAtOneHeadBothRun : Test := withTempDb do
  let (_, orch, svc, st, sa) ← setup (two := true)
  let sb ← sampleId st 302
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sa}\"}")
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sb}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let made ← route st (req .post s!"{evalPath}/runs" "{}")
  let reviews := (arr (bodyJson made) "results").filterMap (str · ["reviewJob", "id"])
  Workers.queuePending svc
  if let some later := reviews[1]? then madeLater later
  let a := agentReq .get "" (pr := 13)
  let shownReviews ← reviews.mapM fun id => route st (named a id)
  let submitted ← reviews.mapM fun id =>
    route st (named (agentReq .post "/review" (submission jobHead evalReview) (pr := 13)) id)
  let judges ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let judgeIds := (← Eval.jobsOfKind "acme" "widgets" .judge).map (·.id)
  if let some later := judgeIds[0]? then madeLater later
  let shownJudges ← judgeIds.toList.mapM fun id => route st (named a id)
  -- No rubric: each judge files in its own words, and one's words bind none of the other's.
  let verdicts (r : Reply) (cat : String) : String :=
    let sj := bodyJson r
    let hids := (arr (sj.getObjValD "humanReview") "comments").filterMap (num · ["id"])
    let aids := (arr (sj.getObjValD "agentReview") "comments").filterMap (str · ["id"])
    s!"\{\"headSha\": \"{jobHead}\", \"review\": \{\"decision\": \"comment\", \
\"body\": \"Judged.\", \"comments\": []}, \"judgement\": \{\"human\": \
{hs (hids.map fun i => v i "missed" [] (cat := cat))}, \"extra\": \
{hs (aids.map fun i => s!"\{\"id\": \"{i}\", \"verdict\": \"valid\", \"note\": \"ok\"}")}, \
\"summary\": \"None.\"}}"
  let filed ← (judgeIds.toList.zip (shownJudges.zip ["naming", "tests"])).mapM
    fun (id, r, cat) => route st (named (agentReq .post "/review" (verdicts r cat) (pr := 13)) id)
  let labels := (← Eval.labelsOf "acme" "widgets" 1).toList.map (·.category) |>.eraseDups
  return checkStatus made 201 "a run of two samples at one head"
    ++ checkEq (shownReviews.map (·.status.toCode.toNat)) [200, 200] "both reviews are read"
    ++ checkEq (submitted.map (·.status.toCode.toNat)) [200, 200] "and submitted"
    ++ checkEq judges 2 "two judges"
    ++ checkEq ((← orch.queued.get).size) 4 "all four queued"
    ++ checkEq (shownJudges.map (·.status.toCode.toNat)) [200, 200] "both judges are read"
    ++ check (shownJudges.all fun r => str (bodyJson r) ["kind"] == some "judge") "as judges"
    ++ checkEq (filed.map (·.status.toCode.toNat)) [200, 200]
      "both file in their own words, with no rubric"
    ++ checkEq (labels.mergeSort (· ≤ ·)) ["naming", "tests"] "each sample's labels its own"

/-- A sample is in the set once: an item rejected and the sample added again, the old item is
    not accepted beside the new. -/
def anItemIsInTheSetOnce : Test := withTempDb do
  let (_, _, _, st, sid) ← setup
  let first ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sid}\"}")
  let id1 := (field first "id").getD ""
  let rejected ← route st (req .post s!"{evalPath}/items/{id1}" "{\"status\": \"rejected\"}")
  let again ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sid}\"}")
  let back ← route st (req .post s!"{evalPath}/items/{id1}" "{\"status\": \"accepted\"}")
  let id2 := (field again "id").getD ""
  let reaccepted ← route st (req .post s!"{evalPath}/items/{id2}" "{\"status\": \"accepted\"}")
  let frozen ← route st (req .post s!"{evalPath}/versions" "{}")
  return checkStatus rejected 200 "rejected"
    ++ checkStatus again 201 "added again by hand"
    ++ checkStatus back 409 "the old item is not accepted beside it"
    ++ checkStatus reaccepted 200 "accepting the accepted one again is no conflict"
    ++ checkEq (num (bodyJson frozen) ["samples"]) (some 1) "the version holds it once"

/-- A run reserves all of itself when it is made: every review and every judge. Two runs in a
    row do not both start; a judge its run reserved is charged nothing more. -/
def aRunReservesAllOfItself : Test := withTempDb do
  let (_, _, svc, st, sa) ← setup (two := true) (limits := { maxEvalJobsPerDay := 3 })
  let sb ← sampleId st 302
  let first ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sa}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let _ ← route st (req .post s!"{evalPath}/items/{(field first "id").getD ""}"
    "{\"status\": \"rejected\"}")
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sb}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let run1 ← route st (req .post s!"{evalPath}/runs" "{\"version\": 1}")
  let run2 ← route st (req .post s!"{evalPath}/runs" "{\"version\": 2}")
  let reserved ← Eval.chargesSince "acme" "widgets"
  Workers.queuePending svc
  let _ ← routeAgent st (agentReq .get "" (pr := 13))
  let _ ← routeAgent st (agentReq .post "/review" (submission jobHead evalReview) (pr := 13))
  let judges ← Eval.judgeStep 3 (fun _ => pure ())
  let after ← Eval.chargesSince "acme" "widgets"
  return checkStatus run1 201 "the first run"
    ++ checkStatus run2 429 "a second does not fit what the first reserved"
    ++ checkEq reserved 2 "the first reserved its review and its judge"
    ++ checkEq judges 1 "its judge is made"
    ++ checkEq after 2 "on what was reserved for it"

/-- A fan-out uses what was reserved for it once: a retry's fan-out is charged in full but for the
    one charge the retry made. -/
def aFanoutUsesItsReservationOnce : Test := withTempDb do
  let (_, _, _, st, sa) ← setup
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sa}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let some v ← Eval.findVersion "acme" "widgets" 1 | return #["no version"]
  let some repo ← Platform.findRepo "acme" "widgets" | return #["no repository"]
  -- No rubric: 1 reserved for the review and 1 for the judge.
  let run ← Eval.createRun repo v none none "" 100
  let .ok run := run | return #["the run was refused"]
  let some review := (← Eval.resultsOf run.id)[0]? | return #["no result"]
  let some job ← Platform.findJob review.review_job | return #["no review job"]
  let _ ← Store.transact (Eval.chargeFanoutIn job 4 100)
  let first ← Eval.chargesSince "acme" "widgets"
  let _ ← Store.transact (Eval.chargeFanoutIn job 4 100)
  let again ← Eval.chargesSince "acme" "widgets"
  return checkEq first 5 "the first fan-out of 4: 1 reserved, 3 more, and the judge's 1"
    ++ checkEq again 9 "a second fan-out of 4, nothing left reserved: 4 more"

/-- What an eval review's job says of its pull request: a title of its own and a description
    that names the pull request, #13, eight ways — and four others. -/
private def ownTitle : String := "Generalise the widget lemma"

private def ownBody : String :=
  "Generalises it.<!-- a comment -->\n\nSee https://github.com/Acme/Widgets/pull/13/files#diff-1, \
[the PR](http://github.com/acme/widgets/pulls/13), acme/widgets#13 and #13; \
https://github.com/acme/widgets/issues/13. https://api.github.com/repos/acme/widgets/pulls/13, \
PR#13 and GH-13. Not #130, acme/widgets#12, PR#130, GH-131 or \
https://github.com/acme/widgets/pull/131."

private def ownBodyShown : String :=
  "Generalises it.\n\nSee (this pull request), [the PR]((this pull request)), (this pull request) \
and (this pull request); \
(this pull request). (this pull request), (this pull request) \
and (this pull request). Not #130, acme/widgets#12, PR#130, GH-131 or \
https://github.com/acme/widgets/pull/131."

/-- A frozen run of #13's sample whose review job has `ownTitle` and `ownBody`, queued: answers
    the review job's id. -/
private def hiddenRun (st : State) (svc : Workers.Services) (sid : String) : IO String := do
  let made ← frozenRun st sid
  let reviewId := (str (resultOf made) ["reviewJob", "id"]).getD ""
  let _ ← Platform.updateJob reviewId fun j =>
    return { j with title := some ownTitle, prBody := some ownBody }
  Workers.queuePending svc
  return reviewId

/-- An eval review is never told which pull request it reviews: its task, prompt and goal name it
    `0` (`Workers.hiddenPr`), and so does `agent show`, whose title and description say nothing
    of which it is; the agent's requests about `0` are resolved to the job's pull request, and
    to nothing else's. The prompt and the instructions say not to look for the pull request's
    reviews, as a calibration job's do; a judge still names its pull request. -/
def anEvalReviewIsToldNoNumber : Test := withTempDb do
  let (_, orch, _, st, sid) ← setup
  let svc := st.services
  let reviewId ← hiddenRun st svc sid
  let some q := (← orch.queued.get)[0]? | return #["nothing was queued"]
  let has (s t : String) := (s.splitOn t).length > 1
  let leaks (s : String) : List String :=
    ["#13", "/13", " 13 ", " 13`", "pull/13", "widgets 13"].filter (has s)
  let shown ← route st (named (agentReq .get "" (pr := 0)) reviewId)
  let shownText := String.fromUTF8! shown.body
  let sj := bodyJson shown
  let diff ← route st (named (agentReq .get "/diff" (pr := 0)) reviewId)
  -- The withheld number names this job's pull request, of this repository, and nothing else.
  let elsewhere ← route st
    { named (agentReq .get "" (pr := 0)) reviewId with
      path := "/api/agent/v1/repos/acme/gadgets/pulls/0" }
  let unnamed ← route st (agentReq .get "" (pr := 0))
  let nobody ← route st (named (agentReq .get "" (pr := 0)) "nope")
  let wrongPull ← route st (named (agentReq .get "" (pr := 12)) reviewId)
  -- The real number is still taken, for a task queued before numbers were withheld.
  let real ← route st (named (agentReq .get "" (pr := 13)) reviewId)
  let submitted ← route st
    (named (agentReq .post "/review" (submission jobHead evalReview) (pr := 0)) reviewId)
  let _ ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let judgeQ := (← orch.queued.get)[1]?
  let some judge := (← Platform.jobsOfPull "acme" "widgets" 13).find? (·.kind? == some .judge)
    | return #["no judge job"]
  let judgeAsZero ← route st (named (agentReq .get "" (pr := 0)) judge.id)
  let judgeShown ← route st (named (agentReq .get "" (pr := 13)) judge.id)
  let instructions := (str sj ["instructions"]).getD ""
  return checkEq q.issueNumber (some 0) "the task names pull request 0"
    ++ checkEq (leaks q.prompt) [] "the prompt names no #13"
    ++ check (has q.prompt "Its number is withheld") "and says it is withheld"
    ++ check (has q.prompt s!"`diff-reviewer agent show acme/widgets 0 --job {reviewId}`" &&
        has q.prompt s!"`diff-reviewer agent diff acme/widgets 0 --job {reviewId}`" &&
        has q.prompt s!"`diff-reviewer agent submit acme/widgets 0 <file> --job {reviewId}`")
      "every command names 0"
    ++ checkEq (leaks q.goal) [] "the goal names no #13"
    ++ check (has q.goal "acme/widgets 0`") "the goal names 0"
    ++ check (has q.prompt Workers.noLookingRule) "the prompt says not to look"
    ++ checkEq q.checkout
      (some { commit := jobHead, fetchRef := some "refs/pull/13/head", isolate := true })
      "orchestra fetches the commit by its pull request, into an isolated checkout with no refs"
    ++ checkStatus shown 200 "agent show of 0"
    ++ checkEq (num sj ["prNumber"]) (some 0) "names 0"
    ++ checkEq (str sj ["jobId"]) (some reviewId) "of the job"
    ++ checkEq (str sj ["title"]) (some ownTitle) "the title, kept"
    ++ check (sj.getObjValD "headRepo" matches .null) "no head repository"
    ++ checkEq (str sj ["body"]) (some ownBodyShown) "the description, without its own links"
    ++ checkEq (leaks ((shownText.replace "#130" "").replace "pull/131" "")) []
      "nothing of agent show names #13, but the description's other pull requests"
    ++ check (has instructions Workers.noLookingRule) "its instructions say not to look"
    ++ checkStatus diff 200 "the diff of 0"
    ++ check ((String.fromUTF8! diff.body).startsWith "diff --git") "its text"
    ++ checkStatus elsewhere 404 "0 of another repository"
    ++ checkStatus unnamed 400 "0 with no job named"
    ++ checkStatus nobody 404 "0 naming no job"
    ++ checkStatus wrongPull 404 "the job under another pull request"
    ++ checkStatus real 200 "the job under its own"
    ++ checkStatus submitted 200 "a submission to 0"
    ++ checkEq (field submitted "status") (some "draft") "the review is in"
    ++ checkStatus judgeAsZero 404 "a judge is no eval review: 0 is not it"
    ++ checkStatus judgeShown 200 "a judge names its pull request"
    ++ checkEq (judgeQ.map (·.issueNumber)) (some (some 13)) "and is queued with it"

/-- An eval run may name the model its reviews run on (`model`, checked for its shape alone): its
    review is queued with it, and the job says so; its judge is not, and runs on the client's.
    A request names no model unless asked to. -/
def anEvalRunNamesItsModel : Test := withTempDb do
  let (_, orch, _, st, sid) ← setup
  let svc := st.services
  freezeOne st sid
  let bad ← ["\"Claude\"", s!"\"{"".pushn 'a' 65}\"", "\"a b\"", "\"\"", "5"].mapM fun m =>
    return (← route st (req .post s!"{evalPath}/runs" s!"\{\"model\": {m}}")).status.toCode.toNat
  let estimate ← route st { req .get s!"{evalPath}/estimate" with query := "model=claude-opus-5-6" }
  let badEstimate ← route st { req .get s!"{evalPath}/estimate" with query := "model=Opus" }
  let made ← route st (req .post s!"{evalPath}/runs"
    "{\"label\": \"opus\", \"model\": \"claude-opus-5-6\"}")
  let reviewId := (str (resultOf made) ["reviewJob", "id"]).getD ""
  Workers.queuePending svc
  let job ← route st (req .get s!"/api/v1/jobs/{reviewId}")
  let _ ← route st (named (agentReq .get "" (pr := 0)) reviewId)
  let submitted ← route st
    (named (agentReq .post "/review" (submission jobHead evalReview) (pr := 0)) reviewId)
  let _ ← Eval.judgeStep 100 (fun _ => pure ())
  Workers.queuePending svc
  let queued ← orch.queued.get
  let runs ← route st (req .get s!"{evalPath}/runs")
  let plain : Orchestra.QueueRequest :=
    { prompt := "", goal := "", upstream := "acme/widgets", issueNumber := none, externalId := "x" }
  return checkEq bad [400, 400, 400, 400, 400] "a model not of a model's shape, or not a string"
    ++ checkEq (str (bodyJson estimate) ["model"]) (some "claude-opus-5-6") "the estimate says it"
    ++ checkStatus badEstimate 400 "and checks it"
    ++ checkStatus made 201 "a run naming a model"
    ++ checkEq (str (bodyJson made) ["model"]) (some "claude-opus-5-6") "the run says it"
    ++ checkEq ((items runs).map (str · ["model"])) [some "claude-opus-5-6"] "so does the list"
    ++ checkEq (queued.map (·.model)) #[some "claude-opus-5-6", none]
      "its review queued with it, its judge with none"
    ++ checkEq (str (bodyJson job) ["model"]) (some "claude-opus-5-6") "the job says what it was"
    ++ checkStatus submitted 200 "the review is in"
    ++ checkEq ((queued.map fun q => (q.toJson.getObjValAs? String "model").toOption))
      #[some "claude-opus-5-6", none] "sent as `model`, and not at all without one"
    ++ check ((plain.toJson.getObjVal? "model").isOk == false) "a request names none unasked"

/-- A model orchestra's client may not name fails the review with orchestra's words: it is never
    asked again without the model, which would measure another. -/
def aRefusedModelFailsTheReview : Test := withTempDb do
  let (f, orch, _, st0, sid) ← setup
  let asked ← IO.mkRef (0 : Nat)
  let refusing : Orchestra.Client :=
    { orch.client with
      queue := fun r => do
        asked.modify (· + 1)
        if r.model.isSome then
          return .error (.refused "orchestra answered 400: model 'claude-opus-5-6' is not one \
client 'diff-reviewer-evals' may queue onto; its queue_policy allows opus")
        orch.client.queue r }
  let svc ← Workers.Services.new (some f.client) (some refusing) (fun _ => pure ()) {}
  let st ← State.new cfg svc
  freezeOne st0 sid
  let made ← route st (req .post s!"{evalPath}/runs" "{\"model\": \"claude-opus-5-6\"}")
  let reviewId := (str (resultOf made) ["reviewJob", "id"]).getD ""
  Workers.queuePending svc
  Workers.queuePending svc
  let some job ← Platform.findJob reviewId | return #["the review job is gone"]
  return checkStatus made 201 "the run is made"
    ++ checkEq job.statusRaw "failed" "its review fails"
    ++ check ((job.error.getD "").startsWith "orchestra refused the model claude-opus-5-6: \
orchestra answered 400: model 'claude-opus-5-6' is not one") "saying why, in orchestra's words"
    ++ checkEq (← asked.get) 1 "asked once, never without the model"
    ++ checkEq (← orch.queued.get).size 0 "nothing queued on another model"

/-- An eval review that fans out is told no more by its sub-runs: each is queued naming
    pull request `0`, reads it as `0` under its own name, and is told not to look. -/
def anEvalSubRunIsToldNoNumber : Test := withTempDb do
  let (_, orch, svc, _, sid) ← setup
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    "{\"fanout\": true, \"prTypes\": [{\"name\": \"feature\", \"categories\": [\
{\"name\": \"naming\"}, {\"name\": \"docs\"}]}]}"
  let reviewId ← hiddenRun st svc sid
  let queued ← orch.queued.get
  let has (s t : String) := (s.splitOn t).length > 1
  let shown ← route st (named (agentReq .get "" (pr := 0)) s!"{reviewId}.naming")
  let sj := bodyJson shown
  let whole ← route st (named (agentReq .get "" (pr := 0)) reviewId)
  return checkEq (queued.map (·.externalId)) #[s!"{reviewId}.default", s!"{reviewId}.naming",
      s!"{reviewId}.docs"] "its sub-runs, queued"
    ++ checkEq (queued.map (·.issueNumber)) #[some 0, some 0, some 0] "each naming pull request 0"
    ++ check (queued.all fun q => has q.prompt "Its number is withheld" &&
        has q.prompt s!"agent show acme/widgets 0 --job {reviewId}." &&
        !has q.prompt "#13" && !has q.prompt "widgets 13" && has q.goal "acme/widgets 0`")
      "each prompt and goal name 0 alone"
    ++ check (queued.all (has ·.prompt Workers.noLookingRule)) "each is told not to look"
    ++ checkStatus shown 200 "a sub-run reads 0"
    ++ checkEq (num sj ["prNumber"]) (some 0) "as 0"
    ++ checkEq (str sj ["body"]) (some ownBodyShown) "without the description's own links"
    ++ check (has ((str sj ["instructions"]).getD "") Workers.noLookingRule)
      "its instructions say not to look"
    ++ checkStatus whole 409 "the job itself is run by its sub-runs"

/-- An eval review under a rubric that reviews by subagents does so, as a review would: one run,
    at the budget of subagents, told how to run them, its job saying so. An eval's review is of
    kind calibration, which by itself is not reviewed by subagents. -/
def anEvalReviewBySubagents : Test := withTempDb do
  let (_, orch, svc, _, sid) ← setup
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    "{\"subagents\": true, \"prTypes\": [{\"name\": \"feature\", \"categories\": [\
{\"name\": \"naming\"}]}]}"
  let reviewId ← hiddenRun st svc sid
  let queued ← orch.queued.get
  let job ← route st (req .get s!"/api/v1/jobs/{reviewId}")
  let shown ← route st (named (agentReq .get "" (pr := 0)) reviewId)
  let has (s t : String) := (s.splitOn t).length > 1
  return checkEq (queued.map (·.externalId)) #[reviewId] "one run, not a fan-out"
    ++ checkEq (queued.map (·.budget)) #[some 1200] "at the budget of subagents"
    ++ checkEq ((bodyJson job).getObjValD "subagents") (Json.bool true) "the job says so"
    ++ checkEq ((bodyJson shown).getObjValD "subagents") (Json.bool true) "the run is told"
    ++ check (has ((str (bodyJson shown) ["instructions"]).getD "") "# Reviewing by subagents")
      "how to review by subagents"

/-- An eval review that is edited: its run reserves the editor with the sub-runs, the editor is told
    no more than they are of which pull request it is, and nothing of the person's review; the
    edited draft is what is judged, and the run says what the editor left out of it. -/
def anEvalReviewIsEdited : Test := withTempDb do
  let (_, orch, svc, _, sid) ← setup
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    "{\"fanout\": true, \"edit\": true, \"prTypes\": [{\"name\": \"feature\", \"categories\": [\
{\"name\": \"naming\"}]}]}"
  let reviewId ← hiddenRun st svc sid
  let estimate ← route st (req .get s!"{evalPath}/estimate")
  let charged ← Eval.chargesSince "acme" "widgets"
  let a (key : String) (r : Req) := route st (named r s!"{reviewId}.{key}")
  let comment (line : Nat) (body : String) := s!"\{\"file\": \"A.lean\", \"start_line\": {line}, \
\"end_line\": {line}, \"body\": \"{body}\", \"category\": \"naming\", \"severity\": \"nit\"}"
  for (key, comments) in [("default", []), ("naming", [comment 4 "Call it foo.",
      comment 5 "Hm.", comment 6 "Or so."])] do
    let _ ← a key (agentReq .get "" (pr := 0))
    let _ ← a key (agentReq .post "/review" (submission jobHead s!"\{\"decision\": \"comment\", \
\"body\": \"x\", \"comments\": [{", ".intercalate comments}]}") (pr := 0))
  let some q := (← orch.queued.get).back? | return #["nothing was queued"]
  let early ← Eval.judgeStep 100 (fun _ => pure ())
  let shown ← a "editor" (agentReq .get "" (pr := 0))
  let shownText := String.fromUTF8! shown.body
  let sj := bodyJson shown
  let ids := (arr (sj.getObjValD "merged") "comments").filterMap (str · ["id"])
  let (c4, c6, c8) := (ids[0]?.getD "", ids[1]?.getD "", ids[2]?.getD "")
  let entries := [s!"\{\"id\": \"{c4}\", \"action\": \"keep\"}",
    s!"\{\"id\": \"{c6}\", \"action\": \"drop\", \"reason\": \"It says nothing.\"}",
    s!"\{\"id\": \"{c8}\", \"action\": \"merge\", \"into\": \"{c4}\", \"reason\": \"The same.\"}"]
  let submitted ← a "editor" (agentReq .post "/review" s!"\{\"headSha\": \"{jobHead}\", \
\"edit\": \{\"summary\": \"One name.\", \"decision\": \"comment\", \
\"comments\": [{", ".intercalate entries}]}}" (pr := 0))
  let judges ← Eval.judgeStep 100 (fun _ => pure ())
  let spent ← Eval.chargesSince "acme" "widgets"
  let runs ← route st (req .get s!"{evalPath}/runs")
  let runId := ((items runs).head?.bind (str · ["id"])).getD ""
  let result := resultOf (← route st (req .get s!"{evalPath}/runs/{runId}"))
  return checkEq (num (bodyJson estimate) ["fanoutWeight"], num (bodyJson estimate) ["agentRuns"])
      (some 3, some 4) "two sub-runs, the editor and the judge, estimated"
    ++ checkEq charged 4 "and reserved"
    ++ checkEq q.externalId s!"{reviewId}.editor" "the editor, queued"
    ++ checkEq (q.issueNumber, q.kleisNarrow, q.checkout.map (·.isolate))
      ((← orch.queued.get)[0]?.map (fun d => (d.issueNumber, d.kleisNarrow,
        d.checkout.map (·.isolate))) |>.getD (none, [], none)) "under the sub-runs' isolation"
    ++ check (q.issueNumber == some 0 && has q.prompt "Its number is withheld" &&
        has q.prompt Workers.noLookingRule && !has q.prompt "#13") "told no number, and not to look"
    ++ checkEq early 0 "no judge before the edit"
    ++ checkStatus shown 200 "its read"
    ++ checkEq (num sj ["prNumber"]) (some 0) "of 0"
    ++ check (has ((str sj ["instructions"]).getD "") Workers.noLookingRule) "not to look"
    ++ check (!has shownText generality && !has shownText duplicate)
      "nothing of the person's review"
    ++ checkStatus submitted 200 "the edit"
    ++ checkEq judges 1 "then a judge"
    ++ checkEq spent 4 "on what was reserved"
    ++ checkEq ((arr result "agent").filterMap (str · ["body"])) ["Call it foo."]
      "the edited draft is what is judged"
    ++ checkEq (num result ["edited", "kept"], num result ["edited", "dropped"],
        num result ["edited", "merged"]) (some 1, some 1, some 1) "and what it lost is counted"

/-! ## Labels, splits and intervals -/

/-- What a label may say: of a comment of the sample, once, with why, and a repeat of one that
    counts. -/
def labelsAreChecked : Test := do
  let l (id : Nat) (kind : EvalLabel.Kind) (of : Option Nat := none) (reason := "why") :
      EvalLabel.Label := { id, kind, of, reason }
  let long := String.ofList (List.replicate 301 'x')
  let refused (what words : String) (ls : List EvalLabel.Label) : Array String :=
    match EvalLabel.check ls [1, 2, 3] with
    | .ok _ => #[s!"{what}: accepted"]
    | .error e => check (has e words) s!"{what}: refused with '{e}'"
  let all := [l 1 .disputed, l 2 .repeat (some 3), l 3 .valid (reason := "")]
  return check (EvalLabel.check all [1, 2, 3] matches .ok _) "labels that fit"
    ++ check ((EvalLabel.listOfJson (EvalLabel.listJson all)).toOption == some all) "read back"
    ++ refused "another sample's comment" "not a comment of the sample" [l 9 .wrong]
    ++ refused "one labelled twice" "labelled twice" [l 1 .wrong, l 1 .disputed]
    ++ refused "no reason" "say why" [l 1 .outOfScope (reason := "")]
    ++ refused "a reason too long" "at most 300" [l 1 .wrong (reason := long)]
    ++ refused "a repeat of nothing" "in 'of'" [l 1 .repeat]
    ++ refused "a repeat of itself" "repeats itself" [l 1 .repeat (some 1)]
    ++ refused "a repeat of another sample's" "names 9" [l 1 .repeat (some 9)]
    ++ refused "a repeat of a repeat" "does not count itself"
      [l 1 .repeat (some 2), l 2 .repeat (some 3)]
    ++ refused "a repeat of one left out" "does not count itself"
      [l 1 .repeat (some 2), l 2 .disputed]
    ++ refused "an 'of' on another label" "is for a repeat" [l 1 .wrong (some 2)]
    ++ checkEq (EvalLabel.restrict [l 1 .repeat (some 9), l 2 .repeat (some 9), l 3 .disputed,
        l 4 .wrong] [1, 2, 3]) [{ l 1 .valid with }, l 2 .repeat (some 1), l 3 .disputed]
      "for some of the comments: a repeat of one left out stands for it, once"
    ++ check (!EvalLabel.labelled [l 1 .valid] && EvalLabel.labelled [l 1 .valid, l 2 .wrong])
      "valid said outright is no label"
    ++ check (((Json.parse "[{\"id\": 1, \"label\": \"odd\"}]").bind EvalLabel.listOfJson)
      matches .error _) "a label not known"

/-- Only the comments that count are scored, in every figure; a repeat is one with the comment it
    repeats, caught if either is; the rest are apart, and an agent comment that only made such a
    point is neither a catch nor an extra. With no label, a judgement counts as it always did. -/
def onlyValidCommentsCount : Test := do
  let h (id : Nat) (verdict : EvalJudge.Verdict) (agentIds : List String) (category : String)
      (severity : Severity := .minor) : EvalJudge.HumanVerdict :=
    { id, verdict, agentIds, category, severity, note := "n" }
  let j : EvalJudge.Judgement :=
    { human := [h 1 .missed [] "api" .major, h 2 .caught ["a1"] "naming", h 3 .caught ["a2"] "docs",
        h 4 .missed [] "docs", h 5 .partly ["a1", "a3"] "api", h 6 .missed [] "naming"]
    , extra := [{ id := "a4", verdict := .valid, note := "n" }] }
  -- 2 repeats 1, so that together they are caught; 3, 4 and 5 do not count; 6 does.
  let labels : List EvalLabel.Label := [{ id := 2, kind := .repeat, of := some 1, reason := "r" },
    { id := 3, kind := .disputed, reason := "r" }, { id := 4, kind := .wrong, reason := "r" },
    { id := 5, kind := .outOfScope, reason := "r" }]
  let a := j.aggregate 4 [2, 3] labels
  let plain := j.aggregate 4 [2, 3]
  let tally (t : EvalJudge.Tally) := (t.comments, t.caught, t.partly, t.missed)
  let cats (a : EvalJudge.Aggregate) := a.byCategory.map fun (k, t) => (k, tally t)
  let counted := j.counted labels
  return checkEq (tally a.overall) (2, 1, 0, 1) "two that count, one caught by its repeat"
    ++ checkEq (tally a.substantive) (1, 1, 0, 0) "substantive by its repeat, and one"
    ++ checkEq (cats a) [("api", (1, 1, 0, 0)), ("naming", (1, 0, 0, 1))]
      "filed under the comment repeated"
    ++ checkEq (a.bySeverity.map fun (k, t) => (k, t.comments)) [("major", 1), ("minor", 1)]
      "and at its severity"
    ++ checkEq (tally a.excluded) (3, 1, 1, 1) "the others apart"
    ++ checkEq (a.agentMatched, a.agentExcluded) (1, 2)
      "a1 caught one that counts; a2 and a3 only others"
    ++ checkEq (a.toJson.getObjValD "matchedShare").compress "0.5" "one of the two left"
    ++ checkEq a.extras.total 1 "no more extras than the judge named"
    ++ checkEq (counted.human.map fun v => (v.id, v.verdict, v.agentIds))
      [(1, .caught, ["a1"]), (6, .missed, [])] "what two runs are compared by"
    ++ checkEq (tally plain.overall) (6, 2, 1, 3) "unlabelled, all count"
    ++ checkEq (tally plain.excluded, plain.agentExcluded) ((0, 0, 0, 0), 0) "and none is apart"
    ++ check (j.counted [] == j) "as they were judged"
    ++ checkEq (tally (a.add a).excluded, (a.add a).agentExcluded) ((6, 2, 2, 2), 4) "added up"

/-- The interval is of pull requests, the same every time, around the recall and narrower with
    more of them; that of a difference is of the same pull requests in both runs. -/
def intervalsAreSteady : Test := do
  let c (credit comments : Nat) : EvalInterval.Cluster := { credit, comments }
  let run (n : Nat) : List (Nat × EvalInterval.Cluster) :=
    (List.range n).map fun i => (i, if i % 2 == 0 then c 4 4 else c 0 1)
  let width (x : Option (Int × Int)) : Int := (x.map fun (lo, hi) => hi - lo).getD 0
  let some (lo, hi) := EvalInterval.ofRecall (run 10) | return #["no interval of ten"]
  -- Forty pull requests of one comment, half of them caught: recall over a draw is Binomial(40, ½)
  -- over 40, whose 2.5% quantile is 14 (P(≤ 13) = 1.9%, P(≤ 14) = 4.0%) and its 5% quantile 15.
  let coins := EvalInterval.ofRecall ((List.range 40).map fun i => (i, c (2 * (i % 2)) 1))
  let one := EvalInterval.ofRecall ((List.range 9).map fun _ => (7, c 2 4))
  -- Four that say something, however many that do not.
  let empty := (List.range 20).map fun i => (i, if i < 4 then c 4 4 else c 0 0)
  let emptyPair := EvalInterval.differenceJson <| (List.range 20).map fun i =>
    (i, if i == 0 then (c 0 4, c 2 4) else (c 0 0, c 0 0))
  let approximate (n : Nat) := (EvalInterval.recallJson (run n)).getObjValD "approximate"
  let same := (List.range 8).map fun i => (i, (c i i, c i i))
  let better := (List.range 8).map fun i => (i, (c i 10, c (i + 5) 10))
  let d := EvalInterval.differenceJson better
  let num (j : Json) (k : String) : Float :=
    ((j.getObjValAs? Float k).toOption).getD 99
  return checkEq (EvalInterval.ofRecall (run 10)) (some (lo, hi)) "the same each time"
    ++ checkEq (EvalInterval.ofRecall (run 10).reverse) (some (lo, hi)) "in any order"
    ++ check (lo < 4000 && 4000 < hi && 0 ≤ lo && hi ≤ 10000) s!"around 0.4: {lo} to {hi}"
    ++ check (width (EvalInterval.ofRecall (run 40)) < hi - lo) "narrower over forty"
    ++ checkEq coins (some (3500, 6500)) "the 95% interval of forty coins, not the 90% one"
    ++ checkEq one none "none of one pull request, however many samples"
    ++ checkEq (EvalInterval.ofRecall (run 4)) none "nor of four"
    ++ check (EvalInterval.ofRecall (run 5)).isSome "but of five"
    ++ checkEq [approximate 4, approximate 5, approximate 14, approximate 15]
      [.bool false, .bool true, .bool true, .bool false] "approximate below fifteen"
    ++ checkEq (EvalInterval.recallJson empty).compress
      "{\"approximate\":false,\"high\":null,\"low\":null,\"pulls\":4}"
      "a pull request with no comment that counts is not one of them"
    ++ checkEq emptyPair.compress "{\"approximate\":false,\"high\":null,\"low\":null,\
\"pulls\":1,\"value\":0.25}" "nor of a difference"
    ++ checkEq (EvalInterval.differenceJson same).compress "{\"approximate\":true,\"high\":0,\
\"low\":0,\"pulls\":7,\"value\":0}" "two runs alike do not differ, whatever is drawn"
    ++ checkEq (num d "value") 0.25 "a difference"
    ++ check (num d "low" > 0.2 && num d "high" < 0.3)
      s!"sure of it where each pull request has it: {d.compress}"
    ++ checkEq (EvalInterval.differenceJson []).compress "null" "none over nothing"

/-- An item is labelled and moved to a split through its route, checked; a version freezes both,
    and what is changed after moves nothing frozen. The judge is shown the labels and told of them
    only where there are some; the run is scored by them, and says so on each comment. -/
def aRunIsScoredByItsLabels : Test := withTempDb do
  let (_, _, svc, st, sid) ← setup
  let item ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sid}\"}")
  let itemId := (field item "id").getD ""
  let write (body : String) := route st (req .post s!"{evalPath}/items/{itemId}" body)
  let nothing ← write "{}"
  let noVersion ← write "{\"labels\": []}"
  let badLabel ← write "{\"version\": 1, \"labels\": [{\"id\": 77, \"label\": \"wrong\", \
\"reason\": \"x\"}]}"
  let badSplit ← write "{\"split\": \"train\"}"
  -- Said to be valid, which is what no label says.
  let valid ← write "{\"version\": 1, \"labels\": [{\"id\": 9, \"label\": \"valid\"}]}"
  let _ ← route st (req .post s!"{evalPath}/versions" "{\"note\": \"unlabelled\"}")
  let label (version : Nat) := write s!"\{\"version\": {version}, \"labels\": [\{\"id\": 10, \
\"label\": \"disputed\", \"reason\": \"Overruled.\"}], \"split\": \"test\"}"
  let lost ← label 1
  let labelled ← label 2
  let v2 ← route st (req .post s!"{evalPath}/versions" "{}")
  let kept ← write "{\"status\": \"accepted\"}"
  let cleared ← write "{\"version\": 4, \"labels\": []}"
  let frozen ← route st (req .get s!"{evalPath}/versions/2")
  let before ← route st (req .get s!"{evalPath}/versions/1")
  let itemOf (r : Reply) := (arr (bodyJson r) "items").head?.getD .null
  -- One run of each version, judged alike: 9 caught, 10 missed.
  let judged (version : Nat) : IO (Json × Json) := do
    let made ← route st (req .post s!"{evalPath}/runs" s!"\{\"version\": {version}}")
    Workers.queuePending svc
    let _ ← routeAgent st (agentReq .get "" (pr := 13))
    let _ ← routeAgent st (agentReq .post "/review" (submission jobHead evalReview) (pr := 13))
    let _ ← Eval.judgeStep 100 (fun _ => pure ())
    Workers.queuePending svc
    let shown := bodyJson (← routeAgent st (agentReq .get "" (pr := 13)))
    let ids := (arr (shown.getObjValD "agentReview") "comments").filterMap (str · ["id"])
    let h := hs [v 9 "caught" [ids[0]?.getD ""], v 10 "missed" [] (cat := "duplication")]
    let _ ← routeAgent st (agentReq .post "/review" (s!"\{\"headSha\": \"{jobHead}\", \"review\": \
\{\"decision\": \"comment\", \"body\": \"Judged.\", \"comments\": []}, \"judgement\": \{\"human\": \
{h}, \"extra\": [\{\"id\": \"{ids[1]?.getD ""}\", \"verdict\": \"valid\", \"note\": \"fair\"}], \
\"summary\": \"One.\"}}") (pr := 13))
    return (shown, bodyJson (← route st (req .get
      s!"{evalPath}/runs/{(field made "id").getD ""}")))
  let (shown1, run1) ← judged 1
  let (shown2, run2) ← judged 2
  let comparing (a b : Json) := route st { req .get s!"{evalPath}/compare" with
    query := s!"a={(str a ["id"]).getD ""}&b={(str b ["id"]).getD ""}&force=true" }
  let compare ← comparing run1 run2
  let back := bodyJson (← comparing run2 run1)
  let cj := bodyJson compare
  -- The review of the sample held out, and of the same one where it was not.
  let heldOut (run : Json) := do
    let id := (str ((arr run "results").head?.getD .null) ["reviewJob", "id"]).getD ""
    return (bodyJson (← route st (req .get s!"/api/v1/jobs/{id}"))).getObjValD "heldOut"
  let (openJob, heldJob) := (← heldOut run1, ← heldOut run2)
  let instructions (j : Json) := (str j ["instructions"]).getD ""
  let shownLabel (j : Json) :=
    ((arr (j.getObjValD "humanReview") "comments")[1]?.bind (str · ["label"]))
  let human := (arr ((arr run2 "results").head?.getD .null) "human")
  return checkStatus nothing 400 "a write that changes nothing"
    ++ checkStatus noVersion 400 "labels of no version of the item"
    ++ checkStatus valid 200 "a comment said to be valid"
    ++ checkStatus lost 409 "labels made of an older state of the item"
    ++ checkStatus badLabel 400 "a label of no comment of the sample"
    ++ checkStatus badSplit 400 "a split that is not one"
    ++ checkStatus labelled 200 "labelled, and held out"
    ++ checkStatus v2 201 "frozen"
    ++ checkEq (num (bodyJson v2) ["counted"], num (bodyJson v2) ["testSamples"]) (some 1, some 1)
      "with one comment that counts, and the split"
    ++ checkEq ((arr (bodyJson kept) "labels").length) 1 "a decision leaves the labels"
    ++ checkEq ((arr (bodyJson cleared) "labels").length) 0 "a person takes them off"
    ++ checkEq ((arr (itemOf frozen) "labels").length, str (itemOf frozen) ["split"])
      (1, some "test") "the version keeps its own"
    ++ checkEq ((arr (itemOf before) "labels").length, str (itemOf before) ["split"])
      (1, some "dev") "as does the one before"
    ++ check (!has (instructions shown1) "Comments with a label" && shownLabel shown1 == none)
      "a judge is told nothing of labels that only say valid"
    ++ check (has (instructions shown2) "Comments with a label") "one of a label is"
    ++ checkEq (shownLabel shown2) (some "disputed") "and shown it"
    ++ checkEq (ratioOf run1 ["aggregate", "overall", "recall"]) (some "0.5")
      "unlabelled: one of two"
    ++ checkEq (ratioOf run2 ["aggregate", "overall", "recall"]) (some "1") "labelled: one of one"
    ++ checkEq (num run2 ["aggregate", "excluded", "count"],
        num run2 ["aggregate", "excluded", "missed"]) (some 1, some 1) "the disputed one apart"
    ++ checkEq (human.map (str · ["label"])) [some "valid", some "disputed"] "each says its label"
    ++ checkEq (str (human[1]?.getD .null) ["labelReason"]) (some "Overruled.") "and why"
    ++ checkEq (num run2 ["recallInterval", "overall", "pulls"]) (some 1) "over one pull request"
    ++ check (((run2.getObjValD "recallInterval").getObjValD "overall").getObjValD "low"
      matches .null) "which gives no interval"
    ++ checkStatus compare 200 "compared"
    ++ checkEq ((arr cj "flips").length) 0 "no flip of one that counts"
    ++ checkEq (ratioOf cj ["a", "aggregate", "overall", "recall"],
        ratioOf cj ["b", "aggregate", "overall", "recall"]) (some "1", some "1")
      "both are scored by the newer version's labels, the older run too"
    ++ checkEq (ratioOf cj ["difference", "overall", "value"]) (some "0")
      "so that a label changed is no change of the agent"
    ++ checkEq (num cj ["labelsVersion"], num back ["labelsVersion"]) (some 2, some 2) "it says so"
    ++ checkEq (ratioOf back ["difference", "overall", "value"]) (some "0") "whichever is first"
    ++ checkEq ((arr cj "samples" ++ arr back "samples").map (str · ["split"]))
      [some "test", some "test"] "a sample either holds out is held out"
    ++ checkEq (openJob, heldJob) (.bool false, .bool true)
      "and the page of its review knows, where its version does"

/-- Write `items` in place of what version `v` holds, as no route does. -/
private def rewriteVersion (v : Eval.Version) (items : List Json) : IO Unit := do
  let row : Store.EvalVersionRow :=
    { owner := v.owner, name := v.name, version := v.version
      items := (Json.arr items.toArray).compress, note := v.note, created_at := v.createdAt }
  Store.transact (HasModel.save row)

/-- A run may be of one split, or of items named, by their ids or their samples'; what it costs
    and what it reviews follow. -/
def aRunMayBeOfAPart : Test := withTempDb do
  let (_, _, _, st, sa) ← setup (two := true)
  let sb ← sampleId st 302
  let a ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sa}\"}")
  let badSplit ← route st (req .post s!"{evalPath}/items"
    s!"\{\"sampleId\": \"{sb}\", \"split\": \"train\"}")
  -- Both samples are of #13: it may be in one split only, here and when a version is frozen.
  let clash ← route st (req .post s!"{evalPath}/items"
    s!"\{\"sampleId\": \"{sb}\", \"split\": \"test\"}")
  let b ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sb}\"}")
  let splitA := field a "split"
  let (a, b) := ((field a "id").getD "", (field b "id").getD "")
  let item (id body : String) := route st (req .post s!"{evalPath}/items/{id}" body)
  let moved ← item b "{\"split\": \"test\"}"
  let halfway ← route st (req .post s!"{evalPath}/versions" "{}")
  let _ ← item b "{\"status\": \"rejected\"}"
  let accept ← item b "{\"status\": \"accepted\"}"
  let accepted ← item b "{\"status\": \"accepted\", \"split\": \"dev\"}"
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  -- A version with a sample in each split: as if they were of two pull requests.
  let some v ← Eval.findVersion "acme" "widgets" 1 | return #["no version"]
  let items := v.items.map fun i =>
    if i.sampleId == sb then { i with split := "test", prNumber := 14 } else i
  rewriteVersion v (items.map Eval.FrozenItem.toJson)
  let estimate (query : String) := do
    return bodyJson (← route st { req .get s!"{evalPath}/estimate" with query })
  let whole ← estimate ""
  let test ← estimate "split=test"
  let named ← estimate s!"items={a},{sb}"
  let run (body : String) := route st (req .post s!"{evalPath}/runs" body)
  let both ← run s!"\{\"split\": \"dev\", \"items\": [\"{a}\"]}"
  let odd ← run "{\"split\": \"train\"}"
  let unknown ← run "{\"items\": [\"nope\"]}"
  let empty ← run "{\"items\": []}"
  let held ← run "{\"split\": \"test\"}"
  let one ← run s!"\{\"items\": [\"{a}\"]}"
  let samples (r : Reply) := (arr (bodyJson r) "results").filterMap (str · ["sampleId"])
  return checkStatus badSplit 400 "an item added to a split that is not one"
    ++ checkEq splitA (some "dev") "added to dev when none is named"
    ++ checkStatus clash 409 "a pull request in both splits, added"
    ++ check (has (String.fromUTF8! clash.body) "#13" && has (String.fromUTF8! clash.body) a)
      "naming it and the item"
    ++ checkStatus moved 200 "moved alone, so that the other may follow"
    ++ checkStatus halfway 409 "but not frozen half done"
    ++ checkStatus accept 409 "nor accepted into the other split"
    ++ checkStatus accepted 200 "but into the same"
    ++ checkEq (num whole ["samples"], num whole ["agentRuns"]) (some 2, some 4) "the whole"
    ++ checkEq (num test ["samples"], num test ["agentRuns"]) (some 1, some 2) "the test split"
    ++ checkEq (num named ["samples"]) (some 2) "items by either id"
    ++ checkStatus both 400 "a split and items"
    ++ checkStatus odd 400 "a split that is not one"
    ++ checkStatus unknown 400 "an item there is not"
    ++ checkStatus empty 400 "no item"
    ++ checkStatus held 201 "a run of the test split"
    ++ checkEq (samples held) [sb] "of its sample alone"
    ++ checkEq (str (bodyJson held) ["split"]) (some "test") "which it says"
    ++ checkStatus one 201 "a run of one item"
    ++ checkEq (samples one) [sa] "of that one"
    ++ checkEq (str (bodyJson one) ["split"]) none "of no split"

/-- Labels that do not read, as another build may have written them, are said to be so and never
    taken for none: their item is not frozen, their version not run, and a run of it not scored. -/
def unreadableLabelsAreNoLabels : Test := withTempDb do
  let (_, _, _, st, sid) ← setup
  let made ← frozenRun st sid
  let path ← Store.pathRef.get
  let listed := bodyJson (← route st (req .get s!"{evalPath}/items"))
  let itemId := (str ((arr listed "items").head?.getD .null) ["id"]).getD ""
  Sqlite.runDB path do
    SQLite.exec (← read) "UPDATE eval_item SET labels = '[{\"id\": 9, \"label\": \"later\"}]'"
  let items ← route st (req .get s!"{evalPath}/items")
  let write (body : String) := route st (req .post s!"{evalPath}/items/{itemId}" body)
  let moved ← write "{\"split\": \"test\"}"
  let frozen ← route st (req .post s!"{evalPath}/versions" "{}")
  let relabelled ← write "{\"version\": 2, \"labels\": []}"
  let again ← route st (req .post s!"{evalPath}/versions" "{}")
  let some v ← Eval.findVersion "acme" "widgets" 1 | return #["no version"]
  let broken := (v.items.map Eval.FrozenItem.toJson).map fun i => i.setObjVal! "labels"
    (.arr #[.mkObj [("id", 9), ("label", "later")]])
  rewriteVersion v broken
  let refused ← route st (req .post s!"{evalPath}/runs" "{\"version\": 1}")
  let run ← route st (req .get s!"{evalPath}/runs/{(field made "id").getD ""}")
  let error (j : Json) (k : String) := (str ((arr j "items").head?.getD .null) [k]).getD ""
  return check (has (error (bodyJson items) "labelsError") "cannot be read") "the item says so"
    ++ check (has ((field moved "labelsError").getD "") "cannot be read") "another write keeps them"
    ++ checkStatus frozen 409 "not frozen"
    ++ checkStatus relabelled 200 "labelled anew"
    ++ checkStatus again 201 "it is"
    ++ checkStatus refused 409 "a version that holds some is not run"
    ++ check (has ((str (resultOf run) ["error"]).getD "") "cannot be read") "a run of it says why"
    ++ check (((resultOf run).getObjValD "aggregate") matches .null) "and is not scored"

/-- An eval set, a version, a run and its result of before labels (`0022`) read as they did: no
    label, the `dev` split, and the same score. -/
def theMigrationFrom0022 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 22) 0
    let db ← read
    SQLite.exec db "INSERT INTO repo (owner, name, mode, created_at) VALUES \
('acme', 'widgets', 'staged', '2026-01-01T00:00:00Z')"
    SQLite.exec db "INSERT INTO eval_item (id, owner, name, sample_id, status, source, rationale, \
facets, created_at) VALUES ('i1', 'acme', 'widgets', 's1', 'accepted', 'operator', 'r', '{}', 't')"
    SQLite.exec db "INSERT INTO eval_version (owner, name, version, items, note, created_at) \
VALUES ('acme', 'widgets', 1, '[{\"sampleId\": \"s1\", \"prNumber\": 13, \"commitId\": \"c\", \
\"baseSha\": \"b\", \"comments\": [{\"id\": 9, \"path\": \"A.lean\", \"line\": 4}, \
{\"id\": 10, \"path\": \"A.lean\", \"line\": 5}], \"substantiveIds\": [9]}]', '', 't')"
    SQLite.exec db "INSERT INTO eval_run (id, owner, name, set_version, rubric_sha, sample_ids, \
label, created_at) VALUES ('r1', 'acme', 'widgets', 1, '', '[\"s1\"]', 'old', 't')"
    SQLite.exec db "INSERT INTO eval_result (run_id, sample_id, owner, name, review_job, \
judgement) VALUES ('r1', 's1', 'acme', 'widgets', 'j1', \
'{\"human\": [{\"id\": 9, \"verdict\": \"caught\", \
\"severity\": \"major\", \"category\": \"api\", \"agentIds\": [\"a1\"]}, {\"id\": 10, \
\"verdict\": \"missed\", \"severity\": \"nit\", \"category\": \"api\"}], \"extra\": []}')"
  let st ← State.new cfg
  let item := (arr (bodyJson (← route st (req .get s!"{evalPath}/items"))) "items").head?.getD .null
  let version := bodyJson (← route st (req .get s!"{evalPath}/versions/1"))
  let run := bodyJson (← route st (req .get s!"{evalPath}/runs/r1"))
  return checkEq (str item ["split"], (arr item "labels").length, num item ["version"])
      (some "dev", 0, some 1) "an old item"
    ++ checkEq (num version ["comments"], num version ["counted"], num version ["testSamples"])
      (some 2, some 2, some 0) "an old version counts every comment"
    ++ checkEq (str run ["split"]) none "an old run is of no split"
    ++ checkEq (ratioOf run ["aggregate", "overall", "recall"],
        ratioOf run ["aggregate", "substantive", "recall"]) (some "0.5", some "1") "its scores"
    ++ checkEq (num run ["aggregate", "excluded", "count"]) (some 0) "with nothing left out"

/-- The agent CLI as the image carries it (0.2.0's requests: `<owner/name> <pr>`, the job in
    `X-Diff-Reviewer-Job`), against a real server on loopback: an eval review's agent reads, reads
    the diff of and submits pull request `0`. -/
def theAgentCliReviewsZero : Test := withTempDb do
  let (_, _, _, st, sid) ← setup
  let svc := st.services
  let reviewId ← hiddenRun st svc sid
  let (port, stop) ← Server.serve { cfg with port := 0 } svc
  try
    let agent : Agent.Config := { url := s!"http://127.0.0.1:{port}", token := agentToken }
    let shown ← Agent.request agent "GET" "acme/widgets" "0" "" (job := some reviewId)
    let diff ← Agent.request agent "GET" "acme/widgets" "0" "/diff" (job := some reviewId)
    let submitted ← Agent.request agent "POST" "acme/widgets" "0" "/review"
      (some (submission jobHead evalReview)) (job := some reviewId)
    let status (r : Except String Http.Response) := match r with
      | .ok r => r.status
      | .error _ => 0
    let prOf (r : Except String Http.Response) : Option Nat := match r with
      | .ok r => (Json.parse r.body).toOption.bind (num · ["prNumber"])
      | .error _ => none
    let some job ← Platform.findJob reviewId | return #["the review job is gone"]
    return checkEq (status shown) 200 "show 0"
      ++ checkEq (prOf shown) (some 0) "it names 0"
      ++ checkEq (status diff) 200 "diff 0"
      ++ checkEq (status submitted) 200 "submit 0"
      ++ checkEq job.statusRaw "draft" "the review is in"
  finally stop

/-- Two runs are compared over one version: runs of two versions are refused unless forced. -/
def compareKeepsToOneVersion : Test := withTempDb do
  let (_, _, _, st, sa) ← setup (two := true)
  let sb ← sampleId st 302
  let first ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sa}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let _ ← route st (req .post s!"{evalPath}/items/{(field first "id").getD ""}"
    "{\"status\": \"rejected\"}")
  let _ ← route st (req .post s!"{evalPath}/items" s!"\{\"sampleId\": \"{sb}\"}")
  let _ ← route st (req .post s!"{evalPath}/versions" "{}")
  let a := (field (← route st (req .post s!"{evalPath}/runs" "{\"version\": 1}")) "id").getD ""
  let b := (field (← route st (req .post s!"{evalPath}/runs" "{\"version\": 2}")) "id").getD ""
  let refused ← route st { req .get s!"{evalPath}/compare" with query := s!"a={a}&b={b}" }
  let forced ← route st
    { req .get s!"{evalPath}/compare" with query := s!"a={a}&b={b}&force=true" }
  return checkStatus refused 409 "runs of two versions"
    ++ checkStatus forced 200 "unless forced"
    ++ checkEq (num (bodyJson forced) ["a", "aggregate", "samples"]) (some 0)
      "over the samples both have: none"

def all : List (String × Test) :=
  [("thePreFilterPrefersSubstance", thePreFilterPrefersSubstance),
   ("anEvalRunNamesItsModel", anEvalRunNamesItsModel),
   ("aRefusedModelFailsTheReview", aRefusedModelFailsTheReview),
   ("judgementsAreChecked", judgementsAreChecked),
   ("recallCountsHalfForPartial", recallCountsHalfForPartial),
   ("flipsAndLeaks", flipsAndLeaks),
   ("curationProposesAndAPersonDecides", curationProposesAndAPersonDecides),
   ("anEvalRunIsReviewedThenJudged", anEvalRunIsReviewedThenJudged),
   ("anEvalReviewBySubagents", anEvalReviewBySubagents),
   ("evalJobsHaveACapOfTheirOwn", evalJobsHaveACapOfTheirOwn),
   ("aJudgeStandsApart", aJudgeStandsApart),
   ("twoJudgesAtOneHeadBothRun", twoJudgesAtOneHeadBothRun),
   ("anItemIsInTheSetOnce", anItemIsInTheSetOnce),
   ("aRunReservesAllOfItself", aRunReservesAllOfItself),
   ("compareKeepsToOneVersion", compareKeepsToOneVersion),
   ("aFanoutUsesItsReservationOnce", aFanoutUsesItsReservationOnce),
   ("anEvalReviewIsToldNoNumber", anEvalReviewIsToldNoNumber),
   ("anEvalSubRunIsToldNoNumber", anEvalSubRunIsToldNoNumber),
   ("anEvalReviewIsEdited", anEvalReviewIsEdited),
   ("labelsAreChecked", labelsAreChecked),
   ("onlyValidCommentsCount", onlyValidCommentsCount),
   ("intervalsAreSteady", intervalsAreSteady),
   ("aRunIsScoredByItsLabels", aRunIsScoredByItsLabels),
   ("aRunMayBeOfAPart", aRunMayBeOfAPart),
   ("unreadableLabelsAreNoLabels", unreadableLabelsAreNoLabels),
   ("theMigrationFrom0022", theMigrationFrom0022),
   ("theAgentCliReviewsZero", theAgentCliReviewsZero)]

end DiffReviewerTest.Eval