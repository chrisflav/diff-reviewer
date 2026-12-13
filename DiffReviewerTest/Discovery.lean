import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Calibration
import DiffReviewerTest.Fanout
import DiffReviewerTest.FakeGit

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Calibration (items num str)

/-!
# Discovery rules and pickers, against fakes

`FakeSearch` adds GitHub's search and the GraphQL query of the hits' heads and sizes to
`FakeGitHub`: the search answers every open pull request of the fake (drafts marked, and hits of
another repository when asked), whatever the query says, and records each query; GraphQL answers
each pull request's head, base, size and state from the fake.
-/

namespace DiffReviewerTest.Discovery

structure FakeSearch where
  gh       : FakeGitHub
  /-- Each pull request's changed lines and files; one not listed has 10 lines in 1 file. -/
  sizes    : IO.Ref (Array (Nat × Nat × Nat))
  /-- Each pull request's `updated_at`; one not listed is `2026-12-01T00:00:00Z`. -/
  updated  : IO.Ref (Array (Nat × String))
  /-- Hits of another repository, answered beside the fake's own. -/
  foreign  : IO.Ref (Array GitHub.SearchHit)
  queries  : IO.Ref (Array String)
  /-- How many pull requests GraphQL was asked of. -/
  graphqlReads : IO.Ref Nat

def FakeSearch.new (pulls : Array GitHub.Pull) : IO FakeSearch := do
  return { gh := ← FakeGitHub.new pulls, sizes := ← IO.mkRef #[], updated := ← IO.mkRef #[]
         , foreign := ← IO.mkRef #[], queries := ← IO.mkRef #[], graphqlReads := ← IO.mkRef 0 }

def FakeSearch.client (f : FakeSearch) : GitHub.Client :=
  { f.gh.client with
    searchPulls := fun q page => do
      f.queries.modify (·.push q)
      if page > 1 then return .ok { items := #[] }
      let updated ← f.updated.get
      let own := (← f.gh.pulls.get).map fun p =>
        ({ number := p.number, title := p.title, body := p.body, author := p.author
         , updatedAt := ((updated.find? (·.1 == p.number)).map (·.2)).getD "2026-12-01T00:00:00Z"
         , createdAt := "2026-11-01T00:00:00Z", labels := p.labels, draft := p.draft
         , repositoryUrl := "https://api.github.com/repos/acme/widgets" } : GitHub.SearchHit)
      return .ok { items := own ++ (← f.foreign.get) }
    graphql := fun _ vars => do
      let pulls ← f.gh.pulls.get
      let sizes ← f.sizes.get
      let mut repo : List (String × Json) := []
      for i in [0:100] do
        let some n := (vars.getObjValAs? Nat s!"n{i}").toOption | break
        f.graphqlReads.modify (· + 1)
        match pulls.find? (·.number == n) with
        | none => repo := repo ++ [(s!"p{i}", .null)]
        | some p =>
          let (lines, files) := ((sizes.find? (·.1 == n)).map fun (_, l, fs) => (l, fs)).getD
            (10, 1)
          repo := repo ++ [(s!"p{i}", Json.mkObj [("number", n), ("headRefOid", p.headSha),
            ("baseRefOid", p.baseSha), ("additions", lines), ("deletions", (0 : Nat)),
            ("changedFiles", files), ("isDraft", p.draft),
            ("state", p.state.toUpper)])]
      return .ok { data := .mkObj [("repository", .mkObj repo)] } }

def FakeSearch.services (f : FakeSearch) (orch : Option FakeOrchestra := none)
    (limits : Workers.Limits := {}) : IO Workers.Services := do
  Workers.Services.new (some f.client) (orch.map (·.client)) (fun _ => pure ()) limits
    (proposer := orch.map (·.client))

def pull (n : Nat) (head : String := headA) (draft := false) : GitHub.Pull :=
  let p := pull7 head draft
  { p with number := n, title := s!"Pull {n}", body := s!"About {n}.", author := "alice" }

def head (n : Nat) : String :=
  let d := toString n
  (String.ofList (List.replicate (40 - d.length) 'a')) ++ d

def rulesPath : String := "/api/v1/repos/acme/widgets/rules"

def register (st : State) (body : String := "{\"mode\": \"staged\"}") : IO Unit := do
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" body)

/-- A new rule from `body`; answers its id. -/
def newRule (st : State) (body : String) : IO String := do
  return (field (← route st (req .post rulesPath body)) "id").getD ""

def reviewJobs : IO (Array Job) := do
  return (← Platform.listJobs).filter (·.isReview)

def has (s t : String) : Bool := (s.splitOn t).length > 1

/-- A rule's query cannot reach past the repository: a scope, an operator or a group is refused,
    checked as it is written; the platform's scope is put in front of the rest; and a hit of
    another repository is no match whatever the search answers. -/
def queriesAreScoped : Test := withTempDb do
  let refused := ["repo:other/x", "label:a repo:other/x", "-repo:acme/widgets", "REPO:other/x",
    "org:other", "user:someone", "owner:other", "label:a OR label:b", "label:a or repo",
    "NOT label:a", "(label:a)", "label:\"unclosed", "a\nb", String.ofList (List.replicate 201 'a'),
    "\"repo:other/x\""]
  let accepted := ["", "label:easy", "-label:WIP author:alice base:master in:title fix",
    "label:\"good first issue\"", "reporter", "orange"]
  let f ← FakeSearch.new #[pull 7 (head 7)]
  f.foreign.set #[{ number := 99, title := "Elsewhere", body := ""
                  , updatedAt := "2026-12-01T00:00:00Z"
                  , repositoryUrl := "https://api.github.com/repos/other/x" }]
  let svc ← f.services
  let st ← State.new cfg svc
  register st
  let bad ← route st (req .post rulesPath "{\"name\": \"Escape\", \"query\": \"repo:other/x\"}")
  let id ← newRule st "{\"name\": \"Easy\", \"query\": \"label:easy\"}"
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobs ← reviewJobs
  return checkEq (refused.filter (Discovery.queryError? · |>.isNone)) [] "queries let through"
    ++ checkEq (accepted.filter (Discovery.queryError? · |>.isSome)) [] "queries refused"
    ++ checkEq (Discovery.scopedQuery "Acme" "Widgets" " label:easy ")
      "repo:acme/widgets is:pr is:open draft:false label:easy" "the scoped query"
    ++ checkEq (Discovery.scopedQuery "acme" "widgets" "") "repo:acme/widgets is:pr is:open \
draft:false" "an unfiltered rule's"
    ++ checkStatus bad 400 "a rule naming another repository"
    ++ checkStatus ran 200 "running the rule"
    ++ checkEq (← f.queries.get) #["repo:acme/widgets is:pr is:open draft:false label:easy"]
      "what was searched"
    ++ checkEq (jobs.map (·.prNumber)) #[7] "the jobs: none of the other repository's hit"

