import DiffReviewer.Inbox
import DiffReviewer.Discovery

open Lean (Json)

/-!
# Keeping the inbox

What the workers do for the inbox on every pass (`step`), for each registered repository:

  * **The operator's teams** in the repository's owner, read through GraphQL once a day
    (`Inbox.teamsQuery`): a review requested of one of them is requested of the operator. A token
    that may not read them, or an owner that is a person, has none.
  * **Discovery**, every `searchSeconds`: four searches of the repository's open pull requests
    (`GitHub.involvedQuery`), `reviewed-by`, `assignee`, `review-requested` (which takes in
    requests of the operator's teams) and `mentions`, each paged to its end; and a fifth, `author`,
    for the operator's own (`authored`), which a proxy whose rules predate it refuses: the inbox
    then has those of them the four find, and asks again in an hour. A pull request found
    is kept with what it was found as and the `updated_at` the search gave; one whose `updated_at`
    is later than the one its lifecycle was read at is `dirty` — later, not different: GitHub's
    search index lags, and may give an older one than GraphQL did. A kept open pull request no
    search found any longer — merged, closed, or the operator no longer involved — is `dirty`
    once, so that reading it says which; one the operator is no longer involved in is then left
    alone until a search finds it again. When a search is cut short, nothing is taken as gone.
  * **Found by discovery** (`checkFound`), with each search: the open pull requests discovery found
    for the operator (`Inbox.foundJob`), which no search of theirs looks for. Their heads, sizes
    and states are read through GraphQL, `Discovery.sizesBatch` a query, one point each, and one
    whose head or state moved, or that was never read, is `dirty`. They are kept as any other,
    with no involvement and their size.
  * **Reading**, the lifecycle of each `dirty` pull request, of each open one the operator is
    involved in that was last read more than `refreshSeconds` ago, and of each found one and each
    of the operator's own last read more than `foundSeconds` ago, for its checks and labels — a
    thread resolved does not move `updated_at` — through GraphQL, `batch` pull requests a query
    (`Inbox.pullsQuery`), at most `perPass` a pass over all repositories. Each of the operator's
    own that is open is read once more through REST (`GET /repos/{owner}/{name}/pulls/{number}`),
    for whether it merges without conflicts, which the GraphQL document does not ask. A merged or
    closed pull request is kept, marked so, and not read again unless a search finds it open.

Bounded as the calibration imports are: GitHub's search, 30 requests a minute, is not asked
anything once its limit is used up, and GraphQL, whose points are a budget apart from REST's, not
once fewer than `reserve` are left — the token is shared, with orchestra too. A refusal for a rate
limit ends the pass, and the repository waits, with why and until when (`Inbox.SyncState`), until
the limit resets. Any other failure is recorded and tried again after a wait that doubles with
each failure in a row (`backoff`): a repository's searches, and each pull request apart, behind
those that are due, so that one GitHub will not answer for does not hold up the rest. Part of an
answer GitHub could not give — an error whose path is in one pull request — is a failure of that
pull request alone, and what was kept of it stays as it was.
-/

namespace DiffReviewer.InboxSync

/-- How the inbox is kept. -/
structure Settings where
  /-- The operator's GitHub login (`DIFF_REVIEWER_GITHUB_LOGIN`). -/
  login          : String
  /-- Seconds between a repository's searches. -/
  searchSeconds  : Nat := 300
  /-- Seconds after which an open pull request the operator is involved in is read again, moved
      or not. -/
  refreshSeconds : Nat := 6 * 3600
  /-- Seconds after which an open pull request discovery found for the operator is read again:
      its checks and labels change without a search or its head telling. -/
  foundSeconds   : Nat := 1800
  /-- Seconds between reads of the operator's teams. -/
  teamsSeconds   : Nat := 86400
  /-- Pull requests read by one GraphQL query. -/
  batch          : Nat := 10
  /-- Pull requests read on one pass, over all repositories. -/
  perPass        : Nat := 50
  /-- GraphQL points left for everything else: the sync pauses under it. -/
  reserve        : Nat := 500

/-- What a pull request may be found as, and the search qualifier that finds it. -/
def searches : List (String × String) :=
  [("reviewed", "reviewed-by"), ("assigned", "assignee"), ("requested", "review-requested"),
   ("mentioned", "mentions")]

/-- The most pages of 100 one search reads: GitHub gives no search more than 1000 results. -/
def maxSearchPages : Nat := GitHub.searchResultCap / 100

private def nowEpoch : IO Int :=
  return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- Why a pass ended early. -/
inductive Stop where
  /-- GitHub's rate limit, or the reserve kept under it: nothing more is asked until `resetAt`. -/
  | limited (why : String) (resetAt : Option String)
  /-- GitHub failed otherwise: recorded, and tried again on the next pass. -/
  | failed (why : String)

/-- Why GitHub's search is not to be asked anything now, and until when, if it is not. -/
private def searchPaused (gh : GitHub.Client) : IO (Option Stop) := do
  let some l ← gh.searchRateLimit | return none
  if l.remaining == 0 && (← nowEpoch) < l.resetAt then
    return some (.limited s!"paused until {isoOfEpoch l.resetAt}: GitHub's search allows 30 \
requests a minute, and they are used up" (some (isoOfEpoch l.resetAt)))
  return none

/-- Why GraphQL is not to be asked anything now, and until when, if it is not: fewer than
    `reserve` points are left before its limit resets. -/
def graphqlPaused (gh : GitHub.Client) (reserve : Nat) : IO (Option Stop) := do
  let some l ← gh.graphqlRateLimit | return none
  if l.remaining < reserve && (← nowEpoch) < l.resetAt then
    return some (.limited s!"paused until {isoOfEpoch l.resetAt}: GitHub's GraphQL points left \
before its limit resets are under the {reserve} kept for everything else (--github-reserve)"
      (some (isoOfEpoch l.resetAt)))
  return none

/-- A rate-limit refusal as a `Stop`: until GitHub's `Retry-After`, or `reset`, or a minute. -/
private def limitedStop (gh : GitHub.Client) (why : String) (reset : Option Int) : IO Stop := do
  let now ← nowEpoch
  let until_ := ((← gh.retryAfter).filter (· > now)).getD (max (now + 60) (reset.getD 0))
  return .limited s!"GitHub's rate limit ({why}); the inbox goes on by itself"
    (some (isoOfEpoch until_))

/-- Seconds to wait after the `failures`-th failure in a row: a minute, doubled each time, at most
    six hours. -/
def backoff (failures : Nat) : Nat :=
  min (60 * 2 ^ (min failures 10 - 1)) (6 * 3600)

/-- Every pull request search `query` finds, page by page; and whether that is all of them — not
    cut by GitHub's cap, nor by a page GitHub says is incomplete. -/
def searchAll (gh : GitHub.Client) (query : String) :
    IO (Except Stop (Array GitHub.SearchHit × Bool)) := do
  let mut all := #[]
  for page in [1:maxSearchPages + 1] do
    if let some stop ← searchPaused gh then return .error stop
    match ← gh.searchPulls query page with
    | .error (.rateLimited why) =>
      return .error (← limitedStop gh why ((← gh.searchRateLimit).map (·.resetAt)))
    | .error e => return .error (.failed s!"searching ({query}): {e.message}")
    | .ok p =>
      all := all ++ p.items
      if p.incomplete then return .ok (all, false)
      if p.items.size < 100 then return .ok (all, true)
  return .ok (all, false)

/-- Until when the proxy is taken to refuse the search of the operator's own pull requests
    (`author:`), which a deployment whose rules predate it does. -/
initialize authorRefusedUntil : IO.Ref Int ← IO.mkRef 0

/-- How long the proxy's refusal of the `author:` search is taken to stand. -/
def authorRetrySeconds : Int := 3600

/-- Discovery for `repo`: its searches, and what they found kept (see the module's comment). -/
def discover (gh : GitHub.Client) (login : String) (repo : Repo) (now : String)
    (log : String → IO Unit := fun _ => pure ()) : IO (Except Stop Unit) := do
  let mut found : Array (GitHub.SearchHit × List String) := #[]
  let mut complete := true
  let nowE ← nowEpoch
  let own := if (← authorRefusedUntil.get) ≤ nowE then [("authored", "author")] else []
  for (as_, qualifier) in searches ++ own do
    match ← searchAll gh (GitHub.involvedQuery repo.owner repo.name qualifier login) with
    | .error (.failed why) =>
      if qualifier == "author" && (why.splitOn "proxy refused").length > 1 then
        log s!"inbox: the proxy refuses the search of your own pull requests ({why}); asking \
again in an hour"
        authorRefusedUntil.set (nowE + authorRetrySeconds)
      else return .error (.failed why)
    | .error stop => return .error stop
    | .ok (hits, all) =>
      complete := complete && all
      for h in hits do
        match found.findIdx? (·.1.number == h.number) with
        | some i => found := found.modify i fun (h', as') => (h', as' ++ [as_])
        | none => found := found.push (h, [as_])
  let kept ← Inbox.ofRepo repo.owner repo.name
  for (h, as') in found do
    let t := (kept.find? (·.number == h.number)).getD
      { owner := repo.owner, name := repo.name, number := h.number, title := h.title
      , author := h.author.toLower }
    -- Never read: what the search says is all there is.
    let t := if t.syncedAt.isNone then { t with title := h.title, author := h.author.toLower }
      else t
    Inbox.save { t with involvement := as', searchUpdatedAt := some h.updatedAt, seenAt := some now
                        dirty := t.dirty || t.fetchedUpdatedAt.all (· < h.updatedAt) }
  if complete then
    for t in kept do
      if t.state == "open" && !t.involvement.isEmpty && !found.any (·.1.number == t.number) then
        Inbox.save { t with involvement := [], dirty := true }
  return .ok ()

/-- The pull requests of `rows` to read now, most needed first: never read, then moved, then the
    most recently updated, and those whose last read failed after all of them; not one waiting
    out its backoff at `now`. Those of `own`, the operator, are read again at `foundBefore`, as
    the found ones are. -/
def toRead (rows : Array Inbox.Tracked) (staleBefore now : String)
    (found : List (Nat × Bool) := []) (foundBefore searchBefore : String := "")
    (own : String := "") : Array Inbox.Tracked :=
  let ownDue (t : Inbox.Tracked) : Bool := t.state == "open" && !own.isEmpty &&
    t.author == own.toLower && t.syncedAt.all (· < foundBefore)
  -- A found one is read again at `foundBefore`, for its checks, which move no `updatedAt`; one
  -- with an approving draft also within a search's interval of the last time it was read or seen
  -- unmoved, as the operator's are through their search.
  let foundDue (t : Inbox.Tracked) : Bool := t.state == "open" &&
    match found.lookup t.number with
    | none => false
    | some approving =>
      let last := match t.syncedAt, t.seenAt with
        | some a, some b => some (if a < b then b else a)
        | a, b => a <|> b
      t.syncedAt.all (· < foundBefore) || (approving && last.all (· < searchBefore))
  let due := rows.filter fun t =>
    !t.retryAt.any (now < ·) &&
    (t.dirty || (t.state == "open" && !t.involvement.isEmpty && t.syncedAt.all (· < staleBefore)) ||
      foundDue t || ownDue t)
  let approving (t : Inbox.Tracked) : Bool := found.lookup t.number == some true
  let rank (t : Inbox.Tracked) : Nat :=
    if t.failures > 0 then 3 else if t.syncedAt.isNone then 0
    else if t.dirty || approving t then 1 else 2
  due.toList.mergeSort (fun a b => rank a < rank b ||
    (rank a == rank b && (a.updatedAt.getD "") ≥ (b.updatedAt.getD ""))) |>.toArray

/-- The open pull requests of `repo` discovery found for the operator (`Inbox.foundJob`) and the
    inbox does not have as closed or merged: their numbers, and whether the job that found each
    holds an approving draft. Only what that takes is read of the jobs, not their reviews. -/
def foundNumbers (repo : Repo) (rows : Array Inbox.Tracked) : IO (List (Nat × Bool)) := do
  let text (x : String) : String := s!"'{x.replace "'" "''"}'"
  let found ← Store.run do
    let rows' ← Sqlite.query s!"SELECT id, pr_number, status, kind, run_for, rule_id, created_at \
FROM review_job WHERE owner = {text repo.owner} AND name = {text repo.name} AND \
rule_id IS NOT NULL"
    let jobs := rows'.filterMap fun r => do
      return ({ id := ← r.text? "id", owner := repo.owner, name := repo.name
              , prNumber := ← (← r.text? "pr_number").toNat?, statusRaw := ← r.text? "status"
              , kindRaw := r.text? "kind", runFor := r.text? "run_for"
              , ruleId := r.text? "rule_id", createdAt := ← r.text? "created_at"
              , updatedAt := "" } : Job)
    let numbers := (jobs.toList.map (·.prNumber)).eraseDups
    let found := numbers.filterMap fun n => do
      let j ← Inbox.foundJob (jobs.filter (·.prNumber == n))
      guard ((rows.find? (·.number == n)).all (·.state == "open"))
      return (n, j.id)
    if found.isEmpty then return []
    -- Their decisions alone: the reviews of the rest are not read.
    let approving ← Sqlite.query s!"SELECT id FROM review_job WHERE id IN \
({", ".intercalate (found.map (text ·.2))}) AND CASE WHEN json_valid(review) THEN \
json_extract(review, '$.decision') = 'approve' ELSE 0 END"
    let ids := approving.toList.filterMap (·.text? "id")
    return found.map fun (n, id) => (n, ids.contains id)
  return found

/-- Until when the proxy is taken to refuse the sizes document with `updatedAt`, which a deployment
    whose rules predate it does: the inbox then asks with discovery's own, and reads the found pull
    requests that carry an approval more often instead. -/
initialize updatedRefusedUntil : IO.Ref Int ← IO.mkRef 0

/-- How long the proxy's refusal of the sizes document with `updatedAt` is taken to stand. -/
def updatedRetrySeconds : Int := 3600

/-- The pull requests discovery found for the operator in `repo` (`foundNumbers`), as GitHub has
    them now (`Discovery.sizesQuery`): each kept with its size, and `dirty` — to be read — when it
    was never read, or its head, its state, whether it is a draft or, where GitHub gives it, its
    `updatedAt` moved. Asked with `updatedAt`, one is `seenAt` now: as followed as a search follows
    the operator's. A pull request GitHub answers in part keeps why, and is read. -/
def checkFound (gh : GitHub.Client) (settings : Settings) (repo : Repo) (log : String → IO Unit) :
    IO (Except Stop (List Nat)) := do
  let rows ← Inbox.ofRepo repo.owner repo.name (threads := false)
  let numbers := (← foundNumbers repo rows).map (·.1)
  let nowE ← nowEpoch
  let nowS := isoOfEpoch nowE
  for batch in (List.range ((numbers.length + Discovery.sizesBatch - 1) / Discovery.sizesBatch)).map
      fun i => (numbers.drop (i * Discovery.sizesBatch)).take Discovery.sizesBatch do
    if let some s ← graphqlPaused gh settings.reserve then return .error s
    let vars := Discovery.sizesVariables repo.owner repo.name batch.toArray
    let ask (updated : Bool) := gh.graphql (Discovery.sizesQuery batch.length updated) vars
    let mut updated : Bool := decide ((← updatedRefusedUntil.get) ≤ nowE)
    let mut answer ← ask updated
    if updated then
      if let .error (.definite why) := answer then
        if (why.splitOn "proxy refused").length > 1 then
          log s!"inbox: the proxy refuses the sizes query with updatedAt ({why}); asking without \
it for an hour"
          updatedRefusedUntil.set (nowE + updatedRetrySeconds)
          updated := false
          answer ← ask false
    match answer with
    | .error (.rateLimited why) =>
      return .error (← limitedStop gh why ((← gh.graphqlRateLimit).map (·.resetAt)))
    | .error e => return .error (.failed s!"reading the found pull requests: {e.message}")
    | .ok a =>
      for (n, i) in batch.zipIdx do
        -- With its threads, if it has any: they are written back.
        let t := (← Inbox.find repo.owner repo.name n).getD
          { owner := repo.owner, name := repo.name, number := n }
        let mine := a.paths.filter fun (p, _) => p.contains s!"p{i}"
        if !mine.isEmpty then
          Inbox.save { t with dirty := true, error := some s!"GitHub answered {t.slug} in part: \
{"; ".intercalate (mine.map (·.2.2)).toList}" }
          continue
        let some p := Discovery.PullInfo.ofAnswer? a.data i | continue
        let moved := t.headSha != some p.headSha || t.state != p.state || t.draft != p.draft ||
          (p.updatedAt.any fun u => t.fetchedUpdatedAt.all (· < u))
        Inbox.save { t with additions := some p.additions, deletions := some p.deletions
                            changedFiles := some p.changedFiles
                            dirty := t.dirty || moved || t.syncedAt.isNone
                            seenAt := if updated then some nowS else t.seenAt }
  return .ok numbers

/-- Whether `t`, one of the operator's (`login`) own and open, merges without conflicts, as
    GitHub's REST read of it says now; none of the others, or when GitHub is still computing it.
    When the read fails, what was kept. -/
def readMergeable (gh : GitHub.Client) (login owner name : String) (t : Inbox.Tracked) :
    IO (Option Bool) := do
  unless t.state == "open" && t.author == login.toLower do return none
  match ← gh.getPull owner name t.number with
  | .ok p => return p.mergeable
  | .error _ => return t.mergeable

/-- Read the lifecycle of `batch`, pull requests of `owner/name`, in one GraphQL query, and keep
    what it says. Answers the query's cost in points. -/
def read (gh : GitHub.Client) (login owner name : String) (batch : Array Inbox.Tracked)
    (nowE : Int) : IO (Except Stop Nat) := do
  let now := isoOfEpoch nowE
  if batch.isEmpty then return .ok 0
  -- A failed read of `t`: kept as it was, with why, waiting longer each time.
  let failed (t : Inbox.Tracked) (why : String) : IO Unit :=
    Inbox.save { t with error := some why, failures := t.failures + 1
                        retryAt := some (isoOfEpoch (nowE + backoff (t.failures + 1))) }
  match ← gh.graphql (Inbox.pullsQuery batch.size)
      (Inbox.pullsVariables owner name login (batch.map (·.number))) with
  | .error (.rateLimited why) =>
    return .error (← limitedStop gh why ((← gh.graphqlRateLimit).map (·.resetAt)))
  | .error e =>
    let why := s!"reading the pull requests: {e.message}"
    for t in batch do failed t why
    return .error (.failed why)
  | .ok a =>
    let repoJ := (a.data.getObjVal? "repository").toOption.getD .null
    for (t, i) in batch.zipIdx do
      -- GitHub's errors about this pull request: those whose path goes through its alias.
      let mine := a.paths.filter fun (p, _) => p.contains s!"p{i}"
      match repoJ.getObjVal? s!"p{i}" with
      -- Not there: missing, unless GitHub says it failed otherwise than by not finding it.
      | .ok .null | .error _ =>
        if !mine.all (·.2.1 == "NOT_FOUND") then
          failed t s!"GitHub could not answer for {t.slug}: \
{"; ".intercalate (mine.map (·.2.2)).toList}"
        else if t.syncedAt.isNone && t.involvement.isEmpty then
          -- Never read, no search found it, and not there: nothing to keep.
          Inbox.remove t.owner t.name t.number
        else
          let why := s!"GitHub has no pull request {t.slug} the token can read\
{if mine.isEmpty then "" else s!" ({"; ".intercalate (mine.map (·.2.2)).toList})"}"
          Inbox.save { t with error := some why, dirty := false, syncedAt := some now
                              failures := 0, retryAt := none }
      | .ok node =>
        if !mine.isEmpty then
          failed t s!"GitHub answered {t.slug} in part: \
{"; ".intercalate (mine.map (·.2.2)).toList}"
        else
        match t.withLifecycle login node with
        | .ok t' =>
          let t' := t'.withCounts login
          let mergeable ← readMergeable gh login owner name t'
          Inbox.save { t' with mergeable, fetchedUpdatedAt := t'.updatedAt, syncedAt := some now
                               dirty := false, error := none, failures := 0, retryAt := none }
        | .error e => failed t s!"GitHub's answer could not be read: {e}"
    let cost := ((a.data.getObjVal? "rateLimit").toOption.bind
      (·.getObjValAs? Nat "cost" |>.toOption)).getD 0
    return .ok cost

/-- The operator's teams in `owner`, as `sync` keeps them, read again once they are older than
    `teamsSeconds`. -/
def refreshTeams (gh : GitHub.Client) (settings : Settings) (sync : Inbox.SyncState)
    (now : Int) : IO Inbox.SyncState := do
  let cutoff := isoOfEpoch (now - settings.teamsSeconds)
  if sync.teamsAt.any (· ≥ cutoff) then return sync
  match ← gh.graphql Inbox.teamsQuery
      (.mkObj [("org", sync.owner.toLower), ("login", settings.login.toLower)]) with
  | .ok a =>
    return { sync with teams := Inbox.teamsOfAnswer a.data, teamsAt := some (isoOfEpoch now) }
  -- A person's account, or a token that may not read the organization's teams: none.
  | .error (.definite _) => return { sync with teams := [], teamsAt := some (isoOfEpoch now) }
  | .error _ => return sync

/-- One pass of keeping the inbox, over every registered repository (see the module's comment). -/
def step (gh : GitHub.Client) (log : String → IO Unit) (settings : Settings) : IO Unit := do
  let mut budget := settings.perPass
  for repo in ← Platform.listRepos do
    let now ← nowEpoch
    let nowS := isoOfEpoch now
    let mut sync ← Inbox.findSync repo.owner repo.name
    if sync.resetAt.any (nowS < ·) then continue
    let stop (sync : Inbox.SyncState) (s : Stop) : IO Unit := do
      match s with
      | .limited why reset => Inbox.saveSync { sync with error := some why, resetAt := reset }
      | .failed why => Inbox.saveSync { sync with error := some why, resetAt := none }
    if let some s ← graphqlPaused gh settings.reserve then
      stop sync s
      return
    sync ← refreshTeams gh settings sync now
    sync := { sync with resetAt := none }
    if sync.searchedAt.all (· ≤ isoOfEpoch (now - settings.searchSeconds)) &&
        !sync.retryAt.any (nowS < ·) then
      match ← discover gh settings.login repo nowS log with
      | .ok () =>
        sync := { sync with searchedAt := some nowS, error := none, failures := 0, retryAt := none }
        match ← checkFound gh settings repo log with
        | .ok _ => pure ()
        | .error s@(.limited _ _) =>
          stop sync s
          return
        | .error (.failed why) => sync := { sync with error := some why }
      | .error s@(.limited _ _) =>
        stop sync s
        return
      | .error (.failed why) =>
        sync := { sync with error := some why, failures := sync.failures + 1
                            retryAt := some (isoOfEpoch (now + backoff (sync.failures + 1))) }
    let rows ← Inbox.ofRepo repo.owner repo.name (threads := false)
    let due := toRead rows (isoOfEpoch (now - settings.refreshSeconds)) nowS
      (← foundNumbers repo rows) (isoOfEpoch (now - settings.foundSeconds))
      (isoOfEpoch (now - settings.searchSeconds)) settings.login
    let due := due.extract 0 budget
    -- One whose last read failed is read alone: a query that fails as a whole fails each of its
    -- pull requests, and one GitHub will not answer for must not keep the others waiting.
    let healthy := due.filter (·.failures == 0)
    let batches := (List.range ((healthy.size + settings.batch - 1) / max settings.batch 1)).map
        (fun i => healthy.extract (i * settings.batch) ((i + 1) * settings.batch)) ++
      (due.filter (·.failures > 0)).toList.map (#[·])
    let mut read_ := 0
    let mut cost := 0
    let mut failed := false
    for batch in batches do
      if let some s ← graphqlPaused gh settings.reserve then
        stop sync s
        return
      -- The batch is read with its threads: a failure keeps them as they were.
      let batch ← batch.filterMapM fun t => Inbox.find t.owner t.name t.number
      match ← read gh settings.login repo.owner repo.name batch now with
      | .ok c =>
        read_ := read_ + batch.size
        cost := cost + c
      | .error s@(.limited _ _) =>
        stop sync s
        return
      | .error (.failed why) =>
        sync := { sync with error := some why }
        failed := true
        break
    -- Reads that all went through clear a read's failure of before; a search's, still waiting
    -- out its backoff, stays.
    if !failed && sync.failures == 0 then sync := { sync with error := none }
    budget := budget - read_
    if read_ > 0 then
      log s!"inbox: read {read_} pull request(s) of {repo.slug} (GraphQL cost {cost})"
    Inbox.saveSync sync

/-- Why a pull request could not be read now. -/
inductive RefreshError where
  /-- GitHub has no such pull request the token can read. -/
  | missing (why : String)
  | failed (why : String)

/-- Seconds within which a pull request read is not read again for a person's refresh. -/
def refreshCooldown : Nat := 30

/-- Read pull request `number` of `repo` now, whether or not the inbox has it yet: a person's
    "refresh". Answers it as kept, or why it could not be read. One read in the last
    `refreshCooldown` seconds is answered as kept, without asking GitHub again; a number GitHub
    has no pull request for is not kept. -/
def refreshOne (gh : GitHub.Client) (settings : Settings) (repo : Repo) (number : Nat) :
    IO (Except RefreshError Inbox.Tracked) := do
  let now ← nowEpoch
  let kept ← Inbox.find repo.owner repo.name number
  if let some t := kept then
    if t.error.isNone && t.syncedAt.any (· ≥ isoOfEpoch (now - refreshCooldown)) then
      return .ok t
  let t := kept.getD { owner := repo.owner, name := repo.name, number }
  if let some (.limited why _) ← graphqlPaused gh settings.reserve then return .error (.failed why)
  -- What a failed refresh leaves of a pull request the inbox did not have: nothing.
  let forget : IO Unit := do
    if kept.isNone then
      if let some t' ← Inbox.find repo.owner repo.name number then
        if t'.syncedAt.isNone && t'.involvement.isEmpty then
          Inbox.remove repo.owner repo.name number
  match ← read gh settings.login repo.owner repo.name #[t] now with
  | .error (.limited why _) | .error (.failed why) =>
    forget
    return .error (.failed why)
  | .ok _ =>
    match ← Inbox.find repo.owner repo.name number with
    | some t' =>
      if let some e := t'.error then
        forget
        return .error (.failed e)
      return .ok t'
    | none => return .error (.missing s!"GitHub has no pull request {t.slug} the token can read")

end DiffReviewer.InboxSync