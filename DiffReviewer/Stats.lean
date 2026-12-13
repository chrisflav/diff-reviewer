import Lean.Data.Json
import DiffReviewer.Platform
import DiffReviewer.GitHub

open Lean (Json JsonNumber)

/-!
# Review statistics

How many pull request reviews the operator (`DIFF_REVIEWER_GITHUB_LOGIN`) submitted on each
registered repository, and on how many pull requests, beside everybody else's: from GitHub's own
record of the repository's reviews, whatever wrote them, not only those the platform posted.

  * **What is kept** (`Review`, `Store.PrReviewRow`). Every review GitHub lists on a pull request of
    the repository updated in the last year, and since: its id, the pull request, the reviewer,
    its state and when it was submitted. They are read by `DiffReviewer.StatsSync` through one
    GraphQL query of the pull requests by `updatedAt` (`pullsQuery`), and one of a pull request's
    further reviews (`reviewsQuery`), and kept by GitHub's id of the review: one read again is
    the same row.
  * **What counts** (`exclusion?`). A review submitted, approving, requesting changes, commenting
    or dismissed since. Not a pending one, which only its author sees and GitHub does not date. Not
    a bot's (`__typename` `Bot`, or a login ending `[bot]`), nor one by a deleted account, nor one
    on the reviewer's own pull request (an author answering in a thread makes one). Not one that is
    only replies in threads — commenting, no body, every comment a reply — as the inbox has it:
    GitHub makes one of each reply, and a discussion would count as many reviews as it has
    answers. Nor one with nothing in it: commenting, no body, no comment. A review of a single
    new comment counts: it opened a thread. One not counted is kept, with why.
  * **What is counted** (`repoJson`). Over windows of whole days in UTC — today, the last 7, 30 and
    365 days, each ending now and starting at midnight — the operator's reviews and the pull
    requests they reviewed, each once however many times; everybody's, the reviews and the pull
    requests anyone reviewed; and the reviewers ranked by reviews and by pull requests, the first
    10 and the operator wherever they are, each with their share. A day's counts, for the last 365
    days, the operator's and everybody's.
-/

namespace DiffReviewer.Stats

/-! ## What is read -/

/-- The fields read of each review. -/
def reviewFragment : String :=
"fragment review on PullRequestReview {
  databaseId state submittedAt body
  author { __typename login }
  comments(first: 10) { totalCount nodes { replyTo { databaseId } } }
}"

/-- The query of a page of a repository's pull requests, most recently updated first, after
    `$cursor` (none: the first page), with each one's first reviews, and of what the query cost;
    its variables are `pullsVariables`. A read, never a mutation, and a fixed document: kleis's
    `diff-reviewer-poster` grant allows it token by token, and a change to it needs the grant
    changed with it. -/
def pullsQuery : String :=
"query($owner: String!, $name: String!, $pulls: Int!, $reviews: Int!, $cursor: String) {
  rateLimit { cost remaining resetAt }
  repository(owner: $owner, name: $name) {
    pullRequests(first: $pulls, after: $cursor, orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number updatedAt
        author { __typename login }
        reviews(first: $reviews) {
          pageInfo { hasNextPage endCursor }
          nodes { ...review }
        }
      }
    }
  }
}
" ++ reviewFragment

/-- The query of a page of one pull request's reviews after `$cursor`: those `pullsQuery` had no
    room for. Its variables are `reviewsVariables`. -/
def reviewsQuery : String :=
"query($owner: String!, $name: String!, $number: Int!, $reviews: Int!, $cursor: String) {
  rateLimit { cost remaining resetAt }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviews(first: $reviews, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes { ...review }
      }
    }
  }
}
" ++ reviewFragment

private def cursorJson : Option String → Json
  | some c => .str c
  | none => .null

def pullsVariables (owner name : String) (pulls reviews : Nat) (cursor : Option String) : Json :=
  .mkObj [("owner", owner.toLower), ("name", name.toLower), ("pulls", pulls),
          ("reviews", reviews), ("cursor", cursorJson cursor)]

def reviewsVariables (owner name : String) (number reviews : Nat) (cursor : Option String) :
    Json :=
  .mkObj [("owner", owner.toLower), ("name", name.toLower), ("number", number),
          ("reviews", reviews), ("cursor", cursorJson cursor)]

