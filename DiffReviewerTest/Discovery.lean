import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.Calibration
import DiffReviewerTest.Fanout
import DiffReviewerTest.FakeGit
import DiffReviewerTest.Inbox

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

def has (s t : String) : Bool := (s.splitOn t).length > 1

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
  /-- Pull requests the search does not find, as if they no longer matched the query. -/
  hidden   : IO.Ref (Array Nat)
  /-- A query holding the first finds only the pull requests of the second. -/
  only     : IO.Ref (Array (String × Array Nat))

def FakeSearch.new (pulls : Array GitHub.Pull) : IO FakeSearch := do
  return { gh := ← FakeGitHub.new pulls, sizes := ← IO.mkRef #[], updated := ← IO.mkRef #[]
         , foreign := ← IO.mkRef #[], queries := ← IO.mkRef #[], graphqlReads := ← IO.mkRef 0
         , hidden := ← IO.mkRef #[], only := ← IO.mkRef #[] }

def FakeSearch.client (f : FakeSearch) : GitHub.Client :=
  { f.gh.client with
    searchPulls := fun q page => do
      f.queries.modify (·.push q)
      if page > 1 then return .ok { items := #[] }
      let updated ← f.updated.get
      let hidden ← f.hidden.get
      let only := (← f.only.get).find? fun (s, _) => has q s
      let found (n : Nat) : Bool := !hidden.contains n && only.all (·.2.contains n)
      let own := ((← f.gh.pulls.get).filter (found ·.number)).map fun p =>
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

/-- A rule's query cannot reach past the repository: a scope, an operator or a group is refused,
    checked as it is written; the platform's scope is put in front of the rest; and a hit of
    another repository is no match whatever the search answers. -/
def queriesAreScoped : Test := withTempDb do
  let refused := ["repo:other/x", "label:a repo:other/x", "-repo:acme/widgets", "REPO:other/x",
    "org:other", "user:someone", "owner:other", "label:a OR label:b", "label:a or repo",
    "NOT label:a", "(label:a)", "label:\"unclosed", "a\nb", String.ofList (List.replicate 201 'a'),
    "\"repo:other/x\"", "label:a\u00A0OR\u00A0repo:other/x", "a\u3000b", "a\u200Bb",
    "sort:created-asc", "-SORT:updated", "is:issue", "type:issue", "is:closed", "is:merged",
    "draft:true", "state:closed", "-is:pr"]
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
  let noUrl : GitHub.SearchHit := { number := 1, title := "", body := "", updatedAt := "" }
  return checkEq (refused.filter (Discovery.queryError? · |>.isNone)) [] "queries let through"
    ++ checkEq (accepted.filter (Discovery.queryError? · |>.isSome)) [] "queries refused"
    ++ checkEq (Discovery.scopedQuery "Acme" "Widgets" " label:easy ")
      "repo:acme/widgets is:pr is:open draft:false label:easy" "the scoped query"
    ++ checkEq (Discovery.scopedQuery "acme" "widgets" "") "repo:acme/widgets is:pr is:open \
draft:false" "an unfiltered rule's"
    ++ checkStatus bad 400 "a rule naming another repository"
    ++ check (!Discovery.hitOf "acme" "widgets" noUrl) "a hit that names no repository"
    ++ checkEq (Discovery.maxQueryCharsFor "acme" "widgets") 200
      "the longest query, of a short name"
    ++ checkEq (Discovery.maxQueryCharsFor "acme" (String.ofList (List.replicate 100 'w')))
      (256 - ("repo:acme/ is:pr is:open draft:false".length + 100 + 1))
      "and of a long one: GitHub's 256 in all"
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
    nothing; it tries what the page has not saved yet, and counts as a run would: not a pull
    request closed since the search. -/
def aPreviewMakesNothing : Test := withTempDb do
  let closed := { pull 9 (head 9) with state := "closed" }
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), closed]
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
    ((i.getObjValAs? Nat "number").toOption, (i.getObjValAs? Bool "fits").toOption,
     (i.getObjValAs? Bool "ready").toOption)).toList
  return checkStatus preview 200 "the preview"
    ++ checkEq fits [(some 7, some true, some true), (some 8, some false, some true),
        (some 9, some true, some false)] "what fits, and what is open and ready"
    ++ checkEq (num (bodyJson preview) ["fit"]) (some 1) "open, ready and within the limit"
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

/-- Each pick of picker `jobId`, as the API answers it: its number, outcome and note. -/
def outcomes (st : State) (jobId : String) : IO (List (Option Nat × Option String × String)) := do
  let r ← route st (req .get s!"/api/v1/repos/acme/widgets/pickers/{jobId}")
  return ((bodyJson r).getObjValD "picks").getArr?.toOption.getD #[] |>.toList.map fun p =>
    (num p ["number"], str p ["outcome"], (str p ["note"]).getD "")

/-- Rule `rule`'s picker made and queued now, its candidates read and `picks` submitted
    (`{"number", "reason"}`s): the picker job's id, and the submission's reply. -/
def pickNow (st : State) (svc : Workers.Services) (rule picks : String) :
    IO (String × Reply) := do
  let ran ← route st (req .post s!"{rulesPath}/{rule}/run" "{}")
  let jobId := (str (bodyJson ran) ["pickerJob"]).getD ""
  Workers.queuePending svc
  let path := s!"/api/agent/v1/repos/acme/widgets/proposals/{jobId}"
  let _ ← route st (req .get path (token := proposerAgentToken))
  let r ← route st (req .post path
    s!"\{\"rubric\": \{}, \"rationale\": \"Why.\", \"picks\": [{picks}]}"
    (token := proposerAgentToken))
  return (jobId, r)

