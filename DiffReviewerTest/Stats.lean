import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server

/-!
# Review statistics

Which reviews count — a bot's, one on the reviewer's own pull request, one of replies only, an
empty one and a pending one do not; the windows, whole days in UTC; each pull request reviewed
counted once; the ranking, ties sharing a rank, and the operator's place outside the first ten;
reviews kept once however often they are read; the sync against a fake GitHub — the backfill a
page at a time, resumed from the kept cursor, a pull request's further reviews, then only what
moved since — and a sync GitHub's proxy refuses, or its rate limit pauses, saying why through the
API.
-/

namespace DiffReviewerTest.Stats

/-- The operator, as GitHub spells them. -/
def me : String := "ChrisFlav"

def account (login : String) (bot := false) : Json :=
  .mkObj [("__typename", if bot then "Bot" else "User"), ("login", login)]

/-- A review node as `Stats.reviewFragment` reads it; `replies` are its comments, each a reply or
    not. -/
def reviewNode (id : Nat) (who : String) (at_ : String) (state := "APPROVED") (body := "LGTM")
    (bot := false) (replies : List Bool := []) (ghost := false) : Json :=
  .mkObj [("databaseId", id), ("state", state),
          ("submittedAt", if state == "PENDING" then Json.null else at_), ("body", body),
          ("author", if ghost then Json.null else account who bot),
          ("comments", .mkObj [("totalCount", replies.length),
            ("nodes", .arr (replies.map fun r => Json.mkObj [("replyTo",
              if r then Json.mkObj [("databaseId", (1 : Nat))] else .null)]).toArray)])]

def exclusionOf (n : Json) (author := "bob") : Option String := Stats.exclusion? n author

/-- What counts: a submitted review by a person on someone else's pull request, with something in
    it. The queries are reads, of fixed documents. -/
def reviewsAreClassified : Test := do
  let t := "2026-12-01T10:00:00Z"
  let commented (replies : List Bool) (body := "") :=
    reviewNode 1 "alice" t (state := "COMMENTED") (body := body) (replies := replies)
  let vars := Stats.pullsVariables "Acme" "Widgets" 50 50 none
  return checkEq (exclusionOf (reviewNode 1 "Alice" t)) none "an approval"
    ++ checkEq (exclusionOf (reviewNode 1 "alice" t (state := "CHANGES_REQUESTED"))) none
        "changes requested"
    ++ checkEq (exclusionOf (reviewNode 1 "alice" t (state := "DISMISSED"))) none "dismissed since"
    ++ checkEq (exclusionOf (reviewNode 1 "mathlib-bors" t (bot := true))) (some "bot")
        "a bot, by its type"
    ++ checkEq (exclusionOf (reviewNode 1 "dependabot[bot]" t)) (some "bot") "a bot, by its login"
    ++ checkEq (exclusionOf (reviewNode 1 "x" t (ghost := true))) (some "ghost")
        "a deleted account"
    ++ checkEq (exclusionOf (reviewNode 1 "Bob" t)) (some "own")
        "on the reviewer's own pull request"
    ++ checkEq (exclusionOf (commented [true])) (some "reply") "a reply in a thread"
    ++ checkEq (exclusionOf (commented [true, true])) (some "reply") "two replies"
    ++ checkEq (exclusionOf (commented [true] (body := "  \n"))) (some "reply")
        "a blank body is none"
    ++ checkEq (exclusionOf (commented [])) (some "empty") "nothing in it"
    ++ checkEq (exclusionOf (commented [false])) none "a new comment: a thread of its own"
    ++ checkEq (exclusionOf (commented [true, false])) none "a reply and a new comment"
    ++ checkEq (exclusionOf (commented [true] (body := "See above."))) none "a reply and a body"
    ++ check (Stats.reviewOf? "acme" "widgets" 7 "bob"
        (reviewNode 1 "alice" t (state := "PENDING"))).isNone "a pending review is not kept"
    ++ checkEq ((Stats.reviewOf? "acme" "widgets" 7 "bob" (reviewNode 9 "Alice" t)).map
        (fun r => (r.id, r.number, r.reviewer, r.submittedAt))) (some (9, 7, "alice", t))
        "kept, the login in lower case"
    ++ check (GitHub.graphqlQuery? Stats.pullsQuery).isSome "the pull requests' query is a query"
    ++ check (GitHub.graphqlQuery? Stats.reviewsQuery).isSome "and the reviews' query"
    ++ checkEq vars.compress
        "{\"cursor\":null,\"name\":\"widgets\",\"owner\":\"acme\",\"pulls\":50,\"reviews\":50}"
        "every value a variable, the repository in lower case"

