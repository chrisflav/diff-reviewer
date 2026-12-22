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

/-- A review; with `comments`, its inline comments as `mine` reads them, each a reply or not. -/
def reviewNode (id : Nat) (at_ who : String) (state := "COMMENTED") (commit := headA)
    (body := "") (comments : Option (List Bool) := none) (commentsTotal : Option Nat := none) :
    Json :=
  let base : List (String × Json) :=
    [("__typename", "PullRequestReview"), ("databaseId", id), ("state", state),
     ("submittedAt", at_), ("body", body),
     ("url", s!"https://github.com/acme/widgets/pull/7#pullrequestreview-{id}"),
     ("commit", .mkObj [("oid", commit)]), ("author", login who)]
  .mkObj <| base ++ match comments with
    | none => []
    | some cs => [("comments", .mkObj [("totalCount", commentsTotal.getD cs.length),
        ("nodes", .arr (cs.map
        fun reply => Json.mkObj [("replyTo",
          if reply then Json.mkObj [("databaseId", (1 : Nat))] else .null)]).toArray)])]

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

def commitNode (at_ sha : String) (who := "alice") : Json :=
  .mkObj [("__typename", "PullRequestCommit"),
          ("commit", .mkObj [("oid", sha), ("messageHeadline", "Fix it"),
                             ("committedDate", at_),
                             ("author", .mkObj [("user", login who)])])]

/-- A review thread of comments `(id, author, body)`. -/
def threadNode (id : String) (comments : List (Nat × String × String)) (resolved := false)
    (outdated := false) (review : Nat := 1) : Json :=
  .mkObj [("id", id), ("isResolved", resolved), ("isOutdated", outdated), ("path", "A.lean"),
          ("line", if outdated then Json.null else (3 : Nat)), ("originalLine", (3 : Nat)),
          ("resolvedBy", if resolved then login "alice" else .null),
          ("comments", .mkObj [("totalCount", comments.length),
                               ("nodes", .arr (nodes.take 1).toArray)]),
          ("latest", .mkObj [("nodes", .arr (nodes.drop (nodes.length - 49)).toArray)])]
where
  nodes := comments.map fun (cid, who, body) => Json.mkObj [("databaseId", cid),
    ("author", login who), ("body", body), ("createdAt", tReview), ("url", s!"https://x/r{cid}"),
    ("pullRequestReview", .mkObj [("databaseId", review)])]