/-- A review as kept. -/
structure Review where
  owner       : String
  name        : String
  id          : Nat
  number      : Nat
  /-- In lower case; empty for a deleted account. -/
  reviewer    : String
  state       : String
  submittedAt : String
  /-- The pull request's author, in lower case. -/
  prAuthor    : String
  /-- Why it is not counted (`exclusion?`); none when it is. -/
  excluded    : Option String := none
  deriving Repr, BEq, Inhabited

private def str? (j : Json) (k : String) : Option String := (j.getObjValAs? String k).toOption

private def nat? (j : Json) (k : String) : Option Nat := (j.getObjValAs? Nat k).toOption

private def nodes (j : Json) (k : String) : Array Json :=
  match j.getObjVal? k >>= (·.getObjVal? "nodes") >>= (·.getArr?) with
  | .ok ns => ns
  | .error _ => #[]

/-- The login of the account at `k` of `j`, in lower case, and whether it is a bot's; an account
    GitHub no longer has is `("", false)`. -/
def accountOf (j : Json) (k : String) : String × Bool :=
  match j.getObjVal? k with
  | .ok a@(.obj _) =>
    let login := ((str? a "login").getD "").toLower
    (login, str? a "__typename" == some "Bot" || login.endsWith "[bot]")
  | _ => ("", false)

/-- Why review node `n` of a pull request by `prAuthor` is not counted, if it is not: `bot`,
    `ghost` (a deleted account), `own` (on the reviewer's own pull request), `reply` (only replies
    in threads) or `empty` (commenting, with no body and no comment). -/
def exclusion? (n : Json) (prAuthor : String) : Option String :=
  let (who, bot) := accountOf n "author"
  if bot then some "bot"
  else if who.isEmpty then some "ghost"
  else if !prAuthor.isEmpty && who == prAuthor then some "own"
  else
    let cs := (n.getObjVal? "comments").toOption.getD .null
    let read := nodes n "comments"
    let total := (nat? cs "totalCount").getD read.size
    if str? n "state" != some "COMMENTED" || !((str? n "body").getD "").trimAscii.isEmpty then none
    else if total == 0 then some "empty"
    -- Of more comments than were read, the first 10 all replies: replies, as one of fewer.
    else if read.size > 0 &&
        read.all (fun c => (c.getObjVal? "replyTo").toOption.any (· != .null)) then some "reply"
    else none

/-- Review node `n` of pull request `number` by `prAuthor`, as kept; none for one still pending,
    which GitHub does not date. -/
def reviewOf? (owner name : String) (number : Nat) (prAuthor : String) (n : Json) :
    Option Review := do
  let id ← nat? n "databaseId"
  let state ← str? n "state"
  guard (state != "PENDING")
  let submittedAt ← str? n "submittedAt"
  return { owner, name, id, number, reviewer := (accountOf n "author").1, state, submittedAt
         , prAuthor, excluded := exclusion? n prAuthor }

/-- What a query said of GitHub's rate limit: its cost, the points left and when they reset. -/
structure Rate where
  cost      : Nat := 0
  remaining : Option Nat := none
  resetAt   : Option String := none
  deriving Repr, Inhabited

def rateOf (data : Json) : Rate :=
  match data.getObjVal? "rateLimit" with
  | .ok r => { cost := (nat? r "cost").getD 0, remaining := nat? r "remaining"
             , resetAt := str? r "resetAt" }
  | .error _ => {}

/-- Where a connection goes on from, if GitHub has more of it. -/
def nextOf (conn : Json) : Option String := do
  let p ← (conn.getObjVal? "pageInfo").toOption
  guard ((p.getObjValAs? Bool "hasNextPage").toOption == some true)
  str? p "endCursor"

/-- A pull request of a page of `pullsQuery`. -/
structure PullReviews where
  number    : Nat
  updatedAt : String
  author    : String
  reviews   : Array Review
  /-- Where its reviews go on from, when it has more than were read. -/
  more      : Option String := none
  deriving Repr, Inhabited

/-- A page of `pullsQuery`. -/
structure Page where
  pulls : Array PullReviews
  /-- Where the pull requests go on from; none on the last page. -/
  next  : Option String
  rate  : Rate
  deriving Repr, Inhabited

