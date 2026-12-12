import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers (FakeGitHub FakeOrchestra services headA headB base pull7 agentReq
  routeAgent submission)

/-!
# The inbox

Whose move a pull request is, under each re-review trigger and in the order things happened; what
became of each review thread the operator started; reading GitHub's GraphQL answer; the sync
against a fake GitHub — backfill, incremental reads, a pull request merged, the search's rate
limit; the API and the agent's report on earlier comments; and a database of before migrated.
-/

namespace DiffReviewerTest.Inbox

/-- The operator, as the suite's GitHub knows them. -/
def me : String := "chrisflav"

/-- Before the operator's review, the review, and after it. -/
def tBefore : String := "2026-12-01T10:00:00Z"
def tReview : String := "2026-12-02T10:00:00Z"
def tAfter : String := "2026-12-03T10:00:00Z"
def tLater : String := "2026-12-04T10:00:00Z"

def login (l : String) : Json := .mkObj [("login", l)]

def nodesOf (xs : List Json) : Json := .mkObj [("nodes", .arr xs.toArray)]

def user (l : String) : Json := .mkObj [("__typename", "User"), ("login", l)]

def team (slug : String) : Json := .mkObj [("__typename", "Team"), ("combinedSlug", slug)]

def reviewNode (id : Nat) (at_ who : String) (state := "COMMENTED") (commit := headA)
    (body := "") : Json :=
  .mkObj [("__typename", "PullRequestReview"), ("databaseId", id), ("state", state),
          ("submittedAt", at_), ("body", body),
          ("url", s!"https://github.com/acme/widgets/pull/7#pullrequestreview-{id}"),
          ("commit", .mkObj [("oid", commit)]), ("author", login who)]

def labelNode (at_ who label : String) (removed := true) : Json :=
  .mkObj [("__typename", if removed then "UnlabeledEvent" else "LabeledEvent"),
          ("createdAt", at_), ("actor", login who), ("label", .mkObj [("name", label)])]

def commentNode (id : Nat) (at_ who body : String) : Json :=
  .mkObj [("__typename", "IssueComment"), ("databaseId", id), ("createdAt", at_), ("body", body),
          ("url", s!"https://github.com/acme/widgets/pull/7#issuecomment-{id}"),
          ("author", login who)]

def requestNode (at_ who : String) (reviewer : Json) : Json :=
  .mkObj [("__typename", "ReviewRequestedEvent"), ("createdAt", at_), ("actor", login who),
          ("requestedReviewer", reviewer)]

def mergedNode (at_ who : String) : Json :=
  .mkObj [("__typename", "MergedEvent"), ("createdAt", at_), ("actor", login who),
          ("commit", .mkObj [("oid", base)])]

def commitNode (at_ sha : String) : Json :=
  .mkObj [("__typename", "PullRequestCommit"),
          ("commit", .mkObj [("oid", sha), ("messageHeadline", "Fix it"),
                             ("committedDate", at_),
                             ("author", .mkObj [("user", login "alice")])])]

/-- A review thread of comments `(id, author, body)`. -/
def threadNode (id : String) (comments : List (Nat × String × String)) (resolved := false)
    (outdated := false) (review : Nat := 1) : Json :=
  .mkObj [("id", id), ("isResolved", resolved), ("isOutdated", outdated), ("path", "A.lean"),
          ("line", if outdated then Json.null else (3 : Nat)), ("originalLine", (3 : Nat)),
          ("resolvedBy", if resolved then login "alice" else .null),
          ("comments", .mkObj [("totalCount", comments.length), ("nodes", .arr (comments.map
            fun (cid, who, body) => Json.mkObj [("databaseId", cid), ("author", login who),
              ("body", body), ("createdAt", tReview), ("url", s!"https://x/r{cid}"),
              ("pullRequestReview", .mkObj [("databaseId", review)])]).toArray)])]