/-- A rule without a picker makes a review job for each new head it matches within its size
    limit — not of a draft, not twice — recording the rule, and makes an older head's `stale`;
    GitHub is asked of a pull request again only once its `updated_at` moves. -/
def aRuleReviewsWhatFits : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9) (draft := true)]
  f.sizes.set #[(8, 500, 3)]
  let svc ← f.services
  let st ← State.new cfg svc
  register st
  let id ← newRule st "{\"name\": \"Quick\", \"query\": \"\", \"maxLines\": 50, \"maxFiles\": 5}"
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let first ← reviewJobs
  let readsBefore ← f.graphqlReads.get
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let readsCached ← f.graphqlReads.get
  let again ← reviewJobs
  f.gh.pulls.set #[pull 7 headB, pull 8 (head 8)]
  f.updated.set #[(7, "2026-12-02T00:00:00Z")]
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let moved ← reviewJobs
  let some old := first[0]? | return #["no job was made"]
  let some oldNow ← Platform.findJob old.id | return #["the job is gone"]
  let rule ← route st (req .get s!"{rulesPath}/{id}")
  return checkStatus ran 200 "running it"
    ++ checkEq (num (bodyJson ran) ["matched"], num (bodyJson ran) ["fit"]) (some 2, some 1)
      "matched (not the draft), and within the limit"
    ++ checkEq (first.map (·.prNumber)) #[7] "the job made: the small one"
    ++ checkEq (first.map (·.ruleId)) #[some id] "recording the rule"
    ++ checkEq (first.map (·.headSha)) #[some (head 7)] "at its head"
    ++ checkEq again.size 1 "no second job of one head"
    ++ checkEq readsBefore 2 "pull requests read through GraphQL"
    ++ checkEq readsCached readsBefore "none read again unmoved"
    ++ checkEq (moved.filter (·.prNumber == 7) |>.size) 2 "a job of the new head"
    ++ checkEq oldNow.statusRaw "stale" "the old head's"
    ++ checkEq (num (bodyJson rule) ["jobsToday"]) (some 2) "its jobs of the day"
    ++ check ((str (bodyJson rule) ["ranAt"]).isSome) "when it ran"