/-- A rule retires the review jobs rules made of heads their pull requests moved on from, whether
    the pull request still matches it or not: grown past its size limit (on its run), or no longer
    found by its search and the rule disabled since (on the workers' sweep). A review asked for by
    hand is not a rule's to retire. -/
def rulesRetireWhatTheyMade : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9)]
  let svc ← f.services
  let st ← State.new cfg svc
  register st
  let byHand ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 9, \"headSha\": \"{head 9}\"}")
  let handId := (field byHand "id").getD ""
  let id ← newRule st "{\"name\": \"Quick\", \"maxLines\": 50}"
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let first := (← reviewJobs).filter (·.ruleId == some id)
  let jobOf (n : Nat) : Option Job := first.find? (·.prNumber == n)
  -- #7 grows past the limit; #8 is no longer found; #9 moves on.
  f.gh.pulls.set #[pull 7 (head 17), pull 8 (head 18), pull 9 (head 19)]
  f.sizes.set #[(7, 500, 3)]
  f.updated.set #[(7, "2026-12-02T00:00:00Z"), (8, "2026-12-02T00:00:00Z"),
    (9, "2026-12-02T00:00:00Z")]
  f.hidden.set #[8]
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let status (j : Option Job) : IO String := do
    let some j := j | return "none"
    return ((← Platform.findJob j.id).map (·.statusRaw)).getD "gone"
  let after7 ← status (jobOf 7)
  let before8 ← status (jobOf 8)
  let _ ← route st (req .put s!"{rulesPath}/{id}" "{\"enabled\": false}")
  Workers.runRules svc
  let after8 ← status (jobOf 8)
  let hand ← status ((← Platform.findJob handId))
  let nine := (← reviewJobs).filter (·.prNumber == 9)
  return checkEq ((first.map (·.prNumber)).qsort (· < ·)) #[7, 8] "the rule's jobs (#9 had one)"
    ++ checkEq after7 "stale" "#7's, grown past the limit, on the rule's run"
    ++ checkEq before8 "pending" "#8's, before the sweep"
    ++ checkEq after8 "stale" "#8's, no longer found and its rule disabled, on the sweep"
    ++ checkEq hand "pending" "the review asked for by hand"
    ++ checkEq (nine.filter (·.ruleId == some id) |>.map (·.headSha)) #[some (head 19)]
      "a job of #9's new head, beside it"

/-- A picker's picks become review jobs within the rule's cap and the repository's, with their
    title and description whole from GitHub when queued — the picker saw them cut; a pick closed
    or made a draft since is not reviewed; the picker is `merged` once settled, a rule-made job of
    it is retired when its pull request moves on, and a pick of a rule disabled since is not
    made. -/
def picksKeepToTheCaps : Test := withTempDb do
  let long := String.ofList (List.replicate 1500 'x')
  let f ← FakeSearch.new #[{ pull 7 (head 7) with body := long }, pull 8 (head 8),
    pull 9 (head 9), pull 10 (head 10), pull 11 (head 11), pull 12 (head 12)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch (limits := { maxJobsPerDay := 2 })
  let st ← State.new cfg svc
  register st
  let a ← newRule st "{\"name\": \"A\", \"pickN\": 5, \"maxJobsPerDay\": 1}"
  let (pa, okA) ← pickNow st svc a
    "{\"number\": 7, \"reason\": \"A.\"}, {\"number\": 8, \"reason\": \"B.\"}, \
{\"number\": 9, \"reason\": \"C.\"}, {\"number\": 10, \"reason\": \"D.\"}"
  let shown ← route st (req .get s!"/api/v1/repos/acme/widgets/pickers/{pa}")
  let cand7 := ((bodyJson shown).getObjValD "candidates").getArrVal? 0 |>.toOption.getD .null
  f.gh.pulls.set #[{ pull 7 (head 7) with body := long },
    { pull 8 (head 8) with state := "closed" }, pull 9 (head 9) (draft := true), pull 10 (head 10), pull 11 (head 11), pull 12 (head 12)]
  Workers.settlePicks svc
  let outA ← outcomes st pa
  let some made7 := (← reviewJobs).find? (·.prNumber == 7) | return #["no job of #7"]
  let bodyBefore := made7.prBody
  Workers.queuePending svc
  let queued7 ← Platform.findJob made7.id
  let b ← newRule st "{\"name\": \"B\", \"pickN\": 5, \"maxJobsPerDay\": 5}"
  let (pb, okB) ← pickNow st svc b
    "{\"number\": 10, \"reason\": \"D.\"}, {\"number\": 11, \"reason\": \"E.\"}"
  Workers.settlePicks svc
  let outB ← outcomes st pb
  let c ← newRule st "{\"name\": \"C\", \"pickN\": 1}"
  let (pc, _) ← pickNow st svc c "{\"number\": 12, \"reason\": \"F.\"}"
  let _ ← route st (req .put s!"{rulesPath}/{c}" "{\"enabled\": false}")
  Workers.settlePicks svc
  let outC ← outcomes st pc
  let statusA := (← Platform.findJob pa).map (·.statusRaw)
  -- #7 moves on: its picker-made job is retired by the sweep, though no rule matched it again.
  f.gh.pulls.modify fun ps => ps.map fun p => if p.number == 7 then { p with headSha := head 17 }
    else p
  Workers.runRules svc
  let after7 := (← Platform.findJob made7.id).map (·.statusRaw)
  let kind (o : List (Option Nat × Option String × String)) := o.map fun (n, k, _) => (n, k)
  return checkStatus okA 200 "A's picks" ++ checkStatus okB 200 "B's picks"
    ++ check (((str cand7 ["description"]).getD long).length < 1100) "the picker saw it cut"
    ++ checkEq (kind outA) [(some 7, some "made"), (some 8, some "closed"), (some 9, some "draft"),
        (some 10, some "capped")] "A's picks: one within its cap"
    ++ check (outA.getLast?.any fun (_, _, n) => has n "maxJobsPerDay") "capped by the rule"
    ++ checkEq (kind outB) [(some 10, some "made"), (some 11, some "capped")]
      "B's: within the repository's cap"
    ++ check (outB.getLast?.any fun (_, _, n) => has n "--max-jobs-per-day")
      "capped by the repository"
    ++ checkEq (kind outC) [(some 12, some "ruleOff")] "C's, its rule disabled since"
    ++ checkEq ((← reviewJobs).filter (·.prNumber == 12)).size 0 "no job of C's pick"
    ++ checkEq bodyBefore none "the job's description before it is queued"
    ++ checkEq (queued7.bind (·.prBody)) (some long) "and once queued: whole"
    ++ checkEq statusA (some "merged") "a settled picker"
    ++ checkEq after7 (some "stale") "a picker-made job of a head moved on from"