/-- A `PullRequest` node as `Inbox.pullFragment` reads it. -/
def prNode (number : Nat := 7) (updatedAt : String := tAfter) (state := "OPEN")
    (title := "Add widgets") (author := "alice") (labels : List String := [])
    (requests : List Json := []) (assignees : List String := []) (timeline : List Json := [])
    (mine : List Json := []) (threads : List Json := []) (head := headA) (body := "")
    (timelineTotal : Option Nat := none) : Json :=
  .mkObj [("number", number), ("title", title), ("state", state), ("isDraft", false),
          ("createdAt", "2026-11-01T00:00:00Z"), ("updatedAt", updatedAt),
          ("closedAt", if state == "OPEN" then Json.null else updatedAt), ("body", body),
          ("author", login author), ("headRefOid", head), ("baseRefOid", base),
          ("labels", nodesOf (labels.map fun (l : String) =>
            Json.mkObj [("name", l), ("color", "ededed"), ("description", Json.null)])),
          ("assignees", nodesOf (assignees.map login)),
          ("reviewRequests", nodesOf (requests.map fun r => Json.mkObj [("requestedReviewer", r)])),
          ("commits", nodesOf [.mkObj [("commit", .mkObj [("oid", head),
            ("statusCheckRollup", .mkObj [("state", "SUCCESS")])])]]),
          ("mine", nodesOf mine),
          ("reviewThreads", .mkObj [("totalCount", threads.length),
                                    ("nodes", .arr threads.toArray)]),
          ("timelineItems", .mkObj [("totalCount", timelineTotal.getD timeline.length),
                                    ("nodes", .arr timeline.toArray)])]

/-- Pull request #`number` of `acme/widgets` as `node` says it is. -/
def tracked (node : Json) (number : Nat := 7) : Except String Inbox.Tracked :=
  ({ owner := "acme", name := "widgets", number } : Inbox.Tracked).withLifecycle me node

/-- Its state for the operator, a member of `acme/reviewers`, under `triggers`. -/
def stateOf (node : Json) (triggers : List Trigger := defaultTriggers)
    (teams : List String := ["acme/reviewers"]) : String :=
  match tracked node with
  | .ok t => (Inbox.status me teams triggers t).state
  | .error e => s!"unread: {e}"

def statusOf (node : Json) (triggers : List Trigger := defaultTriggers) : Option Inbox.Status :=
  (tracked node).toOption.map (Inbox.status me ["acme/reviewers"] triggers)

def awaiting : List Trigger := [.labelRemoved "awaiting-author"]

/-- Whose move, before the operator's review: requested (of them, or of their team), assigned,
    mentioned; a team they are not in is no request of theirs. -/
def stateBeforeAReview : Test := do
  let requested := prNode (requests := [user me])
    (timeline := [requestNode tBefore "alice" (user me)])
  let viaTeam := prNode (requests := [team "acme/reviewers"])
    (timeline := [requestNode tBefore "alice" (team "acme/reviewers")])
  let reason := (statusOf requested).bind (·.reasons[0]?)
  return checkEq (stateOf requested) "requested" "requested of the operator"
    ++ checkEq (reason.map (·.actor)) (some "alice") "who requested it"
    ++ checkEq (reason.bind (·.time)) (some tBefore) "when"
    ++ checkEq (stateOf viaTeam) "requested" "requested of their team"
    ++ checkEq ((statusOf viaTeam).bind (·.requested) |>.map (·.team)) (some true) "via a team"
    ++ checkEq (stateOf viaTeam (teams := [])) "none" "requested of a team they are not in"
    ++ checkEq (stateOf (prNode (assignees := [me]))) "assigned" "assigned"
    ++ checkEq (stateOf (prNode (timeline := [commentNode 5 tBefore "bob" "cc @chrisflav"])))
        "mentioned" "mentioned"
    ++ checkEq (stateOf (prNode (timeline := [commentNode 5 tBefore me "cc @chrisflav"])))
        "none" "the operator mentioning themselves"
    ++ checkEq (stateOf (prNode (body := "Thanks to @chrisflav for the idea.")))
        "mentioned" "mentioned in the description"

/-- After the operator's review, each trigger fires on what someone else did after it, and only
    when the repository has it. -/
