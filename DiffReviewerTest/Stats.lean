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
    A cursor is the index to go on from. -/
structure Hub where
  pulls     : IO.Ref (Array (Nat × String × String × Array Json))
  /-- Each query asked: whether it was the pull requests' (or a pull request's reviews'), and its
      variables. -/
  queries   : IO.Ref (Array (Bool × Json))
  refuse    : IO.Ref (Option GitHub.Error)
  remaining : IO.Ref Nat

def Hub.new : IO Hub :=
  return { pulls := ← IO.mkRef #[], queries := ← IO.mkRef #[], refuse := ← IO.mkRef none
         , remaining := ← IO.mkRef 5000 }

private def pageInfo (more : Bool) (next : Nat) : Json :=
  .mkObj [("hasNextPage", more), ("endCursor", toString next)]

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
    let start := ((vars.getObjValAs? String "cursor").toOption.bind (·.toNat?)).getD 0
    let m := (vars.getObjValAs? Nat "reviews").toOption.getD 100
    let ps := (← h.pulls.get).qsort (fun a b => a.2.1 > b.2.1)
    if isPulls then
      let n := (vars.getObjValAs? Nat "pulls").toOption.getD 100
      let page := ps.extract start (start + n)
      let nodes := page.map fun (num, at_, author, rs) =>
        Json.mkObj [("number", num), ("updatedAt", at_), ("author", account author),
          ("reviews", .mkObj [("pageInfo", pageInfo (rs.size > m) m),
                              ("nodes", .arr (rs.extract 0 m))])]
      return .ok { data := .mkObj [("rateLimit", rate), ("repository", .mkObj [("pullRequests",
        .mkObj [("pageInfo", pageInfo (start + n < ps.size) (start + n)),
                ("nodes", .arr nodes)])])] }
    else
      let num := (vars.getObjValAs? Nat "number").toOption.getD 0
      let some (_, _, _, rs) := ps.find? (·.1 == num)
        | return .ok { data := .mkObj [("repository", .mkObj [("pullRequest", .null)])] }
      return .ok { data := .mkObj [("rateLimit", rate), ("repository", .mkObj [("pullRequest",
        .mkObj [("reviews", .mkObj [("pageInfo", pageInfo (start + m < rs.size) (start + m)),
                                    ("nodes", .arr (rs.extract start (start + m)))])])])] }

def settings : StatsSync.Settings :=
  { everySeconds := 3600, pagesPerPass := 1, pullsPerPage := 3, reviewsPerPull := 2
  , reviewsPerPage := 2, reserve := 10 }

def nowE : IO Int := return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- The backfill reads a page a pass, from the cursor kept, a pull request's further reviews with
    it, and stops at the horizon; then nothing until the next walk is due, which reads only what
    moved since. -/