/-- A picker's submission is bound to its job and repository: under another repository's path, or
    naming a review job, it is not found; once settled, it is not taken again. (Two pickers of one
    repository share the proposals' token and route: which job a submission names is the agent's
    `--job`, as for proposals.) -/
def submissionsAreBound : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/gadgets" "{\"mode\": \"staged\"}")
  let id ← newRule st "{\"name\": \"Pick\", \"pickN\": 1}"
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobId := (str (bodyJson ran) ["pickerJob"]).getD ""
  Workers.queuePending svc
  let body := "{\"rubric\": {}, \"rationale\": \"\", \"picks\": []}"
  let elsewhere ← route st (req .get s!"/api/agent/v1/repos/acme/gadgets/proposals/{jobId}"
    (token := proposerAgentToken))
  let elsewhereSubmit ← route st (req .post
    s!"/api/agent/v1/repos/acme/gadgets/proposals/{jobId}" body (token := proposerAgentToken))
  let hand ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{head 7}\"}")
  let review ← route st (req .post
    s!"/api/agent/v1/repos/acme/widgets/proposals/{(field hand "id").getD ""}" body
    (token := proposerAgentToken))
  let path := s!"/api/agent/v1/repos/acme/widgets/proposals/{jobId}"
  let _ ← route st (req .get path (token := proposerAgentToken))
  let ok ← route st (req .post path body (token := proposerAgentToken))
  Workers.settlePicks svc
  let again ← route st (req .post path body (token := proposerAgentToken))
  return checkStatus elsewhere 404 "read under another repository"
    ++ checkStatus elsewhereSubmit 404 "submitted under another repository"
    ++ checkStatus review 404 "a review job on the proposals' route"
    ++ checkStatus ok 200 "no picks: an answer too"
    ++ checkStatus again 409 "a settled picker"

/-- A rule's picker runs at most once a period from the last one made, however its runs went
    between: a run refused while the picker is at work is not the rule's error, and after that
    picker failed the next waits its period; a picker rule that found nothing to pick from waits
    its period too, rather than searching every few minutes. -/
def thePeriodHolds : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  let orch ← FakeOrchestra.new
  let svc ← f.services orch (limits := { ruleSearchSeconds := 0 })
  let st ← State.new cfg svc
  register st
  let id ← newRule st "{\"name\": \"Pick\", \"pickN\": 1}"
  let first ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let busy ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let ruleAfterBusy ← Discovery.findRule id
  Workers.queuePending svc
  orch.set "e0" "failed"
  Workers.follow svc
  Workers.runRules svc
  let pickers ← Discovery.pickerJobs "acme" "widgets"
  let empty ← newRule st "{\"name\": \"Nothing\", \"pickN\": 1, \"maxLines\": 1}"
  let none_ ← route st (req .post s!"{rulesPath}/{empty}/run" "{}")
  let searches ← f.queries.get
  Workers.runRules svc
  Workers.runRules svc
  let emptyRule ← Discovery.findRule empty
  return checkStatus first 200 "the first picker" ++ checkStatus busy 409 "one at work"
    ++ checkEq (ruleAfterBusy.bind (·.error)) none "not the rule's error"
    ++ checkEq pickers.size 1 "pickers, after the first failed, within the period"
    ++ checkStatus none_ 409 "nothing to pick from"
    ++ check ((emptyRule.bind (·.error)).any Discovery.isNothingToPick) "the rule says so"
    ++ checkEq (← f.queries.get).size searches.size "searches since: none, within the period"

/-- The inbox's `?rule=` shows the pull requests with a review job that rule found. -/
def theInboxByRule : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  let svc ← f.services (limits := { githubLogin := some DiffReviewerTest.Inbox.me })
  let st ← State.new cfg svc
  register st
  for n in [7, 8] do
    let node := DiffReviewerTest.Inbox.prNode n (timeline :=
      [DiffReviewerTest.Inbox.reviewNode n DiffReviewerTest.Inbox.tReview
        DiffReviewerTest.Inbox.me "CHANGES_REQUESTED"])
    if let .ok t := DiffReviewerTest.Inbox.tracked node n then
      Inbox.save { t.withCounts DiffReviewerTest.Inbox.me with involvement := ["reviewed"]
                                                               dirty := false }
  f.hidden.set #[8]
  let id ← newRule st "{\"name\": \"All\"}"
  let _ ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let numbers (r : Reply) : List (Option Nat) :=
    ((bodyJson r).getObjValD "items").getArr?.toOption.getD #[] |>.toList.map (num · ["number"])
  let all ← route st (req .get "/api/v1/inbox")
  let byRule ← route st { req .get "/api/v1/inbox" with query := s!"rule={id}" }
  let byAuto ← route st { req .get "/api/v1/inbox" with query := "rule=autoReview" }
  return checkEq (numbers all).length 2 "the inbox"
    ++ checkEq (numbers byRule) [some 7] "the pull requests the rule found"
    ++ checkEq (numbers byAuto) [] "autoReview found none"

/-- Pull requests 7 and 9 by `alice`, 8 by the operator (`DIFF_REVIEWER_GITHUB_LOGIN`
    `operator`), written in another case. -/