/-- A `PullRequest` node as `Inbox.pullFragment` reads it. -/
def prNode (number : Nat := 7) (updatedAt : String := tAfter) (state := "OPEN")
    (title := "Add widgets") (author := "alice") (labels : List String := [])
    (requests : List Json := []) (assignees : List String := []) (timeline : List Json := [])
    (mine : List Json := []) (threads : List Json := []) (head := headA) (body := "")
    (timelineTotal : Option Nat := none) (lastEditedAt : Option String := none) : Json :=
  .mkObj [("number", number), ("title", title), ("state", state), ("isDraft", false),
          ("createdAt", "2026-11-01T00:00:00Z"), ("updatedAt", updatedAt),
          ("closedAt", if state == "OPEN" then Json.null else updatedAt), ("body", body),
          ("lastEditedAt", (lastEditedAt.map Json.str).getD .null),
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
          ("timelineItems", .mkObj [("filteredCount", timelineTotal.getD timeline.length),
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

/-- A reply in a thread is no review: GitHub makes a review of it, which neither answers a
    trigger, nor drops a request, nor says which commit was reviewed (mathlib4#38223: requested,
    reviewed, then only replied, and shown as re-requested); one with a thread of its own, or
    whose comments were not all read, is a review. A request, of the operator or of any team of
    theirs, fires only when made after the last review, or, with a timeline read in part that
    holds none, when the review is older than all of what was read; what someone else did in the
    same second as the review counts; a label's latest removal is the one that counts; a mention
    in the description dates from the pull request's opening. -/
def repliesAreNotReviews : Test := do
  let review := reviewNode 1 tReview me "CHANGES_REQUESTED" (comments := some [false])
  let reply := reviewNode 2 tLater me (commit := headB) (comments := some [true])
  let replyWithBody := reviewNode 2 tLater me (commit := headB) (body := "See above.")
    (comments := some [true])
  let asked := requestNode tBefore "alice" (user me)
  let standing := prNode (requests := [user me]) (timeline := [asked, review, reply])
    (mine := [review, reply])
  let askedAgain := prNode (requests := [user me])
    (timeline := [asked, review, requestNode tAfter "alice" (user me), reply])
    (mine := [review, reply])
  let viaTeam := prNode (requests := [team "acme/reviewers"])
    (timeline := [requestNode tBefore "alice" (team "acme/reviewers"), review]) (mine := [review])
  -- The timeline read in part, holding no request of the team's.
  let inWindow := prNode (requests := [team "acme/reviewers"])
    (timeline := [commentNode 5 tBefore "bob" "x", review]) (mine := [review])
    (timelineTotal := some 300)
  let beforeWindow := prNode (requests := [team "acme/reviewers"])
    (timeline := [commentNode 5 tAfter "bob" "x"]) (mine := [review]) (timelineTotal := some 300)
  let userBehindTeam := prNode (requests := [team "acme/reviewers", user me])
    (timeline := [requestNode tBefore "alice" (team "acme/reviewers"), review,
                  requestNode tAfter "alice" (user me)]) (mine := [review])
  let newThreadAndReplies := reviewNode 2 tLater me (commit := headB)
    (comments := some [false, true, true])
  let pageCut := reviewNode 2 tLater me (commit := headB) (comments := some [true])
    (commentsTotal := some 20)
  let mentioned (r : Json) := prNode (mine := [review, r])
    (timeline := [review, commentNode 5 tAfter "bob" "@chrisflav ?", r])
  let pushed := prNode (head := headB) (timeline := [review, commitNode tAfter headB, reply])
    (mine := [review, reply])
  let sameSecond := prNode (timeline := [review, labelNode tReview "alice" "awaiting-author"])
  let removedLastByMe := prNode (timeline := [review, labelNode tAfter "alice" "awaiting-author",
    labelNode tAfter "bob" "awaiting-author" (removed := false),
    labelNode tLater me "awaiting-author"])
  let edited (at_ : Option String) := prNode (body := "cc @chrisflav") (lastEditedAt := at_)
    (timeline := [review])
  return checkEq (stateOf standing) "waitingOnAuthor"
      "a request from before the review, standing after a reply"
    ++ checkEq ((statusOf standing).bind (·.lastReview) |>.bind (·.id)) (some 1)
        "the reply is not the last review"
    ++ checkEq (stateOf askedAgain) "waitingForMe" "a request made after the review"
    ++ checkEq (stateOf viaTeam) "waitingOnAuthor" "a team's request from before the review"
    ++ checkEq (stateOf inWindow) "waitingOnAuthor"
        "read in part, the review inside what was read, an old team request"
    ++ checkEq (stateOf beforeWindow) "waitingForMe"
        "read in part, the review before what was read"
    ++ checkEq (stateOf userBehindTeam) "waitingForMe"
        "a new request of the operator behind an old one of their team"
    ++ checkEq (stateOf (mentioned newThreadAndReplies)) "waitingOnAuthor"
        "a review with a thread of its own beside replies is a review"
    ++ checkEq (stateOf (mentioned pageCut)) "waitingOnAuthor"
        "a review whose comments were not all read is a review"
    ++ checkEq (stateOf (mentioned reply)) "waitingForMe" "a reply answers no mention"
    ++ checkEq (stateOf (mentioned replyWithBody)) "waitingOnAuthor"
        "a reply with a body of its own is a review"
    ++ checkEq (stateOf pushed [.newCommits]) "waitingForMe"
        "a reply on the new head does not review it"
    ++ checkEq ((statusOf pushed).bind (·.lastReview) |>.bind (·.commit)) (some headA)
        "the commit last reviewed"
    ++ checkEq (stateOf sameSecond awaiting) "waitingForMe" "the same second as the review"
    ++ checkEq (stateOf removedLastByMe awaiting) "waitingOnAuthor"
        "the latest removal, the operator's"
    ++ checkEq (stateOf (edited (some tAfter)) [.mention]) "waitingOnAuthor"
        "a description edited after the review: dated from its opening"
    ++ checkEq (stateOf (edited none) [.mention]) "waitingOnAuthor"
        "a description never edited"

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
    ++ checkEq ((Inbox.assessmentsOfJson (parse "[{\"id\": 999, \"addressed\": true}, \
{\"id\": 104, \"addressed\": false}]") [101, 104]).toOption.map (·.map (·.id)))
        (some #[104]) "a comment it was not shown, dropped"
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
    ++ check (GitHub.graphqlQuery? "query A { a } query B { b }").isNone "two operations"
    ++ check (GitHub.graphqlQuery? "query A { a } mutation { b }").isNone
        "a query, then a mutation"
    ++ check (GitHub.graphqlQuery? "query A { a } { b }").isNone "a query, then the shorthand"
    ++ check (GitHub.graphqlQuery? "query { ...f } fragment f on X { a }").isSome
        "a fragment and a query"
    ++ check (GitHub.graphqlQuery? "query { a(s: \"} mutation {\") }").isSome
        "a brace in a string"
    ++ check (GitHub.graphqlQuery? Inbox.teamsQuery).isSome "the teams query"
    ++ check (GitHub.graphqlQuery? (Inbox.pullsQuery 10)).isSome "the pull requests query"
    ++ check (ans "{\"data\": {\"a\": 1}}" matches .ok _) "data"
    ++ check (ans "{\"errors\": [{\"type\": \"RATE_LIMITED\", \"message\": \"slow\"}]}"
        matches .error (.rateLimited _)) "the rate limit"
    ++ check (ans "{\"data\": null, \"errors\": [{\"message\": \"no\"}]}"
        matches .error (.definite _)) "errors without data"
    ++ checkEq ((ans "{\"data\": {\"a\": 1}, \"errors\": [{\"message\": \"partly\"}]}").toOption.map
        (·.errors)) (some #["partly"]) "data with errors"
    ++ checkEq ((ans "{\"data\": {\"a\": 1}, \"errors\": [{\"message\": \"x\", \
\"type\": \"NOT_FOUND\", \"path\": [\"repository\", \"p3\", 0]}]}").toOption.map (·.paths))
        (some #[(["repository", "p3", "0"], "NOT_FOUND", "x")]) "where an error is"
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
  /-- Pull requests GitHub answers in part, with an error in their review threads. -/
  partial_ : IO.Ref (List Nat)
  /-- Whether the search fails, otherwise than by its rate limit. -/
  broken   : IO.Ref Bool
  /-- The numbers each query of heads and sizes (`Discovery.sizesQuery`) asked for. -/
  sized    : IO.Ref (Array (Array Nat))
  /-- Whether the proxy refuses the sizes document with `updatedAt`, as one whose rules predate it
      does; and the documents of sizes sent. -/
  oldProxy : IO.Ref Bool
  sizeDocs : IO.Ref (Array String)
  /-- Whether the proxy refuses the `author:` search, as one whose rules predate it does. -/
  noAuthor : IO.Ref Bool
  /-- The pull requests whose REST read says they do not merge; the others merge. -/
  conflicts : IO.Ref (List Nat)
  /-- The pull requests read through REST. -/
  restReads : IO.Ref (Array Nat)

def FakeHub.new : IO FakeHub := do
  return { hits := ← IO.mkRef #[], nodes := ← IO.mkRef #[], queries := ← IO.mkRef #[]
         , searches := ← IO.mkRef 0, limited := ← IO.mkRef false, partial_ := ← IO.mkRef []
         , broken := ← IO.mkRef false, sized := ← IO.mkRef #[], oldProxy := ← IO.mkRef false
         , sizeDocs := ← IO.mkRef #[], noAuthor := ← IO.mkRef false
         , conflicts := ← IO.mkRef [], restReads := ← IO.mkRef #[] }

def FakeHub.client (f : FakeHub) : GitHub.Client where
  listOpenPulls _ _ := return .ok #[]
  getPull _ _ n := do
    f.restReads.modify (·.push n)
    return .ok { number := n, title := "", body := "", headSha := headA, baseSha := base
               , mergeable := some !((← f.conflicts.get).contains n) }
  diff _ _ _ _ := return .ok ""
  listReviews _ _ _ := return .ok #[]
  postReview _ _ _ _ _ _ := return .error (.definite "GitHub answered 403: not here")
  searchPulls q page := do
    f.searches.modify (· + 1)
    if ← f.limited.get then
      return .error (.rateLimited "GitHub answered 403: API rate limit exceeded")
    if ← f.broken.get then return .error (.definite "GitHub answered 502: Bad Gateway")
    if (← f.noAuthor.get) && (q.splitOn " author:").length > 1 then
      return .error (.definite
        "the GitHub proxy refused the request (403): kleis: this query is not allowed")
    unless (q.splitOn "repo:acme/widgets is:pr is:open ").length > 1 do
      return .error (.definite s!"GitHub answered 422: {q}")
    let items := (← f.hits.get).filterMap fun (qual, n, at_) =>
      if (q.splitOn s!"{qual}:{me}").length > 1 && page == 1 then
        some { number := n, title := s!"PR {n}", body := "", updatedAt := at_
             , author := if qual == "author" then me else "alice" }
      else none
    return .ok { items }
  graphql q vars := do
    if (q.splitOn "organization(").length > 1 then
      return .ok { data := .mkObj [("organization", .mkObj [("teams", nodesOf
        [.mkObj [("combinedSlug", "acme/Reviewers")]])])] }
    let ns := (List.range 60).filterMap fun i => (vars.getObjValAs? Nat s!"n{i}").toOption
    if (q.splitOn "additions").length > 1 then
      f.sizeDocs.modify (·.push q)
      if (← f.oldProxy.get) && (q.splitOn "updatedAt").length > 1 then
        return .error (.definite
          "the GitHub proxy refused the request (403): kleis: this query is not allowed")
      f.sized.modify (·.push ns.toArray)
    else f.queries.modify (·.push ns.toArray)
    let nodes ← f.nodes.get
    let repo := ns.zipIdx.map fun (n, i) =>
      (s!"p{i}", ((nodes.find? (·.1 == n)).map (·.2)).getD .null)
    let part ← f.partial_.get
    let paths := ns.zipIdx.filterMap fun (n, i) =>
      if part.contains n then some (["repository", s!"p{i}", "reviewThreads"], "", "Timeout")
      else none
    return .ok { data := .mkObj [("rateLimit", .mkObj [("cost", ns.length)]),
                                 ("repository", .mkObj repo)]
                 errors := (paths.map (·.2.2)).toArray, paths := paths.toArray }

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

/-- A pull request GitHub answers in part keeps what was read of it, is read again, and waits
    behind the others, longer each time; a search that fails waits too; a search's `updated_at`
    older than the one read moves nothing; a person's refresh is not repeated within its
    cooldown, and keeps nothing of a number GitHub has no pull request for. -/
def failuresWait : Test := withTempDb do
  let f ← FakeHub.new
  let gh := f.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  f.hits.set #[("reviewed-by", 10, tAfter), ("reviewed-by", 11, tAfter)]
  let threads := [threadNode "t1" [(101, me, "Rename this.")]]
  setNode f 10 (prNode 10 (timeline := [reviewNode 1 tReview me]) (threads := threads))
  setNode f 11 (prNode 11 (timeline := [reviewNode 2 tReview me]))
  InboxSync.step gh log settings
  -- #10 moves, and GitHub answers it in part.
  f.hits.modify (·.map fun (q, n, at_) => if n == 10 then (q, n, tLater) else (q, n, at_))
  setNode f 10 (prNode 10 (updatedAt := tLater) (timeline := [reviewNode 1 tReview me]))
  f.partial_.set [10]
  let q0 := (← f.queries.get).size
  InboxSync.step gh log settings
  let q1 := (← f.queries.get).size
  let some t10 ← Inbox.find "acme" "widgets" 10 | return #["#10 was not kept"]
  InboxSync.step gh log settings
  let q2 := (← f.queries.get).size
  let ranked := InboxSync.toRead
    #[{ t10 with retryAt := none }, { owner := "acme", name := "widgets", number := 12 }]
    tBefore tLater
  -- A search's `updated_at` older than the one read.
  f.hits.modify (·.map fun (q, n, at_) => if n == 11 then (q, n, tBefore) else (q, n, at_))
  InboxSync.step gh log settings
  let t11 ← Inbox.find "acme" "widgets" 11
  -- The search fails.
  f.broken.set true
  let s0 ← f.searches.get
  InboxSync.step gh log settings
  let s1 ← f.searches.get
  InboxSync.step gh log settings
  let s2 ← f.searches.get
  let sync ← Inbox.findSync "acme" "widgets"
  -- A person's refresh.
  let some repo ← Platform.findRepo "acme" "widgets" | return #["the repository is gone"]
  let q3 := (← f.queries.get).size
  let r1 ← InboxSync.refreshOne gh settings repo 11
  let r2 ← InboxSync.refreshOne gh settings repo 11
  let q4 := (← f.queries.get).size
  let none_ ← InboxSync.refreshOne gh settings repo 99
  let kept99 ← Inbox.find "acme" "widgets" 99
  return checkEq (q1 - q0) 1 "the moved one read"
    ++ checkEq t10.threads.size 1 "its threads kept as they were"
    ++ check t10.dirty "still to be read"
    ++ checkEq t10.fetchedUpdatedAt (some tAfter) "at the updatedAt read before"
    ++ check (t10.error.any fun e => (e.splitOn "Timeout").length > 1) "with why"
    ++ checkEq t10.failures 1 "one failure"
    ++ check t10.retryAt.isSome "waiting"
    ++ checkEq q2 q1 "not read while it waits"
    ++ checkEq (ranked.map (·.number)) #[12, 10] "a failed one behind one never read"
    ++ checkEq (t11.map (·.dirty)) (some false) "an older updated_at moves nothing"
    ++ checkEq (s1 - s0) 1 "the failing search tried"
    ++ checkEq s2 s1 "and not again at once"
    ++ checkEq sync.failures 1 "one failure of the searches"
    ++ check sync.retryAt.isSome "waiting too"
    ++ check (r1 matches .ok _) "a refresh"
    ++ check (r2 matches .ok _) "and another"
    ++ checkEq (q4 - q3) 0 "within the cooldown of the last read, not asked"
    ++ check (none_ matches .error (.missing _)) "a number GitHub has no pull request for"
    ++ check kept99.isNone "is not kept"

/-- A review job discovery made of pull request `n` at `head`, by `rule`, in `status`. -/
def foundJob (n : Nat) (id status : String) (rule : String := "r1") (head := headA)
    (at_ := tAfter) (decision : Option String := none) : IO Unit :=
  Store.run <| HasModel.save ({ id, owner := "acme", name := "widgets", prNumber := n
                              , headSha := some head, statusRaw := status, ruleId := some rule
                              , createdAt := at_, updatedAt := at_
                              , reviewRaw := decision.map fun d =>
                                  s!"\{\"decision\": \"{d}\", \"body\": \"\", \"comments\": []}"
                              } : Job).toRow

/-- Pull requests discovery found, which no search of the operator's finds: their heads and sizes
    asked for with each search, in one cheap query; one never read, or whose head or state moved,
    read in the same batches as the others; one read lately not read again until `foundSeconds`;
    one merged read once more, and then no more; one whose newest rule-made job was rejected or
    made stale not asked for at all. -/
def foundPullsAreKept : Test := withTempDb do
  let f ← FakeHub.new
  let gh := f.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  f.hits.set #[("reviewed-by", 10, tAfter)]
  setNode f 10 (prNode 10 (timeline := [reviewNode 1 tReview me]))
  setNode f 20 (prNode 20 (author := "bob"))
  setNode f 21 (prNode 21)
  setNode f 22 (prNode 22)
  foundJob 10 "j10" "draft"
  foundJob 20 "j20" "draft"
  foundJob 21 "j21" "rejected"
  foundJob 22 "old22" "draft" (at_ := tBefore)
  foundJob 22 "j22" "stale"
  InboxSync.step gh log settings
  let sized1 ← f.sized.get
  let read1 ← f.queries.get
  let t20 ← Inbox.find "acme" "widgets" 20
  -- Nothing moved: asked of, not read.
  InboxSync.step gh log settings
  let sized2 ← f.sized.get
  let read2 ← f.queries.get
  -- Its head moved.
  setNode f 20 (prNode 20 (author := "bob") (head := headB))
  InboxSync.step gh log settings
  let read3 ← f.queries.get
  -- Merged.
  setNode f 20 (prNode 20 (author := "bob") (head := headB) (state := "MERGED"))
  InboxSync.step gh log settings
  let read4 ← f.queries.get
  let merged ← Inbox.find "acme" "widgets" 20
  InboxSync.step gh log settings
  let sized5 ← f.sized.get
  let read5 ← f.queries.get
  -- Read again for its checks and labels once `foundSeconds` have gone by.
  foundJob 23 "j23" "draft"
  setNode f 23 (prNode 23)
  InboxSync.step gh log settings
  let before ← f.queries.get
  -- A second later: one read in the same second is not due again.
  IO.sleep 1100
  InboxSync.step gh log { settings with foundSeconds := 0 }
  let after ← f.queries.get
  let some repo ← Platform.findRepo "acme" "widgets" | return #["the repository is gone"]
  let rows ← Inbox.ofRepo "acme" "widgets"
  return checkEq sized1 #[#[10, 20]] "one query of heads and sizes, of those found"
    ++ checkEq (read1.map (·.qsort (· < ·))) #[#[10, 20]] "read with the operator's, at once"
    ++ checkEq (t20.map fun t => (t.involvement, t.author, t.state)) (some ([], "bob", "open"))
        "kept with no involvement"
    ++ checkEq (t20.bind (·.additions)) (some 0) "and its size"
    ++ checkEq sized2.size 2 "asked of again with the next search"
    ++ checkEq read2.size read1.size "nothing moved, nothing read"
    ++ checkEq read3.back? (some #[20]) "its head moved: read"
    ++ checkEq read4.back? (some #[20]) "merged: read once more"
    ++ checkEq (merged.map (·.state)) (some "merged") "and kept, merged"
    ++ checkEq sized5.back? (some #[10]) "and no longer asked of"
    ++ checkEq read5.size read4.size "nor read"
    ++ checkEq (after.size - before.size) 1 "a found one read again once due"
    ++ checkEq ((← InboxSync.foundNumbers repo rows).map (·.1)) [10, 23]
        "neither a rejected nor a stale one"

/-- Found pull requests asked for with their `updatedAt`: one GitHub changed without a push — a
    label, a comment — is read at the next search, and the others are seen unmoved. Behind a proxy
    whose rules predate that document, it is asked without, and one with an approving draft is read
    each search's interval instead; one answered in part keeps why. -/
def foundPullsAreFollowed : Test := withTempDb do
  let f ← FakeHub.new
  let gh := f.client
  let log (_ : String) : IO Unit := pure ()
  let _ ← Platform.putRepo "acme" "widgets" {}
  for n in [30, 31] do setNode f n (prNode n)
  foundJob 30 "j30" "draft" (decision := some "approve")
  foundJob 31 "j31" "draft" (decision := some "request_changes")
  InboxSync.updatedRefusedUntil.set 0
  InboxSync.step gh log settings
  let docs1 ← f.sizeDocs.get
  let read1 ← f.queries.get
  let seen1 ← Inbox.find "acme" "widgets" 30
  -- Somebody commented: GitHub's `updatedAt` moved, the head did not.
  setNode f 30 (prNode 30 (updatedAt := tLater))
  InboxSync.step gh log settings
  let read2 ← f.queries.get
  -- A proxy that refuses the new document.
  f.oldProxy.set true
  IO.sleep 1100
  InboxSync.step gh log settings
  let docs3 ← f.sizeDocs.get
  let read3 ← f.queries.get
  let refused ← InboxSync.updatedRefusedUntil.get
  -- A search's interval later, nothing moved: the approving one is read, the other is not.
  -- Instants are whole seconds: two of them, for an interval of one.
  IO.sleep 2100
  InboxSync.step gh log { settings with searchSeconds := 1 }
  let read4 ← f.queries.get
  -- Answered in part.
  f.partial_.set [31]
  setNode f 31 (prNode 31 (head := headB))
  InboxSync.step gh log settings
  let t31 ← Inbox.find "acme" "widgets" 31
  InboxSync.updatedRefusedUntil.set 0
  let updated (q : String) : Bool := (q.splitOn "updatedAt").length > 1
  return checkEq (docs1.map updated) #[true] "asked with updatedAt"
    ++ check (seen1.any (·.seenAt.isSome)) "and seen unmoved"
    ++ checkEq read2.back? (some #[30]) "one GitHub changed is read at the next search"
    ++ checkEq (read2.size - read1.size) 1 "and only it"
    ++ checkEq ((docs3.extract docs1.size docs3.size).map updated) #[true, true, false]
        "refused, asked without it"
    ++ check (refused > 0) "and not with it again for a while"
    ++ checkEq (read3.extract read2.size read3.size) #[#[30]]
        "without it, the approving one read with each search, though nothing moved"
    ++ checkEq (read4.extract read3.size read4.size) #[#[30]] "and only it"
    ++ check (t31.any fun t => t.dirty && t.error.any fun e => (e.splitOn "in part").length > 1)
        "answered in part: kept with why, to be read"

/-- The tokens of a GraphQL document, as kleis's pattern of it takes them (`graphqlPattern` in the
    deployment's `castor/diff-reviewer.nix`): names, and one-character punctuators; spaces, tabs,
    line breaks and commas between them ignored. -/
def graphqlTokens (doc : String) : List String := Id.run do
  let mut out : List String := []
  let mut name := ""
  for c in doc.toList do
    if c.isAlphanum || c == '_' then name := name.push c
    else
      unless name.isEmpty do out := out ++ [name]
      name := ""
      if "[]{}():!$.".toList.contains c then out := out ++ [c.toString]
  unless name.isEmpty do out := out ++ [name]
  return out

/-- The document with `updatedAt` is token for token the pattern the deployment's rules need for it
    (`foundSizesQuery`, as the pull request describes it): `$n` and `p` followed by one or two
    digits, the rest as written. -/
def theFoundSizesDocumentMatchesItsPattern : Test := do
  let words (s : String) : List String := graphqlTokens s
  let pattern (count : Nat) : List String :=
    words "query($owner: String!, $name: String!" ++
    (List.range count).flatMap (fun i => ["$", s!"n{i}"] ++ words ": Int!") ++
    words ") { rateLimit { cost remaining resetAt } repository(owner: $owner, name: $name) {" ++
    (List.range count).flatMap (fun i => [s!"p{i}"] ++ words ": pullRequest(number: $" ++
      [s!"n{i}"] ++ words ") { number headRefOid baseRefOid additions deletions changedFiles \
isDraft state updatedAt }") ++
    words "} }"
  return checkEq (words (Discovery.sizesQuery 3 (updated := true))) (pattern 3) "three"
    ++ checkEq (words (Discovery.sizesQuery 50 (updated := true))) (pattern 50) "fifty"
    ++ checkEq (words (Discovery.sizesQuery 2)).length ((pattern 2).length - 2)
        "the old one lacks only updatedAt"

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
  Inbox.save { t.withCounts me with involvement := ["reviewed"], dirty := false
                                    syncedAt := some tAfter }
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
  -- Thread t1 resolved after the agent was shown it: its report on it is still kept.
  let resolved := prNode 7 (timeline := [reviewNode 1 tReview me "CHANGES_REQUESTED",
                                         labelNode tAfter "alice" "awaiting-author"])
    (threads := [threadNode "t1" [(101, me, "Rename this."), (102, "alice", "Done.")]
                   (resolved := true),
                 threadNode "t2" [(103, me, "Why?")] (resolved := true)])
  if let .ok t' := tracked resolved then
    Inbox.save { t'.withCounts me with involvement := ["reviewed"], dirty := false
                                       syncedAt := some tAfter }
  let submitted ← routeAgent st (agentReq .post "/review"
    (withReport "[{\"id\": 103, \"addressed\": true}, \
{\"id\": 101, \"addressed\": \"partial\", \"note\": \"Renamed once.\"}]"))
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
    ++ checkStatus submitted 200 "the report"
    ++ checkEq (((bodyJson job).getObjValD "previousComments").getArrVal? 0 |>.toOption
        |>.bind (·.getObjValAs? String "addressed" |>.toOption)) (some "partial")
        "kept on the job"
    ++ checkStatus page 200 "the pull request's page"
    ++ checkEq (first.getObjValAs? String "status" |>.toOption) (some "resolved")
        "its status, resolved since"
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

/-! ## The operator's own pull requests -/

/-- Each reason's kind and text. -/
def waitsOf (st : Inbox.Status) : List (String × String) :=
  st.reasons.toList.map fun r => (r.kind, r.text)

/-- The operator's own pull request, open, is `mine`, whatever else they are in, its login in any
    case; what it waits on is read from its reviews — each reviewer's latest decision, a dismissal
    taking it back, a request for changes answered by a re-request or a push after it waiting on
    the reviewer —, its checks, its labels, whether it merges, and what others wrote after the
    operator's last push or comment — not in the same second, not a review that wrote nothing,
    bots aside; what is the operator's move comes first, and says where it goes in the tab.
    Merged, it is `merged`. -/
def ownPullsSayWhatTheyWaitOn : Test := do
  let timeline := [reviewNode 2 tBefore "bob" "APPROVED",
    reviewNode 3 tBefore "carol" "CHANGES_REQUESTED",
    reviewNode 4 tBefore "erin" "CHANGES_REQUESTED",
    reviewNode 5 tBefore "frank" "CHANGES_REQUESTED",
    commitNode tReview headA (who := me), requestNode tReview me (user "carol"),
    commentNode 6 tReview "alice" "Seen in the same second.",
    commentNode 7 tReview me "Fixed, I think.",
    reviewNode 1 tAfter "alice" "CHANGES_REQUESTED", reviewNode 8 tAfter "frank" "DISMISSED",
    commentNode 9 tAfter "alice" "Not quite.", reviewNode 10 tAfter "bob" "COMMENTED",
    reviewNode 11 tAfter "bob" "COMMENTED" (body := "Nice."),
    reviewNode 12 tAfter "gina" "COMMENTED",
    commentNode 13 tAfter "github-actions" "Build done."]
  let node := prNode 7 (author := "ChrisFlav") (timeline := timeline)
    (requests := [user "dave", team "acme/reviewers"])
    (labels := ["maintainer-merge", "t-algebra"]) (assignees := [me])
    (threads := [threadNode "t1" [(201, "gina", "Why this?")] (review := 12)])
  let some st := statusOf node | return #["the pull request did not read"]
  let other := stateOf (prNode 7 (timeline := timeline) (requests := [team "acme/reviewers"]))
  let merged := stateOf (prNode 7 (author := me) (state := "MERGED"))
  let some t := (tracked node).toOption | return #["the pull request did not read"]
  let failing := Inbox.ownWaits me { t with ci := some "FAILURE", mergeable := some false
                                            events := #[], labels := #[] }
  let quiet : Inbox.Tracked := { owner := "acme", name := "widgets", number := 8, author := me }
  let waiting := Inbox.ownWaits me { t with events := #[], labels := #[] }
  let bare := Inbox.ownWaits me quiet
  let byLabel := Inbox.ownWaits me { quiet with labels := #[{ name := "merge-conflict" }] }
  -- Alice's request for changes answered by a push.
  let push : Inbox.Event := { kind := "forcePush", time := tLater, actor := me }
  let pushed := Inbox.ownWaits me
    { t with labels := #[], requests := #[], events := t.events.push push }
  return checkEq st.state "mine" "the operator's own, though requested and assigned"
    ++ checkEq (waitsOf st)
      [("changesRequested", "changes requested by alice"),
       ("newComments", "3 new comments by alice, bob, gina since your last push or comment"),
       ("changesAnswered",
        "changes requested by carol, erin, answered: re-review requested, new commits"),
       ("reviewRequested", "review requested from dave, acme/reviewers"),
       ("approved", "approved by bob"), ("maintainer-merge", "maintainer-merge")]
      "what it waits on, the operator's move first"
    ++ checkEq (Inbox.ownRank st.reasons) 0 "first in the tab"
    ++ checkEq (waitsOf { st with reasons := pushed })
      [("changesAnswered", "changes requested by carol, erin, alice, answered: re-review \
requested, new commits"), ("approved", "approved by bob")]
      "every request for changes answered, and nothing written since the push"
    ++ checkEq (Inbox.ownRank pushed) 4 "waiting on others"
    ++ checkEq other "requested" "another's is what it was"
    ++ checkEq merged "merged" "merged, the operator's own"
    ++ checkEq ((failing.map (·.kind)).toList) ["ciFailing", "conflict", "reviewRequested"]
      "CI failing, a conflict"
    ++ checkEq (Inbox.ownRank failing) 1 "after changes requested"
    ++ checkEq (Inbox.ownRank waiting) 4 "waiting on others: after what is the operator's"
    ++ checkEq (bare.toList.map (·.kind)) ["open"] "nothing to wait on"
    ++ checkEq (Inbox.ownRank byLabel) 2 "a conflict by its label"

/-- The sync searches the operator's own pull requests (`author:`), keeps them as `authored` and
    reads each, open, once more through REST, for whether it merges; they are read again at
    `foundSeconds`. A proxy that refuses the search is no failure: it is asked again in an hour,
    and the others go on. -/
def ownPullsAreFollowed : Test := withTempDb do
  InboxSync.authorRefusedUntil.set 0
  let f ← FakeHub.new
  let gh := f.client
  let logs ← IO.mkRef #[]
  let log (m : String) : IO Unit := logs.modify (·.push m)
  let _ ← Platform.putRepo "acme" "widgets" {}
  f.hits.set #[("author", 20, tAfter), ("reviewed-by", 21, tAfter)]
  f.conflicts.set [20]
  setNode f 20 (prNode 20 (author := me))
  setNode f 21 (prNode 21 (timeline := [reviewNode 1 tReview me]))
  InboxSync.step gh log settings
  let some t20 ← Inbox.find "acme" "widgets" 20 | return #["#20 is not kept"]
  let rest ← f.restReads.get
  let sync ← Inbox.findSync "acme" "widgets"
  let state := (Inbox.status me sync.teams [] t20).state
  let synced := { t20 with syncedAt := some tReview, dirty := false }
  let due (own : String) := (InboxSync.toRead #[synced] tBefore tLater [] tAfter tAfter own).map
    (·.number)
  -- A proxy whose rules predate the search.
  f.noAuthor.set true
  let before ← f.searches.get
  InboxSync.step gh log settings
  let refused ← f.searches.get
  let afterRefusal ← Inbox.findSync "acme" "widgets"
  InboxSync.step gh log settings
  let skipped ← f.searches.get
  let some t20' ← Inbox.find "acme" "widgets" 20 | return #["#20 is gone"]
  InboxSync.authorRefusedUntil.set 0
  return checkEq t20.involvement ["authored"] "found as the operator's own"
    ++ checkEq t20.mergeable (some false) "whether it merges, through REST"
    ++ checkEq rest #[20] "only the operator's own read through REST"
    ++ checkEq state "mine" "in its tab"
    ++ check ((Inbox.ownWaits me t20).any (·.kind == "conflict")) "with its conflict"
    ++ checkEq (due me) #[20] "read again at foundSeconds"
    ++ checkEq (due "") #[] "not as another's"
    ++ checkEq (refused - before) 5 "the refused search, and the four"
    ++ checkEq afterRefusal.error none "no failure"
    ++ check ((← logs.get).any fun m => (m.splitOn "refuses the search of your own").length > 1)
      "said in the log"
    ++ checkEq (skipped - refused) 4 "not asked again within the hour"
    ++ checkEq t20'.state "open" "still kept"

/-- The inbox answers the operator's own as `mine`, with where each goes in the tab; merged, it is
    in the closed ones. -/
def ownPullsInTheApi : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc0 : Workers.Services ← DiffReviewerTest.Workers.services (some gh) (some orch) logs
  let svc : Workers.Services := { svc0 with limits := { svc0.limits with githubLogin := some me } }
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let save (node : Json) (n : Nat) : IO Unit := do
    if let .ok t := tracked node n then
      Inbox.save { t with involvement := ["authored"], dirty := false, syncedAt := some tAfter }
  save (prNode 7 (author := me) (timeline := [reviewNode 1 tReview "alice" "CHANGES_REQUESTED"]))
    7
  save (prNode 8 (author := me) (state := "MERGED") (updatedAt := ← nowIso)) 8
  let inbox ← route st (req .get "/api/v1/inbox")
  let items := ((bodyJson inbox).getObjValD "items").getArr?.toOption.getD #[]
  let of (n : Nat) := (items.find? fun i => (i.getObjValAs? Nat "number").toOption == some n).getD
    .null
  let own := (of 7).getObjValD "own"
  return checkEq ((of 7).getObjValAs? String "state" |>.toOption) (some "mine") "its state"
    ++ checkEq (own.getObjValAs? Nat "rank" |>.toOption, own.getObjValAs? Bool "needsMe"
        |>.toOption) (some 0, some true) "where it goes"
    ++ checkEq ((of 8).getObjValAs? String "state" |>.toOption) (some "merged")
      "merged: in the closed ones"
    ++ checkEq ((of 8).getObjValD "own") Json.null "and no rank"

/-- mathlib's bots are bots, apps by their GraphQL login (no `[bot]`) too: their comments are no
    new comments on the operator's own pull request, nor news since a review began; a person
    whose name ends like a bot's is a person. -/
def mathlibBotsAreBots : Test := do
  let bots := ["mathlib-merge-conflicts", "mathlib-dependent-issues", "mathlib-bors",
    "mathlib-update-dependencies", "mathlib-splicebot", "mathlib-triage", "github-actions",
    "dependabot", "dependabot[bot]", "mathlib4-merge-conflict-bot",
    "leanprover-community-bot-assistant", "leanprover-bot", "Mathlib-Dependent-Issues"]
  let people := ["alice", "talbot", "robot", "mathlib-fan", "bors"]
  let botComments := [commitNode tReview headA (who := me),
    commentNode 1 tAfter "mathlib-dependent-issues" "This PR depends on #1.",
    commentNode 2 tAfter "mathlib-merge-conflicts" "This PR has conflicts."]
  let some t := (tracked (prNode 7 (author := me) (timeline := botComments))).toOption
    | return #["the pull request did not read"]
  let waits := Inbox.ownWaits me t
  return checkEq (bots.filter (!Inbox.isBot ·)) [] "every bot"
    ++ checkEq (people.filter Inbox.isBot) [] "no person"
    ++ checkEq (waits.toList.map (·.kind)) ["open"] "no new comments of bots'"
    ++ checkEq (Inbox.ownRank waits) 4 "not the operator's move"
    ++ checkEq (Inbox.sinceDraft me t tReview).size 0 "no news since a review began"

def all : List (String × Test) :=
  [("stateBeforeAReview", stateBeforeAReview),
   ("triggersFireAfterTheLastReview", triggersFireAfterTheLastReview),
   ("theLastReviewCounts", theLastReviewCounts),
   ("repliesAreNotReviews", repliesAreNotReviews),
   ("threadsSayWhatBecameOfThem", threadsSayWhatBecameOfThem),
   ("assessmentsAreChecked", assessmentsAreChecked),
   ("mentionsAndMarkers", mentionsAndMarkers),
   ("aLifecycleIsRead", aLifecycleIsRead),
   ("triggersAreNamed", triggersAreNamed),
   ("graphqlIsReadOnly", graphqlIsReadOnly),
   ("theSyncKeepsTheInbox", theSyncKeepsTheInbox),
   ("failuresWait", failuresWait),
   ("foundPullsAreKept", foundPullsAreKept),
   ("foundPullsAreFollowed", foundPullsAreFollowed),
   ("theFoundSizesDocumentMatchesItsPattern", theFoundSizesDocumentMatchesItsPattern),
   ("theInboxThroughTheApi", theInboxThroughTheApi),
   ("anInboxlessDatabaseIsMigrated", anInboxlessDatabaseIsMigrated),
   ("ownPullsSayWhatTheyWaitOn", ownPullsSayWhatTheyWaitOn),
   ("ownPullsAreFollowed", ownPullsAreFollowed),
   ("ownPullsInTheApi", ownPullsInTheApi),
   ("mathlibBotsAreBots", mathlibBotsAreBots)]

end DiffReviewerTest.Inbox