/-- The page `data`, `pullsQuery`'s answer for `owner/name`, says; none when it says none. -/
def pageOf? (owner name : String) (data : Json) : Option Page := do
  let conn ← (data.getObjVal? "repository" >>= (·.getObjVal? "pullRequests")).toOption
  let pulls ← (conn.getObjVal? "nodes" >>= (·.getArr?)).toOption
  let pulls ← pulls.mapM fun p => do
    let number ← nat? p "number"
    let updatedAt ← str? p "updatedAt"
    let author := (accountOf p "author").1
    let rs := (p.getObjVal? "reviews").toOption.getD .null
    return { number, updatedAt, author, more := nextOf rs
           , reviews := (nodes p "reviews").filterMap (reviewOf? owner name number author) }
  return { pulls, next := nextOf conn, rate := rateOf data }

/-- The reviews `data`, `reviewsQuery`'s answer for pull request `number` by `author`, gives, and
    where they go on from; none when it says none. -/
def morePageOf? (owner name : String) (number : Nat) (author : String) (data : Json) :
    Option (Array Review × Option String) := do
  let pr ← (data.getObjVal? "repository" >>= (·.getObjVal? "pullRequest")).toOption
  let rs ← (pr.getObjVal? "reviews").toOption
  let ns ← (rs.getObjVal? "nodes" >>= (·.getArr?)).toOption
  return (ns.filterMap (reviewOf? owner name number author), nextOf rs)

/-! ## The store -/

open Db.Query.DSL

def Review.toRow (r : Review) (now : String) : Store.PrReviewRow :=
  { owner := r.owner, name := r.name, review_id := r.id, number := r.number
  , reviewer := r.reviewer, state := r.state, submitted_at := r.submittedAt
  , pr_author := r.prAuthor, excluded := r.excluded, synced_at := now }

/-- Keep `rs`, read at `now`, in one transaction: a review kept already is written over. -/
def saveReviews (rs : Array Review) (now : String) : IO Unit :=
  Store.transact do
    for r in rs do HasModel.save (r.toRow now)

/-- The reviews kept of `owner/name`. -/
def reviewsOf (owner name : String) : IO (Array Review) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let r ← from Store.PrReviewRow
    guard r.owner = owner
    guard r.name = name
    select r
  return rows.map fun r =>
    { owner := r.owner, name := r.name, id := r.review_id.toNat, number := r.number.toNat
    , reviewer := r.reviewer, state := r.state, submittedAt := r.submitted_at
    , prAuthor := r.pr_author, excluded := r.excluded }

/-- How far the sync has got with one repository (`Store.StatsSyncRow`). -/
structure SyncState where
  owner            : String
  name             : String
  cursor           : Option String := none
  walkUntil        : Option String := none
  walkTop          : Option String := none
  walkStartedAt    : Option String := none
  backfilled       : Bool := false
  backfilledThrough : Option String := none
  syncedThrough    : Option String := none
  syncedAt         : Option String := none
  error            : Option String := none
  refused          : Bool := false
  resetAt          : Option String := none
  failures         : Nat := 0
  retryAt          : Option String := none
  due              : Bool := false
  pageSize         : Option Nat := none
  pageSizeLeft     : Nat := 0
  /-- The pull requests stepped past, `(number, updatedAt)`, oldest first. -/
  skipped          : Array (Nat × String) := #[]
  deriving Repr, Inhabited

/-- The most pull requests stepped past that are kept. -/
def maxSkipped : Nat := 100

def skippedOfRaw (raw : Option String) : Array (Nat × String) :=
  match raw.bind (Json.parse · |>.toOption) |>.bind (·.getArr?.toOption) with
  | some xs => xs.filterMap fun x => do
      return (← nat? x "number", ← str? x "updatedAt")
  | none => #[]

def skippedJson (xs : Array (Nat × String)) : Json :=
  .arr (xs.map fun (n, t) => .mkObj [("number", n), ("updatedAt", t)])

/-- Whether a walk is under way. -/
def SyncState.walking (s : SyncState) : Bool := s.walkUntil.isSome