def withOwn : IO FakeSearch :=
  FakeSearch.new #[pull 7 (head 7), { pull 8 (head 8) with author := "OpErator" }, pull 9 (head 9)]

def operatorLimits : Workers.Limits := { githubLogin := some "operator" }

/-- The operator's own pull requests are never reviewed by discovery, whatever it is: autoReview
    and a rule make no job of one, a preview counts it apart with why, and it is no new match; a
    person still asks for one by hand. -/
def ownPullsAreNotDiscovered : Test := withTempDb do
  let f ← withOwn
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st "{\"mode\": \"staged\", \"autoReview\": true}"
  Workers.discover svc
  let auto ← reviewJobs
  let id ← newRule st "{\"name\": \"All\"}"
  let preview ← route st (req .post s!"{rulesPath}/{id}/preview" "{}")
  -- New heads, so that the rule has something to make.
  f.gh.pulls.set #[pull 7 (head 17), { pull 8 (head 18) with author := "OpErator" },
    pull 9 (head 19)]
  f.updated.set #[(7, "2026-12-02T00:00:00Z"), (8, "2026-12-02T00:00:00Z"),
    (9, "2026-12-02T00:00:00Z")]
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let byRule ← reviewJobs
  let byHand ← route st (req .post "/api/v1/jobs"
    "{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 8}")
  let shown := ((bodyJson preview).getObjValD "items").getArr?.toOption.getD #[]
  let leftOut := shown.toList.map fun i => (num i ["number"], str i ["leftOut"])
  let numbers (js : Array Job) : List Nat := (js.map (·.prNumber)).toList.mergeSort
  return checkEq (numbers auto) [7, 9] "autoReview: not the operator's"
    ++ checkEq (num (bodyJson preview) ["mine"]) (some 1) "the preview counts it apart"
    ++ checkEq (num (bodyJson preview) ["fit"], num (bodyJson preview) ["new"]) (some 2, some 0)
      "and not as fitting, nor new"
    ++ checkEq leftOut [(some 7, none), (some 8, some Discovery.operatorsOwnText), (some 9, none)]
      "saying why"
    ++ checkEq (num (bodyJson ran) ["fit"]) (some 2) "the rule's run: not as fitting"
    ++ checkEq (numbers (byRule.filter (·.ruleId == some id))) [7, 9] "nor reviewed"
    ++ checkStatus byHand 201 "by hand"