/-- The epoch second of `s`. -/
def epoch (s : String) : Int := (epochOfIso? s).getD 0

def review (id number : Nat) (who at_ : String) (excluded : Option String := none)
    (state := "APPROVED") : Stats.Review :=
  { owner := "acme", name := "widgets", id, number, reviewer := who.toLower, state
  , submittedAt := at_, prAuthor := "bob", excluded }

def windowOf (j : Json) (id : String) : Json :=
  match j.getObjVal? "windows" >>= (·.getArr?) with
  | .ok ws => (ws.find? fun w => (w.getObjValAs? String "id").toOption == some id).getD .null
  | .error _ => .null

def natAt (j : Json) (path : List String) : Option Nat :=
  match path with
  | [] => j.getNat?.toOption
  | k :: rest => (j.getObjVal? k).toOption.bind (natAt · rest)

/-- Today is from midnight UTC; the last 7, 30 and 365 days end with today; a pull request
    reviewed twice is one; what is excluded is not counted, by anyone. -/
def windowsCountWholeDays : Test := withTempDb do
  let _ ← Platform.putRepo "acme" "widgets" {}
  let now := epoch "2026-12-13T15:00:00Z"
  Stats.saveReviews #[
    review 1 1 me "2026-12-13T00:00:00Z", review 2 1 me "2026-12-13T09:00:00Z",
    review 3 2 me "2026-12-12T23:59:59Z", review 4 3 me "2026-12-07T00:00:00Z",
    review 5 4 me "2026-12-06T23:59:59Z", review 6 5 me "2026-11-14T00:00:00Z",
    review 7 6 me "2026-11-13T23:59:59Z", review 8 7 me "2025-12-14T00:00:00Z",
    review 9 8 me "2025-12-13T23:59:59Z",
    review 10 1 "alice" "2026-12-13T10:00:00Z",
    review 11 9 "renovate" "2026-12-13T10:00:00Z" (excluded := some "bot"),
    review 12 9 me "2026-12-13T10:00:00Z" (excluded := some "reply")] "2026-12-13T15:00:00Z"
  let j ← Stats.repoJson "acme" "widgets" (some me) now
  let mine (w : String) := (natAt (windowOf j w) ["mine", "reviews"],
    natAt (windowOf j w) ["mine", "pulls"])
  let today := windowOf j "today"
  let days := (j.getObjValD "daily").getArr?.toOption.getD #[]
  let day (d : String) := days.find? fun x => (x.getObjValAs? String "date").toOption == some d
  return checkEq (mine "today") (some 2, some 1) "today: two reviews of one pull request"
    ++ checkEq (mine "7d") (some 4, some 3) "the last 7 days, from midnight six days ago"
    ++ checkEq (mine "30d") (some 6, some 5) "the last 30 days"
    ++ checkEq (mine "365d") (some 8, some 7) "the last 365 days"
    ++ checkEq (today.getObjValAs? String "since").toOption (some "2026-12-13T00:00:00Z")
        "today starts at midnight UTC"
    ++ checkEq ((windowOf j "7d").getObjValAs? String "since").toOption
        (some "2026-12-07T00:00:00Z") "seven days with today"
    ++ checkEq (natAt today ["total", "reviews"], natAt today ["total", "pulls"],
        natAt today ["total", "reviewers"]) (some 3, some 1, some 2)
        "everybody's: three reviews of one pull request by two, the bot and the reply not counted"
    ++ checkEq ((day "2026-12-13").map fun d => (natAt d ["reviews"], natAt d ["pulls"],
        natAt d ["allReviews"], natAt d ["allPulls"])) (some (some 2, some 1, some 3, some 1))
        "today's counts"
    ++ check (day "2025-12-13").isNone "a day before the widest window is not given"
    ++ checkEq (natAt j ["sync", "reviewsKept"]) (some 12) "every review kept, counted or not"

/-- Reviewers are ranked by reviews, ties by pull requests, then by login; a tie shares its rank
    and the next is skipped; the operator outside the first ten is shown, with their share. -/