def findSync (owner name : String) : IO SyncState := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let s ← from Store.StatsSyncRow
    guard s.owner = owner
    guard s.name = name
    select s
  return match rows[0]? with
    | some r => { owner, name, cursor := r.cursor, walkUntil := r.walk_until
                , walkTop := r.walk_top, walkStartedAt := r.walk_started_at
                , backfilled := r.backfilled, backfilledThrough := r.backfilled_through
                , syncedThrough := r.synced_through, syncedAt := r.synced_at, error := r.error
                , refused := r.refused, resetAt := r.reset_at, failures := r.failures.toNat
                , retryAt := r.retry_at, due := r.due, pageSize := r.page_size.map (·.toNat)
                , pageSizeLeft := r.page_size_left.toNat, skipped := skippedOfRaw r.skipped }
    | none => { owner, name }

def saveSync (s : SyncState) : IO Unit := do
  let now ← nowIso
  Store.run <| HasModel.save
    ({ owner := s.owner, name := s.name, cursor := s.cursor, walk_until := s.walkUntil
     , walk_top := s.walkTop, walk_started_at := s.walkStartedAt, backfilled := s.backfilled
     , backfilled_through := s.backfilledThrough, synced_through := s.syncedThrough
     , synced_at := s.syncedAt, error := s.error, refused := s.refused, reset_at := s.resetAt
     , failures := s.failures, retry_at := s.retryAt, due := s.due
     , page_size := s.pageSize.map Int.ofNat, page_size_left := s.pageSizeLeft
     , skipped := if s.skipped.isEmpty then none else some (skippedJson s.skipped).compress
     , updated_at := now } : Store.StatsSyncRow)

/-- Ask for a walk of `owner/name` at the next pass, its period up or not: the platform posted a
    review there. One under way is followed by another. -/
def syncSoon (owner name : String) : IO Unit := do
  saveSync { (← findSync owner name) with due := true }

private def optJson : Option String → Json
  | some s => .str s
  | none => .null

def SyncState.toJson (s : SyncState) (kept : Nat) : Json :=
  .mkObj [("syncedAt", optJson s.syncedAt), ("syncedThrough", optJson s.syncedThrough),
          ("backfilled", s.backfilled), ("backfilledThrough", optJson s.backfilledThrough),
          ("walking", s.walking), ("walkStartedAt", optJson s.walkStartedAt),
          ("walkUntil", optJson s.walkUntil), ("error", optJson s.error),
          ("refused", s.refused), ("resetAt", optJson s.resetAt),
          ("retryAt", optJson s.retryAt), ("reviewsKept", kept),
          ("skipped", skippedJson s.skipped)]

/-! ## What is counted -/

/-- A window of the statistics: the last `days` days in UTC, today the last of them. -/
structure Window where
  id   : String
  days : Nat
  deriving Repr, BEq

def windows : List Window := [⟨"today", 1⟩, ⟨"7d", 7⟩, ⟨"30d", 30⟩, ⟨"365d", 365⟩]

/-- Days of the daily counts: the widest window's. -/
def seriesDays : Nat := 365

/-- When window `days` starts, `now` in it: midnight UTC, `days - 1` days before today's. -/
def windowSince (now : Int) (days : Nat) : String :=
  isoOfEpoch (now - now % 86400 - ((days : Int) - 1) * 86400)

/-- A reviewer's reviews and the pull requests they reviewed, in one window. -/
structure Count where
  login   : String
  reviews : Nat
  pulls   : Nat
  deriving Repr, BEq, Inhabited

/-- What reviewers are ranked by: their reviews, or the pull requests they reviewed. -/
inductive By where
  | reviews
  | pulls
  deriving Repr, BEq

/-- `c`'s key under `b`: what it is ranked by, then what breaks a tie. -/
def Count.key (b : By) (c : Count) : Nat × Nat :=
  match b with
  | .reviews => (c.reviews, c.pulls)
  | .pulls => (c.pulls, c.reviews)

/-- A reviewer's place: ranked with ties sharing a rank, the next rank after them skipped
    (`1, 2, 2, 4`). -/
structure Entry where
  rank    : Nat
  login   : String
  reviews : Nat
  pulls   : Nat
  deriving Repr, BEq, Inhabited

/-- `cs` ranked by `b`: most first; tied by `b`, by the other count, then by login, all sharing
    the rank of the first of them. -/