/-- A picker is not shown the operator's own pull requests. -/
def pickersLeaveOwnOut : Test := withTempDb do
  let f ← withOwn
  let orch ← FakeOrchestra.new
  let svc ← f.services orch (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let id ← newRule st "{\"name\": \"Pick\", \"pickN\": 2, \"criteria\": \"Any.\"}"
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobId := (str (bodyJson ran) ["pickerJob"]).getD ""
  Workers.queuePending svc
  let shown ← route st (req .get s!"/api/agent/v1/repos/acme/widgets/proposals/{jobId}"
    (token := proposerAgentToken))
  let cands := ((bodyJson shown).getObjValD "candidates").getArr?.toOption.getD #[]
  return checkStatus ran 200 "the picker"
    ++ checkEq (cands.toList.map (num · ["number"])) [some 7, some 9] "its candidates"

/-- A picker shown the operator's own pull requests — made by a service with no login — has its
    pick of one settled as `own` by one with it, with no job made. -/
def oldPicksOfOwnAreLeft : Test := withTempDb do
  let f ← withOwn
  let orch ← FakeOrchestra.new
  let blind ← f.services orch
  let st ← State.new cfg blind
  register st
  let id ← newRule st "{\"name\": \"Pick\", \"pickN\": 2, \"criteria\": \"Any.\"}"
  let (jobId, r) ← pickNow st blind id
    "{\"number\": 8, \"reason\": \"A.\"}, {\"number\": 9, \"reason\": \"B.\"}"
  Workers.settlePicks (← f.services orch (limits := operatorLimits))
  let settled ← outcomes st jobId
  let made := (← reviewJobs).map (·.prNumber)
  return checkStatus r 200 "picks of a picker shown them"
    ++ checkEq (settled.map fun (n, o, _) => (n, o)) [(some 8, some "own"), (some 9, some "made")]
      "settled: the operator's left"
    ++ checkEq made #[9] "made: not the operator's"

/-- Rules with a priority fill the repository's ready target together, the higher priority
    first, and make nothing once it is reached, saying why; a rule without one runs as before,
    outside it; the preview and the rules say where the target stands; and the target and the
    priorities are checked as they are written. -/
def aReadyTargetFillsByPriority : Test := withTempDb do
  let f ← FakeSearch.new ((List.range 7).toArray.map fun i => pull (7 + i) (head (7 + i)))
  f.only.set #[("label:ag", #[7, 8]), ("label:ring", #[9, 10, 11, 12]), ("label:free", #[13])]
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let target ← route st (req .put "/api/v1/repos/acme/widgets/ready-target"
    "{\"readyTarget\": 2}")
  let ag ← newRule st "{\"name\": \"AG\", \"query\": \"label:ag\", \"priority\": 1}"
  let ring ← newRule st "{\"name\": \"Ring\", \"query\": \"label:ring\", \"priority\": 2}"
  let free ← newRule st "{\"name\": \"Free\", \"query\": \"label:free\"}"
  Workers.runRules svc
  let first ← reviewJobs
  let ringNote := (← Discovery.findRule ring).bind (·.error)
  let raised ← route st (req .put "/api/v1/repos/acme/widgets/ready-target"
    "{\"readyTarget\": 5}")
  let ran ← route st (req .post s!"{rulesPath}/{ring}/run" "{}")
  let second ← reviewJobs
  let preview ← route st (req .post s!"{rulesPath}/{ring}/preview" "{}")
  let rules ← route st (req .get rulesPath)
  let bad ← [ "{\"priority\": 0}", "{\"priority\": \"high\"}",
      "{\"priority\": 1, \"pickN\": 2, \"criteria\": \"Any.\"}"].mapM fun b =>
    return (← route st (req .put s!"{rulesPath}/{free}" b)).status.toCode.toNat
  let badTarget ← ["{\"readyTarget\": 0}", "{}", "{\"readyTarget\": 501}"].mapM fun b =>
    return (← route st (req .put "/api/v1/repos/acme/widgets/ready-target" b)).status.toCode.toNat
  let cleared ← route st (req .put "/api/v1/repos/acme/widgets/ready-target"
    "{\"readyTarget\": null}")
  let numbers (js : Array Job) (id : String) : List Nat :=
    ((js.filter (·.ruleId == some id)).map (·.prNumber)).toList.mergeSort
  return checkStatus target 200 "setting the target"
    ++ checkEq (numbers first ag) [7, 8] "the higher priority first"
    ++ checkEq (numbers first ring) [] "the lower: nothing, the target reached"
    ++ check (ringNote.any (has · "waiting for higher-priority rules")) "saying why"
    ++ checkEq (numbers first free) [13] "a rule without a priority, outside the target"
    ++ checkStatus raised 200 "raising the target"
    ++ checkEq (num (bodyJson raised) ["pool", "gap"]) (some 2) "room for two more"
    ++ checkEq (numbers second ring) [9, 10] "the lower priority's, the longest open first"
    ++ check ((str (bodyJson ran) ["note"]).any (has · "target reached: 0 ready, 5 under way"))
      "and why it made no more"
    ++ checkEq (num (bodyJson preview) ["new"], num (bodyJson preview) ["wouldMake"])
      (some 2, some 0) "the preview: new matches, none made"
    ++ check ((str (bodyJson preview) ["targetNote"]).any (has · "target reached"))
      "saying why"
    ++ checkEq (num (bodyJson rules) ["readyTarget"], num (bodyJson rules) ["pool", "underWay"])
      (some 5, some 5) "the rules: the target and where it stands"
    ++ checkEq bad [400, 400, 400] "a priority of 0, not a number, or with a picker"
    ++ checkEq badTarget [400, 400, 400] "a target of 0, none, or past the most"
    ++ checkEq (str (bodyJson cleared) ["readyTarget"], (bodyJson cleared).getObjValD "pool")
      (none, .null) "cleared"

/-- Opening a pull request's page makes an empty draft (`POST /api/v1/open`), which keeps
    neither autoReview nor a rule of the ready target from reviewing it: discovery takes the
    draft over, by its id, as a job made now for the daily caps, and the target counts it only
    then. A draft the person wrote to, or picked an action for, keeps its head. -/
def anOpenedPageKeepsNothingFromDiscovery : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9), pull 10 (head 10)]
  f.only.set #[("label:ag", #[9])]
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let openPull (n : Nat) : IO String := do
    return (field (← route st (req .post "/api/v1/open" s!"\{\"ref\": \"acme/widgets#{n}\"}"))
      "id").getD ""
  let seven ← openPull 7
  let eight ← openPull 8
  let nine ← openPull 9
  let ten ← openPull 10
  -- #7's draft was opened long ago; #10's has an action picked, which makes no version.
  if let some j ← Platform.findJob seven then
    Store.run <| HasModel.save { j with createdAt := "2026-11-01T00:00:00Z" }.toRow
  if let some j ← Platform.findJob ten then
    Store.run <| HasModel.save { j with postActionsByPerson := true }.toRow
  if let some j ← Platform.findJob eight then
    let written : Job := { j with
      version := 2
      reviewRaw := some "{\"decision\":\"comment\",\"body\":\"Mine.\",\"comments\":[]}" }
    Store.run <| HasModel.save written.toRow
  let target ← route st (req .put "/api/v1/repos/acme/widgets/ready-target"
    "{\"readyTarget\": 2}")
  let before := num (bodyJson target) ["pool", "ready"]
  let _ ← newRule st "{\"name\": \"AG\", \"query\": \"label:ag\", \"priority\": 1}"
  Workers.runRules svc
  let rules ← route st (req .get rulesPath)
  let _ ← route st (req .put "/api/v1/repos/acme/widgets"
    "{\"mode\": \"staged\", \"autoReview\": true}")
  Workers.discover svc
  let jobs ← reviewJobs
  let of (n : Nat) := jobs.filter (·.prNumber == n)
  return checkEq before (some 0) "an opened page is not ready for the target"
    ++ checkEq ((of 7).map fun j => (j.id, j.ruleId, j.byPerson, j.statusRaw))
        #[(seven, some Discovery.autoReviewId, false, "pending")] "autoReview takes the draft over"
    ++ check ((of 7).all (·.createdAt != "2026-11-01T00:00:00Z"))
        "made now, so the daily caps count it"
    ++ checkEq ((of 8).map fun j => (j.id, j.byPerson)) #[(eight, true)]
        "a draft written to keeps its head"
    ++ checkEq ((of 10).map fun j => (j.id, j.byPerson, j.statusRaw)) #[(ten, true, "draft")]
        "and one with an action picked"
    ++ checkEq ((of 9).map fun j => (j.id, j.byPerson, j.statusRaw)) #[(nine, false, "pending")]
        "and a rule of the target takes one over"
    ++ checkEq (num (bodyJson rules) ["pool", "underWay"]) (some 1) "counted then"

/-- A ready pull request that moves on is reviewed again ahead of new matches, even a higher
    priority rule's: the pool does not decay. -/