def theOperatorOutsideTheTopTen : Test := do
  let others := (List.range 12).toArray.map fun i =>
    ({ login := s!"r{i}", reviews := 30 - i, pulls := 10 } : Stats.Count)
  let cs := others.push { login := "chrisflav", reviews := 3, pulls := 12 }
    |>.push { login := "tie", reviews := 30, pulls := 9 }
  let b := Stats.board cs .reviews (some "chrisflav")
  let byPulls := Stats.board cs .pulls (some "chrisflav")
  let total := cs.foldl (· + ·.reviews) 0
  let w := Stats.windowJson ⟨"7d", 7⟩ "2026-12-07T00:00:00Z" cs 40 (some "chrisflav")
  let meJ := (w.getObjValD "byReviews").getObjValD "me"
  return checkEq b.top.size 10 "the first ten"
    ++ checkEq (b.top.map (·.rank)).toList [1, 1, 3, 4, 5, 6, 7, 8, 9, 10] "a tie shares its rank"
    ++ checkEq ((b.top.extract 0 2).map (·.login)).toList ["r0", "tie"]
        "tied, more pull requests first"
    ++ checkEq (b.me.map (·.rank)) (some 14) "the operator, outside them"
    ++ checkEq (byPulls.me.map (·.rank)) (some 1) "first by pull requests"
    ++ checkEq (Stats.board cs .reviews (some "nobody")).me.isNone true "one who did not review"
    ++ checkEq (meJ.getObjValAs? Nat "rank").toOption (some 14) "through the API's shape"
    ++ checkEq (meJ.getObjVal? "reviewShare").toOption (some (Stats.share 3 total))
        "with their share"
    ++ checkEq (Stats.share 1 3).compress "0.3333" "a share to four places"
    ++ checkEq (Stats.share 1 0) Json.null "of nothing"

/-- A review read twice is one row, as last read. -/
def upsertsAreIdempotent : Test := withTempDb do
  let rs := #[review 1 1 "alice" "2026-12-01T00:00:00Z", review 2 1 me "2026-12-01T01:00:00Z"]
  Stats.saveReviews rs "2026-12-01T02:00:00Z"
  Stats.saveReviews rs "2026-12-01T03:00:00Z"
  let once ← Stats.reviewsOf "acme" "widgets"
  Stats.saveReviews #[review 1 1 "alice" "2026-12-01T00:00:00Z" (state := "DISMISSED")]
    "2026-12-01T04:00:00Z"
  let after ← Stats.reviewsOf "acme" "widgets"
  return checkEq once.size 2 "kept once"
    ++ checkEq after.size 2 "and again"
    ++ checkEq ((after.find? (·.id == 1)).map (·.state)) (some "DISMISSED") "as last read"

/-! ## The sync, against a fake GitHub -/

/-- GitHub's GraphQL over in-memory pull requests: each `(number, updatedAt, author, reviews)`.
    The pull requests' cursor is a key, as GitHub's is: the `updatedAt` and number of the last
    pull request given, so that one updated meanwhile moves above it and nothing below shifts. A
    pull request's reviews' cursor is an index. -/
structure Hub where
  pulls     : IO.Ref (Array (Nat × String × String × Array Json))
  /-- Each query asked: whether it was the pull requests' (or a pull request's reviews'), and its
      variables. -/
  queries   : IO.Ref (Array (Bool × Json))
  refuse    : IO.Ref (Option GitHub.Error)
  remaining : IO.Ref Nat
  /-- Pull requests whose reviews GitHub fails to answer: a page of them, with their reviews, is
      answered in part. -/
  broken    : IO.Ref (List Nat)

def Hub.new : IO Hub :=
  return { pulls := ← IO.mkRef #[], queries := ← IO.mkRef #[], refuse := ← IO.mkRef none
         , remaining := ← IO.mkRef 5000, broken := ← IO.mkRef [] }

private def pageInfo (more : Bool) (next : String) : Json :=
  .mkObj [("hasNextPage", more), ("endCursor", next)]

/-- Whether `a` comes before `b`, most recently updated first, then by number, highest first. -/
private def before (a b : String × Nat) : Bool := a.1 > b.1 || (a.1 == b.1 && a.2 > b.2)