def ranked (cs : Array Count) (b : By) : Array Entry := Id.run do
  let sorted := cs.qsort fun x y =>
    let (x1, x2) := x.key b
    let (y1, y2) := y.key b
    x1 > y1 || (x1 == y1 && (x2 > y2 || (x2 == y2 && x.login < y.login)))
  let mut out : Array Entry := #[]
  -- The last one's count ranked by, and its rank.
  let mut prev : Option (Nat × Nat) := none
  for (c, i) in sorted.zipIdx do
    let rank := match prev with
      | some (k, r) => if k == (c.key b).1 then r else i + 1
      | none => 1
    prev := some ((c.key b).1, rank)
    out := out.push { rank, login := c.login, reviews := c.reviews, pulls := c.pulls }
  return out

/-- The places shown: the first `n`, and the operator's wherever they are, if they reviewed. -/
structure Board where
  top : Array Entry
  me  : Option Entry
  deriving Repr, Inhabited

/-- How many places a board shows. -/
def boardSize : Nat := 10

def board (cs : Array Count) (b : By) (me : Option String) (n : Nat := boardSize) : Board :=
  let all := ranked cs b
  { top := all.extract 0 n, me := me.bind fun m => all.find? (·.login == m) }

/-- `a / b` to four places, as a JSON number; `null` when `b` is `0`. -/
def share (a b : Nat) : Json :=
  if b == 0 then .null else .num ⟨((a * 10000 + b / 2) / b : Nat), 4⟩

/-- Everybody's reviews and reviewed pull requests in a window, and how many reviewed. -/
structure Totals where
  reviews   : Nat
  pulls     : Nat
  reviewers : Nat
  deriving Repr, BEq, Inhabited

def Entry.toJson (e : Entry) (t : Totals) : Json :=
  .mkObj [("rank", e.rank), ("login", e.login), ("reviews", e.reviews), ("pulls", e.pulls),
          ("reviewShare", share e.reviews t.reviews), ("pullShare", share e.pulls t.pulls)]

def Board.toJson (b : Board) (t : Totals) : Json :=
  .mkObj [("top", .arr (b.top.map (·.toJson t))),
          ("me", match b.me with | some e => e.toJson t | none => .null)]

/-- One window of a repository's statistics, as the API answers it. -/
def windowJson (w : Window) (since : String) (cs : Array Count) (pulls : Nat)
    (me : Option String) : Json :=
  let t : Totals := { reviews := cs.foldl (· + ·.reviews) 0, pulls, reviewers := cs.size }
  let mine := (me.bind fun m => cs.find? (·.login == m)).getD default
  .mkObj [("id", w.id), ("days", w.days), ("since", since),
          ("mine", .mkObj [("reviews", mine.reviews), ("pulls", mine.pulls)]),
          ("total", .mkObj [("reviews", t.reviews), ("pulls", t.pulls),
                            ("reviewers", t.reviewers)]),
          ("byReviews", (board cs .reviews me).toJson t),
          ("byPulls", (board cs .pulls me).toJson t)]

/-- A day's counts: the operator's reviews and reviewed pull requests, and everybody's. -/
structure Day where
  date       : String
  reviews    : Nat
  pulls      : Nat
  allReviews : Nat
  allPulls   : Nat
  deriving Repr, BEq, Inhabited

def Day.toJson (d : Day) : Json :=
  .mkObj [("date", d.date), ("reviews", d.reviews), ("pulls", d.pulls),
          ("allReviews", d.allReviews), ("allPulls", d.allPulls)]

/-- The rows of `sql` with text parameters `params` (`?1`, `?2`, … in order), each its first
    `cols` columns as text; `NULL` as the empty string. -/
private def rowsOf (sql : String) (params : Array String) (cols : Nat) :
    Sqlite.M (Array (Array String)) := do
  let db ← read
  let stmt ← db.prepare sql
  for (p, i) in params.zipIdx do stmt.bindText (Int32.ofNat (i + 1)) p
  let mut out := #[]
  while ← stmt.step do
    let mut row := #[]
    for c in [0:cols] do row := row.push (← stmt.columnText (Int32.ofNat c))
    out := out.push row
  return out

private def natAt (row : Array String) (i : Nat) : Nat := (row[i]?.bind (·.toNat?)).getD 0

/-- What a repository's statistics are made of, read in one go: each reviewer's counts per window
    (in the order of `sinces`), the pull requests anyone reviewed per window, the operator's and
    everybody's counts per day since `seriesSince`, and how many reviews are kept. -/
structure Raw where
  counts : Array (Array Count)
  pulls  : Array Nat
  days   : Array Day
  kept   : Nat
  deriving Inhabited