def triggersFireAfterTheLastReview : Test := do
  let mine := reviewNode 1 tReview me "CHANGES_REQUESTED"
  let removedAfter := prNode (timeline := [mine, labelNode tAfter "alice" "awaiting-author"])
  let removedBefore := prNode (timeline := [labelNode tBefore "alice" "awaiting-author", mine])
  let removedByMe := prNode (timeline := [mine, labelNode tAfter me "awaiting-author"])
  let removedAndBack := prNode (labels := ["awaiting-author"])
    (timeline := [mine, labelNode tAfter "alice" "awaiting-author",
                  labelNode tLater "bob" "awaiting-author" (removed := false)])
  let reRequested := prNode (requests := [user me])
    (timeline := [mine, requestNode tAfter "alice" (user me)])
  let mentionedAfter := prNode (timeline := [mine, commentNode 5 tAfter "bob" "@chrisflav ping"])
  let mentionedBefore := prNode (timeline := [commentNode 5 tBefore "bob" "@chrisflav ping", mine])
  let pushed := prNode (head := headB) (timeline := [mine, commitNode tAfter headB])
  let label := (statusOf removedAfter awaiting).bind (·.reasons[0]?)
  let rereq := (statusOf reRequested).bind (·.reasons[0]?)
  return checkEq (stateOf (prNode (timeline := [mine]))) "waitingOnAuthor" "nothing since"
    ++ checkEq (stateOf removedAfter awaiting) "waitingForMe" "the label removed after"
    ++ checkEq (label.map (·.kind)) (some "labelRemoved") "the reason's kind"
    ++ checkEq (label.map (·.text)) (some "label awaiting-author removed by alice")
        "the reason, in words"
    ++ checkEq (label.bind (·.time)) (some tAfter) "the reason's time"
    ++ checkEq (stateOf removedAfter) "waitingOnAuthor" "the label, without its trigger"
    ++ checkEq (stateOf removedAfter [.labelRemoved "Awaiting-Author"]) "waitingForMe"
        "a label's name in another case"
    ++ checkEq (stateOf removedBefore awaiting) "waitingOnAuthor" "the label removed before"
    ++ checkEq (stateOf removedByMe awaiting) "waitingOnAuthor" "removed by the operator"
    ++ checkEq (stateOf removedAndBack awaiting) "waitingOnAuthor" "removed and put back"
    ++ checkEq (stateOf reRequested) "waitingForMe" "requested again"
    ++ checkEq (rereq.map (·.text)) (some "review re-requested by alice") "re-requested, in words"
    ++ checkEq (stateOf reRequested awaiting) "waitingOnAuthor" "requested again, without reRequest"
    ++ checkEq (stateOf mentionedAfter) "waitingForMe" "mentioned after"
    ++ checkEq (stateOf mentionedBefore) "waitingOnAuthor" "mentioned before"
    ++ checkEq (stateOf pushed [.newCommits]) "waitingForMe" "new commits"
    ++ checkEq (stateOf pushed) "waitingOnAuthor" "new commits, without newCommits"
    ++ checkEq (stateOf (prNode (timeline := [mine, commitNode tAfter headA])) [.newCommits])
        "waitingOnAuthor" "a commit of the head that was reviewed"

/-- The last review is what counts, whether or not the timeline's page holds it; an approval is
    `approved` until a trigger fires; reasons come earliest first; merged is merged. -/
def theLastReviewCounts : Test := do
  let first := reviewNode 1 tReview me
  let again := reviewNode 2 tLater me
  let reviewedAgain :=
    prNode (timeline := [first, labelNode tAfter "alice" "awaiting-author", again])
  -- The timeline's page holds only what came after; the operator's reviews are read apart.
  let offPage := prNode (timeline := [labelNode tAfter "alice" "awaiting-author"])
    (mine := [first]) (timelineTotal := some 300)
  let both := prNode (timeline := [first, labelNode tLater "alice" "awaiting-author",
                                    commentNode 5 tAfter "bob" "@chrisflav?"])
  let approved := prNode (timeline := [reviewNode 1 tReview me "APPROVED"])
  let approvedThenMentioned := prNode (timeline := [reviewNode 1 tReview me "APPROVED",
                                                    commentNode 5 tAfter "bob" "@chrisflav"])
  let merged := prNode (state := "MERGED") (timeline := [first, mergedNode tAfter "bob"])
  let st := statusOf both (awaiting ++ [.mention])
  return checkEq (stateOf reviewedAgain awaiting) "waitingOnAuthor"
      "a trigger before the last review"
    ++ checkEq (stateOf offPage awaiting) "waitingForMe" "a review off the timeline's page"
    ++ check ((tracked offPage).toOption.any (·.truncated)) "a timeline read in part says so"
    ++ checkEq ((st.map (·.reasons.map (·.kind))).getD #[]) #["mention", "labelRemoved"]
        "two reasons, earliest first"
    ++ checkEq (st.bind (·.since)) (some tAfter) "waiting since the first"
    ++ checkEq (stateOf approved) "approved" "approved"
    ++ checkEq (stateOf approvedThenMentioned) "waitingForMe" "approved, then mentioned"
    ++ checkEq (stateOf merged) "merged" "merged"
    ++ checkEq ((statusOf merged).bind (·.reasons[0]?) |>.map (·.text)) (some "merged by bob")
        "merged, in words"

/-- What became of each thread: resolved, outdated, replied, open; a thread somebody else started
    is none of the operator's. The agent is shown those not resolved. -/
def threadsSayWhatBecameOfThem : Test := do
  let node := prNode (timeline := [reviewNode 1 tReview me]) (threads := [
    threadNode "t1" [(101, me, "Rename this."), (102, "alice", "Done.")],
    threadNode "t2" [(103, me, "Why?")] (resolved := true),
    threadNode "t3" [(104, me, "Not here.")] (outdated := true),
    threadNode "t4" [(105, me, "Hm."), (106, "alice", "?"), (107, me, "This.")],
    threadNode "t5" [(108, "bob", "Mine.")]])
  match tracked node with
  | .error e => return #[s!"the pull request did not read: {e}"]
  | .ok t =>
    let st := t.threads.map (Inbox.threadStatus me ·)
    return checkEq st #[some ("replied", some "alice"), some ("resolved", some "alice"),
                        some ("outdated", none), some ("open", none), none] "the statuses"
      ++ checkEq (Inbox.threadCounts me t)
          { open_ := 1, replied := 1, outdated := 1, resolved := 1 }
          "the counts"
      ++ checkEq (Inbox.offeredIds me t) [101, 104, 105] "what the agent is shown"
      ++ checkEq ((Inbox.previousComments me t).map
          (·.getObjValAs? String "status" |>.toOption))
          #[some "replied", some "outdated", some "open"]
          "with their statuses"