def Hub.client (h : Hub) : GitHub.Client where
  listOpenPulls _ _ := return .ok #[]
  getPull _ _ _ := return .error (.definite "GitHub answered 404: Not Found")
  diff _ _ _ _ := return .ok ""
  listReviews _ _ _ := return .ok #[]
  postReview _ _ _ _ _ _ := return .error (.definite "GitHub answered 403: not here")
  graphql q vars := do
    let isPulls := q == Stats.pullsQuery
    h.queries.modify (·.push (isPulls, vars))
    if let some e ← h.refuse.get then return .error e
    let rate := Json.mkObj [("cost", (1 : Nat)), ("remaining", ← h.remaining.get),
                            ("resetAt", "2099-01-01T00:00:00Z")]
    let cursor := (vars.getObjValAs? String "cursor").toOption
    let m := (vars.getObjValAs? Nat "reviews").toOption.getD 100
    let ps : Array (Nat × String × String × Array Json) :=
      (← h.pulls.get).qsort fun a b => before (a.2.1, a.1) (b.2.1, b.1)
    if isPulls then
      let n := (vars.getObjValAs? Nat "pulls").toOption.getD 100
      let after : Array (Nat × String × String × Array Json) :=
        match cursor.map (·.splitOn "|") with
        | some [at_, num] => ps.filter fun (n', at', _) => before (at_, num.toNat!) (at', n')
        | _ => ps
      let page := after.extract 0 n
      let broken ← h.broken.get
      if m > 0 && page.any (broken.contains ·.1) then
        return .ok { data := .mkObj [("rateLimit", rate), ("repository", .mkObj
          [("pullRequests", .null)])], errors := #["Timeout"] }
      let nodes := page.map fun ((num, at_, author, rs) : Nat × String × String × Array Json) =>
        Json.mkObj [("number", num), ("updatedAt", at_), ("author", account author),
          ("reviews", .mkObj [("pageInfo", pageInfo (rs.size > m) (toString m)),
                              ("nodes", .arr (rs.extract 0 m))])]
      let next := match page.back? with
        | some (num, at_, _, _) => s!"{at_}|{num}"
        | none => cursor.getD ""
      return .ok { data := .mkObj [("rateLimit", rate), ("repository", .mkObj [("pullRequests",
        .mkObj [("pageInfo", pageInfo (after.size > n) next), ("nodes", .arr nodes)])])] }
    else
      let start := (cursor.bind (·.toNat?)).getD 0
      let num := (vars.getObjValAs? Nat "number").toOption.getD 0
      let some (_, _, _, rs) := ps.find? (·.1 == num)
        | return .ok { data := .mkObj [("repository", .mkObj [("pullRequest", .null)])] }
      return .ok { data := .mkObj [("rateLimit", rate), ("repository", .mkObj [("pullRequest",
        .mkObj [("reviews", .mkObj [("pageInfo", pageInfo (start + m < rs.size)
                                       (toString (start + m))),
                                    ("nodes", .arr (rs.extract start (start + m)))])])])] }

def settings : StatsSync.Settings :=
  { everySeconds := 3600, pagesPerPass := 1, pullsPerPage := 3, reviewsPerPull := 2
  , reviewsPerPage := 2, reserve := 10 }

def nowE : IO Int := return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- The ids of the reviews kept of `acme/widgets`, in order. -/
def keptIds : IO (List Nat) := do
  return ((← Stats.reviewsOf "acme" "widgets").map (·.id)).qsort (· < ·) |>.toList

/-- The backfill reads a page a pass, from the cursor kept, a pull request's further reviews with
    it, and stops at the horizon though GitHub has more; a pull request updated while it walks is
    read by the next walk. Then nothing until the next walk is due, which reads what moved since,
    going on past a page whose oldest pull request was updated exactly where it stops. -/
def theSyncWalksAndResumes : Test := withTempDb do
  let h ← Hub.new
  let gh := h.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  let now ← nowE
  let ago (minutes : Nat) : String := isoOfEpoch (now - minutes * 60)
  let day := 24 * 60
  let pr (n : Nat) (minutes : Nat) (rs : Array Json) := (n, ago minutes, "bob", rs)
  h.pulls.set #[
    pr 1 60 #[reviewNode 11 me (ago 60)],
    pr 2 120 #[reviewNode 21 "alice" (ago 120)],
    pr 3 180 #[reviewNode 31 me (ago 300), reviewNode 32 "alice" (ago 240),
               reviewNode 33 "carol" (ago 180)],
    pr 4 240 #[], pr 5 300 #[reviewNode 51 me (ago 300)], pr 6 360 #[],
    pr 7 420 #[reviewNode 71 "alice" (ago 420)],
    pr 8 (400 * day) #[reviewNode 81 me (ago (400 * day))],
    pr 9 (401 * day) #[reviewNode 91 me (ago (401 * day))],
    pr 10 (402 * day) #[reviewNode 101 me (ago (402 * day))],
    pr 11 (403 * day) #[reviewNode 111 me (ago (403 * day))]]
  StatsSync.step gh log settings
  let s1 ← Stats.findSync "acme" "widgets"
  let q1 ← h.queries.get
  -- #6, below the cursor, is reviewed and moves to the top while the backfill walks.
  h.pulls.modify (·.map fun p => if p.1 == 6 then pr 6 10 #[reviewNode 61 me (ago 10)] else p)
  -- Settings of a process of its own, as after a restart: only the database has the cursor.
  StatsSync.step gh log { settings with reviewsPerPage := 5 }
  let s2 ← Stats.findSync "acme" "widgets"
  let q2 ← h.queries.get
  StatsSync.step gh log settings
  let s3 ← Stats.findSync "acme" "widgets"
  let kept3 ← keptIds
  let n3 := (← h.queries.get).size
  StatsSync.step gh log settings
  let n4 := (← h.queries.get).size
  StatsSync.step gh log { settings with everySeconds := 0 }
  let s5 ← Stats.findSync "acme" "widgets"
  let q5 ← h.queries.get
  let kept5 ← keptIds
  -- #4 and #5 move; #0 is updated in the very second the last walk's newest was (#6's), and
  -- comes after it: the page ending at #6 is not where the walk stops.
  h.pulls.modify fun ps => (ps.map fun p =>
      if p.1 == 4 then pr 4 5 #[reviewNode 41 "alice" (ago 5)]
      else if p.1 == 5 then pr 5 7 (p.2.2.2.push (reviewNode 52 "alice" (ago 7))) else p)
    |>.push (pr 0 10 #[reviewNode 1 "alice" (ago 10)])
  StatsSync.step gh log { settings with everySeconds := 0, pagesPerPass := 5 }
  let s6 ← Stats.findSync "acme" "widgets"
  let n6 := (← h.queries.get).size
  let kept6 ← keptIds
  let cursorOf (q : Bool × Json) := (q.2.getObjVal? "cursor").toOption
  return checkEq (q1.map (·.1)).toList [true, false] "a page, and #3's further reviews"
    ++ checkEq (q1[1]?.bind fun q => (q.2.getObjValAs? Nat "number").toOption) (some 3)
        "asked of #3"
    ++ checkEq (q1[0]?.bind cursorOf) (some Json.null) "the backfill from the top"
    ++ checkEq s1.cursor (some s!"{ago 180}|3") "the cursor kept"
    ++ check (s1.walking && !s1.backfilled) "the backfill under way"
    ++ checkEq s1.backfilledThrough (some (ago 180)) "back as far as the page"
    ++ checkEq (q2.back?.bind cursorOf) (some (Json.str s!"{ago 180}|3"))
        "the next pass from the cursor kept"
    ++ checkEq s2.cursor (some s!"{ago 420}|7") "past #6, now above it"
    ++ check (!s3.walking && s3.backfilled) "the backfill done"
    ++ checkEq n3 (q2.size + 1) "at the horizon, with a page more on GitHub"
    ++ checkEq s3.syncedThrough (some (ago 60)) "through the newest when it began"
    ++ checkEq kept3 [11, 21, 31, 32, 33, 51, 71, 81, 91, 101]
        "the year's reviews and the page past it, not #6's moved above the cursor nor beyond"
    ++ checkEq n4 n3 "nothing asked until the next walk is due"
    ++ checkEq (q5.size - n4) 1 "the walk after: one page"
    ++ checkEq (q5.back?.bind cursorOf) (some Json.null) "from the top"
    ++ checkEq kept5 [11, 21, 31, 32, 33, 51, 61, 71, 81, 91, 101] "#6's review read by it"
    ++ checkEq s5.syncedThrough (some (ago 10)) "through the newest now"
    ++ checkEq (n6 - q5.size) 2 "a page ending where the walk stops, then one more"
    ++ check (!s6.walking) "and done"
    ++ checkEq kept6 [1, 11, 21, 31, 32, 33, 41, 51, 52, 61, 71, 81, 91, 101]
        "the one updated in the same second read"

/-- A page GitHub keeps failing to answer is read smaller every two failures, down to one pull
    request, which is then stepped past without its reviews and kept as stepped past; the walk
    goes on at the full size. -/
def aFailingPageIsSteppedPast : Test := withTempDb do
  let h ← Hub.new
  let gh := h.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  let now ← nowE
  let ago (minutes : Nat) : String := isoOfEpoch (now - minutes * 60)
  h.pulls.set ((List.range 5).toArray.map fun i =>
    (i + 1, ago (60 * (i + 1)), "bob", #[reviewNode (10 * (i + 1)) me (ago (60 * (i + 1)))]))
  h.broken.set [2]
  let pass : IO Stats.SyncState := do
    StatsSync.step gh log settings
    let s ← Stats.findSync "acme" "widgets"
    -- Not waiting out the backoff.
    Stats.saveSync { s with retryAt := none }
    return s
  let s1 ← pass
  let s2 ← pass
  let s3 ← pass
  let _ ← pass
  let s5 ← pass
  let s6 ← pass
  let s7 ← pass
  let qs ← h.queries.get
  let sizes := qs.toList.map fun q =>
    ((q.2.getObjValAs? Nat "pulls").toOption.getD 0,
     (q.2.getObjValAs? Nat "reviews").toOption.getD 0)
  return checkEq (s1.failures, s1.pageSize) (1, none) "a failure: the same page again"
    ++ checkEq s2.pageSize (some 1) "two: one pull request a page"
    ++ check (!s2.refused) "an answer in part is no refusal"
    ++ checkEq (s3.pageSize, s3.failures) (some 1, 0) "#1 alone read"
    ++ checkEq s5.pageSize (some 0) "#2 alone fails twice: stepped past"
    ++ checkEq (s6.skipped.map (·.1)).toList [2] "and kept as stepped past"
    ++ checkEq s6.pageSize none "the full size again"
    ++ check (!s7.walking && s7.backfilled) "the walk done"
    ++ checkEq sizes [(3, 2), (3, 2), (1, 2), (1, 2), (1, 2), (1, 0), (3, 2)]
        "three, three, one, one, one, one without its reviews, three"
    ++ checkEq (← keptIds) [10, 30, 40, 50] "every review but #2's"

/-- kleis refusing the query is kept with why and waited on; a rate limit under the reserve pauses
    until GitHub's reset; the API says both. -/
def aRefusedSyncSaysWhy : Test := withTempDb do
  let h ← Hub.new
  let gh := h.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  let _ ← Platform.putRepo "acme" "gadgets" {}
  let now ← nowE
  h.pulls.set #[(1, isoOfEpoch (now - 3600), "bob", #[reviewNode 11 me (isoOfEpoch now)])]
  h.refuse.set (some (.definite
    "the GitHub proxy refused the request (403): kleis: this query is not allowed"))
  StatsSync.step gh log { settings with pagesPerPass := 2 }
  let n1 := (← h.queries.get).size
  StatsSync.step gh log { settings with pagesPerPass := 2 }
  let n2 := (← h.queries.get).size
  let refused ← Stats.findSync "acme" "widgets"
  -- Allowed again, but under the reserve: a page read, then a pause.
  h.refuse.set none
  h.remaining.set 5
  Stats.saveSync { owner := "acme", name := "widgets" }
  Stats.saveSync { owner := "acme", name := "gadgets" }
  StatsSync.step gh log { settings with pagesPerPass := 2 }
  -- `acme/gadgets` first, as the repositories are listed.
  let limited ← Stats.findSync "acme" "widgets"
  let n3 := (← h.queries.get).size
  let svc0 ← DiffReviewerTest.Workers.services none none (← IO.mkRef #[])
  let svc : Workers.Services := { svc0 with limits := { svc0.limits with githubLogin := some me } }
  -- The refusal again, for the API to say.
  Stats.saveSync refused
  let st ← State.new cfg svc (clock := pure now)
  let r ← route st (req .get "/api/v1/stats")
  let repos := (bodyJson r).getObjValD "repos" |>.getArr? |>.toOption |>.getD #[]
  let repoNamed (n : String) :=
    repos.find? fun x => (x.getObjValAs? String "name").toOption == some n
  let syncOf (n : String) := (repoNamed n).map (·.getObjValD "sync")
  let gadgets := (repoNamed "gadgets").getD .null
  let refusedJ := (syncOf "widgets").getD .null
  return checkEq n1 2 "each repository asked once"
    ++ checkEq n2 n1 "and not again while it waits"
    ++ check (refused.error.any fun e => (e.splitOn "kleis: this query").length > 1)
        "the refusal kept, in the proxy's words"
    ++ check refused.refused "as a refusal"
    ++ checkEq refused.failures 1 "one failure"
    ++ check refused.retryAt.isSome "waiting"
    ++ checkEq (n3 - n2) 1 "one page read under the reserve"
    ++ check (limited.error.any fun e => (e.splitOn "paused until").length > 1)
        "the next repository paused"
    ++ check limited.walking "its walk still to do"
    ++ checkEq limited.resetAt (some "2099-01-01T00:00:00Z") "until GitHub's reset"
    ++ checkStatus r 200 "the statistics"
    ++ checkEq ((bodyJson r).getObjValAs? String "login").toOption (some "chrisflav")
        "the operator"
    ++ checkEq (refusedJ.getObjValAs? Bool "refused").toOption (some true) "the refusal said"
    ++ check ((refusedJ.getObjValAs? String "error").toOption.any
        fun e => (e.splitOn "kleis").length > 1) "with why"
    ++ checkEq ((gadgets.getObjValD "windows").getArr?.toOption.map
        (·.map (·.getObjValAs? String "id" |>.toOption.getD ""))) (some #["today", "7d", "30d",
        "365d"]) "the four windows"
    ++ checkEq (natAt (windowOf gadgets "today") ["mine", "reviews"]) (some 1)
        "the review read before the pause"

/-- A cursor GitHub says is not one it takes starts the walk again from the top, and only then:
    not the proxy's refusal quoting the document, nor any other failure. A refusal is not read
    smaller. A rate limit is no refusal. -/
def aBadCursorStartsAgain : Test := do
  let s : Stats.SyncState := { owner := "acme", name := "widgets", cursor := some "Y3Vyc29y"
                             , walkUntil := some "2026-01-01T00:00:00Z" }
  let bad := StatsSync.stopped s (.failed "GitHub answered the pull requests' reviews in part: \
`Y3Vyc29y` does not appear to be a valid cursor." false) 0
  let proxy := StatsSync.stopped s (.failed "reading the pull requests' reviews: the GitHub proxy \
refused the request (403): kleis: no rule for `$cursor: String` does not appear to be a valid \
cursor" true) 0
  let other := StatsSync.stopped s (.failed "GitHub answered 502" false) 0
  let refusedTwice := StatsSync.stopped { proxy with retryAt := none } (.failed "kleis" true) 0
  let limited := StatsSync.stopped { s with refused := true }
    (.limited "paused until 2099-01-01T00:00:00Z: …" (some "2099-01-01T00:00:00Z")) 0
  return checkEq bad.cursor none "dropped"
    ++ check bad.walking "the walk still under way, down to where it stops"
    ++ checkEq proxy.cursor (some "Y3Vyc29y") "the proxy's refusal keeps it"
    ++ checkEq other.cursor (some "Y3Vyc29y") "kept"
    ++ checkEq other.retryAt (some (isoOfEpoch 60)) "waiting a minute"
    ++ checkEq refusedTwice.pageSize none "a refusal twice: not read smaller"
    ++ check (!limited.refused) "a rate limit is no refusal"
    ++ checkEq (StatsSync.shrink 50) (10, 5) "fifty: ten, five times"
    ++ checkEq (StatsSync.shrink 10) (1, 10) "ten: one, ten times"
    ++ checkEq (StatsSync.shrink 1) (0, 1) "one: stepped past"

def all : List (String × Test) :=
  [("reviewsAreClassified", reviewsAreClassified),
   ("windowsCountWholeDays", windowsCountWholeDays),
   ("theOperatorOutsideTheTopTen", theOperatorOutsideTheTopTen),
   ("upsertsAreIdempotent", upsertsAreIdempotent),
   ("theSyncWalksAndResumes", theSyncWalksAndResumes),
   ("aFailingPageIsSteppedPast", aFailingPageIsSteppedPast),
   ("aRefusedSyncSaysWhy", aRefusedSyncSaysWhy),
   ("aBadCursorStartsAgain", aBadCursorStartsAgain)]

end DiffReviewerTest.Stats