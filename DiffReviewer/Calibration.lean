import Lean.Data.Json
import DiffReviewer.Platform
import DiffReviewer.GitHub
import DiffReviewer.Score
import DiffReviewer.Rubrics

open Lean (Json)

/-!
# Calibration

How good are the agent's reviews? Calibration answers it against the reviews the people a
repository trusts (`Repo.trustedReviewers`) wrote on its past pull requests:

  * **Import** (`requestImport`, then `importStep` on every pass of the workers). Closed pull
    requests are listed, and of each, the reviews by trusted reviewers and their inline comments
    are read. By default (`byReviewer`) they are those the trusted reviewers reviewed, found by a
    search of each reviewer's (`listByReviewer`), taken by turns so that one prolific reviewer does
    not crowd out the others; or (`recent`) the most recently updated closed pull requests,
    reviewed by anyone. What one reviewer said of one commit — every review they submitted of it,
    merged — is a **sample**: the commit, the base the pull request had there (the merge base of
    its base and that commit, which is what GitHub's diff of the pull request showed), the
    reviewer, the strongest state of the reviews (`CHANGES_REQUESTED`, then `APPROVED`, then
    `COMMENTED`), their bodies, and their comments on the diff at that commit, each with its side.
  * **What is dropped.** A comment not anchored to a line of the review's own commit and a reply in
    a thread are dropped — the agent writes none of those — and counted; so were comments on the
    old side (`droppedLeft`) by the imports of builds whose agent wrote none there;
    a sample that lost comments so is `partial`, and scored for its decision only. A comment GitHub
    calls outdated *now* is kept: it is placed by its `original_line` on the commit it was written
    against, which is the sample's, and dropping it would drop exactly the comments the author
    acted on. A review that says nothing is dropped if it is a comment; an approval or a request
    for changes that says nothing is kept, as a `decision` sample.
  * **Idempotent.** Every review looked at is recorded with what became of it
    (`Store.ReviewSeenRow`) and never looked at again: importing again adds only reviews not seen
    — to the sample of their group when there is one — counts nothing twice, and adds nothing to
    a group whose sample a person deleted. A `byReviewer` import passes over, for a reviewer, the
    pull requests an import that trusted that reviewer read and that were not updated since
    (`skipped`), and searches on past them: importing again reaches further back, and a reviewer
    trusted later has their reviews of the pull requests read before imported all the same. An
    import reads by the trusted reviewers it was asked with (`Import.trusted`), and is what records
    who they were. A pull request skipped as `unreadable` counts as read, as one read whole does.
  * **Bounded.** An import reads a bounded number of pull requests a pass. It pauses, to go on
    later, when GitHub says its rate limit is reached, and when the requests left fall under a
    reserve kept for discovery and posting, until the limit resets; and a search, which has a
    limit of its own (30 requests a minute), when that one is used up. A pull request that fails
    three times is skipped as `unreadable`. A person may cancel an import.
  * **Runs** (`createRun`). A run asks for one `calibration` job per sample, at the sample's commit
    and with its base for the diff. The jobs go through the queue and the agent as any review does,
    with the same prompt and rubric — and a token narrowed to the platform and, of GitHub, to
    git and downloads of Lean's releases and the dependencies its lake manifest names, never its
    own repository (`Workers.narrowingFor`) — but the review is never posted
    (`Job.notPostable`), discovery never makes them `stale`, and they count toward a daily cap of
    their own per repository (`maxCalibrationJobsPerDay`): a charge when a run makes one and
    another when a person runs it again (`retryJob`), each checked in one transaction with the
    write it allows. What the agent is given names no sample and says nothing of the person's
    review.
  * **Held out, by pull request** (`splitOf`, `assignSplits`, `poolSamples`). Every sample is
    `eval` or `pool`, by a stable hash of its pull request against the repository's `evalShare`
    (50 by default), fixed once assigned and stored; a sample of a pull request that has a split
    already takes it. By pull request, not by review: two reviewers of one pull request, or two
    rounds of it, say much the same, and one must not teach what the other tests. Changing the
    share changes only the pull requests split later. Runs measure on `eval` samples; a run may be
    asked of the `pool`, to give rubric proposals evidence, and its scores are never in an
    aggregate. What the agent learns from — the examples of style, a rubric proposal's misses and
    pool aggregates — is of `pool` samples whose pull request has no `eval` sample (which samples
    stored before the split was by pull request may have).
  * **Derived** (`derivedOf`). A score is `derived`, and left out of aggregates unless asked like
    a stale one, when its sample's pull request is one the rubric its job was reviewed by was
    derived from — the commit of the rubrics repository it was pinned to (`Rubrics.provenanceOf`),
    or for a job of before, its rubric version and style notes version (`Platform.Provenance`):
    what a rubric learned from is no test of it.
  * **Not the platform's own.** An import skips the reviews the platform posted — by GitHub's id
    of a job's `postedReview`, or by the marker in their body — and counts them as `ownPosts`: the
    agent is not to be scored against, nor learn from, itself.
  * **Scores** (`scoreJob`, and `scorePending` on every pass). When a calibration job's review is a
    draft, the agent's first draft is scored against its sample (`DiffReviewer.Score`) and kept per
    job and matcher version; a draft that cannot be scored is marked so, once. A score whose sample
    a later review has since joined is marked `stale`, and kept as it was. Runs and the repository
    are aggregates of the scores of samples not deleted, stale ones left out unless asked
    (`runJson`, `summaryJson`).
-/

namespace DiffReviewer.Calibration

open Db.Query.DSL
open Score (HumanComment)

private def optStr : Option String → Json
  | some s => .str s
  | none   => .null

private def nowEpoch : IO Int :=
  return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-! ## Samples -/

/-- What one trusted reviewer said of one commit of a pull request. -/
structure Sample where
  id          : String
  owner       : String
  name        : String
  prNumber    : Nat
  /-- GitHub's ids of the reviews merged into it. -/
  reviewIds   : List Nat
  reviewer    : String
  /-- The strongest of its reviews' `state`s, as GitHub gave it. -/
  state       : String
  body        : String
  commitId    : String
  baseSha     : String
  title       : String
  prBody      : String
  /-- The comments kept, as stored: a JSON array of `HumanComment.toJson`. -/
  commentsRaw : String
  droppedLeft : Nat
  droppedOutdated : Nat
  droppedReplies  : Nat
  /-- `full`, `partial` or `decision`; see `Score`. -/
  scope       : String
  submittedAt : Option String
  importedAt  : String
  updatedAt   : String
  deletedAt   : Option String
  /-- `eval` or `pool`; `none` until assigned (`assignSplits`). -/
  split       : Option String := none

def Sample.comments (s : Sample) : List HumanComment :=
  match Json.parse s.commentsRaw >>= (·.getArr?) with
  | .ok xs => xs.toList.filterMap (HumanComment.ofJson · |>.toOption)
  | .error _ => []

def Sample.toJson (s : Sample) : Json :=
  .mkObj [("id", s.id), ("owner", s.owner), ("name", s.name), ("prNumber", s.prNumber),
          ("reviewIds", .arr (s.reviewIds.map fun (n : Nat) => (n : Json)).toArray),
          ("reviewer", s.reviewer), ("state", s.state),
          ("body", s.body), ("commitId", s.commitId), ("baseSha", s.baseSha),
          ("title", s.title), ("scope", s.scope),
          ("comments", .arr (s.comments.map HumanComment.toJson).toArray),
          ("dropped", .mkObj [("left", s.droppedLeft), ("outdated", s.droppedOutdated),
                              ("replies", s.droppedReplies)]),
          ("submittedAt", optStr s.submittedAt), ("importedAt", s.importedAt),
          ("updatedAt", s.updatedAt), ("deleted", s.deletedAt.isSome),
          ("deletedAt", optStr s.deletedAt), ("split", optStr s.split)]

private def natsOfRaw (raw : String) : List Nat :=
  match Json.parse raw >>= (·.getArr?) with
  | .ok xs => xs.toList.filterMap (·.getNat?.toOption)
  | .error _ => []

private def Sample.ofRow (r : Store.SampleRow) : Sample :=
  { id := r.id, owner := r.owner, name := r.name, prNumber := r.pr_number.toNat
  , reviewIds := natsOfRaw r.review_ids, reviewer := r.reviewer, state := r.state, body := r.body
  , commitId := r.commit_id, baseSha := r.base_sha, title := r.title, prBody := r.pr_body
  , commentsRaw := r.comments, droppedLeft := r.dropped_left.toNat
  , droppedOutdated := r.dropped_outdated.toNat, droppedReplies := r.dropped_replies.toNat
  , scope := r.scope, submittedAt := r.submitted_at, importedAt := r.imported_at
  , updatedAt := r.updated_at, deletedAt := r.deleted_at, split := r.split }

private def Sample.toRow (s : Sample) : Store.SampleRow :=
  { id := s.id, owner := s.owner, name := s.name, pr_number := s.prNumber
  , review_ids := (Json.arr (s.reviewIds.map fun (n : Nat) => (n : Json)).toArray).compress
  , reviewer := s.reviewer, state := s.state, body := s.body
  , commit_id := s.commitId, base_sha := s.baseSha, title := s.title, pr_body := s.prBody
  , comments := s.commentsRaw, dropped_left := s.droppedLeft
  , dropped_outdated := s.droppedOutdated, dropped_replies := s.droppedReplies
  , scope := s.scope, submitted_at := s.submittedAt, imported_at := s.importedAt
  , updated_at := s.updatedAt, deleted_at := s.deletedAt, split := s.split }

private def fetchSamples (owner name : String) : Sqlite.M (Array Sample) := do
  let rows ← HasModel.fetch <| query% do
    let s ← from Store.SampleRow
    guard s.owner = owner
    guard s.name = name
    select s
  return rows.map Sample.ofRow

/-- The samples of `owner/name` not deleted — or, with `deleted`, all of them, the deleted ones
    marked by their `deletedAt` — the most recently reviewed first. -/
def listSamples (owner name : String) (deleted := false) : IO (Array Sample) := do
  let all ← Store.run (fetchSamples owner name)
  -- The id breaks ties between reviews submitted in the same second, so the order is total.
  let key (s : Sample) : String := s.submittedAt.getD s.importedAt
  return (all.filter (deleted || ·.deletedAt.isNone)).qsort fun a b =>
    key a > key b || (key a == key b && a.id > b.id)

/-- FNV-1a, 64 bits, of the UTF-8 of `s`: a hash that is the same on every build and machine. -/
def stableHash (s : String) : UInt64 :=
  s.toUTF8.foldl (fun h b => (h ^^^ b.toUInt64) * 1099511628211) 14695981039346656037

/-- The split of the samples of pull request `pr` of `owner/name`, with `evalShare` percent held
    out: `eval` when the hash of `owner/name#pr` falls under the share. -/
def splitOf (owner name : String) (pr : Nat) (evalShare : Nat) : String :=
  let bucket := (stableHash (prKey owner name pr)).toNat % 100
  if bucket < evalShare then "eval" else "pool"

/-- The split a new sample of pull request `pr` takes, among `samples`: the one a sample of the
    pull request has already — the first stored, should an old database hold two — or `splitOf`'s
    with the share now. -/
def splitFor (samples : Array Sample) (owner name : String) (pr : Nat) (evalShare : Nat) :
    String :=
  match (samples.filter (·.prNumber == pr)).toList.filterMap (·.split) with
  | s :: _ => s
  | [] => splitOf owner name pr evalShare

/-- Give every sample of `repo` without a split one (`splitFor`), and store it: a split, once
    made, never changes. Nothing is written, and no write lock taken, when every sample has one;
    otherwise in one transaction that reads the repository's share again. -/
def assignSplits (repo : Repo) : IO Unit := do
  let all ← Store.run (fetchSamples repo.owner repo.name)
  unless all.any (·.split.isNone) do return
  let now ← nowIso
  Store.transact do
    let some repo ← Platform.fetchRepo repo.owner repo.name | return
    let mut all ← fetchSamples repo.owner repo.name
    for i in [0:all.size] do
      let some s := all[i]? | continue
      if s.split.isSome then continue
      let s : Sample := { s with split := some (splitFor all s.owner s.name s.prNumber
                                                  repo.evalShare), updatedAt := now }
      HasModel.save s.toRow
      all := all.set! i s

/-- The pull requests of `owner/name` that have an `eval` sample, deleted or not. -/
def evalPulls (owner name : String) : IO (List Nat) := do
  let all ← Store.run (fetchSamples owner name)
  return ((all.filter (·.split == some "eval")).toList.map (·.prNumber)).eraseDups

/-- The samples of `repo` an agent may learn from: of the `pool`, not deleted, and of a pull
    request no `eval` sample is of. The most recently reviewed first. -/
def poolSamples (repo : Repo) : IO (Array Sample) := do
  assignSplits repo
  let held ← evalPulls repo.owner repo.name
  return (← listSamples repo.owner repo.name).filter fun s =>
    s.split == some "pool" && !held.contains s.prNumber

/-- The ids of `owner/name`'s deleted samples. -/
def deletedSamples (owner name : String) : IO (List String) := do
  return ((← Store.run (fetchSamples owner name)).filter (·.deletedAt.isSome)).toList.map (·.id)

/-- Sample `id`, deleted or not. -/
def findSample (id : String) : IO (Option Sample) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let s ← from Store.SampleRow
    guard s.id = id
    select s
  return rows[0]?.map Sample.ofRow

/-- Delete sample `id` of `owner/name`: it is no longer listed, picked for a run or counted in an
    aggregate, and importing again neither brings it back nor adds to it. Its scores are kept, and
    shown, marked, with the runs that used it. Answers whether there was such a sample. -/
def deleteSample (owner name id : String) : IO Bool := do
  let now ← nowIso
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let s ← from Store.SampleRow
      guard s.id = id
      select s
    let some r := rows[0]? | return false
    unless r.owner == owner && r.name == name && r.deleted_at.isNone do return false
    HasModel.save { r with deleted_at := some now }
    return true

/-- How strong a review's state is, for a sample of several: a request for changes over an
    approval over a comment. -/
def stateRank : String → Nat
  | "CHANGES_REQUESTED" => 3
  | "APPROVED"          => 2
  | "COMMENTED"         => 1
  | _                   => 0

/-! ## Imports -/

/-- What an import keeps of a pull request it is to read. -/
structure PullRef where
  number  : Nat
  title   : String
  body    : String
  /-- Empty for one a search found, which says no base: reading it asks for the pull request. -/
  baseSha : String
  /-- When GitHub last updated it, as a search found it; empty otherwise. -/
  updatedAt : String := ""
  deriving Repr, BEq, Inhabited

def PullRef.toJson (p : PullRef) : Json :=
  .mkObj ([("number", (p.number : Json)), ("title", p.title), ("body", p.body),
           ("baseSha", p.baseSha)] ++
    if p.updatedAt.isEmpty then [] else [("updatedAt", (p.updatedAt : Json))])

def PullRef.ofJson (j : Json) : Except String PullRef := do
  return { number := ← j.getObjValAs? Nat "number", title := ← j.getObjValAs? String "title"
         , body := ← j.getObjValAs? String "body", baseSha := ← j.getObjValAs? String "baseSha"
         , updatedAt := (j.getObjValAs? String "updatedAt").toOption.getD "" }

/-- How an import finds the closed pull requests it reads. -/
inductive ImportMode where
  /-- Those each trusted reviewer reviewed, by a search of theirs, taken by turns. -/
  | byReviewer
  /-- The most recently updated, reviewed by anyone. -/
  | recent
  deriving Repr, BEq, Inhabited

def ImportMode.toString : ImportMode → String
  | .byReviewer => "byReviewer"
  | .recent => "recent"

def ImportMode.ofString? : String → Option ImportMode
  | "byReviewer" => some .byReviewer
  | "recent" => some .recent
  | _ => none

/-- The mode an import is of unless it says: `byReviewer` for a repository with trusted
    reviewers, whose own reviews it is after. -/
def ImportMode.default (repo : Repo) : ImportMode :=
  if repo.trustedReviewers.isEmpty then .recent else .byReviewer

/-- One trusted reviewer's search, as far as a `byReviewer` import has got with it. Each request
    is the first page of the closed pull requests the reviewer reviewed, updated at `before` or
    earlier, and the next one's `before` is the last of them: no query is paged far, and GitHub's
    cap of 1000 results a query (`GitHub.searchResultCap`) is never reached. Only when a whole
    page shares one time (to the second) is the next page of the same query asked for. -/
structure Walk where
  login   : String
  before  : Option String := none
  page    : Nat := 1
  /-- Every pull request the reviewer reviewed has been found. -/
  done    : Bool := false
  /-- What was found, most recently updated first, less what an earlier import read and was not
      updated since. -/
  hits    : Array PullRef := #[]
  /-- What was found and passed over so. -/
  skipped : Array Nat := #[]
  /-- Why GitHub refused to search for the reviewer (`422`: a login it does not know, or one
      renamed): their search ended with nothing more, and the others go on. -/
  refused : Option String := none
  /-- How many short pages running GitHub said were incomplete: the same request is made again,
      up to `maxIncompleteRetries`. -/
  incompletes : Nat := 0
  /-- The search was ended by a short page GitHub kept saying was incomplete: what it found may
      not be all. -/
  cutShort : Bool := false
  deriving Repr, BEq, Inhabited

def Walk.toJson (w : Walk) : Json :=
  .mkObj [("login", w.login), ("before", (w.before.map Json.str).getD .null), ("page", w.page),
          ("done", w.done), ("hits", .arr (w.hits.map PullRef.toJson)),
          ("skipped", .arr (w.skipped.map fun (n : Nat) => (n : Json))),
          ("refused", (w.refused.map Json.str).getD .null), ("incompletes", w.incompletes),
          ("cutShort", w.cutShort)]

def Walk.ofJson (j : Json) : Except String Walk := do
  return { login := ← j.getObjValAs? String "login"
         , before := (j.getObjValAs? String "before").toOption
         , page := ← j.getObjValAs? Nat "page", done := ← j.getObjValAs? Bool "done"
         , hits := ← (← (← j.getObjVal? "hits").getArr?).mapM PullRef.ofJson
         , skipped := ← (← (← j.getObjVal? "skipped").getArr?).mapM (·.getNat?)
         , refused := (j.getObjValAs? String "refused").toOption
         , incompletes := (j.getObjValAs? Nat "incompletes").toOption.getD 0
         , cutShort := (j.getObjValAs? Bool "cutShort").toOption.getD false }

/-- The results GitHub's search gives a page. -/
def searchPageSize : Nat := 100

/-- The most pages of one query a walk asks for: GitHub gives no more (`GitHub.searchResultCap`). -/
def maxSearchPages : Nat := GitHub.searchResultCap / searchPageSize

/-- How many short pages running GitHub may say are incomplete before the last of them is taken
    for the end of the search: else a search that keeps timing out would keep its import running,
    and every later import of the repository waiting. -/
def maxIncompleteRetries : Nat := 3

/-- `w` on, with `found`, what its next request found. A pull request an earlier import that
    trusted the reviewer read (`readAt`: when the last such import was asked for) and that was not
    updated since is passed over; one found already is not kept twice. A short page ends the
    search, unless GitHub says it is incomplete: then the same request is made again, until the
    `maxIncompleteRetries`th such page running, which ends it (`cutShort`). -/
def Walk.advance (w : Walk) (found : GitHub.SearchPage)
    (readAt : Nat → Option String) : Walk := Id.run do
  let mut w := w
  let page := found.items
  for h in page do
    if w.hits.any (·.number == h.number) || w.skipped.contains h.number then continue
    -- Updated before the import that read it was asked for: nothing new since. The same second
    -- is not before, and is read again.
    if (readAt h.number).any (h.updatedAt < ·) then
      w := { w with skipped := w.skipped.push h.number }
    else
      w := { w with hits := w.hits.push { number := h.number, title := h.title, body := h.body
                                         , baseSha := "", updatedAt := h.updatedAt } }
  if page.size < searchPageSize then
    if !found.incomplete then return { w with done := true, incompletes := 0 }
    if w.incompletes + 1 ≥ maxIncompleteRetries then
      return { w with done := true, cutShort := true, incompletes := w.incompletes + 1 }
    return { w with incompletes := w.incompletes + 1 }
  w := { w with incompletes := 0 }
  let last := (page.back?.map (·.updatedAt)).getD ""
  if w.before == some last then
    if w.page ≥ maxSearchPages then return { w with done := true }
    return { w with page := w.page + 1 }
  return { w with before := some last, page := 1 }

/-- The pull requests of `walks`, by turns — the first of each reviewer's not taken yet, then the
    second, … — at most `limit`, each once. When a reviewer's turn comes and what their search found
    is used up but it has not ended, it must go on before the turns can: that reviewer, with what
    is taken so far. -/
def roundRobin (walks : Array Walk) (limit : Nat) : Array PullRef × Option String := Id.run do
  let mut taken : Array PullRef := #[]
  let mut next : Array Nat := walks.map fun _ => 0
  -- Each round takes one from some reviewer, or ends: at most as many rounds as there are hits.
  for _ in [0:(walks.map (·.hits.size)).sum + 1] do
    let mut progressed := false
    for k in [0:walks.size] do
      if taken.size ≥ limit then return (taken, none)
      let w := walks[k]!
      let mut n := next[k]!
      while h : n < w.hits.size do
        if taken.any (·.number == w.hits[n].number) then n := n + 1 else break
      next := next.set! k n
      if h : n < w.hits.size then
        taken := taken.push w.hits[n]
        next := next.set! k (n + 1)
        progressed := true
      else if !w.done then
        return (taken, some w.login)
    if !progressed then break
  return (taken, none)

/-- The default and the most closed pull requests an import reads. -/
def defaultImportLimit : Nat := 50

def maxImportLimit : Nat := 200

/-- How many times reading one pull request may fail before it is skipped as `unreadable`. -/
def maxPullFailures : Nat := 3

/-- What an import counts, in this order. Every review is counted once, by the import that first
    looks at it. -/
def statKeys : List String :=
  ["pulls", "skipped", "unsearchable", "reviews", "imported", "merged", "known", "deleted",
   "empty", "unreachable", "unreadable", "ownPosts",
   "droppedLeft", "droppedOutdated", "droppedReplies"]

/-- A request to import, and how far it has got. -/
structure Import where
  id         : String
  owner      : String
  name       : String
  limit      : Nat
  /-- `queued`, `running`, `done`, `failed` or `cancelled`. -/
  status     : String
  pulls      : Option (Array PullRef)
  nextIndex  : Nat
  /-- How many times reading pull request `nextIndex` has failed. -/
  failures   : Nat
  stats      : List (String × Nat)
  error      : Option String
  requestedAt : String
  updatedAt  : String
  /-- When GitHub's rate limit resets, while the import waits for it: refused for the limit, or
      paused under the reserve. -/
  resetAt    : Option String := none
  mode       : ImportMode := .recent
  /-- The trusted reviewers it was asked with, in whose reviews it reads; `none` for one asked
      before they were recorded, which then reads by the repository's. -/
  trusted    : Option (List String) := none
  /-- While a `byReviewer` import lists its pull requests: each trusted reviewer's search. -/
  walks      : Option (Array Walk) := none

def Import.stat (i : Import) (k : String) : Nat := ((i.stats.lookup k).getD 0)

def Import.toJson (i : Import) : Json :=
  .mkObj [("id", i.id), ("owner", i.owner), ("name", i.name), ("limit", i.limit),
          ("mode", i.mode.toString),
          ("trustedReviewers", (i.trusted.map fun ts => Json.arr (ts.toArray.map Json.str)).getD
            .null),
          ("status", i.status),
          ("pullsListed", (i.pulls.map fun ps => (ps.size : Json)).getD .null),
          ("pullsRead", i.nextIndex), ("failures", i.failures),
          ("stats", .mkObj (statKeys.map fun k => (k, (i.stat k : Json)))),
          ("error", optStr i.error), ("resetAt", optStr i.resetAt),
          ("requestedAt", i.requestedAt), ("updatedAt", i.updatedAt)]

private def Import.ofRow (r : Store.ImportRow) : Import :=
  let pulls := r.pulls.bind fun raw =>
    (Json.parse raw >>= (·.getArr?) >>= (·.mapM PullRef.ofJson)).toOption
  let stats := match Json.parse r.stats >>= (·.getObj?) with
    | .ok kvs => kvs.toList.filterMap fun (k, v) => (v.getNat?.toOption.map (k, ·))
    | .error _ => []
  { id := r.id, owner := r.owner, name := r.name, limit := r.pull_limit.toNat
  , status := r.status, pulls, nextIndex := r.next_index.toNat, failures := r.failures.toNat
  , stats, error := r.error, requestedAt := r.requested_at, updatedAt := r.updated_at
  , resetAt := r.reset_at, mode := (r.mode.bind ImportMode.ofString?).getD .recent
  , trusted := r.trusted.bind fun raw =>
      (Json.parse raw >>= (·.getArr?) >>= (·.toList.mapM (·.getStr?))).toOption
  , walks := r.walks.bind fun raw =>
      (Json.parse raw >>= (·.getArr?) >>= (·.mapM Walk.ofJson)).toOption }

private def Import.toRow (i : Import) : Store.ImportRow :=
  { id := i.id, owner := i.owner, name := i.name, pull_limit := i.limit, status := i.status
  , pulls := i.pulls.map fun ps => (Json.arr (ps.map PullRef.toJson)).compress
  , next_index := i.nextIndex, failures := i.failures
  , stats := (Json.mkObj (i.stats.map fun (k, v) => (k, (v : Json)))).compress
  , error := i.error, requested_at := i.requestedAt, updated_at := i.updatedAt
  , reset_at := i.resetAt, mode := some i.mode.toString
  , trusted := i.trusted.map fun ts => (Json.arr (ts.toArray.map Json.str)).compress
  , walks := i.walks.map fun ws => (Json.arr (ws.map Walk.toJson)).compress }

private def fetchImports : Sqlite.M (Array Import) := do
  let rows ← HasModel.fetch <| query% do
    let i ← from Store.ImportRow
    select i
    order_by i.requested_at
    order_by i.id
  return rows.map Import.ofRow

/-- The imports of `owner/name`, newest first (ties broken by id). -/
def importsOf (owner name : String) : IO (Array Import) := do
  return ((← Store.run fetchImports).filter fun i => i.owner == owner && i.name == name).reverse

private def active (i : Import) : Bool := i.status == "queued" || i.status == "running"

/-- Queue an import of `limit` closed pull requests of `repo`: those its trusted reviewers
    reviewed (`byReviewer`), or the most recently updated (`recent`). One import of a repository
    runs at a time: while one is queued or running, another is refused with it (`.error`). -/
def requestImport (repo : Repo) (limit : Nat) (mode := ImportMode.default repo) :
    IO (Except Import Import) := do
  let now ← nowIso
  let i : Import :=
    { id := ← randomHex 8, owner := repo.owner, name := repo.name, limit, status := "queued"
    , pulls := none, nextIndex := 0, failures := 0, stats := [], error := none
    , requestedAt := now, updatedAt := now, mode, trusted := some repo.trustedReviewers }
  Store.transact do
    if let some cur := (← fetchImports).find? fun j =>
        j.owner == repo.owner && j.name == repo.name && active j then
      return .error cur
    HasModel.save i.toRow
    return .ok i

/-- Cancel import `id` of `owner/name`, if it is queued or running: what it has stored stays, and
    the workers read no more of it. `none` when there is no such import; an error, with it, when
    it has ended already. -/
def cancelImport (owner name id : String) : IO (Option (Except Import Import)) := do
  let now ← nowIso
  Store.transact do
    let some i := (← fetchImports).find? fun j => j.id == id && j.owner == owner && j.name == name
      | return none
    unless active i do return some (.error i)
    let i := { i with status := "cancelled", updatedAt := now }
    HasModel.save i.toRow
    return some (.ok i)

/-- Write the workers' progress on `i`, unless it was cancelled meanwhile: then `none`, and the
    workers stop. The check and the write are one transaction, so a cancel is never overwritten. -/
private def saveImport (i : Import) : IO (Option Import) := do
  let i := { i with updatedAt := ← nowIso }
  Store.transact do
    let some cur := (← fetchImports).find? (·.id == i.id) | return none
    unless active cur do return none
    HasModel.save i.toRow
    return some i

private def addStats (a b : List (String × Nat)) : List (String × Nat) :=
  statKeys.filterMap fun k =>
    let v := (a.lookup k).getD 0 + (b.lookup k).getD 0
    if v == 0 then none else some (k, v)

/-- Why a pull request could not be read on this pass. -/
inductive ReadError where
  /-- GitHub's rate limit: nothing more is asked of it on this pass. -/
  | rateLimited (why : String)
  /-- No answer, or a `5xx`: the pull request is read again on the next pass. -/
  | retry (why : String)

private def readError (e : GitHub.Error) : ReadError :=
  match e with
  | .rateLimited why => .rateLimited why
  | e => .retry e.message

private def fetchSeen (owner name : String) : Sqlite.M (Array Store.ReviewSeenRow) :=
  HasModel.fetch <| query% do
    let r ← from Store.ReviewSeenRow
    guard r.owner = owner
    guard r.name = name
    select r

/-- Record reviews `ids` of `repo` as seen, with what became of them. -/
private def markSeen (repo : Repo) (ids : List Nat) (outcome : String)
    (sample : Option String := none) : Sqlite.M Unit := do
  let now ← nowIso
  for id in ids do
    HasModel.save ({ owner := repo.owner, name := repo.name, review_id := id, outcome
                   , sample_id := sample, seen_at := now } : Store.ReviewSeenRow)

/-- One review's part of a sample: the review, and its comments kept and dropped. -/
structure Part where
  review   : GitHub.PostedReview
  kept     : Array HumanComment
  outdated : Nat
  replies  : Nat

/-- The comments of review `r` among `comments`, kept or dropped. -/
def partOf (r : GitHub.PostedReview) (comments : Array GitHub.ReviewComment) : Part := Id.run do
  let mut kept : Array HumanComment := #[]
  let mut outdated := 0
  let mut replies := 0
  for c in comments do
    unless c.reviewId == some r.id do continue
    if c.inReplyTo.isSome then replies := replies + 1
    else match c.side.bind Side.ofString?, c.originalLine with
      | some side, some line =>
        -- Not anchored to the review's own commit: written against another.
        if !c.originalCommitId.isEmpty && c.originalCommitId != r.commitId then
          outdated := outdated + 1
        else
          -- A range from one side to the other starts at a line of the other version: what is
          -- kept of it is the line it ends on, where GitHub shows it.
          let across := c.startSide.any (· != side.toString)
          let start := if across then line else c.originalStartLine.getD line
          kept := kept.push { id := c.id, path := c.path, startLine := min start line, line
                            , body := c.body, side }
      -- On the whole file, or on no line at all.
      | _, _ => outdated := outdated + 1
  return { review := r, kept, outdated, replies }

/-- The scope of a sample of `parts`: `decision` when they say nothing but their state,
    `partial` when comments that were findings were dropped, `full` otherwise. -/
private def scopeOf (comments : List HumanComment) (body : String) (dropped : Nat) : String :=
  if comments.isEmpty && body.trimAscii.isEmpty then "decision"
  else if dropped > 0 then "partial"
  else "full"

/-- Store `parts` — reviews of one reviewer of one commit, none seen yet — as the sample of their
    group: a new one, or added to the one there is. A group whose sample was deleted gets nothing.
    The check and the writes are one transaction, so that two processes importing at once store
    each review once. Answers what became of them: `imported`, `merged`, `deleted` or `known`. -/
private def storeGroup (repo : Repo) (p : PullRef) (base : String) (parts : List Part) :
    IO String := do
  let now ← nowIso
  let fresh ← randomHex 8
  Store.transact do
    let seen := (← fetchSeen repo.owner repo.name).map (·.review_id.toNat)
    let parts := parts.filter (!seen.contains ·.review.id)
    let some first := parts.head? | return "known"
    let commit := first.review.commitId
    let reviewer := first.review.author.toLower
    let existing := (← fetchSamples repo.owner repo.name).find? fun s =>
      s.prNumber == p.number && s.commitId == commit && s.reviewer == reviewer
    let ids := parts.map (·.review.id)
    if let some s := existing then
      if s.deletedAt.isSome then
        markSeen repo ids "deleted" (some s.id)
        return "deleted"
    let old : Sample := existing.getD
      { id := fresh, owner := repo.owner, name := repo.name, prNumber := p.number, reviewIds := []
      , reviewer, state := "", body := "", commitId := commit, baseSha := base, title := p.title
      , prBody := p.body, commentsRaw := "[]", droppedLeft := 0, droppedOutdated := 0
      , droppedReplies := 0, scope := "decision", submittedAt := none, importedAt := now
      , updatedAt := now, deletedAt := none
      , split := some (splitFor (← fetchSamples repo.owner repo.name) repo.owner repo.name
                         p.number repo.evalShare) }
    let comments := old.comments ++ parts.flatMap (·.kept.toList)
    let bodies := ([old.body] ++ parts.map (·.review.body)).filter (!·.trimAscii.isEmpty)
    let body := "\n\n".intercalate bodies
    let state := (parts.map (·.review.state)).foldl
      (fun a b => if stateRank b > stateRank a then b else a) old.state
    -- Dropped by an import from before comments on the old side were kept; none are now.
    let left := old.droppedLeft
    let outdated := old.droppedOutdated + (parts.map (·.outdated)).sum
    let submittedAt := (parts.filterMap (·.review.submittedAt)).foldl
      (fun a b => if a.all (· < b) then some b else a) old.submittedAt
    let s : Sample :=
      { old with reviewIds := old.reviewIds ++ ids, state, body
                 commentsRaw := (Json.arr (comments.map HumanComment.toJson).toArray).compress
                 droppedLeft := left, droppedOutdated := outdated
                 droppedReplies := old.droppedReplies + (parts.map (·.replies)).sum
                 scope := scopeOf comments body (left + outdated), submittedAt, updatedAt := now }
    HasModel.save s.toRow
    markSeen repo ids "sample" (some s.id)
    -- A score of the sample as it was is no longer of the whole of it.
    if existing.isSome then
      let scores ← HasModel.fetch <| query% do
        let r ← from Store.ScoreRow
        guard r.sample_id = s.id
        select r
      for r in scores do
        unless r.stale == some true do HasModel.save { r with stale := some true }
    return if existing.isSome then "merged" else "imported"

/-- Read pull request `p` of `repo`, and store what each trusted reviewer said of each commit it
    reviewed, from the reviews not seen before. Answers what it counted. A pull request GitHub
    refuses to show (a `4xx`) counts as `unreadable`, and a commit it cannot compare as
    `unreachable` — a force-push may have left it unreferenced — so that neither holds the import
    up. -/
def importPull (gh : GitHub.Client) (repo : Repo) (p : PullRef) :
    IO (Except ReadError (List (String × Nat))) := do
  let trusted := repo.trustedReviewers
  let reviews ← match ← gh.listReviews repo.owner repo.name p.number with
    | .ok rs => pure rs
    | .error (.definite _) => return .ok [("unreadable", 1)]
    | .error e => return .error (readError e)
  let mine := reviews.filter fun r =>
    trusted.contains r.author.toLower && r.state != "PENDING" && validSha r.commitId
  if mine.isEmpty then return .ok []
  let seen := (← Store.run (fetchSeen repo.owner repo.name)).map (·.review_id.toNat)
  let fresh := mine.filter (!seen.contains ·.id)
  if fresh.isEmpty then return .ok [("known", mine.size)]
  -- The platform's own posts — under the operator's login, who may well be trusted — are not a
  -- person's review: by the id GitHub gave a job's post, or by the marker every post carries.
  let posted := (← Platform.listJobs).toList.filterMap fun j =>
    if j.owner == repo.owner && j.name == repo.name then
      (j.postedReview.bind (Json.parse · |>.toOption)).bind (·.getObjValAs? Nat "id" |>.toOption)
    else none
  let own (r : GitHub.PostedReview) : Bool :=
    posted.contains r.id || (r.body.splitOn "<!-- diff-reviewer job ").length > 1
  let ownPosts := fresh.filter own
  unless ownPosts.isEmpty do
    Store.transact (markSeen repo (ownPosts.toList.map (·.id)) "own")
  let fresh := fresh.filter (!own ·)
  if fresh.isEmpty then
    return .ok ([("known", mine.size - ownPosts.size)] ++
      if ownPosts.isEmpty then [] else [("ownPosts", ownPosts.size)])
  let comments ← match ← gh.listReviewComments repo.owner repo.name p.number with
    | .ok cs => pure cs
    | .error (.definite _) => return .ok [("unreadable", 1)]
    | .error e => return .error (readError e)
  let mut stats : List (String × Nat) :=
    [("reviews", fresh.size), ("known", mine.size - fresh.size - ownPosts.size),
     ("ownPosts", ownPosts.size)]
  -- One group per commit and reviewer, in the order GitHub listed the reviews.
  let mut groups : Array ((String × String) × Array Part) := #[]
  for r in fresh do
    let part := partOf r comments
    stats := addStats stats [("droppedOutdated", part.outdated), ("droppedReplies", part.replies)]
    -- A comment that says nothing is nothing to compare; an approval or a request for changes
    -- that says nothing is still a decision.
    if part.kept.isEmpty && r.body.trimAscii.isEmpty &&
        !(r.state == "APPROVED" || r.state == "CHANGES_REQUESTED") then
      Store.transact (markSeen repo [r.id] "empty")
      stats := addStats stats [("empty", 1)]
      continue
    let key := (r.commitId, r.author.toLower)
    groups := match groups.findIdx? (·.1 == key) with
      | some i => groups.modify i fun (k, ps) => (k, ps.push part)
      | none => groups.push (key, #[part])
  -- A pull request a search found says no base: it is asked for, once there is a group.
  let baseSha ← if p.baseSha.isEmpty && !groups.isEmpty then
      match ← gh.getPull repo.owner repo.name p.number with
      | .ok pull => pure pull.baseSha
      | .error (.definite _) => return .ok (addStats stats [("unreadable", 1)])
      | .error e => return .error (readError e)
    else pure p.baseSha
  let mut bases : List (String × Option String) := []
  for ((commit, _), parts) in groups do
    let base ← match bases.lookup commit with
      | some b => pure b
      | none =>
        let b ← match ← gh.mergeBase repo.owner repo.name baseSha commit with
          | .ok b => pure (some b)
          | .error (.definite _) => pure none
          | .error e => return .error (readError e)
        bases := (commit, b) :: bases
        pure b
    let some base := base
      | Store.transact (markSeen repo (parts.toList.map (·.review.id)) "unreachable")
        stats := addStats stats [("unreachable", parts.size)]
        continue
    let outcome ← storeGroup repo p base parts.toList
    stats := addStats stats <| match outcome with
      | "imported" => [("imported", 1), ("merged", parts.size - 1)]
      | "merged" => [("merged", parts.size)]
      | "deleted" => [("deleted", parts.size)]
      | _ => [("known", parts.size)]
  return .ok stats

/-- Record `why` as the import's error, with when the rate limit it waits for resets, unless they
    are the ones recorded: a failure repeated on every pass is written once. -/
private def importFailed (i : Import) (why : String) (status := i.status)
    (resetAt : Option String := none) : IO Unit := do
  if i.error == some why && i.status == status && i.resetAt == resetAt then return
  let _ ← saveImport { i with error := some why, status, resetAt }

/-- When GitHub's rate limit resets, as its last answer said. -/
private def resetOf (gh : GitHub.Client) : IO (Option String) := do
  return (← gh.rateLimit).map (isoOfEpoch ·.resetAt)

/-- Why GitHub is not to be asked anything more for imports now, if it is not: what it said last
    leaves fewer than `reserve` requests before its limit resets. The reserve is for discovery and
    posting, which matter more than an import that can wait. -/
def pausedFor (gh : GitHub.Client) (reserve : Nat) : IO (Option String) := do
  let some l ← gh.rateLimit | return none
  if l.remaining < reserve && (← nowEpoch) < l.resetAt then
    -- No count in the text: it is recorded once per window, not again on every pass.
    return some s!"paused until {isoOfEpoch l.resetAt}: GitHub's requests left before its limit \
resets are under the {reserve} kept for discovery and posting (--github-reserve)"
  return none

/-- Why GitHub's search is not to be asked anything more now, if it is not: its own limit, 30
    requests a minute, is used up until it resets. -/
def searchPausedFor (gh : GitHub.Client) : IO (Option String) := do
  let some l ← gh.searchRateLimit | return none
  if l.remaining == 0 && (← nowEpoch) < l.resetAt then
    return some s!"paused until {isoOfEpoch l.resetAt}: GitHub's search allows 30 requests a \
minute, and they are used up"
  return none

/-- When GitHub's search limit resets, as its last answer said. -/
private def searchResetOf (gh : GitHub.Client) : IO (Option String) := do
  return (← gh.searchRateLimit).map (isoOfEpoch ·.resetAt)

/-- For each pull request of `owner/name` and trusted reviewer an import other than `except` read
    it by, when the last of those imports was asked for: it was read after, so a pull request not
    updated since has nothing new of that reviewer's. An import reads only its trusted reviewers'
    reviews, so one that did not trust a reviewer says nothing of theirs; nor does one that did not
    record whom it trusted. A pull request skipped as `unreadable` counts as read. -/
private def readAtOf (owner name except : String) : IO (Nat → String → Option String) := do
  let mut at_ : Std.HashMap (Nat × String) String := {}
  for j in ← Store.run fetchImports do
    unless j.owner == owner && j.name == name && j.id != except do continue
    for p in (j.pulls.getD #[]).extract 0 j.nextIndex do
      for login in j.trusted.getD [] do
        if (at_.get? (p.number, login)).all (· < j.requestedAt) then
          at_ := at_.insert (p.number, login) j.requestedAt
  return fun n login => at_.get? (n, login)

/-- How one import's pass ended. -/
private inductive Pass where
  /-- Out of budget, done, cancelled, or waiting to retry a pull request: the next import may go
      on. -/
  | next (budget : Nat)
  /-- GitHub is not to be asked anything more on this pass. -/
  | stop

/-- List the pull requests of `byReviewer` import `i` of `repo`: search each trusted reviewer's on
    until the turns (`roundRobin`) give `i.limit`, or every search has ended. What each search has
    found is written after each request, so a pass cut short — by the search's rate limit, or
    GitHub not answering — goes on where it stopped. The listed import, or how the pass ends. -/
private def listByReviewer (gh : GitHub.Client) (log : String → IO Unit) (repo : Repo)
    (i : Import) (budget : Nat) : IO (Except Pass (Import × Array PullRef)) := do
  let mut i := i
  let mut walks := i.walks.getD (repo.trustedReviewers.toArray.map ({ login := · }))
  let readAt ← readAtOf repo.owner repo.name i.id
  -- Waiting for a time GitHub gave (`Retry-After`, or a minute): nothing is asked, or written.
  if let some t := i.resetAt then
    if (← nowIso) < t then return .error (.next budget)
  repeat
    let (taken, need) := roundRobin walks i.limit
    let some login := need
      | let skipped := (walks.foldl (init := #[]) fun acc w =>
            acc ++ w.skipped.filter (!acc.contains ·)).size
        let refused := (walks.filter (·.refused.isSome)).size
        -- What is kept of the searches once listed: whose ended and why, not what they found.
        let listed : Import := { i with pulls := some taken, status := "running", error := none,
                                        walks := some (walks.map ({ · with hits := #[],
                                                                           skipped := #[] }))
                                        resetAt := none,
                                        stats := addStats i.stats [("pulls", taken.size),
                                                                   ("skipped", skipped),
                                                                   ("unsearchable", refused)] }
        let some i' ← saveImport listed | return .error (.next budget)
        log s!"calibration import {i.id} of {repo.slug}: {taken.size} closed pull request(s) \
the trusted reviewers reviewed, {skipped} read before and passed over"
        return .ok (i', taken)
    let some k := walks.findIdx? (·.login == login) | return .error (.next budget)
    let w := walks[k]!
    if let some why ← searchPausedFor gh then
      importFailed i why (resetAt := ← searchResetOf gh)
      return .error (.next budget)
    match ← gh.searchReviewedPulls repo.owner repo.name login w.before w.page with
    | .ok found =>
      let w' := w.advance found (readAt · login)
      walks := walks.set! k w'
      -- Short and incomplete: GitHub ran out of time; the same request is made on the next pass,
      -- unless it was the last try.
      let incomplete := found.incomplete && found.items.size < searchPageSize && !w'.done
      let error := if incomplete then some s!"GitHub's search of the pull requests {login} \
reviewed was incomplete; it is asked again on the next pass" else none
      let some i' ← saveImport { i with walks := some walks, status := "running", resetAt := none,
                                        error } | return .error (.next budget)
      i := i'
      if incomplete then return .error (.next budget)
    | .error (.rateLimited why) =>
      -- A secondary limit says when to try again (`Retry-After`); without that, a minute at
      -- least, or until the search's own limit resets.
      let now ← nowEpoch
      let searchReset := ((← gh.searchRateLimit).map (·.resetAt)).getD 0
      let until_ := ((← gh.retryAfter).filter (· > now)).getD (max (now + 60) searchReset)
      importFailed i s!"GitHub's rate limit ({why}); it goes on by itself"
        (resetAt := some (isoOfEpoch until_))
      return .error .stop
    | .error (.definite why) =>
      if why.startsWith "GitHub answered 422" then
        -- A login GitHub does not know, or one renamed: that search ends, the others go on.
        log s!"calibration import {i.id} of {repo.slug}: GitHub refused to search for {login}: \
{why}"
        walks := walks.set! k { w with done := true, refused := some why }
        let some i' ← saveImport { i with walks := some walks, status := "running" }
          | return .error (.next budget)
        i := i'
      else
        importFailed i s!"searching the pull requests {login} reviewed: {why}" "failed"
        return .error (.next budget)
    | .error e =>
      importFailed i s!"searching the pull requests {login} reviewed: {e.message}"
      return .error (.next budget)
  return .error (.next budget)

/-- Read import `i` of `repo` on, at most `budget` pull requests. -/
private def runImport (gh : GitHub.Client) (log : String → IO Unit) (reserve : Nat)
    (repo : Repo) (i : Import) (budget : Nat) : IO Pass := do
  let mut i := i
  let mut budget := budget
  -- It reads by the trusted reviewers it was asked with: that is what records who they were.
  let repo := match i.trusted with
    | some ts => { repo with trustedReviewers := ts }
    | none => repo
  if let some why ← pausedFor gh reserve then
    importFailed i why (resetAt := ← resetOf gh)
    return .stop
  let pulls ← match i.pulls with
    | some ps => pure ps
    | none =>
      if i.mode == .byReviewer then
        match ← listByReviewer gh log repo i budget with
        | .ok (i', ps) =>
          i := i'
          pure ps
        | .error pass => return pass
      else
        match ← gh.listClosedPulls repo.owner repo.name i.limit with
        | .ok ps =>
          let ps := ps.map fun p =>
            ({ number := p.number, title := p.title, body := p.body, baseSha := p.baseSha }
              : PullRef)
          let listed : Import := { i with pulls := some ps, status := "running", error := none,
                                          resetAt := none,
                                          stats := addStats i.stats [("pulls", ps.size)] }
          let some i' ← saveImport listed | return .next budget
          i := i'
          log s!"calibration import {i.id} of {repo.slug}: {ps.size} closed pull request(s)"
          pure ps
        | .error (.rateLimited why) =>
          importFailed i s!"GitHub's rate limit ({why}); it goes on by itself"
            (resetAt := ← resetOf gh)
          return .stop
        | .error (.definite why) =>
          importFailed i s!"listing the closed pull requests: {why}" "failed"
          return .next budget
        | .error e =>
          importFailed i s!"listing the closed pull requests: {e.message}"
          return .next budget
  while i.nextIndex < pulls.size && budget > 0 do
    let some p := pulls[i.nextIndex]? | break
    if let some why ← pausedFor gh reserve then
      importFailed i why (resetAt := ← resetOf gh)
      return .stop
    budget := budget - 1
    let next ← match ← importPull gh repo p with
      | .ok stats =>
        pure { i with nextIndex := i.nextIndex + 1, failures := 0,
                      stats := addStats i.stats stats, error := none, resetAt := none }
      | .error (.rateLimited why) =>
        importFailed i s!"GitHub's rate limit ({why}); it goes on by itself"
          (resetAt := ← resetOf gh)
        return .stop
      | .error (.retry why) =>
        if i.failures + 1 ≥ maxPullFailures then
          log s!"calibration import {i.id} of {repo.slug}: #{p.number} skipped after \
{maxPullFailures} failures: {why}"
          pure { i with nextIndex := i.nextIndex + 1, failures := 0,
                        stats := addStats i.stats [("unreadable", 1)],
                        error := some s!"#{p.number} was skipped after {maxPullFailures} \
failures: {why}" }
        else
          let failed : Import := { i with failures := i.failures + 1,
                                          error := some s!"reading #{p.number}: {why}; it is \
read again on the next pass" }
          let _ ← saveImport failed
          return .next budget
    let some i' ← saveImport next | return .next budget
    i := i'
  if i.nextIndex ≥ pulls.size then
    -- What the searches GitHub refused were, said once the import is done.
    let refused := ((i.walks.getD #[]).filterMap fun w =>
      w.refused.map fun why => s!"{w.login} ({why})").toList
    let refusedNote := if refused.isEmpty then [] else
      [s!"GitHub refused to search for {", ".intercalate refused}: a login it does not know, or \
one renamed; the other trusted reviewers' pull requests were read"]
    -- And those ended by a page GitHub kept saying was incomplete.
    let cut := ((i.walks.getD #[]).filter (·.cutShort)).toList.map (·.login)
    let cutNote := if cut.isEmpty then [] else
      [s!"GitHub's search of the pull requests {", ".intercalate cut} reviewed was incomplete \
{maxIncompleteRetries} times running; it was taken as the end, and an older pull request may \
have been missed"]
    let note := match refusedNote ++ cutNote with
      | [] => none
      | ns => some ("; ".intercalate ns)
    if let some _ ← saveImport { i with status := "done", error := i.error <|> note } then
      log s!"calibration import {i.id} of {repo.slug} is done: {i.stat "imported"} new \
sample(s)"
  return .next budget

/-- One pass of importing: the queued and running imports, oldest first, reading at most
    `budget` pull requests in all. Each pull request's outcome is written as soon as it is read,
    so a pass cut short loses nothing. GitHub's rate limit, or its requests left falling under
    `reserve`, ends the pass: the import goes on where it stopped on a later one. -/
def importStep (gh : GitHub.Client) (log : String → IO Unit) (budget : Nat)
    (reserve : Nat := 500) : IO Unit := do
  let mut budget := budget
  for i in (← Store.run fetchImports).filter active do
    if budget == 0 then return
    let some repo ← Platform.findRepo i.owner i.name
      | importFailed i "the repository is no longer registered" "failed"
        continue
    if repo.trustedReviewers.isEmpty then
      importFailed i "the repository names no trusted reviewers" "failed"
      continue
    match ← runImport gh log reserve repo i budget with
    | .stop => return
    | .next b => budget := b

/-! ## Runs -/

/-- The most samples one run reviews. -/
def maxRunSamples : Nat := 20

/-- A set of calibration jobs asked for together. -/
structure Run where
  id        : String
  owner     : String
  name      : String
  sampleIds : List String
  createdAt : String
  /-- `eval` or `pool`, as the run was asked for; `none` for a run stored before runs recorded
      it (`splitOfRun`). -/
  split     : Option String := none
  /-- The commit of the rubrics repository every job of the run reviews by, pinned when it was
      made; `none` for a run of before, or with no rubric in use. -/
  rubricSha : Option String := none

private def Run.ofRow (r : Store.RunRow) : Run :=
  let ids := match Json.parse r.sample_ids >>= (·.getArr?) with
    | .ok xs => xs.toList.filterMap (·.getStr?.toOption)
    | .error _ => []
  { id := r.id, owner := r.owner, name := r.name, sampleIds := ids, createdAt := r.created_at
    split := r.split, rubricSha := r.rubric_sha.filter (!·.isEmpty) }

/-- The runs of `owner/name`, newest first (ties broken by id). -/
def runsOf (owner name : String) : IO (Array Run) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.RunRow
    guard r.owner = owner
    guard r.name = name
    select r
    order_by_desc r.created_at
    order_by_desc r.id
  return rows.map Run.ofRow

def findRun (owner name id : String) : IO (Option Run) := do
  return (← runsOf owner name).find? (·.id == id)

/-- Every job of a kind other than `review`, found by the index on the kind: reviews, which are
    most of the jobs, are stored without one. -/
private def fetchKindedJobs : Sqlite.M (Array Job) := do
  let rows ← HasModel.fetch <| query% do
    let j ← from Store.JobRow
    guard j.kind.isSome
    select j
    order_by_desc j.created_at
    order_by_desc j.id
  return rows.map Job.ofRow

/-- The calibration jobs of `owner/name`, newest first. -/
def calibrationJobs (owner name : String) : IO (Array Job) := do
  return (← Store.run fetchKindedJobs).filter fun j =>
    j.owner == owner && j.name == name && j.kind? == some .calibration

/-- The statuses in which a calibration job is still to be run. -/
private def liveStatuses : List JobStatus := [.pending, .queued, .running]

private def isLive (j : Job) : Bool := j.status?.any (liveStatuses.contains ·)

/-- A live eval judge of pull request `pr` of `owner/name`, if there is one: the one job shown a
    person's review, which no review of that pull request is run beside (`DiffReviewer.Eval`). -/
def liveJudgeIn (owner name : String) (pr : Nat) : Sqlite.M (Option Job) := do
  return (← fetchKindedJobs).find? fun j =>
    j.owner == owner && j.name == name && j.prNumber == pr && j.kind? == some .judge && isLive j

/-- Why a review of live judge `j`'s pull request waits. -/
def judgeBusy (j : Job) : String :=
  s!"a judge, job {j.id}, is being run on #{j.prNumber}, and is shown its person's review; \
the review waits until it is done"

/-- The ids of the eval runs (`DiffReviewer.Eval`): their jobs are calibration jobs, of samples
    an operator chose, and count in none of calibration's own choices or aggregates. -/
def evalRunIds : IO (List String) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.EvalRunRow
    select r
  return rows.toList.map (·.id)

/-- `count` samples of `repo` of split `split` for a run: of those no live calibration job is
    reviewing, the ones reviewed by the fewest calibration jobs so far, the most recently reviewed
    first among equals. -/
def pickSamples (repo : Repo) (count : Nat) (split := "eval") : IO (List String) := do
  assignSplits repo
  let jobs ← calibrationJobs repo.owner repo.name
  -- A review of an eval run is no use of a sample by calibration; a live one still holds it.
  let evalRuns ← evalRunIds
  let own := jobs.filter fun j => !j.runId.any (evalRuns.contains ·)
  let uses (s : Sample) : Nat := (own.filter (·.sampleId == some s.id)).size
  let live (s : Sample) : Bool := jobs.any fun j => j.sampleId == some s.id && isLive j
  let samples := (← listSamples repo.owner repo.name).filter fun s =>
    !live s && s.split == some split
  -- `listSamples` is newest first, and the sort is stable on the index it carries.
  let ranked := samples.zipIdx.qsort fun (a, i) (b, j) =>
    uses a < uses b || (uses a == uses b && i < j)
  return (ranked.toList.take count).map (·.1.id)

/-- Why a run, or a retry, was not made. -/
inductive RunError where
  | notFound
  | invalid (why : String)
  | conflict (why : String)
  /-- The daily cap of calibration jobs would be passed. -/
  | capped (why : String)

/-- The charges on `owner/name`'s daily cap since `since`. -/
private def chargesSince (owner name since : String) : Sqlite.M Nat := do
  let rows ← HasModel.fetch <| query% do
    let c ← from Store.ChargeRow
    guard c.owner = owner
    guard c.name = name
    select c
  return (rows.filter (·.charged_at ≥ since)).size

private def charge (owner name jobId now : String) : Sqlite.M Unit := do
  HasModel.save ({ id := ← randomHex 8, owner, name, job_id := jobId, charged_at := now }
    : Store.ChargeRow)

private def capMessage (slug : String) (made more cap : Nat) : String :=
  s!"{slug} has run {made} calibration job(s) in the last 24 hours; {more} more would pass the \
most allowed, {cap} (--max-calibration-jobs-per-day)"

private def capError (slug : String) (made more cap : Nat) : RunError :=
  .capped (capMessage slug made more cap)

/-- How many charges a calibration job of `repo` will cost under `doc`, the rubric its run is
    pinned to: the sub-runs it fans out to (`Rubric.fanoutPlan`), or one. -/
private def fanoutWeight (repo : Repo) (doc : Option Rubric) : Nat :=
  match doc.bind repo.fanoutPlan with
  | some plan => if plan.size ≤ repo.maxFanout then plan.size else 1
  | none => 1

/-- The charges a calibration job fanned out to `size` sub-runs costs beyond the one it was
    charged when it was made or run again, inside the transaction that fans it out: why not when
    they would pass `cap`. -/
def chargeFanoutIn (job : Job) (size cap : Nat) : Sqlite.M (Except String Unit) := do
  let now ← nowIso
  let since := isoOfEpoch ((← nowEpoch) - 86400)
  let made ← chargesSince job.owner job.name since
  let more := size - 1
  if made + more > cap then
    let why := capMessage s!"{job.owner}/{job.name}" made more cap
    return .error s!"{why}; its {size} sub-runs wait"
  for _ in [0:more] do charge job.owner job.name job.id now
  return .ok ()

/-- The charge for running a sub-run of calibration job `job` again, inside a transaction: why
    not when it would pass `cap`. -/
def chargeRetryIn (job : Job) (cap : Nat) : Sqlite.M (Except String Unit) := do
  let now ← nowIso
  let made ← chargesSince job.owner job.name (isoOfEpoch ((← nowEpoch) - 86400))
  if made + 1 > cap then
    let why := capMessage s!"{job.owner}/{job.name}" made 1 cap
    return .error s!"{why}; the sub-run is not run again"
  charge job.owner job.name job.id now
  return .ok ()

/-- A run of `repo` over `sampleIds`: one `pending` calibration job for each, at the sample's
    commit and with its base, every one pinned to the commit of the rubrics repository in use now
    (`Rubrics.pinFor`), so that the run measures one rubric. In one transaction with the checks
    that every sample is the repository's, not deleted and not being reviewed by a live
    calibration job already — one sample is one job at a time — and that the jobs fit in what is
    left of `cap`, the charges on the repository's cap in the last 24 hours; each job is a
    charge, and one that will fan out — under the rubric pinned — is counted for each of its
    sub-runs. Every sample must be of `split`: `eval`, what calibration measures by, unless the
    run is asked of the `pool`, whose scores give rubric proposals evidence and are never in an
    aggregate. -/
def createRun (repo : Repo) (sampleIds : List String) (cap : Nat) (split := "eval")
    (rubricsConfigured := false) :
    IO (Except RunError (Run × Array Job)) := do
  assignSplits repo
  let now ← nowIso
  let since := isoOfEpoch ((← nowEpoch) - 86400)
  let runId ← randomHex 8
  let ids ← sampleIds.mapM fun _ => randomHex 8
  -- Pinned when the run is made — unless the rubrics repository has never been read for the
  -- repository, when the jobs wait to be pinned, all to one commit, as they are queued (`pinRun`).
  let unread ← if rubricsConfigured then
      pure ((← Rubrics.headOf repo.owner repo.name).all (·.readAt.isNone))
    else pure false
  let pin ← Rubrics.pinFor repo.owner repo.name
  let pin := if unread then none else pin
  let doc ← match pin with
    | some sha => pure (((← Rubrics.cached sha repo.owner repo.name).bind
        (·.rubric?.toOption)).bind id)
    | none => pure none
  Store.transact do
    let samples ← fetchSamples repo.owner repo.name
    let jobs := (← fetchKindedJobs).filter fun j =>
      j.owner == repo.owner && j.name == repo.name && j.kind? == some .calibration
    let mut picked : Array Sample := #[]
    for sid in sampleIds do
      let some s := samples.find? fun s => s.id == sid && s.deletedAt.isNone
        | return .error (.invalid s!"'{sid}' is not a sample of {repo.slug}")
      unless s.split == some split do
        return .error (.invalid s!"sample {sid} is a {s.split.getD "?"} sample, and this run is \
of the {split} samples{if split == "eval" then "; examples and proposals learn from the pool, \
which calibration does not measure by" else ""}")
      if let some j := jobs.find? fun j => j.sampleId == some sid && isLive j then
        return .error (.conflict s!"sample {sid} is being reviewed already, by job {j.id}")
      if let some j ← liveJudgeIn repo.owner repo.name s.prNumber then
        return .error (.conflict (judgeBusy j))
      picked := picked.push s
    let made ← chargesSince repo.owner repo.name since
    -- A job that will fan out is charged for each of its sub-runs: one now, the rest when it is
    -- fanned out (`chargeFanoutIn`); a run that cannot pay for all of them is refused now.
    let weight := fanoutWeight repo doc
    if made + picked.size * weight > cap then
      return .error (capError repo.slug made (picked.size * weight) cap)
    let jobs : Array Job := Array.zipWith (fun (s : Sample) id =>
      ({ id := id, owner := repo.owner, name := repo.name, prNumber := s.prNumber
       , headSha := some s.commitId, baseSha := some s.baseSha, title := some s.title
       , prBody := some s.prBody, createdAt := now, updatedAt := now
       , kindRaw := some JobKind.calibration.toString, sampleId := some s.id
       , runId := some runId, rubricSha := pin
       , rubricVersion := if pin.isSome || unread then none else some 0 } : Job))
       picked ids.toArray
    for j in jobs do
      HasModel.save j.toRow
      charge repo.owner repo.name j.id now
    let run : Run :=
      { id := runId, owner := repo.owner, name := repo.name, sampleIds, createdAt := now
        split := some split, rubricSha := pin }
    HasModel.save ({ id := runId, owner := repo.owner, name := repo.name
                   , sample_ids := (Json.arr (sampleIds.map Json.str).toArray).compress
                   , created_at := now, split := some split
                   , rubric_sha := if unread then none else some (pin.getD "") } : Store.RunRow)
    return .ok (run, jobs)

/-- The commit run `runId` is pinned to, pinning it to `pin` when it is pinned to nothing yet: a
    run made before the rubrics repository was read pins all its jobs to the one its first job is
    queued under. `""` in the row is pinned to no rubric. One transaction. -/
def pinRun (runId : String) (pin : Option String) : IO (Option String) := do
  Store.transact do
    let rows ← HasModel.fetch <| query% do
      let r ← from Store.RunRow
      guard r.id = runId
      select r
    let some row := rows[0]? | return pin
    match row.rubric_sha with
    | some s => return if s.isEmpty then none else some s
    | none =>
      HasModel.save { row with rubric_sha := some (pin.getD "") }
      return pin

/-- A person's `failed → pending` of calibration job `id`, read at `version`: run it again, which
    charges the repository's cap like a new job. Refused while another live job reviews the same
    sample, as `createRun` refuses it. Both checks are in the transaction of the write. -/
def retryJob (id : String) (version : Nat) (cap : Nat) : IO (Except RunError Job) := do
  let now ← nowIso
  let since := isoOfEpoch ((← nowEpoch) - 86400)
  Store.transact do
    let some job ← Platform.fetchJob id | return .error .notFound
    unless job.version == version do
      return .error (.conflict s!"job {id} has changed since it was read (version {version}, now \
{job.version}); reload it")
    unless job.status? == some .failed do
      return .error (.conflict s!"job {id} is {job.statusRaw} and cannot be made pending from \
here")
    -- One sample is one live job: a newer run may have picked it since this one failed.
    if let some other := (← fetchKindedJobs).find? fun j =>
        j.id != id && j.sampleId.isSome && j.sampleId == job.sampleId && isLive j then
      return .error (.conflict s!"sample {job.sampleId.getD ""} is being reviewed by job \
{other.id}; job {id} is not run again")
    if let some j ← liveJudgeIn job.owner job.name job.prNumber then
      return .error (.conflict (judgeBusy j))
    let made ← chargesSince job.owner job.name since
    if made + 1 > cap then return .error (capError s!"{job.owner}/{job.name}" made 1 cap)
    let next := { job with statusRaw := JobStatus.pending.toString, queueEntry := none
                           error := none, postDirect := false, version := job.version + 1
                           updatedAt := now, fanoutRound := none }
    HasModel.save next.toRow
    charge job.owner job.name id now
    return .ok next

/-! ## Scores -/

private def fetchScores : Sqlite.M (Array Store.ScoreRow) :=
  HasModel.fetch <| query% do
    let s ← from Store.ScoreRow
    guard s.matcher_version = (Score.matcherVersion : Int)
    select s

/-- The score of job `id` by the current matcher, as stored. -/
def scoreOf (id : String) : IO (Option Store.ScoreRow) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let s ← from Store.ScoreRow
    guard s.job_id = id
    guard s.matcher_version = (Score.matcherVersion : Int)
    select s
  return rows[0]?

/-- The scores of `owner/name` by the current matcher. -/
def scoresOf (owner name : String) : IO (Array Store.ScoreRow) := do
  return (← Store.run fetchScores).filter fun s => s.owner == owner && s.name == name

private def saveScore (job : Job) (sampleId : String) (score : Json) : IO Unit := do
  Store.run <| HasModel.save
    ({ job_id := job.id, matcher_version := Score.matcherVersion, run_id := job.runId
     , sample_id := sampleId, owner := job.owner, name := job.name
     , rubric_version := job.rubricVersion.map Int.ofNat, score := score.compress
     , created_at := ← nowIso, stale := some false, rubric_sha := job.rubricSha }
     : Store.ScoreRow)

/-- Score calibration job `job` against its sample, by the current matcher, unless that is done:
    the agent's first draft — what it submitted, before anything a person did — against what the
    trusted reviewer said, for the sample's scope. Answers whether a score was written. Nothing is
    written for a job with no draft yet; a draft that does not read, or a sample that is gone, is
    written as `unscorable`, with why, so that it is not tried again on every pass. -/
def scoreJob (job : Job) : IO Bool := do
  unless job.kind? == some .calibration do return false
  let some sid := job.sampleId | return false
  if (← scoreOf job.id).isSome then return false
  let some draft := (← Platform.revisions job.id).find? (·.author == Author.agent.toString)
    | return false
  let unscorable (why : String) : IO Bool := do
    saveScore job sid (.mkObj [("matcherVersion", Score.matcherVersion), ("unscorable", why)])
    return true
  let review ← match Review.ofJsonString draft.reviewRaw with
    | .ok r => pure r
    | .error e => return ← unscorable s!"the agent's draft does not read: {e}"
  let some sample ← findSample sid | return ← unscorable s!"sample {sid} is gone"
  saveScore job sid (Score.score review sample.state sample.comments sample.scope).toJson
  return true

/-- Score every calibration job that has a draft and no score by the current matcher: a job whose
    scoring on submission was missed, and every job again once the matcher changes. The jobs are
    found by the index on the kind, and those scored already left out before anything else is
    read. Answers how many were scored. -/
def scorePending : IO Nat := do
  let scored := (← Store.run fetchScores).map (·.job_id)
  let mut n := 0
  for j in ← Store.run fetchKindedJobs do
    if scored.contains j.id || j.kind? != some .calibration then continue
    if ← scoreJob j then n := n + 1
  return n

/-! ## What is read -/

private def isStale (r : Store.ScoreRow) : Bool := r.stale == some true

/-- The commit of the rubrics repository score `r`'s job reviewed by: the one the score records,
    or its job's. -/
private def shaOfScore (jobs : Array Job) (r : Store.ScoreRow) : Option String :=
  r.rubric_sha <|> (jobs.find? (·.id == r.job_id)).bind (·.rubricSha)

/-- Which of the scores of `owner/name` are `derived`: of a sample whose pull request — or which
    itself — what its job reviewed by was derived from. Of a job pinned to a commit of the rubrics
    repository, what that commit carries (`Rubrics.provenanceOf`): a merged rubric proposal's, or
    an exported version's, the rubric and the style notes together. Of a job of before, the
    rubric version it was reviewed against, or the style notes version its agent was given
    (`Job.notesVersion`), as the database kept them. By pull request, so that a sample of such a
    pull request imported later is flagged too. Neither is a test of what learned from it. -/
def derivedOf (owner name : String) : IO (Store.ScoreRow → Bool) := do
  let rubrics ← Platform.rubricHistory owner name
  let notes ← Platform.notesHistory owner name
  let samples ← Store.run (fetchSamples owner name)
  let jobs ← calibrationJobs owner name
  let scores ← scoresOf owner name
  let shas := (scores.toList.filterMap (shaOfScore jobs)).eraseDups
  let byCommit ← Rubrics.provenanceOf owner name shas
  return fun r =>
    let pr := (samples.find? (·.id == r.sample_id)).map fun s => prKey owner name s.prNumber
    let hit (p : Provenance) : Bool :=
      p.samples.contains r.sample_id || pr.any (p.prs.contains ·)
    match shaOfScore jobs r with
    | some sha => ((byCommit.lookup sha).map hit).getD false
    | none =>
      let byRubric := rubrics.any fun v =>
        r.rubric_version == some (v.version : Int) && hit v.derived
      let notesVersion := (jobs.find? (·.id == r.job_id)).bind (·.notesVersion)
      let byNotes := notes.any fun n => notesVersion == some n.version && hit n.derived
      byRubric || byNotes

/-- What an aggregate leaves out, and what it is asked to take in. -/
structure Filter where
  /-- The samples deleted, and those of the other split, whose scores are never aggregated. -/
  deleted  : List String := []
  others   : List String := []
  derived  : Store.ScoreRow → Bool := fun _ => false
  /-- The scores of jobs not checked out isolated at their commit (`Job.isolated`): run on the
      default branch, which may hold the change as merged, so possibly better than blind. -/
  unisolated : Store.ScoreRow → Bool := fun _ => false
  includeStale   : Bool := false
  includeDerived : Bool := false
  includeUnisolated : Bool := true

/-- The aggregate of `rows` under `f`: never of the samples deleted or of the pool, and, unless
    asked, not of the stale or derived scores; with how many of those there were and whether they
    are in. -/
private def aggregateOf (rows : Array Store.ScoreRow) (f : Filter) : Json :=
  let rows := rows.filter fun r => !f.deleted.contains r.sample_id && !f.others.contains r.sample_id
  let agg := rows.foldl (init := ({} : Score.Aggregate)) fun a r =>
    if isStale r && !f.includeStale then a else
    if f.derived r && !f.includeDerived then a else
    if f.unisolated r && !f.includeUnisolated then a else
    match Json.parse r.score with
    | .ok j => (a.add j).getD a
    | .error _ => a
  agg.toJson.setObjVal! "staleScores" ((rows.filter isStale).size : Json)
    |>.setObjVal! "staleIncluded" f.includeStale
    |>.setObjVal! "derivedScores" ((rows.filter f.derived).size : Json)
    |>.setObjVal! "derivedIncluded" f.includeDerived
    |>.setObjVal! "unisolatedScores" ((rows.filter f.unisolated).size : Json)
    |>.setObjVal! "unisolatedIncluded" f.includeUnisolated

/-- The filter of `owner/name`'s aggregates of the samples of `split`: `eval` for what calibration
    measures, `pool` for the evidence a rubric proposal is given. -/
def filterOf (owner name : String) (includeStale includeDerived : Bool) (split := "eval")
    (includeUnisolated := true) : IO Filter := do
  if let some repo ← Platform.findRepo owner name then assignSplits repo
  let all ← Store.run (fetchSamples owner name)
  -- The pool's aggregates, which a proposal reads, leave out every sample of a pull request that
  -- is held out, whatever its own split.
  let held ← evalPulls owner name
  let outside (s : Sample) : Bool :=
    s.split != some split || (split == "pool" && held.contains s.prNumber)
  let isolated := ((← calibrationJobs owner name).filter (·.isolated == some true)).map (·.id)
  return { deleted := ← deletedSamples owner name
         , others := (all.filter outside).toList.map (·.id)
         , derived := ← derivedOf owner name
         , unisolated := fun r => !isolated.contains r.job_id
         , includeStale, includeDerived, includeUnisolated }

/-- How many of `jobs` are in each status, as `{status: n}`. -/
private def statusCounts (jobs : Array Job) : Json :=
  let names := (jobs.map (·.statusRaw)).toList.eraseDups
  .mkObj (names.map fun s => (s, ((jobs.filter (·.statusRaw == s)).size : Json)))

/-- The split run `run` is of: the one it records, or for a run stored before runs recorded it,
    the one its samples have — every sample of a run is of one split (`createRun`), and a split
    once assigned is kept — and `eval` when none of them is left to say. -/
def splitOfRun (run : Run) : IO String := do
  if let some s := run.split then return s
  let samples ← Store.run (fetchSamples run.owner run.name)
  return ((run.sampleIds.findSome? fun id =>
    (samples.find? (·.id == id)).bind (·.split))).getD "eval"

/-- A run, with the split it is of, and its aggregate — of the samples not deleted and not of the
    pool, and of the scores not stale and not derived unless asked, so that a run of the pool has
    an empty one, and says why; with `detail`, each of its jobs beside its sample, marked when
    deleted, and its score, marked when stale or derived. -/
def runJson (run : Run) (detail : Bool) (includeStale := false) (includeDerived := false)
    (includeUnisolated := true) : IO Json := do
  let jobs := (← calibrationJobs run.owner run.name).filter (·.runId == some run.id)
  let scores := (← scoresOf run.owner run.name).filter (·.run_id == some run.id)
  let split ← splitOfRun run
  let f ← filterOf run.owner run.name includeStale includeDerived (includeUnisolated :=
    includeUnisolated)
  let fields : List (String × Json) :=
    [("id", run.id), ("owner", run.owner), ("name", run.name), ("createdAt", run.createdAt),
     ("split", split), ("rubricSha", optStr run.rubricSha), ("samples", run.sampleIds.length),
     ("jobs", statusCounts jobs),
     ("aggregate", aggregateOf scores f)]
  unless detail do return .mkObj fields
  let results ← jobs.mapM fun j => do
    let rubricSha ← Rubrics.shaOfJob j
    let sample ← match j.sampleId with
      | some sid => findSample sid
      | none => pure none
    let row := scores.find? (·.job_id == j.id)
    let score := row.bind fun r => (Json.parse r.score).toOption
    return Json.mkObj [
      ("jobId", j.id), ("status", j.statusRaw), ("error", optStr j.error),
      ("rubricVersion", (j.rubricVersion.map fun v => (v : Json)).getD .null),
      ("rubricSha", optStr rubricSha), ("prType", optStr j.prType),
      ("isolated", (j.isolated.map fun b => (b : Json)).getD .null),
      ("sample", (sample.map fun s => Json.mkObj [("id", s.id), ("prNumber", s.prNumber),
        ("reviewer", s.reviewer), ("state", s.state), ("commitId", s.commitId),
        ("title", s.title), ("scope", s.scope), ("comments", s.comments.length),
        ("deleted", s.deletedAt.isSome), ("split", optStr s.split)]).getD .null),
      ("score", score.getD .null), ("scoreStale", row.any isStale),
      ("scoreDerived", row.any f.derived), ("scoreUnisolated", row.any f.unisolated)]
  return .mkObj (fields ++ [("results", .arr results)])

/-- The aggregate over every scored calibration job of `owner/name` whose sample is not deleted
    and not of the pool (and whose score is neither stale nor derived, unless asked), and the same
    for each rubric the jobs were reviewed by (`byRubric`): each commit of the rubrics repository,
    a version of before rubrics lived in git at the commit the export made of it, and a version
    the mapping does not have by its number (both `null`: before rubrics) — the rubric scored
    most recently first. -/
def summaryJson (owner name : String) (includeStale := false) (includeDerived := false)
    (split := "eval") (includeUnisolated := true) : IO Json := do
  let f ← filterOf owner name includeStale includeDerived split includeUnisolated
  let evalRuns ← evalRunIds
  -- The scores of eval runs' reviews are the eval run's (`byPlace`), not calibration's.
  let scores := (← scoresOf owner name).filter fun s =>
    !f.deleted.contains s.sample_id && !s.run_id.any (evalRuns.contains ·)
  let jobs ← calibrationJobs owner name
  let mapping ← Rubrics.mappingRows owner name
  -- Each score's rubric: its commit, or its old version's, or the old version alone.
  let keyOf (r : Store.ScoreRow) : Option String × Option Int :=
    match shaOfScore jobs r with
    | some sha => (some sha, ((mapping.find? fun m => m.kind == "rubric" && m.commit_sha == sha).map
        (·.version)))
    | none =>
      let mapped := r.rubric_version.bind fun v =>
        (mapping.find? fun m => m.kind == "rubric" && m.version == v).map (·.commit_sha)
      (mapped, r.rubric_version)
  let newest (k : Option String × Option Int) : String :=
    ((scores.filter (keyOf · == k)).map (·.created_at)).foldl (fun a b => if b > a then b else a) ""
  let keys := ((scores.map keyOf).toList.eraseDups.toArray.qsort fun a b =>
    newest a > newest b).toList
  return .mkObj [
    ("owner", owner), ("name", name), ("split", split), ("runs", (← runsOf owner name).size),
    ("samples", (← listSamples owner name).size),
    ("overall", aggregateOf scores f),
    ("byRubric", .arr (keys.map fun k =>
      Json.mkObj [("rubricSha", optStr k.1),
        ("rubricVersion", (k.2.map fun n => (n.toNat : Json)).getD .null),
        ("aggregate", aggregateOf (scores.filter (keyOf · == k)) f)]).toArray)]

end DiffReviewer.Calibration