/-- The agent's report on earlier comments is checked against what it was shown. -/
def assessmentsAreChecked : Test := do
  let parse (s : String) := (Json.parse s).toOption.getD .null
  let ok := Inbox.assessmentsOfJson (parse "[{\"id\": 101, \"addressed\": true}, \
{\"id\": 104, \"addressed\": \"partial\", \"note\": \"Half.\"}]") [101, 104]
  let bad (s : String) := Inbox.assessmentsOfJson (parse s) [101, 104] matches .error _
  return checkEq (ok.toOption.map (·.map (·.addressed))) (some #["true", "partial"]) "two read"
    ++ check (bad "[{\"id\": 999, \"addressed\": true}]") "a comment it was not shown"
    ++ check (bad "[{\"id\": 101, \"addressed\": true}, {\"id\": 101, \"addressed\": false}]")
        "one comment twice"
    ++ check (bad "[{\"id\": 101, \"addressed\": \"yes\"}]") "neither true, false nor partial"
    ++ check (bad s!"[\{\"id\": 101, \"addressed\": true, \"note\": \"{"".pushn 'x' 2001}\"}]")
        "a note too long"
    ++ check (bad "{\"id\": 101}") "not an array"
    ++ checkEq ((Inbox.assessmentsOfRaw
          (some "[{\"id\": 101, \"addressed\": false, \"note\": \"n\"}]"))
        |>.map (·.toJson.compress)) #["{\"addressed\":false,\"id\":101,\"note\":\"n\"}"]
        "read back as written"

/-- A mention is `@login` as a word; the platform's marker links a review to its job. -/
def mentionsAndMarkers : Test := do
  return check (Inbox.mentions me "cc @chrisflav") "a plain mention"
    ++ check (Inbox.mentions me "Thanks, @ChrisFlav.") "in another case, before a full stop"
    ++ check (Inbox.mentions me "(@chrisflav)") "in brackets"
    ++ check (!Inbox.mentions me "mail me@chrisflav.org") "an address"
    ++ check (!Inbox.mentions me "@chrisflav-bot did it") "a longer login"
    ++ check (!Inbox.mentions me "@chrisflavx") "a login it starts"
    ++ check (!Inbox.mentions me "`@chrisflav`") "in code"
    ++ check (!Inbox.mentions me "") "nothing"
    ++ checkEq (Inbox.jobOfBody "Fine.\n\n<!-- diff-reviewer job 0123abcd -->") (some "0123abcd")
        "a job's marker"
    ++ checkEq (Inbox.jobOfBody "Fine. <!-- diff-reviewer job x") none "half a marker"
    ++ checkEq (Inbox.shownBody "Fine.\n\n<!-- diff-reviewer job 0123abcd -->") "Fine."
        "a body without the marker"

/-- A review the platform posted is linked to its job, read from the timeline. -/
def aLifecycleIsRead : Test := do
  let node := prNode (labels := ["t-algebra"]) (assignees := ["Bob"])
    (requests := [user "Carol", team "acme/reviewers"])
    (timeline := [reviewNode 9 tReview me (body := "LGTM\n\n<!-- diff-reviewer job feed01 -->"),
                  commentNode 5 tAfter "bob" "@chrisflav see above"])
    (mine := [reviewNode 9 tReview me])
  match tracked node with
  | .error e => return #[s!"the pull request did not read: {e}"]
  | .ok t =>
    return checkEq t.title "Add widgets" "the title"
      ++ checkEq t.ci (some "SUCCESS") "the checks"
      ++ checkEq (t.labels.map (·.name)) #["t-algebra"] "the labels"
      ++ checkEq t.assignees #["bob"] "the assignees, in lower case"
      ++ checkEq t.requests #[{ who := "carol" }, { who := "acme/reviewers", team := true }]
          "the requests"
      ++ checkEq (t.events.map (·.kind)) #["review", "comment", "mention"]
          "the events, a review read twice kept once"
      ++ checkEq (t.events[0]?.bind (·.jobId)) (some "feed01") "the job a review was"
      ++ checkEq (t.events[0]?.bind (·.body)) (some "LGTM") "its body without the marker"
      ++ checkEq t.headSha (some headA) "the head"
      ++ check (!t.truncated) "read whole"

/-- Re-review triggers are named as the settings name them; a repository that names none has the
    default. -/
def triggersAreNamed : Test := do
  return checkEq (Trigger.ofString? "labelRemoved:awaiting-author")
      (some (.labelRemoved "awaiting-author")) "a label's removal"
    ++ checkEq (Trigger.ofString? "labelRemoved: ") none "a label without a name"
    ++ checkEq (Trigger.ofString? "approve") none "an unknown trigger"
    ++ checkEq (triggersOfRaw none) defaultTriggers "none stored"
    ++ checkEq (triggersOfRaw (some "[\"newCommits\", \"bogus\"]")) [.newCommits]
        "what this build does not know is left out"
    ++ checkEq ((Trigger.labelRemoved "x").toString) "labelRemoved:x" "named back"

/-- Only a query is sent; GitHub's errors are read as the errors they are; the search names the
    repository and the operator in lower case. -/
def graphqlIsReadOnly : Test := do
  let ans (s : String) := GitHub.GraphqlAnswer.ofBody s
  return check (GitHub.graphqlQuery? "query($n: Int!) { a }").isSome "a query"
    ++ check (GitHub.graphqlQuery? "  # a comment\n query Named { a }").isSome "after a comment"
    ++ check (GitHub.graphqlQuery? "mutation { addComment }").isNone "a mutation"
    ++ check (GitHub.graphqlQuery? "# query\nmutation { x }").isNone "a mutation after a comment"
    ++ check (GitHub.graphqlQuery? "{ viewer { login } }").isNone "the shorthand"
    ++ check (GitHub.graphqlQuery? "queryx { a }").isNone "not the keyword"
    ++ check (GitHub.graphqlQuery? "subscription { a }").isNone "a subscription"
    ++ check (ans "{\"data\": {\"a\": 1}}" matches .ok _) "data"
    ++ check (ans "{\"errors\": [{\"type\": \"RATE_LIMITED\", \"message\": \"slow\"}]}"
        matches .error (.rateLimited _)) "the rate limit"
    ++ check (ans "{\"data\": null, \"errors\": [{\"message\": \"no\"}]}"
        matches .error (.definite _)) "errors without data"
    ++ checkEq ((ans "{\"data\": {\"a\": 1}, \"errors\": [{\"message\": \"partly\"}]}").toOption.map
        (·.errors)) (some #["partly"]) "data with errors"
    ++ checkEq (GitHub.involvedQuery "Acme" "Widgets" "reviewed-by" "ChrisFlav")
        "repo:acme/widgets is:pr is:open reviewed-by:chrisflav" "the search, in lower case"

/-! ## The sync, against a fake GitHub -/

/-- GitHub's search and GraphQL, over in-memory pull requests. -/
structure FakeHub where
  /-- Each search qualifier's hits: `(qualifier, number, updated_at)`. -/
  hits     : IO.Ref (Array (String × Nat × String))
  /-- Each pull request's node, by number. -/
  nodes    : IO.Ref (Array (Nat × Json))
  /-- The numbers each GraphQL query of pull requests asked for. -/
  queries  : IO.Ref (Array (Array Nat))
  searches : IO.Ref Nat
  limited  : IO.Ref Bool

def FakeHub.new : IO FakeHub := do
  return { hits := ← IO.mkRef #[], nodes := ← IO.mkRef #[], queries := ← IO.mkRef #[]
         , searches := ← IO.mkRef 0, limited := ← IO.mkRef false }

def FakeHub.client (f : FakeHub) : GitHub.Client where
  listOpenPulls _ _ := return .ok #[]
  getPull _ _ _ := return .error (.definite "GitHub answered 404: Not Found")
  diff _ _ _ _ := return .ok ""
  listReviews _ _ _ := return .ok #[]
  postReview _ _ _ _ _ _ := return .error (.definite "GitHub answered 403: not here")
  searchPulls q page := do
    f.searches.modify (· + 1)
    if ← f.limited.get then
      return .error (.rateLimited "GitHub answered 403: API rate limit exceeded")
    unless (q.splitOn "repo:acme/widgets is:pr is:open ").length > 1 do
      return .error (.definite s!"GitHub answered 422: {q}")
    let items := (← f.hits.get).filterMap fun (qual, n, at_) =>
      if (q.splitOn s!"{qual}:{me}").length > 1 && page == 1 then
        some { number := n, title := s!"PR {n}", body := "", updatedAt := at_, author := "alice" }
      else none
    return .ok { items }
  graphql q vars := do
    if (q.splitOn "organization(").length > 1 then
      return .ok { data := .mkObj [("organization", .mkObj [("teams", nodesOf
        [.mkObj [("combinedSlug", "acme/Reviewers")]])])] }
    let ns := (List.range 20).filterMap fun i => (vars.getObjValAs? Nat s!"n{i}").toOption
    f.queries.modify (·.push ns.toArray)
    let nodes ← f.nodes.get
    let repo := ns.zipIdx.map fun (n, i) =>
      (s!"p{i}", ((nodes.find? (·.1 == n)).map (·.2)).getD .null)
    return .ok { data := .mkObj [("rateLimit", .mkObj [("cost", ns.length)]),
                                 ("repository", .mkObj repo)] }

def settings : InboxSync.Settings := { login := me, searchSeconds := 0 }

def setNode (f : FakeHub) (n : Nat) (node : Json) : IO Unit :=
  f.nodes.modify fun ns => (ns.filter (·.1 != n)).push (n, node)

/-- The first pass finds every pull request the searches find and reads them in one query; a pass
    with nothing moved reads nothing; one moved is read again alone; one no search finds any
    longer is read once more and kept, merged; the search's rate limit stops the pass and says
    until when. -/
def theSyncKeepsTheInbox : Test := withTempDb do
  let f ← FakeHub.new
  let gh := f.client
  let logs ← IO.mkRef #[]
  let log (m : String) : IO Unit := logs.modify (·.push m)
  let _ ← Platform.putRepo "acme" "widgets"
    { reReviewTriggers := some [.labelRemoved "awaiting-author"] }
  f.hits.set #[("reviewed-by", 10, tAfter), ("reviewed-by", 11, tAfter),
               ("review-requested", 12, tAfter), ("mentions", 11, tAfter)]
  setNode f 10 (prNode 10 (timeline := [reviewNode 1 tReview me "CHANGES_REQUESTED",
                                        labelNode tAfter "alice" "awaiting-author"]))
  setNode f 11 (prNode 11 (timeline := [reviewNode 2 tReview me]))
  setNode f 12 (prNode 12 (requests := [team "acme/reviewers"]))
  InboxSync.step gh log settings
  let first ← f.queries.get
  let rows ← Inbox.ofRepo "acme" "widgets"
  let sync ← Inbox.findSync "acme" "widgets"
  let row (n : Nat) := rows.find? (·.number == n)
  let stateOfRow (n : Nat) : String :=
    ((row n).map fun t => (Inbox.status me sync.teams awaiting t).state).getD "missing"
  -- Nothing moved: searched again, nothing read.
  InboxSync.step gh log settings
  let quiet ← f.queries.get
  -- #11 moved.
  f.hits.modify (·.map fun (q, n, at_) => if n == 11 then (q, n, tLater) else (q, n, at_))
  setNode f 11 (prNode 11 (updatedAt := tLater) (title := "Add widgets, again")
    (timeline := [reviewNode 2 tReview me]))
  InboxSync.step gh log settings
  let moved ← f.queries.get
  let t11 ← Inbox.find "acme" "widgets" 11
  -- #10 merged: no search finds it.
  f.hits.modify (·.filter (·.2.1 != 10))
  setNode f 10 (prNode 10 (state := "MERGED") (updatedAt := tLater)
    (timeline := [reviewNode 1 tReview me, mergedNode tLater "bob"]))
  InboxSync.step gh log settings
  let gone ← f.queries.get
  let t10 ← Inbox.find "acme" "widgets" 10
  InboxSync.step gh log settings
  let after ← f.queries.get
  -- The search's rate limit.
  f.limited.set true
  let before ← f.searches.get
  InboxSync.step gh log settings
  let searched ← f.searches.get
  let limitedSync ← Inbox.findSync "acme" "widgets"
  InboxSync.step gh log settings
  let waited ← f.searches.get
  return checkEq (first.map (·.qsort (· < ·))) #[#[10, 11, 12]]
      "the first pass: one query of all three"
    ++ checkEq ((rows.map (·.number)).qsort (· < ·)) #[10, 11, 12] "three kept"
    ++ checkEq ((row 11).map (·.involvement)) (some ["reviewed", "mentioned"]) "found as"
    ++ checkEq sync.teams ["acme/reviewers"] "the operator's teams, in lower case"
    ++ checkEq (stateOfRow 10) "waitingForMe" "the label removed after the review"
    ++ checkEq (stateOfRow 11) "waitingOnAuthor" "reviewed, nothing since"
    ++ checkEq (stateOfRow 12) "requested" "requested of their team"
    ++ checkEq quiet.size 1 "nothing moved, nothing read"
    ++ checkEq (moved.back?) (some #[11]) "the one moved read alone"
    ++ checkEq (t11.map (·.title)) (some "Add widgets, again") "and kept as it now is"
    ++ checkEq (gone.back?) (some #[10]) "the one gone read once more"
    ++ checkEq (t10.map (·.state)) (some "merged") "kept, merged"
    ++ checkEq (t10.map (·.involvement)) (some []) "no longer found"
    ++ checkEq after.size gone.size "a merged one is not read again"
    ++ checkEq (searched - before) 1 "the rate limit stops the searches"
    ++ check (limitedSync.error.any fun e => (e.splitOn "rate limit").length > 1)
        "and says why"
    ++ check limitedSync.resetAt.isSome "and until when"
    ++ checkEq waited searched "nothing is asked until then"

/-! ## The API, and the agent's report -/

/-- The inbox and a pull request's page through the API, a repository's triggers set through its
    settings, and an agent re-reviewing a pull request shown the operator's open comments, whose
    report on them is checked, kept and shown beside each thread. -/
def theInboxThroughTheApi : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc0 : Workers.Services ← DiffReviewerTest.Workers.services (some gh) (some orch) logs
  let svc : Workers.Services := { svc0 with limits := { svc0.limits with githubLogin := some me } }
  let st ← State.new cfg svc
  let badTriggers ← route st (req .put "/api/v1/repos/acme/widgets"
    "{\"reReviewTriggers\": [\"labelRemoved:awaiting-author\", \"approve\"]}")
  let put ← route st (req .put "/api/v1/repos/acme/widgets"
    "{\"reReviewTriggers\": [\"labelRemoved:awaiting-author\", \"mention\", \"mention\"]}")
  let kept ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let node := prNode 7 (timeline := [reviewNode 1 tReview me "CHANGES_REQUESTED",
                                     labelNode tAfter "alice" "awaiting-author"])
    (threads := [threadNode "t1" [(101, me, "Rename this."), (102, "alice", "Done.")],
                 threadNode "t2" [(103, me, "Why?")] (resolved := true)])
  let some t := (tracked node).toOption | return #["the pull request did not read"]
  Inbox.save { t with involvement := ["reviewed"], dirty := false, syncedAt := some tAfter }
  let inbox ← route st (req .get "/api/v1/inbox")
  let item := ((bodyJson inbox).getObjValD "items").getArrVal? 0 |>.toOption |>.getD .null
  let missing ← route st (req .get "/api/v1/pulls/acme/widgets/8")
  -- A review by the agent, of the pull request the operator reviewed.
  let created ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{headA}\"}")
  let id := (field created "id").getD ""
  Workers.queuePending svc
  let shown ← routeAgent st (agentReq .get "")
  let previous := (bodyJson shown).getObjValD "previousComments"
  let instructions := ((bodyJson shown).getObjValAs? String "instructions").toOption.getD ""
  let withReport (report : String) : String :=
    s!"\{\"headSha\": \"{headA}\", \"prType\": null, \"review\": {fine}, \
\"previousComments\": {report}}"
  let resolvedOne ← routeAgent st (agentReq .post "/review"
    (withReport "[{\"id\": 103, \"addressed\": true}]"))
  let submitted ← routeAgent st (agentReq .post "/review"
    (withReport "[{\"id\": 101, \"addressed\": \"partial\", \"note\": \"Renamed once.\"}]"))
  let job ← route st (req .get s!"/api/v1/jobs/{id}")
  let page ← route st (req .get "/api/v1/pulls/acme/widgets/7")
  let threads := (bodyJson page).getObjValD "threads"
  let first := threads.getArrVal? 0 |>.toOption |>.getD .null
  let assessment := first.getObjValD "assessment"
  return checkStatus badTriggers 400 "an unknown trigger"
    ++ checkStatus put 201 "the triggers set, registering it"
    ++ checkEq ((bodyJson put).getObjValD "reReviewTriggers").compress
        "[\"labelRemoved:awaiting-author\",\"mention\"]" "set, once each"
    ++ checkEq ((bodyJson kept).getObjValD "reReviewTriggers").compress
        "[\"labelRemoved:awaiting-author\",\"mention\"]" "kept by a write that leaves them out"
    ++ checkStatus inbox 200 "the inbox"
    ++ checkEq (item.getObjValAs? String "state" |>.toOption) (some "waitingForMe")
        "waiting for the operator"
    ++ checkEq ((item.getObjValD "reasons").getArrVal? 0 |>.toOption
        |>.bind (·.getObjValAs? String "text" |>.toOption))
        (some "label awaiting-author removed by alice") "and why"
    ++ checkEq ((item.getObjValD "threads").getObjValAs? Nat "replied" |>.toOption) (some 1)
        "the replied thread counted"
    ++ checkStatus missing 404 "a pull request the inbox does not have"
    ++ checkStatus shown 200 "agent show"
    ++ checkEq (previous.getArr?.toOption.map (·.size)) (some 1) "the comment not resolved"
    ++ checkEq ((previous.getArrVal? 0).toOption.bind (·.getObjValAs? Nat "id" |>.toOption))
        (some 101) "by its id"
    ++ check ((instructions.splitOn "earlier comments").length > 1) "and asked about"
    ++ checkStatus resolvedOne 400 "a report on a comment it was not shown"
    ++ checkStatus submitted 200 "the report"
    ++ checkEq (((bodyJson job).getObjValD "previousComments").getArrVal? 0 |>.toOption
        |>.bind (·.getObjValAs? String "addressed" |>.toOption)) (some "partial")
        "kept on the job"
    ++ checkStatus page 200 "the pull request's page"
    ++ checkEq (first.getObjValAs? String "status" |>.toOption) (some "replied") "its status"
    ++ checkEq (assessment.getObjValAs? String "jobId" |>.toOption) (some id)
        "the agent's report beside the thread"
    ++ checkEq (assessment.getObjValAs? String "note" |>.toOption) (some "Renamed once.")
        "with its note"

/-- A database `0012` built, with a repository and a job in it, is brought up to date: the
    repository has the default triggers, the job no report, and the inbox's tables are there. -/
def anInboxlessDatabaseIsMigrated : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 12) 0
    let db ← read
    SQLite.exec db "INSERT INTO repo (owner, name, mode, created_at) VALUES \
('acme', 'widgets', 'staged', '2026-01-01T00:00:00Z')"
    SQLite.exec db "INSERT INTO review_job (id, owner, name, pr_number, head_sha, status, \
queue_entry, review, version, created_at, updated_at) VALUES ('j1', 'acme', 'widgets', 7, NULL, \
'draft', NULL, NULL, 3, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')"
  let repos ← Platform.listRepos
  let some job ← Platform.findJob "j1" | return #["the old job is gone"]
  Inbox.save { owner := "acme", name := "widgets", number := 7, title := "t" }
  let kept ← Inbox.ofRepo "acme" "widgets"
  Inbox.saveSync { owner := "acme", name := "widgets", teams := ["acme/x"] }
  let sync ← Inbox.findSync "acme" "widgets"
  return checkEq (repos.map (·.reReviewTriggers)) #[defaultTriggers] "the default triggers"
    ++ checkEq job.previousCommentsRaw none "no report"
    ++ checkEq (job.toJson.getObjValD "previousComments") Json.null "shown as none"
    ++ checkEq (kept.map (·.number)) #[7] "the inbox keeps a pull request"
    ++ checkEq sync.teams ["acme/x"] "and the sync's state"

def all : List (String × Test) :=
  [("stateBeforeAReview", stateBeforeAReview),
   ("triggersFireAfterTheLastReview", triggersFireAfterTheLastReview),
   ("theLastReviewCounts", theLastReviewCounts),
   ("threadsSayWhatBecameOfThem", threadsSayWhatBecameOfThem),
   ("assessmentsAreChecked", assessmentsAreChecked),
   ("mentionsAndMarkers", mentionsAndMarkers),
   ("aLifecycleIsRead", aLifecycleIsRead),
   ("triggersAreNamed", triggersAreNamed),
   ("graphqlIsReadOnly", graphqlIsReadOnly),
   ("theSyncKeepsTheInbox", theSyncKeepsTheInbox),
   ("theInboxThroughTheApi", theInboxThroughTheApi),
   ("anInboxlessDatabaseIsMigrated", anInboxlessDatabaseIsMigrated)]

end DiffReviewerTest.Inbox