/-- Each rule has its own cap, and the repository's still bounds them all. -/
def eachRuleHasItsCap : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9), pull 10 (head 10)]
  let svc ← f.services (limits := { maxJobsPerDay := 3 })
  let st ← State.new cfg svc
  register st
  let a ← newRule st "{\"name\": \"A\", \"maxJobsPerDay\": 1}"
  let b ← newRule st "{\"name\": \"B\", \"maxJobsPerDay\": 5}"
  let ranA ← route st (req .post s!"{rulesPath}/{a}/run" "{}")
  let ranA2 ← route st (req .post s!"{rulesPath}/{a}/run" "{}")
  let ranB ← route st (req .post s!"{rulesPath}/{b}/run" "{}")
  let jobs ← reviewJobs
  let badCap ← route st (req .put s!"{rulesPath}/{a}" "{\"maxJobsPerDay\": 0}")
  return checkEq ((jobs.filter (·.ruleId == some a)).size) 1 "rule A's jobs, at its cap"
    ++ check ((str (bodyJson ranA2) ["note"]).any (has · "maxJobsPerDay")) "A says why it waits"
    ++ checkEq ((jobs.filter (·.ruleId == some b)).size) 2 "rule B's, at the repository's cap"
    ++ check ((str (bodyJson ranB) ["note"]).any (has · "--max-jobs-per-day"))
      "B says why it waits"
    ++ checkEq jobs.size 3 "every job, within --max-jobs-per-day"
    ++ checkStatus ranA 200 "A ran"
    ++ checkStatus badCap 400 "a cap of 0"

/-- `autoReview` keeps its meaning: every open pull request, as an unfiltered rule with no picker,
    its jobs recorded as `autoReview`'s; and the jobs list is filtered by the rule that found a job,
    by `autoReview`, and by none (by hand). -/
def autoReviewIsTheUnfilteredRule : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  let svc ← f.services
  let st ← State.new cfg svc
  register st "{\"mode\": \"staged\", \"autoReview\": true}"
  Workers.discover svc
  let id ← newRule st "{\"name\": \"Only 9\"}"
  f.gh.pulls.set #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9)]
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let _ ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 11}")
  let repo ← route st (req .get "/api/v1/repos/acme/widgets")
  let numbers (r : Reply) : List (Option Nat) := (items r).map (num · ["prNumber"])
  let auto ← route st { req .get "/api/v1/jobs" with query := "rule=autoReview" }
  let byRule ← route st { req .get "/api/v1/jobs" with query := s!"rule={id}" }
  let byHand ← route st { req .get "/api/v1/jobs" with query := "rule=none" }
  let rules ← route st (req .get rulesPath)
  return checkEq ((bodyJson repo).getObjValAs? Bool "autoReview" |>.toOption) (some true)
      "the setting, as it was"
    ++ checkEq (numbers auto).length 2 "autoReview's jobs"
    ++ checkEq (numbers byRule) [some 9] "the rule's: what autoReview had not made"
    ++ checkEq (numbers byHand) [some 11] "the job asked for by hand"
    ++ checkEq ((bodyJson rules).getObjValAs? Bool "autoReview" |>.toOption) (some true)
      "the rules say autoReview is on"

/-- A preview says what a rule matches now — sizes, what fits, what has a review — and makes
    nothing; it tries what the page has not saved yet. -/
def aPreviewMakesNothing : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  f.sizes.set #[(8, 500, 3)]
  let svc ← f.services
  let st ← State.new cfg svc
  register st
  let id ← newRule st "{\"name\": \"Quick\", \"maxLines\": 50}"
  let preview ← route st (req .post s!"{rulesPath}/{id}/preview" "{}")
  let wider ← route st (req .post s!"{rulesPath}/{id}/preview" "{\"maxLines\": null}")
  let invalid ← route st (req .post s!"{rulesPath}/{id}/preview" "{\"query\": \"org:x\"}")
  let jobs ← reviewJobs
  let some rule ← Discovery.findRule id | return #["the rule is gone"]
  let shown := (bodyJson preview).getObjValD "items"
  let fits := ((shown.getArr?.toOption.getD #[]).map fun i =>
    ((i.getObjValAs? Nat "number").toOption, (i.getObjValAs? Bool "fits").toOption)).toList
  return checkStatus preview 200 "the preview"
    ++ checkEq fits [(some 7, some true), (some 8, some false)] "what fits"
    ++ checkEq (num (bodyJson preview) ["wouldMake"]) (some 1) "what a run would make"
    ++ checkEq (num (bodyJson wider) ["wouldMake"]) (some 2) "without the limit, unsaved"
    ++ checkStatus invalid 400 "an unsaved query that escapes"
    ++ checkEq jobs.size 0 "jobs made"
    ++ checkEq rule.maxLines (some 50) "the rule, unchanged"
    ++ checkEq rule.ranAt none "the rule, never run"

/-- The workers run a rule when it is due — one without a picker every `ruleSearchSeconds` — and
    never a disabled one. -/
def rulesRunWhenDue : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7)]
  let svc ← f.services (limits := { ruleSearchSeconds := 3600 })
  let st ← State.new cfg svc
  register st
  let _ ← newRule st "{\"name\": \"On\"}"
  let _ ← newRule st "{\"name\": \"Off\", \"enabled\": false}"
  Workers.runRules svc
  Workers.runRules svc
  let jobs ← reviewJobs
  return checkEq (← f.queries.get).size 1 "searches over two passes"
    ++ checkEq jobs.size 1 "jobs"