/-- Read `Raw` of `owner/name` for windows starting at `sinces`, the widest last. -/
def readRaw (owner name : String) (me : Option String) (sinces : Array String)
    (seriesSince : String) : IO Raw := Store.run do
  let k := sinces.size
  let widest := s!"?{k}"
  let per (i : Nat) := s!"SUM(submitted_at >= ?{i + 1}), \
COUNT(DISTINCT CASE WHEN submitted_at >= ?{i + 1} THEN number END)"
  let scope := s!"FROM pr_review WHERE owner = ?{k + 1} AND name = ?{k + 2} \
AND excluded IS NULL AND submitted_at >= {widest}"
  let cols := ", ".intercalate ((List.range k).map per)
  let byReviewer ← rowsOf s!"SELECT reviewer, {cols} {scope} GROUP BY reviewer"
    (sinces ++ #[owner, name]) (1 + 2 * k)
  let counts := (List.range k).toArray.map fun i => byReviewer.filterMap fun row =>
    let c : Count := { login := row[0]?.getD "", reviews := natAt row (1 + 2 * i)
                     , pulls := natAt row (2 + 2 * i) }
    if c.reviews == 0 then none else some c
  let pullCols := ", ".intercalate ((List.range k).map fun i =>
    s!"COUNT(DISTINCT CASE WHEN submitted_at >= ?{i + 1} THEN number END)")
  let pullsRow ← rowsOf s!"SELECT {pullCols} {scope}" (sinces ++ #[owner, name]) k
  let pulls := (List.range k).toArray.map (natAt (pullsRow[0]?.getD #[]))
  let days ← rowsOf "SELECT substr(submitted_at, 1, 10) AS day, SUM(reviewer = ?3), \
COUNT(DISTINCT CASE WHEN reviewer = ?3 THEN number END), COUNT(*), COUNT(DISTINCT number) \
FROM pr_review WHERE owner = ?1 AND name = ?2 AND excluded IS NULL AND submitted_at >= ?4 \
GROUP BY day ORDER BY day" #[owner, name, me.getD "", seriesSince] 5
  let days := days.map fun row =>
    { date := row[0]?.getD "", reviews := natAt row 1, pulls := natAt row 2
    , allReviews := natAt row 3, allPulls := natAt row 4 }
  let keptRow ← rowsOf "SELECT COUNT(*) FROM pr_review WHERE owner = ?1 AND name = ?2"
    #[owner, name] 1
  return { counts, pulls, days, kept := natAt (keptRow[0]?.getD #[]) 0 }

/-- The statistics of `owner/name` at `now` for operator `me`, as the API answers them, with how
    far the sync has got. -/
def repoJson (owner name : String) (me : Option String) (now : Int) : IO Json := do
  let me := me.map String.toLower
  let sinces := (windows.map fun w => windowSince now w.days).toArray
  let seriesSince := windowSince now seriesDays
  let raw ← readRaw owner name me sinces seriesSince
  let ws := windows.toArray.zipIdx.map fun (w, i) =>
    windowJson w (sinces[i]?.getD "") (raw.counts[i]?.getD #[]) (raw.pulls[i]?.getD 0) me
  let sync ← findSync owner name
  return .mkObj [("owner", owner), ("name", name), ("windows", .arr ws),
                 ("daily", .arr (raw.days.map (·.toJson))), ("sync", sync.toJson raw.kept)]

/-- `GET /api/v1/stats`: every registered repository's statistics at `now`, for operator `me`;
    `syncOn` whether the workers keep them. -/
def statsJson (me : Option String) (now : Int) (syncOn : Bool := true) : IO Json := do
  let mut repos := #[]
  for repo in ← Platform.listRepos do
    repos := repos.push (← repoJson repo.owner repo.name me now)
  let fields : List (String × Json) :=
    [("login", optJson (me.map String.toLower)), ("now", isoOfEpoch now), ("timeZone", "UTC"),
     ("today", (windowSince now 1).take 10 |>.toString), ("syncOn", syncOn),
     ("repos", .arr repos)]
  return .mkObj <| fields ++ match me with
    | some _ => []
    | none => [("note", Json.str "DIFF_REVIEWER_GITHUB_LOGIN is not set: there is nobody's \
reviews to count as yours, and everybody's are shown")]

end DiffReviewer.Stats