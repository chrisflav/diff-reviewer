import DiffReviewer.Stats
import DiffReviewer.InboxSync

open Lean (Json)

/-!
# Keeping the review statistics

What the workers do for the statistics (`step`), for each registered repository: a **walk** of its
pull requests by `updatedAt`, newest first, a page of `pullsPerPage` at a time through GraphQL
(`Stats.pullsQuery`), each with its first `reviewsPerPull` reviews, and the rest of a pull
request's reviews read with a query of their own (`Stats.reviewsQuery`) before the page is kept.
Every review read is kept by its id (`Stats.saveReviews`), so reading one twice changes nothing.

  * **The backfill** is the first walk: down to the pull requests updated before midnight UTC
    `horizonDays - 1` days ago, the widest window. On mathlib4, about 16 500 pull requests a year,
    some 330 pages.
  * **Then incremental**: every `everySeconds`, a walk down to the newest `updatedAt` the last
    walk read (`syncedThrough`), the pull requests updated since; a review submitted, or
    dismissed, moves its pull request's `updatedAt`. A pull request updated while a walk is under
    way moves to the top, before its cursor: the next walk reads it. A review the platform posts
    asks for a walk at the next pass (`Stats.syncSoon`).
  * **Restartable.** The walk's cursor is kept after each page, once the page and every further
    review of its pull requests are kept: a pass cut short — by a restart, a rate limit or a failure
    — reads the page again, and nothing is lost or counted twice. A cursor GitHub no longer takes
    starts the walk again from the top, still down to where it stops.
  * **A page that keeps failing** — an answer in part, no answer — is read smaller after every
    two failures in a row: 10 pull requests, then one, then one without its reviews, which steps
    past it; the pull requests stepped past are kept in the state and shown. A refusal is not
    retried smaller: it would be refused the same.
  * **Within GitHub's limits.** At most `pagesPerPass` pages a pass over all repositories. The
    statistics are the least urgent of GraphQL's readers: they pause, until the limit resets,
    once fewer than `reserve` points are left — what the query answers in `rateLimit`, or what
    GitHub's headers last said — so that the inbox and discovery keep the rest. A refusal for a rate
    limit ends the pass, and the repository says why and until when.
  * **Refused.** Any other failure, kleis refusing the query among them, is kept with why
    (`refused` when it was a refusal rather than no answer) and tried again after a wait that
    doubles with each failure in a row, up to 6 hours; the statistics page says so.
-/

namespace DiffReviewer.StatsSync

/-- How the statistics are kept. -/
structure Settings where
  /-- Seconds between the end of a walk and the start of the next. -/
  everySeconds   : Nat := 30 * 60
  /-- Pages of pull requests read on one pass, over all repositories; `0` keeps no statistics. -/
  pagesPerPass   : Nat := 2
  pullsPerPage   : Nat := 50
  /-- Reviews read with each pull request, and a page of the rest. -/
  reviewsPerPull : Nat := 50
  reviewsPerPage : Nat := 100
  /-- GraphQL points left for everything else: the sync pauses under it. -/
  reserve        : Nat := 1500
  /-- Days back the backfill reads: the widest window. -/
  horizonDays    : Nat := Stats.seriesDays

private def nowEpoch : IO Int :=
  return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- Why a pass ended early. -/
inductive Stop where
  /-- GitHub's rate limit, or the reserve kept under it: nothing more is asked until `resetAt`. -/
  | limited (why : String) (resetAt : Option String)
  /-- GitHub, or the proxy in front of it, refused (`refused`) or did not answer. -/
  | failed (why : String) (refused : Bool)
  deriving Repr

/-- A rate-limit refusal as a `Stop`: until GitHub's `Retry-After`, or `reset`, or a minute. -/
private def limitedStop (gh : GitHub.Client) (why : String) (reset : Option Int) : IO Stop := do
  let now ← nowEpoch
  let until_ := ((← gh.retryAfter).filter (· > now)).getD (max (now + 60) (reset.getD 0))
  return .limited s!"GitHub's rate limit ({why}); the statistics go on by themselves"
    (some (isoOfEpoch until_))

/-- Why GraphQL is not to be asked anything now: fewer than `reserve` points left, by the last
    answer's `rate` or GitHub's headers. -/
def paused (gh : GitHub.Client) (reserve : Nat) (rate : Option Stats.Rate) (now : Int) :
    IO (Option Stop) := do
  if let some r := rate then
    if let some left := r.remaining then
      if left < reserve && r.resetAt.any (isoOfEpoch now < ·) then
        return some (.limited s!"paused until {r.resetAt.getD ""}: GitHub's GraphQL points left \
are under the {reserve} the statistics leave for everything else" r.resetAt)
  match ← InboxSync.graphqlPaused gh reserve with
  | some (.limited why reset) => return some (.limited why reset)
  | _ => return none