def aMovedReadyPullComesFirst : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9), pull 10 (head 10)]
  f.only.set #[("label:ag", #[7]), ("label:ring", #[8, 9])]
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 2}")
  let ag ← newRule st "{\"name\": \"AG\", \"query\": \"label:ag\", \"priority\": 1}"
  let ring ← newRule st "{\"name\": \"Ring\", \"query\": \"label:ring\", \"priority\": 2}"
  Workers.runRules svc
  let first ← reviewJobs
  let track (n : Nat) (sha : String) : IO Unit :=
    Inbox.save { owner := "acme", name := "widgets", number := n, title := s!"Pull {n}"
                 author := "alice", headSha := some sha }
  for j in first do
    let _ ← Platform.updateJob j.id fun j => .ok { j with statusRaw := "draft" }
    track j.prNumber (head j.prNumber)
  let full ← route st (req .post s!"{rulesPath}/{ring}/run" "{}")
  -- #8 moves on, and the higher priority rule finds a new one.
  f.gh.pulls.set #[pull 7 (head 7), pull 8 (head 18), pull 9 (head 9), pull 10 (head 10)]
  f.updated.set #[(8, "2026-12-02T00:00:00Z")]
  f.only.set #[("label:ag", #[7, 10]), ("label:ring", #[8, 9])]
  track 8 (head 18)
  let inbox ← route st (req .get "/api/v1/inbox")
  let _ ← route st (req .post s!"{rulesPath}/{ring}/run" "{}")
  let made := (← reviewJobs).filter fun j => !first.any (·.id == j.id)
  let pools := ((bodyJson inbox).getObjValD "repos").getArr?.toOption.getD #[]
  return checkEq ((first.map (·.prNumber)).toList.mergeSort) [7, 8] "the first two"
    ++ check ((str (bodyJson full) ["note"]).any (has · "target reached: 2 ready, 0 under way"))
      "both ready: the target reached"
    ++ checkEq (pools.toList.map (num · ["pool", "ready"])) [some 1] "the inbox: one still ready"
    ++ checkEq (made.toList.map fun j => (j.prNumber, j.headSha, j.ruleId))
      [(8, some (head 18), some ring)] "#8 again, before #10 of the higher priority"
    ++ checkEq ((← Discovery.findRule ag).bind (·.error)).isSome true "AG says why it waits"

/-- The target's gap holds across runs: a pull request the operator is in is not taken, since it
    would never count as ready; a run makes nothing more while the pool is full; after a failed
    review job none is made for an hour; a pull request whose review was posted is done, and one
    whose review was rejected is left alone, whatever is pushed; and a run while another is under
    way is refused. -/
def theTargetHoldsItsGap : Test := withTempDb do
  -- Jobs of one pull request with `statuses`, oldest first, found by a rule.
  let reReview (statuses : List String) : Workers.TargetStanding :=
    Workers.targetStanding (statuses.toArray.zipIdx.map fun (st, i) =>
      ({ id := s!"j{i}", owner := "acme", name := "widgets", prNumber := 7, statusRaw := st
       , ruleId := some "r", createdAt := s!"2026-12-0{i + 1}T00:00:00Z"
       , updatedAt := "2026-12-01T00:00:00Z" } : Job)) "2026-11-01T00:00:00Z"
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8), pull 9 (head 9), pull 10 (head 10),
    pull 11 (head 11)]
  f.only.set #[("label:ag", #[7, 8, 9]), ("label:ring", #[10, 11])]
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 2}")
  let ag ← newRule st "{\"name\": \"AG\", \"query\": \"label:ag\", \"priority\": 1}"
  let ring ← newRule st "{\"name\": \"Ring\", \"query\": \"label:ring\", \"priority\": 2}"
  -- The operator is assigned #7: another tab's, never ready.
  Inbox.save { owner := "acme", name := "widgets", number := 7, title := "Pull 7", author := "alice"
               headSha := some (head 7), assignees := #["operator"], involvement := ["assigned"] }
  let run : IO Reply := route st (req .post s!"{rulesPath}/{ag}/run" "{}")
  let _ ← run
  let first ← reviewJobs
  let again ← run
  let second ← reviewJobs
  -- #8's review fails: nothing is made for an hour, though the gap is open again.
  let some j8 := first.find? (·.prNumber == 8) | return #["no job of #8"]
  let _ ← Platform.updateJob j8.id fun j => .ok { j with statusRaw := "failed" }
  let afterFail ← run
  let third ← reviewJobs
  -- The operator rejects #8's review, and #9's is posted; then both are pushed to.
  let _ ← Platform.updateJob j8.id fun j => .ok { j with statusRaw := "rejected" }
  let some j9 := first.find? (·.prNumber == 9) | return #["no job of #9"]
  let _ ← Platform.updateJob j9.id fun j => .ok { j with statusRaw := "posted" }
  f.gh.pulls.set #[pull 7 (head 7), pull 8 (head 18), pull 9 (head 19), pull 10 (head 10),
    pull 11 (head 11)]
  f.updated.set #[(8, "2026-12-02T00:00:00Z"), (9, "2026-12-02T00:00:00Z")]
  let _ ← run
  let fourth ← (← reviewJobs).filterM fun j => return !third.any (·.id == j.id)
  Workers.targetRunning.set #["acme/widgets"]
  let busy ← route st (req .post s!"{rulesPath}/{ring}/run" "{}")
  Workers.targetRunning.set #[]
  let numbers (js : Array Job) : List Nat := (js.map (·.prNumber)).toList.mergeSort
  return checkEq (numbers first) [8, 9] "not #7, which the operator is in"
    ++ checkEq second.size first.size "nothing more while the pool is full"
    ++ check ((str (bodyJson again) ["note"]).any (has · "target reached: 0 ready, 2 under way"))
      "saying so"
    ++ checkEq third.size first.size "nothing after a failure"
    ++ check ((str (bodyJson afterFail) ["note"]).any (has · "failed at")) "saying why"
    ++ checkEq ((fourth.toList.map fun j => (j.prNumber, j.ruleId)).mergeSort (·.1 ≤ ·.1))
      [(10, some ring), (11, some ring)] "#9 posted is done, #8 rejected is left alone"
    ++ checkStatus busy 409 "a run while another is under way"
    ++ checkEq (reReview ["draft"], reReview ["stale"], reReview ["running", "rejected"],
        reReview ["draft", "failed"], reReview ["posted", "draft"], reReview [])
      (.reReview, .reReview, .fresh, .fresh, .done, .fresh)
      "re-reviews: decided by the newest, none of a posted review"

