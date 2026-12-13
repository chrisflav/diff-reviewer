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
    way moves to the top, before its cursor: the next walk reads it.
  * **Restartable.** The walk's cursor is kept after each page, once the page and every further
    review of its pull requests are kept: a pass cut short — by a restart, a rate limit or a failure
    — reads the page again, and nothing is lost or counted twice. A cursor GitHub no longer takes
    starts the walk again from the top, still down to where it stops.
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
  everySeconds   : Nat := 6 * 3600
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

/-- Whether `e` says the cursor it was given is not one GitHub takes. -/
def badCursor (why : String) : Bool := (why.toLower.splitOn "cursor").length > 1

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
  match ← gh.graphql Stats.pullsQuery
      (Stats.pullsVariables owner name settings.pullsPerPage settings.reviewsPerPull s.cursor) with
  | .error (.rateLimited why) =>
    return .error (← limitedStop gh why ((← gh.graphqlRateLimit).map (·.resetAt)))
  | .error e => return .error (failure e "reading the pull requests' reviews")
  | .ok a =>
    if !a.errors.isEmpty then
      return .error (.failed s!"GitHub answered the pull requests' reviews in part: \
{"; ".intercalate a.errors.toList}" false)
    let some page := Stats.pageOf? owner name a.data
      | return .error (.failed s!"GitHub has no repository {owner}/{name} the token can read" false)
    let mut reviews := page.pulls.flatMap (·.reviews)
    let mut cost := page.rate.cost
    for p in page.pulls do
      if p.more.isNone then continue
      match ← moreReviews gh settings owner name p with
      | .error stop => return .error stop
      | .ok (rs, c) =>
        reviews := reviews ++ rs
        cost := cost + c
    Stats.saveReviews reviews (isoOfEpoch now)
    let top := s.walkTop <|> page.pulls[0]?.map (·.updatedAt)
    let oldest := page.pulls.back?.map (·.updatedAt)
    let reached := if s.backfilled then s.backfilledThrough else oldest <|> s.backfilledThrough
    let ok := { s with error := none, refused := false, failures := 0, retryAt := none
                     , resetAt := none }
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

/-- `s` after `stop`, at `now`: a rate limit waits for its reset; anything else waits longer with
    each failure in a row, and a cursor GitHub no longer takes is dropped. -/
def stopped (s : Stats.SyncState) (stop : Stop) (now : Int) : Stats.SyncState :=
  match stop with
  | .limited why reset => { s with error := some why, resetAt := reset }
  | .failed why refused =>
    let s := if s.cursor.isSome && badCursor why then { s with cursor := none } else s
    { s with error := some why, refused, failures := s.failures + 1, resetAt := none
           , retryAt := some (isoOfEpoch (now + InboxSync.backoff (s.failures + 1))) }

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
      if s.backfilled && s.syncedAt.any (· > isoOfEpoch (now - settings.everySeconds)) then
        continue
      s := startWalk settings s now
    let mut pages := 0
    let mut kept := 0
    let mut cost := 0
    while budget > 0 && s.walking do
      if let some stop ← paused gh settings.reserve rate now then
        Stats.saveSync (stopped s stop now)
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
        Stats.saveSync (stopped s stop now)
        if stop matches .limited _ _ then return
        break
    if pages > 0 then
      log s!"statistics: read {pages} page(s) of {repo.slug}'s pull requests, {kept} review(s) \
(GraphQL cost {cost}){if s.walking then "" else ", up to date"}"

end DiffReviewer.StatsSync