def theSyncWalksAndResumes : Test := withTempDb do
  let h ← Hub.new
  let gh := h.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  let now ← nowE
  let ago (hours : Nat) : String := isoOfEpoch (now - hours * 3600)
  let pr (n : Nat) (hours : Nat) (rs : Array Json) := (n, ago hours, "bob", rs)
  h.pulls.set #[
    pr 1 1 #[reviewNode 11 me (ago 1)],
    pr 2 2 #[reviewNode 21 "alice" (ago 2)],
    pr 3 3 #[reviewNode 31 me (ago 5), reviewNode 32 "alice" (ago 4),
             reviewNode 33 "carol" (ago 3)],
    pr 4 4 #[], pr 5 5 #[reviewNode 51 me (ago 5)], pr 6 6 #[],
    pr 7 7 #[reviewNode 71 "alice" (ago 7)],
    pr 8 (400 * 24) #[reviewNode 81 me (ago (400 * 24))],
    pr 9 (401 * 24) #[reviewNode 91 me (ago (401 * 24))]]
  StatsSync.step gh log settings
  let s1 ← Stats.findSync "acme" "widgets"
  let q1 ← h.queries.get
  -- A pass with settings of its own, as after a restart: it goes on from the kept cursor.
  StatsSync.step gh log { settings with pullsPerPage := 3 }
  let s2 ← Stats.findSync "acme" "widgets"
  let q2 ← h.queries.get
  StatsSync.step gh log settings
  let s3 ← Stats.findSync "acme" "widgets"
  let kept3 ← Stats.reviewsOf "acme" "widgets"
  let n3 := (← h.queries.get).size
  StatsSync.step gh log settings
  let n4 := (← h.queries.get).size
  -- #5 is reviewed again, and moves to the top.
  h.pulls.modify (·.map fun p => if p.1 == 5 then
    (5, ago 0, "bob", p.2.2.2.push (reviewNode 52 "alice" (ago 0))) else p)
  StatsSync.step gh log { settings with everySeconds := 0 }
  let s5 ← Stats.findSync "acme" "widgets"
  let q5 ← h.queries.get
  let kept5 ← Stats.reviewsOf "acme" "widgets"
  let cursorOf (q : Bool × Json) := (q.2.getObjVal? "cursor").toOption
  return checkEq (q1.map (·.1)).toList [true, false] "a page, and #3's further reviews"
    ++ checkEq (q1[1]?.bind fun q => (q.2.getObjValAs? Nat "number").toOption) (some 3)
        "asked of #3"
    ++ checkEq (q1[0]?.bind cursorOf) (some Json.null) "the backfill from the top"
    ++ checkEq s1.cursor (some "3") "the cursor kept"
    ++ check (s1.walking && !s1.backfilled) "the backfill under way"
    ++ checkEq s1.backfilledThrough (some (ago 3)) "back as far as the page"
    ++ checkEq (q2.back?.bind cursorOf) (some (Json.str "3")) "the next pass from the cursor kept"
    ++ checkEq s2.cursor (some "6") "and on"
    ++ check (!s3.walking && s3.backfilled) "the backfill done"
    ++ checkEq s3.syncedThrough (some (ago 1)) "through the newest pull request"
    ++ checkEq ((kept3.map (·.id)).qsort (· < ·)).toList [11, 21, 31, 32, 33, 51, 71, 81, 91]
        "every review of the year's pull requests, and those of the page past it"
    ++ checkEq n4 n3 "nothing asked until the next walk is due"
    ++ checkEq (q5.size - n4) 1 "the walk after: one page"
    ++ checkEq (q5.back?.bind cursorOf) (some Json.null) "from the top"
    ++ check (kept5.any (·.id == 52)) "the new review kept"
    ++ checkEq kept5.size (kept3.size + 1) "the rest once"
    ++ checkEq s5.syncedThrough (some (ago 0)) "through the newest now"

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

/-- A cursor GitHub no longer takes starts the walk again from the top; any other failure keeps
    it. -/
def aBadCursorStartsAgain : Test := do
  let s : Stats.SyncState := { owner := "acme", name := "widgets", cursor := some "Y3Vyc29y"
                             , walkUntil := some "2026-01-01T00:00:00Z" }
  let bad := StatsSync.stopped s (.failed "GitHub refused the query: `after` cursor is invalid"
    true) 0
  let other := StatsSync.stopped s (.failed "GitHub answered 502" false) 0
  return checkEq bad.cursor none "dropped"
    ++ check bad.walking "the walk still under way, down to where it stops"
    ++ checkEq other.cursor (some "Y3Vyc29y") "kept"
    ++ checkEq other.retryAt (some (isoOfEpoch 60)) "waiting a minute"

def all : List (String × Test) :=
  [("reviewsAreClassified", reviewsAreClassified),
   ("windowsCountWholeDays", windowsCountWholeDays),
   ("theOperatorOutsideTheTopTen", theOperatorOutsideTheTopTen),
   ("upsertsAreIdempotent", upsertsAreIdempotent),
   ("theSyncWalksAndResumes", theSyncWalksAndResumes),
   ("aRefusedSyncSaysWhy", aRefusedSyncSaysWhy),
   ("aBadCursorStartsAgain", aBadCursorStartsAgain)]

end DiffReviewerTest.Stats