/-- A verdict holds for the target whatever is pushed: an approved review, though the push makes
    its job `stale`, leaves the pull request done; a rejected one leaves it alone for
    `targetRejectedDays`, until the operator asks for a review by hand; and the preview leaves
    both out as the run does, saying why. -/
def verdictsHoldForTheTarget : Test := withTempDb do
  let f ← FakeSearch.new #[pull 7 (head 7), pull 8 (head 8)]
  f.only.set #[("label:ag", #[7, 8])]
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 1}")
  let ag ← newRule st "{\"name\": \"AG\", \"query\": \"label:ag\", \"priority\": 1}"
  let run : IO Reply := route st (req .post s!"{rulesPath}/{ag}/run" "{}")
  let push (heads : List (Nat × Nat)) (at_ : String) : IO Unit := do
    f.gh.pulls.modify fun ps => ps.map fun p =>
      match heads.find? (·.1 == p.number) with
      | some (_, h) => pull p.number (head h)
      | none => p
    f.updated.modify fun us => (us.filter fun (n, _) => !heads.any (·.1 == n)) ++
      (heads.map fun (n, _) => (n, at_)).toArray
  let _ ← run
  let some j7 := (← reviewJobs).find? (·.prNumber == 7) | return #["no job of #7"]
  let _ ← Platform.updateJob j7.id fun j => .ok { j with statusRaw := "draft" }
  let _ ← Platform.updateJob j7.id fun j => .ok { j with statusRaw := "approved" }
  -- A push makes #7's approved job stale; #8 is reviewed in its place.
  push [(7, 17)] "2026-12-02T00:00:00Z"
  let _ ← run
  let some j7' ← Platform.findJob j7.id | return #["#7's job is gone"]
  let some j8 := (← reviewJobs).find? (·.prNumber == 8) | return #["no job of #8"]
  let _ ← Platform.updateJob j8.id fun j => .ok { j with statusRaw := "draft" }
  let _ ← Platform.updateJob j8.id fun j => .ok { j with statusRaw := "rejected" }
  -- Pushed to again, both: neither comes back.
  push [(7, 27), (8, 18)] "2026-12-03T00:00:00Z"
  let before ← reviewJobs
  let _ ← run
  let after ← reviewJobs
  let preview ← route st (req .post s!"{rulesPath}/{ag}/preview" "{}")
  let shown := ((bodyJson preview).getObjValD "items").getArr?.toOption.getD #[]
  let leftOut := shown.toList.map fun i => (num i ["number"], (str i ["leftOut"]).isSome)
  -- The operator asks for #8 by hand: the target leaves it while that review is on its way, and
  -- may take it again once it is done, at its next push.
  let hand ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 8, \"headSha\": \"{head 18}\"}")
  push [(8, 28)] "2026-12-04T00:00:00Z"
  let _ ← run
  let whileHand := (← reviewJobs).filter fun j => j.ruleId == some ag && j.prNumber == 8
  let _ ← Platform.updateJob ((field hand "id").getD "") fun j =>
    .ok { j with statusRaw := "draft" }
  push [(8, 38)] "2026-12-05T00:00:00Z"
  let _ ← run
  let last := (← reviewJobs).filter fun j => j.ruleId == some ag && j.headSha == some (head 38)
  return checkEq (j7'.statusRaw, j7'.approvedAt.isSome) ("stale", true)
      "#7's approved job, stale, keeps its approval"
    ++ checkEq (j8.prNumber, j8.headSha) (8, some (head 8)) "#8 in #7's place"
    ++ checkEq after.size before.size "neither the approved nor the rejected comes back"
    ++ checkEq leftOut [(some 7, true), (some 8, true)] "the preview leaves both out"
    ++ checkEq (num (bodyJson preview) ["new"], num (bodyJson preview) ["wouldMake"])
      (some 0, some 0) "and would make none"
    ++ checkEq whileHand.size 1 "none while the review asked for by hand is on its way"
    ++ checkEq last.size 1 "#8 again, once asked for by hand"

/-- A rule with a priority may have no daily limit of its own — a new one has none unless it says
    one — and the target alone stops it, `--max-jobs-per-day` still bounding the repository; one
    without a priority must have one, and gets the default back when its priority is cleared; a
    priority given to a rule keeps the limit it has. -/