private def failure (e : GitHub.Error) (what : String) : Stop :=
  .failed s!"{what}: {e.message}" (e matches .definite _)

/-- Every further review of `p`, after those its page held. -/
def moreReviews (gh : GitHub.Client) (settings : Settings) (owner name : String)
    (p : Stats.PullReviews) : IO (Except Stop (Array Stats.Review × Nat)) := do
  let mut all := #[]
  let mut cost := 0
  let mut cursor := p.more
  while cursor.isSome do
    match ← gh.graphql Stats.reviewsQuery
        (Stats.reviewsVariables owner name p.number settings.reviewsPerPage cursor) with
    | .error (.rateLimited why) =>
      return .error (← limitedStop gh why ((← gh.graphqlRateLimit).map (·.resetAt)))
    | .error e => return .error (failure e s!"reading the reviews of {owner}/{name}#{p.number}")
    | .ok a =>
      if !a.errors.isEmpty then
        return .error (.failed s!"GitHub answered the reviews of {owner}/{name}#{p.number} in \
part: {"; ".intercalate a.errors.toList}" false)
      let some (rs, next) := Stats.morePageOf? owner name p.number p.author a.data
        | return .error (.failed s!"GitHub has no pull request {owner}/{name}#{p.number} the \
token can read" false)
      all := all ++ rs
      cost := cost + (Stats.rateOf a.data).cost
      -- A cursor that does not move would be read for ever.
      cursor := if next == cursor then none else next
  return .ok (all, cost)

/-- Whether `why` is GitHub saying the cursor it was given is not one it takes: in GitHub's own
    words, and not the proxy's, whose refusal may quote the document. -/
def badCursor (why : String) : Bool :=
  (why.splitOn "does not appear to be a valid cursor").length > 1 &&
    (why.splitOn "the GitHub proxy refused").length == 1

/-- The size of page the walk reads after a failure of a page of `size`, with how many of them
    cover it: 10, then 1, then `0` — one pull request without its reviews, to step past it. -/
def shrink (size : Nat) : Nat × Nat :=
  if size > 10 then (10, (size + 9) / 10) else if size > 1 then (1, size) else (0, 1)

/-- Failures in a row of one page, not refusals, after which a smaller page is read. -/
def failuresToShrink : Nat := 2

/-- `s` as a walk is started at `now`: from the top, down to where the last walk began or, for the
    backfill, to the horizon. -/
def startWalk (settings : Settings) (s : Stats.SyncState) (now : Int) : Stats.SyncState :=
  let horizon := Stats.windowSince now settings.horizonDays
  let until_ := match s.syncedThrough with
    | some t => if s.backfilled && t > horizon then t else horizon
    | none => horizon
  { s with cursor := none, walkUntil := some until_, walkTop := none
         , walkStartedAt := some (isoOfEpoch now) }

/-- Read the walk's next page of `owner/name` and keep it: the state after it, the reviews kept and
    what GitHub said of its rate limit. -/