/-- A rule may say its reviews do not fan out: its jobs are queued as one run whatever the rubric
    says, and another rule's fan out. -/
def aRuleMayNotFanOut : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch
  let svc ← DiffReviewerTest.FakeGit.withGit svc
  let st ← State.new cfg svc
  register st
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets"
    DiffReviewerTest.Fanout.fanoutRubric
  register st "{\"mode\": \"staged\", \"prType\": \"feature\"}"
  let one ← newRule st "{\"name\": \"One run\", \"fanout\": false, \"maxJobsPerDay\": 1}"
  let _ ← route st (req .post s!"{rulesPath}/{one}/run" "{}")
  Workers.queuePending svc
  let queued ← orch.queued.get
  let some job := (← reviewJobs)[0]? | return #["no job was made"]
  return checkEq job.fanoutOff true "the job runs as one"
    ++ checkEq (queued.map (·.externalId)) #[job.id] "queued as one run, not sub-runs"

/-- A pick rule's run makes a picker job, of the repository and narrowed, through the proposals'
    client; its agent reads the candidates on the proposals' route with the proposals' token, and
    submits at most `pickN` of them, each named once; the workers then make a review job of each
    pick, recording the rule, the picker and the reason. -/
def aPickerPicks : Test := withTempDb do
  let wip : GitHub.Label := { name := "easy" }
  let f ← FakeSearch.new #[{ pull 7 (head 7) with labels := #[wip] }, pull 8 (head 8),
    pull 9 (head 9)]
  f.sizes.set #[(9, 900, 30)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch
  let st ← State.new cfg svc
  register st
  let id ← newRule st "{\"name\": \"Pick\", \"pickN\": 1, \"criteria\": \"Prefer easy ones.\", \
\"maxLines\": 100}"
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobId := (str (bodyJson ran) ["pickerJob"]).getD ""
  let again ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  Workers.queuePending svc
  let queued ← orch.queued.get
  let path := s!"/api/agent/v1/repos/acme/widgets/proposals/{jobId}"
  let byReviewer ← route st (req .get path (token := agentToken))
  let shown ← route st (req .get path (token := proposerAgentToken))
  let submit (body : String) := route st (req .post path body (token := proposerAgentToken))
  let picks (ps : String) : String := s!"\{\"rubric\": \{}, \"rationale\": \"Why.\", \
\"picks\": [{ps}]}"
  let notOne ← submit (picks "{\"number\": 9, \"reason\": \"Too big.\"}")
  let tooMany ← submit (picks "{\"number\": 7, \"reason\": \"A.\"}, {\"number\": 8, \"reason\": \
\"B.\"}")
  let twice ← submit (picks "{\"number\": 7, \"reason\": \"A.\"}, {\"number\": 7, \"reason\": \
\"A.\"}")
  let noReason ← submit (picks "{\"number\": 7}")
  let before ← reviewJobs
  let ok ← submit (picks "{\"number\": 7, \"reason\": \"Labelled easy.\"}")
  let resubmit ← submit (picks "{\"number\": 8, \"reason\": \"B.\"}")
  Workers.settlePicks svc
  let made ← reviewJobs
  let picker ← route st (req .get s!"/api/v1/repos/acme/widgets/pickers/{jobId}")
  let listed ← route st { req .get "/api/v1/jobs" with query := "kind=picker" }
  let some pj ← Platform.findJob jobId | return #["the picker job is gone"]
  let moved ← route st (req .post s!"/api/v1/jobs/{jobId}/status" (statusBody "pending"
    pj.version))
  let shownJ := bodyJson shown
  let cands := (shownJ.getObjValD "candidates").getArr?.toOption.getD #[]
  let pick := ((bodyJson picker).getObjValD "picks").getArrVal? 0 |>.toOption.getD .null
  return checkStatus ran 200 "running the pick rule"
    ++ checkStatus again 409 "again while its picker is at work"
    ++ checkEq (queued.map (·.issueNumber)) #[none] "queued of no pull request"
    ++ checkEq (queued.map (·.kleisNarrow)) #[["services: diff-reviewer"]] "narrowed"
    ++ checkEq (queued.map (·.checkout)) #[none] "with no pull request checked out"
    ++ check (queued.any fun q => has q.prompt "agent proposal show") "told how to read them"
    ++ checkStatus byReviewer 401 "a reviewer's token"
    ++ checkStatus shown 200 "the picker's read"
    ++ checkEq (cands.toList.map (num · ["number"])) [some 7, some 8]
      "its candidates: not the one past the size limit"
    ++ checkEq ((cands[0]?.bind (num · ["additions"])), (cands[0]?.bind (str · ["description"])))
      (some 10, some "About 7.") "each with its size and description"
    ++ check (cands[0]?.any fun c => (c.getObjValD "labels").compress == "[\"easy\"]")
      "and its labels"
    ++ checkEq (str shownJ ["criteria"], num shownJ ["n"]) (some "Prefer easy ones.", some 1)
      "the criteria and n"
    ++ check (has ((str shownJ ["instructions"]).getD "") "data") "told the candidates are data"
    ++ checkStatus notOne 400 "a pick that is not a candidate"
    ++ checkStatus tooMany 400 "more picks than n"
    ++ checkStatus twice 400 "a pull request picked twice"
    ++ checkStatus noReason 400 "a pick without a reason"
    ++ checkEq before.size 0 "review jobs before the picks are in"
    ++ checkStatus ok 200 "the picks"
    ++ checkStatus resubmit 409 "submitted once"
    ++ checkEq (made.map (·.prNumber)) #[7] "the review job of the pick"
    ++ checkEq (made.map (·.ruleId)) #[some id] "of the rule"
    ++ checkEq (made.map (·.pickReason)) #[some "Labelled easy."] "with the reason"
    ++ checkEq (made.map (·.pickerJob)) #[some jobId] "and the picker"
    ++ checkEq (str pick ["outcome"], str pick ["jobId"]) (some "made", made[0]?.map (·.id))
      "the pick links its job"
    ++ checkEq ((items listed).map (str · ["id"])) [some jobId] "the picker in the job list"
    ++ checkStatus moved 409 "a person does not move a picker"