def aTargetRuleNeedsNoDailyLimit : Test := withTempDb do
  let f ← FakeSearch.new ((List.range 14).toArray.map fun i => pull (7 + i) (head (7 + i)))
  let svc ← f.services (limits := { operatorLimits with maxJobsPerDay := 13 })
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 12}")
  let made ← route st (req .post rulesPath "{\"name\": \"All\", \"priority\": 1}")
  let id := (field made "id").getD ""
  let previewed ← route st (req .post s!"{rulesPath}/{id}/preview" "{}")
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobs ← reviewJobs
  let refused ← route st (req .post rulesPath "{\"name\": \"B\", \"maxJobsPerDay\": null}")
  let other ← newRule st "{\"name\": \"C\", \"maxJobsPerDay\": 5, \"enabled\": false}"
  let given' ← route st (req .put s!"{rulesPath}/{other}" "{\"priority\": 2}")
  let cleared ← route st (req .put s!"{rulesPath}/{id}" "{\"priority\": null}")
  -- The repository's cap: 13 a day, one left after the target's 12.
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 20}")
  let _ ← route st (req .put s!"{rulesPath}/{other}" "{\"maxJobsPerDay\": null}")
  let capped ← route st (req .post s!"{rulesPath}/{other}/run" "{}")
  return checkStatus made 201 "a rule with a priority"
    ++ check ((bodyJson made).getObjValD "maxJobsPerDay" == .null) "has no daily limit"
    ++ checkEq (num (bodyJson previewed) ["wouldMake"]) (some 12) "the preview: the target's 12"
    ++ checkEq jobs.size 12 "the run: past the default 10, to the target"
    ++ check ((str (bodyJson ran) ["note"]).any (has · "target reached")) "then stops"
    ++ checkStatus refused 400 "none without a priority"
    ++ checkEq (num (bodyJson given') ["maxJobsPerDay"]) (some 5) "a priority keeps the limit"
    ++ checkEq (num (bodyJson cleared) ["maxJobsPerDay"]) (some Discovery.defaultJobsPerDay)
      "no priority: the default back"
    ++ checkEq (((bodyJson capped).getObjValD "made").getArr?.toOption.getD #[]).size 1
      "the repository's cap still holds"
    ++ check ((str (bodyJson capped) ["note"]).any (has · "--max-jobs-per-day"))
      "saying so"

/-- A rule with no daily limit of its own has the default where no ready target stops it: in a
    repository without one, its run and its preview keep to 10, and its note says so. -/
def noLimitIsTheDefaultApartFromATarget : Test := withTempDb do
  let f ← FakeSearch.new ((List.range 14).toArray.map fun i => pull (7 + i) (head (7 + i)))
  let svc ← f.services (limits := operatorLimits)
  let st ← State.new cfg svc
  register st
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": 12}")
  let made ← route st (req .post rulesPath "{\"name\": \"All\", \"priority\": 1}")
  let id := (field made "id").getD ""
  let _ ← route st (req .put "/api/v1/repos/acme/widgets/ready-target" "{\"readyTarget\": null}")
  let previewed ← route st (req .post s!"{rulesPath}/{id}/preview" "{}")
  let ran ← route st (req .post s!"{rulesPath}/{id}/run" "{}")
  let jobs ← reviewJobs
  return check ((bodyJson made).getObjValD "maxJobsPerDay" == .null) "a rule with no limit"
    ++ checkEq (num (bodyJson previewed) ["wouldMake"]) (some Discovery.defaultJobsPerDay)
      "the preview, without a target: the default"
    ++ checkEq jobs.size Discovery.defaultJobsPerDay "the run: the default"
    ++ check ((str (bodyJson ran) ["note"]).any (has · s!"made {Discovery.defaultJobsPerDay}"))
      "saying so"

/-- Migration 0028 takes the verdicts of the jobs approved, posted or rejected before it to be of
    their last write, and gives the rest none. -/
def theMigrationFrom0027 : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 27) 0
    let db ← read
    for (id, status) in [("a", "approved"), ("p", "posted"), ("r", "rejected"), ("d", "draft"),
        ("s", "stale")] do
      SQLite.exec db s!"INSERT INTO review_job (id, owner, name, pr_number, status, version, \
created_at, updated_at) VALUES ('{id}', 'acme', 'widgets', 7, '{status}', 1, \
'2026-12-01T00:00:00Z', '2026-12-0{id.length + 1}T10:00:00Z')"
  let _ ← State.new cfg
  let verdicts ← ["a", "p", "r", "d", "s"].mapM fun id => do
    let j ← Platform.findJob id
    return (j.bind (·.approvedAt), j.bind (·.rejectedAt))
  let at_ := some "2026-12-02T10:00:00Z"
  return checkEq verdicts [(at_, none), (at_, none), (none, at_), (none, none), (none, none)]
    "approved and posted: approved then; rejected: rejected then; the rest: none"

def all : List (String × Test) :=
  [("queriesAreScoped", queriesAreScoped),
   ("aRuleReviewsWhatFits", aRuleReviewsWhatFits),
   ("eachRuleHasItsCap", eachRuleHasItsCap),
   ("autoReviewIsTheUnfilteredRule", autoReviewIsTheUnfilteredRule),
   ("aPreviewMakesNothing", aPreviewMakesNothing),
   ("rulesRunWhenDue", rulesRunWhenDue),
   ("aRuleMayNotFanOut", aRuleMayNotFanOut),
   ("aPickerPicks", aPickerPicks),
   ("pickersKeepToPeriodAndCap", pickersKeepToPeriodAndCap),
   ("rulesRetireWhatTheyMade", rulesRetireWhatTheyMade),
   ("picksKeepToTheCaps", picksKeepToTheCaps),
   ("submissionsAreBound", submissionsAreBound),
   ("thePeriodHolds", thePeriodHolds),
   ("theInboxByRule", theInboxByRule),
   ("ownPullsAreNotDiscovered", ownPullsAreNotDiscovered),
   ("pickersLeaveOwnOut", pickersLeaveOwnOut),
   ("oldPicksOfOwnAreLeft", oldPicksOfOwnAreLeft),
   ("aReadyTargetFillsByPriority", aReadyTargetFillsByPriority),
   ("anOpenedPageKeepsNothingFromDiscovery", anOpenedPageKeepsNothingFromDiscovery),
   ("aMovedReadyPullComesFirst", aMovedReadyPullComesFirst),
   ("theTargetHoldsItsGap", theTargetHoldsItsGap),
   ("verdictsHoldForTheTarget", verdictsHoldForTheTarget),
   ("aTargetRuleNeedsNoDailyLimit", aTargetRuleNeedsNoDailyLimit),
   ("theMigrationFrom0027", theMigrationFrom0027),
   ("noLimitIsTheDefaultApartFromATarget", noLimitIsTheDefaultApartFromATarget)]

end DiffReviewerTest.Discovery