def readPage (gh : GitHub.Client) (settings : Settings) (owner name : String)
    (s : Stats.SyncState) (now : Int) : IO (Except Stop (Stats.SyncState × Nat × Stats.Rate)) := do
  let some until_ := s.walkUntil | return .ok (s, 0, {})
  let size := s.pageSize.getD settings.pullsPerPage
  -- Stepping past a pull request GitHub would not answer for: it alone, without its reviews.
  let skip := size == 0
  match ← gh.graphql Stats.pullsQuery (Stats.pullsVariables owner name (if skip then 1 else size)
      (if skip then 0 else settings.reviewsPerPull) s.cursor) with
  | .error (.rateLimited why) =>
    return .error (← limitedStop gh why ((← gh.graphqlRateLimit).map (·.resetAt)))
  | .error e => return .error (failure e "reading the pull requests' reviews")
  | .ok a =>
    if !a.errors.isEmpty then
      return .error (.failed s!"GitHub answered the pull requests' reviews in part: \
{"; ".intercalate a.errors.toList}" false)
    let some page := Stats.pageOf? owner name a.data
      | return .error (.failed s!"GitHub has no repository {owner}/{name} the token can read" false)
    let mut reviews := if skip then #[] else page.pulls.flatMap (·.reviews)
    let mut cost := page.rate.cost
    for p in page.pulls do
      if skip || p.more.isNone then continue
      match ← moreReviews gh settings owner name p with
      | .error stop => return .error stop
      | .ok (rs, c) =>
        reviews := reviews ++ rs
        cost := cost + c
    Stats.saveReviews reviews (isoOfEpoch now)
    let top := s.walkTop <|> page.pulls[0]?.map (·.updatedAt)
    let oldest := page.pulls.back?.map (·.updatedAt)
    let reached := if s.backfilled then s.backfilledThrough else oldest <|> s.backfilledThrough
    let skipped := if skip then
        (s.skipped ++ page.pulls.map fun p => (p.number, p.updatedAt)).toList.reverse.take
          Stats.maxSkipped |>.reverse.toArray
      else s.skipped
    -- Back to the full size once the smaller pages covered the one that failed.
    let (pageSize, pageSizeLeft) := match s.pageSize with
      | some k => if k == 0 || s.pageSizeLeft ≤ 1 then (none, 0) else (some k, s.pageSizeLeft - 1)
      | none => (none, 0)
    let ok := { s with error := none, refused := false, failures := 0, retryAt := none
                     , resetAt := none, skipped, pageSize, pageSizeLeft }
    if page.next.isNone || oldest.all (· < until_) then
      -- The walk is done: everything updated up to its top is read.
      let s' := { ok with cursor := none, walkUntil := none, walkTop := none
                        , syncedThrough := top <|> s.syncedThrough
                        , syncedAt := some (isoOfEpoch now), backfilled := true
                        , backfilledThrough := if s.backfilled then s.backfilledThrough
                            else some until_ }
      return .ok (s', reviews.size, { page.rate with cost })
    return .ok ({ ok with cursor := page.next, walkTop := top, backfilledThrough := reached },
      reviews.size, { page.rate with cost })

/-- `s` after `stop`, at `now`, its pages of `full` pull requests: a rate limit waits for its
    reset; anything else waits longer with each failure in a row. A cursor GitHub no longer takes
    is dropped. A page that fails otherwise than by a refusal, `failuresToShrink` times in a row, is
    read again smaller (`shrink`), down to stepping past one pull request, which the state keeps. -/
def stopped (s : Stats.SyncState) (stop : Stop) (now : Int) (full : Nat := 50) :
    Stats.SyncState :=
  match stop with
  | .limited why reset => { s with error := some why, refused := false, resetAt := reset }
  | .failed why refused =>
    let failures := s.failures + 1
    let s := if s.cursor.isSome && badCursor why then
        { s with cursor := none, pageSize := none, pageSizeLeft := 0 }
      else if !refused && failures % failuresToShrink == 0 then
        let (k, left) := shrink (s.pageSize.getD full)
        { s with pageSize := some k, pageSizeLeft := left }
      else s
    { s with error := some why, refused, failures, resetAt := none
           , retryAt := some (isoOfEpoch (now + InboxSync.backoff failures)) }

/-- One pass of keeping the statistics, over every registered repository (see the module's
    comment). -/
def step (gh : GitHub.Client) (log : String → IO Unit) (settings : Settings) : IO Unit := do
  let mut budget := settings.pagesPerPass
  let mut rate : Option Stats.Rate := none
  for repo in ← Platform.listRepos do
    if budget == 0 then return
    let now ← nowEpoch
    let nowS := isoOfEpoch now
    let mut s ← Stats.findSync repo.owner repo.name
    if s.resetAt.any (nowS < ·) || s.retryAt.any (nowS < ·) then continue
    if !s.walking then
      if s.backfilled && !s.due &&
          s.syncedAt.any (· > isoOfEpoch (now - settings.everySeconds)) then
        continue
      s := { startWalk settings s now with due := false }
    let mut pages := 0
    let mut kept := 0
    let mut cost := 0
    while budget > 0 && s.walking do
      if let some stop ← paused gh settings.reserve rate now then
        Stats.saveSync (stopped s stop now settings.pullsPerPage)
        return
      match ← readPage gh settings repo.owner repo.name s now with
      | .ok (s', n, r) =>
        s := s'
        rate := some r
        budget := budget - 1
        pages := pages + 1
        kept := kept + n
        cost := cost + r.cost
        Stats.saveSync s
      | .error stop =>
        Stats.saveSync (stopped s stop now settings.pullsPerPage)
        if stop matches .limited _ _ then return
        break
    if pages > 0 then
      log s!"statistics: read {pages} page(s) of {repo.slug}'s pull requests, {kept} review(s) \
(GraphQL cost {cost}){if s.walking then "" else ", up to date"}"

end DiffReviewer.StatsSync