/-- A picker that fails makes nothing; its rule's picker runs at most once a period, and every
    repository's at most `--max-picker-jobs-per-day`. -/
def pickersKeepToPeriodAndCap : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch (limits := { maxPickerJobsPerDay := 1, ruleSearchSeconds := 0 })
  let st ← State.new cfg svc
  register st
  let _ ← newRule st "{\"name\": \"Pick\", \"pickN\": 2, \"pickEveryHours\": 24}"
  Workers.runRules svc
  let pickers ← Discovery.pickerJobs "acme" "widgets"
  Workers.queuePending svc
  orch.set "e0" "failed"
  Workers.follow svc
  Workers.settlePicks svc
  let some failed := pickers[0]? | return #["no picker was made"]
  let some failedNow ← Platform.findJob failed.id | return #["the picker is gone"]
  Workers.runRules svc
  let afterPeriod ← Discovery.pickerJobs "acme" "widgets"
  let other ← newRule st "{\"name\": \"Other\", \"pickN\": 1}"
  let capped ← route st (req .post s!"{rulesPath}/{other}/run" "{}")
  let searches ← f.queries.get
  return checkEq pickers.size 1 "picker jobs after the first pass"
    ++ checkEq failedNow.statusRaw "failed" "the picker, once its run ended without picks"
    ++ checkEq (← reviewJobs).size 0 "review jobs of a failed picker"
    ++ checkEq afterPeriod.size 1 "picker jobs within the period"
    ++ checkStatus capped 429 "a second picker past --max-picker-jobs-per-day"
    ++ checkEq searches.size 1 "searches: none for a picker refused by its cap"

def all : List (String × Test) :=
  [("queriesAreScoped", queriesAreScoped),
   ("aRuleReviewsWhatFits", aRuleReviewsWhatFits),
   ("eachRuleHasItsCap", eachRuleHasItsCap),
   ("autoReviewIsTheUnfilteredRule", autoReviewIsTheUnfilteredRule),
   ("aPreviewMakesNothing", aPreviewMakesNothing),
   ("rulesRunWhenDue", rulesRunWhenDue),
   ("aRuleMayNotFanOut", aRuleMayNotFanOut),
   ("aPickerPicks", aPickerPicks),
   ("pickersKeepToPeriodAndCap", pickersKeepToPeriodAndCap)]

end DiffReviewerTest.Discovery