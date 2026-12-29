import Lean.Data.Json
import DiffReviewer.Platform
import DiffReviewer.GitHub

open Lean (Json)

/-!
# The inbox

Every review posted under the operator's name (`DIFF_REVIEWER_GITHUB_LOGIN`) is a round of a
conversation: the author answers, pushes, asks again, and the pull request is the operator's to
look at once more. The inbox keeps, for each registered repository, the open pull requests the
operator is involved in — reviewed, assigned, asked to review, directly or through a team,
mentioned, or the author — with their lifecycle as GitHub tells it, and says of each whose move
it is.

  * **What is kept** (`Tracked`). The pull request's title, author, state, labels, heads,
    assignees and the reviews requested; its timeline (`Event`: commits and force-pushes, reviews
    by anyone, comments, requests of reviews and their removal, labels added and removed,
    assignments, merging and closing, and the mentions of the operator found in what was written);
    and its review threads (`Thread`), with whether GitHub calls each resolved or outdated. It is
    read by `DiffReviewer.InboxSync`, through GraphQL, and kept as read: once merged or closed it
    stays, marked so.
  * **Whose move** (`status`), computed when read, under the repository's re-review triggers as
    they are then (`Repo.reReviewTriggers`):
      - *merged* or *closed*;
      - the operator's own, open: *mine*, with what it waits on (`ownWaits`) — changes requested,
        CI failing, a merge conflict, comments since their last push or comment, which are theirs
        to answer; else the reviews requested, the approvals, the merge labels;
      - never reviewed by the operator: *requested*, when their review is requested now, of them
        or of a team of theirs; else *assigned*; else *mentioned*; else nothing to show;
      - reviewed: *waiting for me* when a trigger fired after their last review — each fires on
        what someone else did after it, or in the same second; else *approved*, when that review
        approved; else *waiting on author*. A review that is only replies in threads is not a
        review here (`myReviews`).
    Each state carries its reasons: who did what, when.
  * **Was it addressed?** (`threadStatus`). Each review thread the operator started is `resolved`
    (GitHub's `isResolved`), `outdated` (the lines it was on changed), `replied` (the last word in
    it is somebody else's) or `open`. An agent re-reviewing the pull request is shown those not
    resolved (`previousComments`), and says of each whether the code it reviews addresses it,
    which its job keeps (`Job.previousCommentsRaw`).

  * **What the agent made of it** (`agentReviews`). The strictest finished review by an agent of the
    pull request's head, with the verdict as the agent submitted it and what became of it since,
    and never a plain approval in doubt (`pick`);
    else that one is under way; else that an agent reviewed an older commit, without its verdict.

Logins are kept in lower case, as GitHub compares them.
-/

namespace DiffReviewer.Inbox

/-! ## What is kept of a pull request -/

/-- The longest body kept of a comment or a review in the timeline, in characters. -/
def maxEventBodyChars : Nat := 1000

/-- The longest body kept of a comment in a review thread: what an agent is shown of it. -/
def maxThreadBodyChars : Nat := 4000

/-- The longest title, and commit headline, kept. -/
def maxTitleChars : Nat := 300
def maxHeadlineChars : Nat := 200

/-- `s`, cut to `n` characters, with an ellipsis when it was cut. -/
def cut (s : String) (n : Nat) : String :=
  if s.length ≤ n then s else (s.take n).toString ++ "…"

/-- One thing that happened to a pull request. `kind` is one of `commit`, `forcePush`, `review`,
    `comment`, `reviewRequested`, `reviewRequestRemoved`, `labeled`, `unlabeled`, `assigned`,
    `unassigned`, `merged`, `closed`, `reopened`, `readyForReview`, `convertToDraft` and
    `mention`; a kind this build does not know is kept and shown as it is. -/
structure Event where
  kind    : String
  /-- When, RFC 3339; for a commit, when it was committed, which may be before it was pushed. -/
  time    : String
  /-- Who did it, in lower case; empty when GitHub does not say (a deleted account). -/
  actor   : String := ""
  /-- GitHub's id of a review or a comment. -/
  id      : Option Nat := none
  /-- A review's state: `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED`, `DISMISSED`. -/
  state   : Option String := none
  /-- A review's commit, a commit's own id, a force-push's new head, a merge's commit. -/
  commit  : Option String := none
  label   : Option String := none
  /-- Whom a request or an assignment is of: a login, or `org/slug` for a team (`team`). -/
  subject : Option String := none
  team    : Bool := false
  /-- A review's or a comment's body, cut to `maxEventBodyChars`; a commit's headline. -/
  body    : Option String := none
  url     : Option String := none
  /-- Where a mention is: `description`, `comment`, `review` or `reviewComment`. -/
  place   : Option String := none
  /-- The job whose review this is, by the marker its body carries. -/
  jobId   : Option String := none
  /-- A review that is only replies in threads, without a body, a decision or a thread of its
      own: GitHub makes one of each reply. Not a review for the inbox's purposes. -/
  reply   : Bool := false
  /-- A review with comments in threads, as the threads read say: what it wrote is there, and
      not in its body. -/
  threaded : Bool := false
  deriving Repr, BEq, Inhabited

private def optJson {α : Type} (f : α → Json) : Option α → Json
  | some a => f a
  | none => .null

def Event.toJson (e : Event) : Json :=
  .mkObj [("kind", e.kind), ("at", e.time), ("actor", e.actor),
          ("id", optJson (fun (n : Nat) => (n : Json)) e.id), ("state", optJson Json.str e.state),
          ("commit", optJson Json.str e.commit), ("label", optJson Json.str e.label),
          ("subject", optJson Json.str e.subject), ("team", e.team),
          ("body", optJson Json.str e.body), ("url", optJson Json.str e.url),
          ("place", optJson Json.str e.place), ("jobId", optJson Json.str e.jobId),
          ("reply", e.reply), ("threaded", e.threaded)]

private def str? (j : Json) (k : String) : Option String := (j.getObjValAs? String k).toOption

private def nat? (j : Json) (k : String) : Option Nat := (j.getObjValAs? Nat k).toOption

/-- The login of the object under `k` (`{"login": …}`), in lower case. -/
private def login? (j : Json) (k : String) : Option String :=
  ((j.getObjVal? k).bind (·.getObjValAs? String "login")).toOption.map String.toLower

def Event.ofJson? (j : Json) : Option Event := do
  let kind ← str? j "kind"
  let time ← str? j "at"
  return { kind, time, actor := (str? j "actor").getD "", id := nat? j "id"
         , state := str? j "state", commit := str? j "commit", label := str? j "label"
         , subject := str? j "subject", team := (j.getObjValAs? Bool "team").toOption.getD false
         , body := str? j "body", url := str? j "url", place := str? j "place"
         , jobId := str? j "jobId", reply := (j.getObjValAs? Bool "reply").toOption.getD false
         , threaded := (j.getObjValAs? Bool "threaded").toOption.getD false }

/-- A review of a person's or a team's that is requested. -/
structure Requested where
  /-- A login, or `org/slug` for a team; in lower case. -/
  who  : String
  team : Bool := false
  deriving Repr, BEq, Inhabited

def Requested.toJson (r : Requested) : Json :=
  if r.team then .mkObj [("team", r.who)] else .mkObj [("login", r.who)]

def Requested.ofJson? (j : Json) : Option Requested :=
  match str? j "team", str? j "login" with
  | some t, _ => some { who := t.toLower, team := true }
  | none, some l => some { who := l.toLower }
  | none, none => none

/-- One comment of a review thread. -/
structure ThreadComment where
  id       : Nat
  author   : String
  body     : String
  time     : String
  url      : String := ""
  /-- The review it was submitted with. -/
  reviewId : Option Nat := none
  deriving Repr, BEq, Inhabited

def ThreadComment.toJson (c : ThreadComment) : Json :=
  .mkObj [("id", c.id), ("author", c.author), ("body", c.body), ("at", c.time), ("url", c.url),
          ("reviewId", optJson (fun (n : Nat) => (n : Json)) c.reviewId)]

def ThreadComment.ofJson? (j : Json) : Option ThreadComment := do
  return { id := ← nat? j "id", author := (str? j "author").getD "", body := (str? j "body").getD ""
         , time := (str? j "at").getD "", url := (str? j "url").getD ""
         , reviewId := nat? j "reviewId" }

/-- A review thread: inline comments on one place of the diff, the first one starting it. -/
structure Thread where
  /-- GitHub's node id of the thread. -/
  id           : String
  path         : String
  /-- The line it is on at the head now, none once outdated; and the line it was written on. -/
  line         : Option Nat := none
  originalLine : Option Nat := none
  resolved     : Bool := false
  outdated     : Bool := false
  resolvedBy   : Option String := none
  comments     : Array ThreadComment := #[]
  /-- Whether it has more comments than were read. -/
  truncated    : Bool := false
  deriving Repr, BEq, Inhabited

def Thread.toJson (t : Thread) : Json :=
  .mkObj [("id", t.id), ("path", t.path),
          ("line", optJson (fun (n : Nat) => (n : Json)) t.line),
          ("originalLine", optJson (fun (n : Nat) => (n : Json)) t.originalLine),
          ("resolved", t.resolved), ("outdated", t.outdated),
          ("resolvedBy", optJson Json.str t.resolvedBy),
          ("comments", .arr (t.comments.map (·.toJson))), ("truncated", t.truncated)]

def Thread.ofJson? (j : Json) : Option Thread := do
  let comments := match j.getObjVal? "comments" >>= (·.getArr?) with
    | .ok cs => cs.filterMap ThreadComment.ofJson?
    | .error _ => #[]
  let bool (k : String) := (j.getObjValAs? Bool k).toOption.getD false
  return { id := ← str? j "id", path := (str? j "path").getD "", line := nat? j "line"
         , originalLine := nat? j "originalLine", resolved := bool "resolved"
         , outdated := bool "outdated", resolvedBy := str? j "resolvedBy", comments
         , truncated := bool "truncated" }

/-- A pull request in the inbox. -/
structure Tracked where
  owner       : String
  name        : String
  number      : Nat
  title       : String := ""
  author      : String := ""
  /-- `open`, `merged` or `closed`. -/
  state       : String := "open"
  draft       : Bool := false
  headSha     : Option String := none
  baseSha     : Option String := none
  labels      : Array GitHub.Label := #[]
  assignees   : Array String := #[]
  requests    : Array Requested := #[]
  /-- The head commit's checks, rolled up: `SUCCESS`, `FAILURE`, `PENDING`, `ERROR`, … -/
  ci          : Option String := none
  openedAt    : Option String := none
  updatedAt   : Option String := none
  closedAt    : Option String := none
  /-- Oldest first. -/
  events      : Array Event := #[]
  threads     : Array Thread := #[]
  truncated   : Bool := false
  /-- When the timeline was read in part: the time of the oldest of its events that was read.
      What happened before it is not known, but for the operator's own reviews. -/
  timelineFrom : Option String := none
  /-- `reviewed`, `assigned`, `requested`, `mentioned`, `authored`: what the last searches found. -/
  involvement : List String := []
  searchUpdatedAt  : Option String := none
  seenAt           : Option String := none
  fetchedUpdatedAt : Option String := none
  syncedAt         : Option String := none
  dirty       : Bool := true
  error       : Option String := none
  /-- How many of the operator's threads are in each status as of the last read, as stored
      (`ThreadCounts`, JSON); none when it was not counted. -/
  countsRaw   : Option String := none
  /-- Reads that failed in a row, and when the next may be. -/
  failures    : Nat := 0
  retryAt     : Option String := none
  /-- Of one discovery found (`foundJob`), its size as last read; none of the others. -/
  additions    : Option Nat := none
  deletions    : Option Nat := none
  changedFiles : Option Nat := none
  /-- Of one of the operator's own, whether it merges without conflicts, as GitHub's REST read of
      it last said (`InboxSync.readMergeable`); none when it did not say, and of the others. -/
  mergeable    : Option Bool := none
  deriving Repr, Inhabited

def Tracked.slug (t : Tracked) : String := s!"{t.owner}/{t.name}#{t.number}"

/-- The pull request on github.com. -/
def Tracked.url (t : Tracked) : String := s!"https://github.com/{t.owner}/{t.name}/pull/{t.number}"

private def arrOf {α : Type} (raw : String) (f : Json → Option α) : Array α :=
  match Json.parse raw >>= (·.getArr?) with
  | .ok xs => xs.filterMap f
  | .error _ => #[]

/-- `r` as kept; without its threads unless `threads`, for a list that shows only their counts. -/
def Tracked.ofRow (r : Store.InboxPullRow) (threads := true) : Tracked :=
  { owner := r.owner, name := r.name, number := r.number.toNat, title := r.title
  , author := r.author, state := r.state, draft := r.draft, headSha := r.head_sha
  , baseSha := r.base_sha
  , labels := (match Json.parse r.labels with
      | .ok j => GitHub.labelsOfJson j
      | .error _ => #[])
  , assignees := arrOf r.assignees (·.getStr?.toOption)
  , requests := arrOf r.requests Requested.ofJson?, ci := r.ci_state, openedAt := r.opened_at
  , updatedAt := r.updated_at, closedAt := r.closed_at
  , events := arrOf r.events Event.ofJson?
  , threads := if threads then arrOf r.threads Thread.ofJson? else #[]
  , truncated := r.truncated, timelineFrom := r.timeline_from
  , involvement := stringsOfRaw (some r.involvement)
  , searchUpdatedAt := r.search_updated_at, seenAt := r.seen_at
  , fetchedUpdatedAt := r.fetched_updated_at, syncedAt := r.synced_at, dirty := r.dirty
  , error := r.error, countsRaw := r.thread_counts, failures := (r.failures.getD 0).toNat
  , retryAt := r.retry_at, additions := r.additions.map (·.toNat)
  , deletions := r.deletions.map (·.toNat), changedFiles := r.changed_files.map (·.toNat)
  , mergeable := r.mergeable }

def Tracked.toRow (t : Tracked) : Store.InboxPullRow :=
  { owner := t.owner, name := t.name, number := t.number, title := t.title, author := t.author
  , state := t.state, draft := t.draft, head_sha := t.headSha, base_sha := t.baseSha
  , labels := Platform.labelsString t.labels
  , assignees := rawOfStrings t.assignees.toList
  , requests := (Json.arr (t.requests.map (·.toJson))).compress, ci_state := t.ci
  , opened_at := t.openedAt, updated_at := t.updatedAt, closed_at := t.closedAt
  , events := (Json.arr (t.events.map (·.toJson))).compress
  , threads := (Json.arr (t.threads.map (·.toJson))).compress, truncated := t.truncated
  , timeline_from := t.timelineFrom
  , involvement := rawOfStrings t.involvement, search_updated_at := t.searchUpdatedAt
  , seen_at := t.seenAt, fetched_updated_at := t.fetchedUpdatedAt, synced_at := t.syncedAt
  , dirty := t.dirty, error := t.error, thread_counts := t.countsRaw
  , failures := some t.failures, retry_at := t.retryAt
  , additions := t.additions.map Int.ofNat, deletions := t.deletions.map Int.ofNat
  , changed_files := t.changedFiles.map Int.ofNat, mergeable := t.mergeable }

/-! ## Reading GitHub's answer -/

/-- Whether `body` mentions `login`: `@login`, in any case, not inside a word or an address before
    it (`me@login.org`), nor followed by more of a login (`@login-bot`). -/
def mentions (login body : String) : Bool :=
  let parts := body.toLower.splitOn ("@" ++ login.toLower)
  let rec go : List String → Bool
    | a :: b :: rest =>
      let before := a.toList.getLast?
      let after := b.toList.head?
      let startOk := before.all fun c => !(c.isAlphanum || c == '-' || c == '_' || c == '/' ||
        c == '.' || c == '`')
      let endOk := after.all fun c => !(c.isAlphanum || c == '-' || c == '_')
      (startOk && endOk) || go (b :: rest)
    | _ => false
  go parts

/-- The id of the job whose marker (`<!-- diff-reviewer job <id> -->`) `body` carries, if it
    carries one: what links a review the platform posted to its job. -/
def jobOfBody (body : String) : Option String := do
  let rest ← (body.splitOn "<!-- diff-reviewer job ").getLast?
  guard ((body.splitOn "<!-- diff-reviewer job ").length > 1)
  let id := String.ofList (rest.toList.takeWhile (·.isAlphanum))
  guard (!id.isEmpty && (rest.drop id.length).toString.startsWith " -->")
  return id

/-- `body` without the platform's marker at its end, and cut to `n` characters. -/
def shownBody (body : String) (n : Nat := maxEventBodyChars) : String :=
  let b := match jobOfBody body with
    | some id =>
      let m := s!"<!-- diff-reviewer job {id} -->"
      ((body.splitOn m).headD body).trimAsciiEnd.toString
    | none => body
  cut b n

/-- The most commits of a pull request's timeline, reviews by anyone, and so on, read: GitHub's
    largest page. Older events are not read; the operator's own reviews are read apart from the
    rest (`mine`), so that their last review is always known. -/
def timelinePage : Nat := 100

/-- The fields read of each pull request (`pullsQuery`). -/
def pullFragment : String :=
"fragment pr on PullRequest {
  number title state isDraft createdAt updatedAt closedAt body lastEditedAt
  author { login }
  headRefOid baseRefOid
  labels(first: 30) { nodes { name color description } }
  assignees(first: 20) { nodes { login } }
  reviewRequests(first: 30) {
    nodes { requestedReviewer { __typename ... on User { login } ... on Team { combinedSlug } } }
  }
  commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
  mine: reviews(last: 50, author: $login) {
    nodes {
      databaseId state submittedAt body url commit { oid } author { login }
      comments(first: 10) { totalCount nodes { replyTo { databaseId } } }
    }
  }
  reviewThreads(last: 100) {
    totalCount
    nodes {
      id isResolved isOutdated path line originalLine resolvedBy { login }
      comments(first: 1) {
        totalCount
        nodes { databaseId author { login } body createdAt url pullRequestReview { databaseId } }
      }
      latest: comments(last: 49) {
        nodes { databaseId author { login } body createdAt url pullRequestReview { databaseId } }
      }
    }
  }
  timelineItems(last: 100, itemTypes: [PULL_REQUEST_COMMIT, PULL_REQUEST_REVIEW, ISSUE_COMMENT,
      REVIEW_REQUESTED_EVENT, REVIEW_REQUEST_REMOVED_EVENT, LABELED_EVENT, UNLABELED_EVENT,
      ASSIGNED_EVENT, UNASSIGNED_EVENT, MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT,
      HEAD_REF_FORCE_PUSHED_EVENT, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT]) {
    filteredCount
    nodes {
      __typename
      ... on PullRequestCommit {
        commit { oid messageHeadline committedDate author { user { login } } }
      }
      ... on PullRequestReview {
        databaseId state submittedAt body url commit { oid } author { login }
      }
      ... on IssueComment { databaseId body createdAt url author { login } }
      ... on ReviewRequestedEvent {
        createdAt actor { login }
        requestedReviewer { __typename ... on User { login } ... on Team { combinedSlug } }
      }
      ... on ReviewRequestRemovedEvent {
        createdAt actor { login }
        requestedReviewer { __typename ... on User { login } ... on Team { combinedSlug } }
      }
      ... on LabeledEvent { createdAt actor { login } label { name } }
      ... on UnlabeledEvent { createdAt actor { login } label { name } }
      ... on AssignedEvent {
        createdAt actor { login } assignee { __typename ... on User { login } }
      }
      ... on UnassignedEvent {
        createdAt actor { login } assignee { __typename ... on User { login } }
      }
      ... on MergedEvent { createdAt actor { login } commit { oid } }
      ... on ClosedEvent { createdAt actor { login } }
      ... on ReopenedEvent { createdAt actor { login } }
      ... on HeadRefForcePushedEvent { createdAt actor { login } afterCommit { oid } }
      ... on ReadyForReviewEvent { createdAt actor { login } }
      ... on ConvertToDraftEvent { createdAt actor { login } }
    }
  }
}"

/-- The query of pull requests `numbers` of a repository, one alias each (`p0`, `p1`, …), and of
    what the query cost; its variables are `pullsVariables`, in lower case. kleis's
    `diff-reviewer-poster` grant allows this document (and `teamsQuery`) and no other, token by
    token: a change to either needs the grant changed with it. -/
def pullsQuery (count : Nat) : String :=
  let vars := ", ".intercalate ((List.range count).map (s!"$n{·}: Int!"))
  let aliases := "\n".intercalate ((List.range count).map fun i =>
    s!"    p{i}: pullRequest(number: $n{i}) \{ ...pr }")
  s!"query($owner: String!, $name: String!, $login: String!, {vars}) \{
  rateLimit \{ cost remaining resetAt }
  repository(owner: $owner, name: $name) \{
{aliases}
  }
}
{pullFragment}"

def pullsVariables (owner name login : String) (numbers : Array Nat) : Json :=
  .mkObj ([("owner", (owner.toLower : Json)), ("name", name.toLower),
           ("login", login.toLower)] ++
    (numbers.toList.zipIdx.map fun (n, i) => (s!"n{i}", (n : Json))))

/-- The query of the teams of organization `$org` that `$login` is a member of. A token that may
    not read them (no `read:org`), or an owner that is a person, answers none. -/
def teamsQuery : String :=
"query($org: String!, $login: String!) {
  organization(login: $org) { teams(first: 100, userLogins: [$login]) { nodes { combinedSlug } } }
}"

/-- The teams `data` of `teamsQuery` names, in lower case. -/
def teamsOfAnswer (data : Json) : List String :=
  match (data.getObjVal? "organization" >>= (·.getObjVal? "teams") >>= (·.getObjVal? "nodes") >>=
      (·.getArr?)) with
  | .ok ns => ns.toList.filterMap fun n => (str? n "combinedSlug").map String.toLower
  | .error _ => []

private def nodes (j : Json) (k : String) : Array Json :=
  match j.getObjVal? k >>= (·.getObjVal? "nodes") >>= (·.getArr?) with
  | .ok ns => ns
  | .error _ => #[]

private def requestedOf? (j : Json) : Option Requested :=
  match (j.getObjVal? "requestedReviewer").toOption with
  | some r => match str? r "__typename" with
    | some "Team" => (str? r "combinedSlug").map fun s => { who := s.toLower, team := true }
    | _ => (str? r "login").map fun l => { who := l.toLower }
  | none => none

/-- A review as an event, from a `PullRequestReview` node; none for one still pending, which only
    its author sees. -/
private def reviewEvent? (n : Json) : Option Event := do
  let time ← str? n "submittedAt"
  let state := str? n "state"
  guard (state != some "PENDING")
  let body := (str? n "body").getD ""
  return { kind := "review", time, actor := (login? n "author").getD "", id := nat? n "databaseId"
         , state
         , commit := ((n.getObjVal? "commit").toOption.bind (str? · "oid")).map String.toLower
         , body := shownBody body, url := str? n "url", jobId := jobOfBody body }

/-- The events of a timeline node, as `pullFragment` reads it: the event itself, and a mention of
    `login` when what it wrote mentions them. -/
private def eventsOfNode (login : String) (n : Json) : Array Event :=
  let actor := (login? n "actor").getD ""
  let at_ := (str? n "createdAt").getD ""
  let one (e : Event) : Array Event := #[e]
  match str? n "__typename" with
  | some "PullRequestCommit" =>
    match (n.getObjVal? "commit").toOption with
    | some c =>
      let author := ((c.getObjVal? "author" >>= (·.getObjVal? "user")).toOption.bind
        (str? · "login")).map String.toLower
      one { kind := "commit", time := (str? c "committedDate").getD "", actor := author.getD ""
          , commit := (str? c "oid").map String.toLower
          , body := (str? c "messageHeadline").map (cut · maxHeadlineChars) }
    | none => #[]
  | some "PullRequestReview" =>
    match reviewEvent? n with
    | some e =>
      let raw := (str? n "body").getD ""
      if e.actor != login.toLower && mentions login raw then
        #[e, { kind := "mention", time := e.time, actor := e.actor, place := some "review"
             , url := e.url, body := some (cut raw 300), id := e.id }]
      else #[e]
    | none => #[]
  | some "IssueComment" =>
    let raw := (str? n "body").getD ""
    let author := (login? n "author").getD ""
    let e : Event := { kind := "comment", time := at_, actor := author, id := nat? n "databaseId"
                     , body := shownBody raw, url := str? n "url", jobId := jobOfBody raw }
    if author != login.toLower && mentions login raw then
      #[e, { kind := "mention", time := at_, actor := author, place := some "comment"
           , url := e.url, body := some (cut raw 300), id := e.id }]
    else #[e]
  | some "ReviewRequestedEvent" | some "ReviewRequestRemovedEvent" =>
    let kind := if str? n "__typename" == some "ReviewRequestedEvent" then "reviewRequested"
      else "reviewRequestRemoved"
    let r := requestedOf? n
    one { kind, time := at_, actor, subject := r.map (·.who), team := r.any (·.team) }
  | some "LabeledEvent" | some "UnlabeledEvent" =>
    let kind := if str? n "__typename" == some "LabeledEvent" then "labeled" else "unlabeled"
    one { kind, time := at_, actor
        , label := (n.getObjVal? "label").toOption.bind (str? · "name") }
  | some "AssignedEvent" | some "UnassignedEvent" =>
    let kind := if str? n "__typename" == some "AssignedEvent" then "assigned" else "unassigned"
    one { kind, time := at_, actor, subject := login? n "assignee" }
  | some "MergedEvent" =>
    one { kind := "merged", time := at_, actor
        , commit := ((n.getObjVal? "commit").toOption.bind (str? · "oid")).map String.toLower }
  | some "ClosedEvent" => one { kind := "closed", time := at_, actor }
  | some "ReopenedEvent" => one { kind := "reopened", time := at_, actor }
  | some "HeadRefForcePushedEvent" =>
    one { kind := "forcePush", time := at_, actor
        , commit := ((n.getObjVal? "afterCommit").toOption.bind (str? · "oid")).map String.toLower }
  | some "ReadyForReviewEvent" => one { kind := "readyForReview", time := at_, actor }
  | some "ConvertToDraftEvent" => one { kind := "convertToDraft", time := at_, actor }
  | _ => #[]

/-- `t` as GitHub's `PullRequest` node `j` (`pullFragment`) says it is now, read for `login`:
    everything but the sync's own bookkeeping, which is left as it was. -/
def Tracked.withLifecycle (t : Tracked) (login : String) (j : Json) : Except String Tracked := do
  let number ← j.getObjValAs? Nat "number"
  unless number == t.number do throw s!"GitHub answered #{number} for #{t.number}"
  let me := login.toLower
  let state := match str? j "state" with
    | some "MERGED" => "merged"
    | some "CLOSED" => "closed"
    | _ => "open"
  let author := (login? j "author").getD ""
  let openedAt := str? j "createdAt"
  let body := (str? j "body").getD ""
  -- A mention in the description dates from when the pull request was opened: an edit would
  -- re-date one that was there from the start, which is worse than missing one an edit added.
  -- (`lastEditedAt` is read, and not used for this.)
  let description : Array Event :=
    if author != me && mentions login body then
      #[{ kind := "mention", time := openedAt.getD ""
        , actor := author, place := some "description", url := some t.url
        , body := some (cut body 300) }]
    else #[]
  let timeline := (j.getObjVal? "timelineItems").toOption.getD .null
  let fromTimeline := (nodes j "timelineItems").flatMap (eventsOfNode login)
  -- The operator's reviews, read apart: every one of them, whatever the timeline's page holds.
  let seen := fromTimeline.filterMap fun e => if e.kind == "review" then e.id else none
  let mine := (nodes j "mine").filterMap reviewEvent? |>.filter fun e =>
    !(e.id.any seen.contains)
  -- The operator's reviews that are only replies: a comment, no body, every comment a reply.
  let replies := (nodes j "mine").filterMap fun n => do
    guard (str? n "state" == some "COMMENTED" && ((str? n "body").getD "").trimAscii.isEmpty)
    let cs := (n.getObjVal? "comments").toOption.getD .null
    let read := nodes n "comments"
    guard (read.size > 0 && (nat? cs "totalCount").getD read.size == read.size)
    guard (read.all fun c => (c.getObjVal? "replyTo").toOption.any (· != .null))
    nat? n "databaseId"
  let threadsJ := (j.getObjVal? "reviewThreads").toOption.getD .null
  let threads := (nodes j "reviewThreads").map fun th =>
    let comment (c : Json) : ThreadComment :=
      { id := (nat? c "databaseId").getD 0, author := (login? c "author").getD ""
      , body := shownBody ((str? c "body").getD "") maxThreadBodyChars
      , time := (str? c "createdAt").getD "", url := (str? c "url").getD ""
      , reviewId := (c.getObjVal? "pullRequestReview").toOption.bind (nat? · "databaseId") }
    -- The first comment, which says whose thread it is, and the latest, which say where it is.
    let first := (nodes th "comments").map comment
    let latest := (nodes th "latest").map comment |>.filter fun c => !first.any (·.id == c.id)
    let cs := first ++ latest
    let total := ((th.getObjVal? "comments").toOption.bind (nat? · "totalCount")).getD cs.size
    ({ id := (str? th "id").getD "", path := (str? th "path").getD "", line := nat? th "line"
     , originalLine := nat? th "originalLine"
     , resolved := (th.getObjValAs? Bool "isResolved").toOption.getD false
     , outdated := (th.getObjValAs? Bool "isOutdated").toOption.getD false
     , resolvedBy := login? th "resolvedBy", comments := cs, truncated := total > cs.size }
      : Thread)
  -- A mention in a review thread's comment, as one in the timeline.
  let inThreads := threads.flatMap fun th => th.comments.filterMap fun c =>
    if c.author != me && mentions login c.body then
      some { kind := "mention", time := c.time, actor := c.author, place := some "reviewComment"
           , url := some c.url, body := some (cut c.body 300), id := some c.id }
    else none
  let events := (description ++ fromTimeline ++ mine ++ inThreads).toList.mergeSort
    (fun a b => a.time ≤ b.time) |>.toArray
  let events := events.map fun e =>
    if e.kind == "review" && e.id.any replies.contains then { e with reply := true } else e
  -- Which reviews have comments in the threads read.
  let events := events.map fun e =>
    if e.kind == "review" && e.id.any (fun id => threads.any (·.comments.any (·.reviewId == id)))
    then { e with threaded := true } else e
  let total (x : Json) := (nat? x "totalCount").getD 0
  let timelineCut := (nat? timeline "filteredCount").getD 0 > (nodes j "timelineItems").size
  let ci := (nodes j "commits")[0]?.bind fun n =>
    (n.getObjVal? "commit" >>= (·.getObjVal? "statusCheckRollup")).toOption.bind (str? · "state")
  return { t with
    title := cut ((str? j "title").getD t.title) maxTitleChars, author, state
    draft := (j.getObjValAs? Bool "isDraft").toOption.getD false
    headSha := (str? j "headRefOid").map String.toLower
    baseSha := (str? j "baseRefOid").map String.toLower
    labels := (GitHub.labelsOfJson (.arr (nodes j "labels")))
    assignees := (nodes j "assignees").filterMap fun a => (str? a "login").map String.toLower
    requests := (nodes j "reviewRequests").filterMap requestedOf?
    ci, openedAt, updatedAt := str? j "updatedAt", closedAt := str? j "closedAt"
    events, threads
    truncated := timelineCut || total threadsJ > threads.size
    timelineFrom := if timelineCut then
        (fromTimeline.map (·.time)).foldl (init := none) fun m x =>
          if x.isEmpty then m else some (match m with
            | some y => if x < y then x else y
            | none => x)
      else none }

/-! ## Whose move it is -/

/-- Why a pull request is in the state it is: what happened, who did it, and when. -/
structure Reason where
  /-- What fired: a trigger's name (`mention`, `reRequest`, `newCommits`, `labelRemoved`), or the
      state's own (`requested`, `assigned`, `mentioned`, `reviewed`, `approved`, `merged`,
      `closed`). -/
  kind  : String
  /-- When; none when what fired is a state of now with no event read for it. -/
  time  : Option String := none
  actor : String := ""
  /-- In a sentence. -/
  text  : String
  url   : Option String := none
  deriving Repr, BEq, Inhabited

def Reason.toJson (r : Reason) : Json :=
  .mkObj [("kind", r.kind), ("at", optJson Json.str r.time), ("actor", r.actor), ("text", r.text),
          ("url", optJson Json.str r.url)]

/-- Whose move a pull request is, for the operator. `state` is `waitingForMe`, `requested`,
    `assigned`, `mentioned`, `waitingOnAuthor`, `approved`, `mine` (the operator's own, open:
    `ownWaits` its reasons), `merged`, `closed`, or `none` when none of them holds (a review
    request was withdrawn before they reviewed). -/
structure Status where
  state     : String
  /-- When it became so: what fired first, the request, the review. -/
  since     : Option String := none
  /-- The first says most; a pull request waiting for the operator has one per trigger fired. -/
  reasons   : Array Reason := #[]
  /-- The operator's last review. -/
  lastReview : Option Event := none
  /-- Of whom a review is requested now that is the operator's: `login`, or a team's `org/slug`. -/
  requested : Option Requested := none
  assigned  : Bool := false
  deriving Repr, Inhabited

/-- The operator's reviews of `t`, oldest first: not those that are only replies in threads,
    which neither answer a trigger nor say which commit was reviewed. -/
def myReviews (me : String) (t : Tracked) : Array Event :=
  t.events.filter fun e => e.kind == "review" && !e.reply && e.actor == me.toLower

/-- The review requests standing now that are the operator's: of them, or of a team of theirs. -/
def requestsOf (me : String) (teams : List String) (t : Tracked) : Array Requested :=
  t.requests.filter fun r => if r.team then teams.contains r.who else r.who == me.toLower

/-- The first of `requestsOf`. -/
def requestedOf (me : String) (teams : List String) (t : Tracked) : Option Requested :=
  (requestsOf me teams t)[0]?

private def short (sha : String) : String := (sha.take 7).toString

private def by_ (actor : String) : String := if actor.isEmpty then "" else s!" by {actor}"

/-- The latest event of `t` with `p`, if there is one. -/
private def latest (t : Tracked) (p : Event → Bool) : Option Event :=
  t.events.reverse.find? p

/-- Why a review is requested of `r` now: the latest request of it that `t`'s timeline holds. -/
private def requestReason (t : Tracked) (r : Requested) (kind : String) (again : Bool) : Reason :=
  let ev := latest t fun e => e.kind == "reviewRequested" && e.subject == some r.who
  let what := if again then "review re-requested" else "review requested"
  let via := if r.team then s!" of {r.who}" else ""
  { kind, time := ev.map (·.time), actor := (ev.map (·.actor)).getD ""
  , text := s!"{what}{via}{by_ ((ev.map (·.actor)).getD "")}" }

/-- What fired of `trigger` after the operator's last review `last`: each on what someone other
    than the operator did after it. -/
def fired (me : String) (teams : List String) (t : Tracked) (last : Event) (trigger : Trigger) :
    Array Reason :=
  let me := me.toLower
  -- In the same second as the review counts: GitHub's times are to the second, and what
  -- someone else did then the operator had not seen.
  let after (e : Event) : Bool := e.time ≥ last.time && e.actor != me
  match trigger with
  | .mention =>
    (t.events.filter fun e => e.kind == "mention" && after e).map fun e =>
      let place := match e.place with
        | some "description" => "the description"
        | some "review" => "a review"
        | some "reviewComment" => "a review comment"
        | _ => "a comment"
      { kind := "mention", time := some e.time, actor := e.actor, url := e.url
      , text := s!"mentioned{by_ e.actor} in {place}" }
  | .reRequest =>
    -- A request standing now, of the operator or of any team of theirs, that was made after the
    -- review. GitHub drops a request when its reviewer reviews, but not for a reply in a thread,
    -- nor a team's for a member's review. One the timeline read holds no making of is taken to
    -- be since only when the timeline was read in part and the review is older than all of what
    -- was read: when the review is inside what was read, so would a request since be.
    let since (r : Requested) : Bool :=
      match latest t fun e => e.kind == "reviewRequested" && e.subject == some r.who with
      | some e => after e
      | none => t.timelineFrom.any (last.time < ·)
    match (requestsOf me teams t).find? since with
    | some r => #[requestReason t r "reRequest" true]
    | none => #[]
  | .newCommits =>
    match last.commit, t.headSha with
    | some c, some h =>
      if c == h then #[] else
      let ev := latest t fun e => (e.kind == "commit" || e.kind == "forcePush") && after e
      let ev := ev <|> latest t fun e => e.kind == "commit" || e.kind == "forcePush"
      #[{ kind := "newCommits", time := ev.map (·.time), actor := (ev.map (·.actor)).getD ""
        , text := s!"new commits since your review of {short c} (head {short h})" }]
    | _, _ => #[]
  | .labelRemoved name =>
    let same (l : String) := l.toLower == name.toLower
    if t.labels.any (same ·.name) then #[] else
    -- Its latest removal, which must be somebody else's, after the review.
    match latest t fun e => e.kind == "unlabeled" && e.label.any same with
    | some e =>
      if !after e then #[] else
      #[{ kind := "labelRemoved", time := some e.time, actor := e.actor
        , text := s!"label {name} removed{by_ e.actor}" }]
    | none => #[]

/-- The accounts known to do a bot's work, whose comments say nothing a person said: GitHub's
    apps that post on mathlib4 — GitHub Actions, Dependabot and mathlib's own (`mathlib-bors`,
    `mathlib-merge-conflicts`, `mathlib-dependent-issues`, `mathlib-update-dependencies`,
    `mathlib-splicebot`, `mathlib-triage`) — and the bot accounts that are users
    (`mathlib4-merge-conflict-bot`, `leanprover-community-bot-assistant`, `leanprover-bot`).
    GraphQL names an app by its slug alone, without the `[bot]` REST adds, so an app must be
    listed to be known. -/
def knownBots : List String :=
  ["github-actions", "dependabot", "mathlib-bors", "mathlib-merge-conflicts",
   "mathlib-dependent-issues", "mathlib-update-dependencies", "mathlib-splicebot",
   "mathlib-triage", "mathlib4-merge-conflict-bot", "leanprover-community-bot-assistant",
   "leanprover-bot", "leanprover-community-mathlib4-bot"]

/-- Whether `login` is a bot's: one of `knownBots`, or a GitHub app's as REST names it (`…[bot]`).
    A guess by any other part of the name would take a person for one. -/
def isBot (login : String) : Bool :=
  let l := login.toLower
  l.endsWith "[bot]" || knownBots.contains l

/-! ## The operator's own pull requests -/

/-- The labels that say one of the operator's own pull requests waits on a maintainer to merge it:
    mathlib's, which any repository may use. -/
def mergeLabels : List String := ["maintainer-merge", "ready-to-merge"]

/-- The label a bot puts on a pull request whose branch conflicts with its base: mathlib's. -/
def conflictLabel : String := "merge-conflict"

/-- The latest decisive review of each reviewer of `t` but `me`, oldest first: approving or
    requesting changes. A review of comments leaves the decision before it standing; one
    dismissed takes it back. -/
def decisions (me : String) (t : Tracked) : Array Event := Id.run do
  let mut out : Array Event := #[]
  for e in t.events do
    unless e.kind == "review" && !e.reply && !e.actor.isEmpty && e.actor != me do continue
    match e.state with
    | some "APPROVED" | some "CHANGES_REQUESTED" =>
      out := (out.filter (·.actor != e.actor)).push e
    | some "DISMISSED" => out := out.filter (·.actor != e.actor)
    | _ => pure ()
  return out

/-- When `me` last pushed to `t` or wrote on it, as its timeline read it: a commit or force-push of
    theirs, a comment, a review or a reply in a thread. -/
def lastOwnMove (me : String) (t : Tracked) : Option String :=
  (t.events.reverse.find? fun e => e.actor == me &&
    ["commit", "forcePush", "comment", "review"].contains e.kind).map (·.time)

/-- Whether review `e` wrote anything: a body, or comments in threads (`Event.threaded`). An
    approval, a request for changes or a dismissal with neither is a decision, no comment. -/
def Event.wrote (e : Event) : Bool :=
  e.threaded || e.body.any (!·.trimAscii.isEmpty)

/-- What others wrote on `t` after `me`'s last push or comment (`lastOwnMove`; all that was read,
    when the timeline has none of theirs), not in the same second, which they had seen: comments,
    and reviews that wrote anything (`Event.wrote`) — replies in threads too —, by anyone but `me`
    and the bots (`isBot`). -/
def newComments (me : String) (t : Tracked) : Array Event :=
  let since := lastOwnMove me t
  t.events.filter fun e => (e.kind == "comment" || (e.kind == "review" && e.wrote)) &&
    !e.actor.isEmpty && e.actor != me && !isBot e.actor && since.all (· < e.time)

/-- How request for changes `e` of `t` was answered since, if it was: its reviewer's review asked
    for again (`re-review requested`), or commits pushed after it (`new commits`), as far as the
    timeline tells — a commit by the time it was committed, a force-push by the time it was
    pushed: the GraphQL document reads no push time of a commit. -/
def answerOf (t : Tracked) (e : Event) : Option String :=
  if t.events.any fun x => x.kind == "reviewRequested" && x.subject == some e.actor &&
      e.time < x.time then some "re-review requested"
  else if t.events.any fun x => (x.kind == "commit" || x.kind == "forcePush") && e.time < x.time
  then some "new commits"
  else none

/-- `xs` without repeats, in order. -/
private def distinct (xs : Array String) : Array String :=
  xs.foldl (init := #[]) fun acc x => if acc.contains x then acc else acc.push x

/-- The kinds of `ownWaits` that are the operator's move, in the order the tab sorts by. -/
def ownMoves : List String := ["changesRequested", "ciFailing", "conflict", "newComments"]

/-- What one of the operator's own pull requests waits on, the operator's move first, in the order
    of `ownMoves` — a request for changes only while it is not answered (`answerOf`) —; then what
    others are to do: requests for changes answered (`changesAnswered`), reviews requested,
    approvals, the labels of `mergeLabels`. Each a `Reason`, its `kind` one of those named. With
    none, it waits on nothing the inbox can tell (`open`). -/
def ownWaits (me : String) (t : Tracked) : Array Reason := Id.run do
  let me := me.toLower
  let list (xs : Array String) : String := ", ".intercalate (distinct xs).toList
  let decided := decisions me t
  let requested := decided.filter (·.state == some "CHANGES_REQUESTED")
  let changes := requested.filter (answerOf t · |>.isNone)
  let answered := requested.filterMap fun e => (answerOf t e).map (e, ·)
  let approvals := decided.filter (·.state == some "APPROVED")
  let labels := t.labels.map (·.name.toLower)
  let mut out : Array Reason := #[]
  if let some e := changes.back? then
    out := out.push { kind := "changesRequested", time := some e.time, actor := e.actor
                    , url := e.url
                    , text := s!"changes requested by {list (changes.map (·.actor))}" }
  if t.ci == some "FAILURE" || t.ci == some "ERROR" then
    out := out.push { kind := "ciFailing", text := "CI failing" }
  if t.mergeable == some false || labels.contains conflictLabel then
    out := out.push { kind := "conflict", text := "merge conflict" }
  let fresh := newComments me t
  if let some e := fresh[0]? then
    let n := fresh.size
    out := out.push { kind := "newComments", time := some e.time, actor := e.actor, url := e.url
                    , text := s!"{n} new comment{if n == 1 then "" else "s"} by \
{list (fresh.map (·.actor))} since your last push or comment" }
  if let some (e, _) := answered.back? then
    out := out.push { kind := "changesAnswered", time := some e.time, actor := e.actor
                    , url := e.url
                    , text := s!"changes requested by {list (answered.map (·.1.actor))}, \
answered: {list (answered.map (·.2))}" }
  unless t.requests.isEmpty do
    let ev := t.events.reverse.find? (·.kind == "reviewRequested")
    out := out.push { kind := "reviewRequested", time := ev.map (·.time)
                    , text := s!"review requested from {list (t.requests.map (·.who))}" }
  if let some e := approvals.back? then
    out := out.push { kind := "approved", time := some e.time, actor := e.actor, url := e.url
                    , text := s!"approved by {list (approvals.map (·.actor))}" }
  for l in mergeLabels do
    if labels.contains l then
      let ev := t.events.reverse.find? fun e => e.kind == "labeled" && e.label.any (·.toLower == l)
      out := out.push { kind := l, time := ev.map (·.time), actor := (ev.map (·.actor)).getD ""
                      , text := l }
  if out.isEmpty then
    out := out.push { kind := "open", time := t.openedAt, text := "nothing requested yet" }
  return out

/-- Where one of the operator's own pull requests goes in its tab: the first of `ownMoves` among
    its waits (`ownWaits`), or after them all when it waits on others. -/
def ownRank (waits : Array Reason) : Nat :=
  (ownMoves.findIdx? fun k => waits.any (·.kind == k)).getD ownMoves.length

/-- Whose move `t` is, for the operator `me`, who is a member of `teams`, under `triggers`. -/
def status (me : String) (teams : List String) (triggers : List Trigger) (t : Tracked) : Status :=
  let me := me.toLower
  let requested := requestedOf me teams t
  let assigned := t.assignees.contains me
  let last := (myReviews me t).back?
  let base : Status := { state := "none", lastReview := last, requested, assigned }
  if t.state == "merged" || t.state == "closed" then
    let ev := latest t (·.kind == t.state)
    { base with state := t.state, since := t.closedAt <|> ev.map (·.time)
                reasons := #[{ kind := t.state, time := t.closedAt <|> ev.map (·.time)
                             , actor := (ev.map (·.actor)).getD ""
                             , text := s!"{t.state}{by_ ((ev.map (·.actor)).getD "")}" }] }
  else if !me.isEmpty && t.author == me then
    let waits := ownWaits me t
    let first := if ownRank waits < ownMoves.length then waits[0]?.bind (·.time) else none
    { base with state := "mine", since := first <|> t.openedAt, reasons := waits }
  else match last with
  | none =>
    if let some r := requested then
      let reason := requestReason t r "requested" false
      { base with state := "requested", since := reason.time, reasons := #[reason] }
    else if assigned then
      let ev := latest t fun e => e.kind == "assigned" && e.subject == some me
      { base with state := "assigned", since := ev.map (·.time)
                  reasons := #[{ kind := "assigned", time := ev.map (·.time)
                               , actor := (ev.map (·.actor)).getD ""
                               , text := s!"assigned{by_ ((ev.map (·.actor)).getD "")}" }] }
    else match latest t (·.kind == "mention") with
      | some e =>
        { base with state := "mentioned", since := some e.time
                    reasons := #[{ kind := "mentioned", time := some e.time, actor := e.actor
                                 , url := e.url, text := s!"mentioned{by_ e.actor}" }] }
      | none => base
  | some r =>
    let all := triggers.toArray.flatMap (fired me teams t r)
    -- Earliest first: the first is how long the pull request has waited.
    let all := all.toList.mergeSort (fun a b => (a.time.getD "~") ≤ (b.time.getD "~")) |>.toArray
    let what := match r.state with
      | some "APPROVED" => "approved"
      | some "CHANGES_REQUESTED" => "requested changes"
      | _ => "reviewed"
    if !all.isEmpty then
      { base with state := "waitingForMe", since := all[0]!.time <|> some r.time, reasons := all }
    else if r.state == some "APPROVED" then
      { base with state := "approved", since := some r.time
                  reasons := #[{ kind := "approved", time := some r.time, url := r.url
                               , text := "you approved" }] }
    else
      { base with state := "waitingOnAuthor", since := some r.time
                  reasons := #[{ kind := "reviewed", time := some r.time, url := r.url
                               , text := s!"you {what}; no trigger since" }] }

/-! ## Was it addressed? -/

/-- What became of a review thread the operator started: `resolved`, `outdated`, `replied` (the
    last comment is somebody else's: who, beside it) or `open`; none for a thread somebody else
    started. -/
def threadStatus (me : String) (th : Thread) : Option (String × Option String) := do
  let first ← th.comments[0]?
  guard (first.author == me.toLower)
  if th.resolved then return ("resolved", th.resolvedBy)
  if th.outdated then return ("outdated", none)
  let last := th.comments.back?.getD first
  if last.author != me.toLower then return ("replied", some last.author)
  return ("open", none)

/-- How many of the threads the operator started are in each status. -/
structure ThreadCounts where
  open_    : Nat := 0
  replied  : Nat := 0
  outdated : Nat := 0
  resolved : Nat := 0
  deriving Repr, BEq

def ThreadCounts.toJson (c : ThreadCounts) : Json :=
  .mkObj [("open", c.open_), ("replied", c.replied), ("outdated", c.outdated),
          ("resolved", c.resolved)]

def ThreadCounts.ofJson? (j : Json) : Option ThreadCounts := do
  let n (k : String) := (j.getObjValAs? Nat k).toOption
  return { open_ := ← n "open", replied := ← n "replied", outdated := ← n "outdated"
         , resolved := ← n "resolved" }

def threadCounts (me : String) (t : Tracked) : ThreadCounts :=
  t.threads.foldl (init := {}) fun c th =>
    match threadStatus me th with
    | some ("open", _) => { c with open_ := c.open_ + 1 }
    | some ("replied", _) => { c with replied := c.replied + 1 }
    | some ("outdated", _) => { c with outdated := c.outdated + 1 }
    | some ("resolved", _) => { c with resolved := c.resolved + 1 }
    | _ => c

/-- The counts as kept at the last read (`Tracked.countsRaw`), or counted from the threads. -/
def keptCounts (me : String) (t : Tracked) : ThreadCounts :=
  (t.countsRaw.bind (Json.parse · |>.toOption) |>.bind ThreadCounts.ofJson?).getD
    (threadCounts me t)

/-- `t` with its thread counts kept, for a list that does not read the threads. -/
def Tracked.withCounts (me : String) (t : Tracked) : Tracked :=
  { t with countsRaw := some (threadCounts me t).toJson.compress }

/-- What the agent said of one of the operator's earlier comments: whether the code it reviewed
    addresses it — `true`, `false` or `partial` — and why, briefly. -/
structure Assessment where
  /-- GitHub's id of the comment that starts the thread. -/
  id        : Nat
  addressed : String
  note      : String := ""
  deriving Repr, BEq

/-- The longest note kept of an assessment, in characters. -/
def maxNoteChars : Nat := 2000

/-- The most assessments one submission carries. -/
def maxAssessments : Nat := 200

def Assessment.toJson (a : Assessment) : Json :=
  let addressed : Json := match a.addressed with
    | "true" => true
    | "false" => false
    | s => s
  .mkObj [("id", a.id), ("addressed", addressed), ("note", a.note)]

/-- The assessments of a submission's `previousComments`, checked: each an object with the `id`
    of a comment, once, `addressed` `true`, `false` or `"partial"`, and a `note` of at most
    `maxNoteChars` characters. Only those of comments in `offered` (what `agent show` printed)
    are kept; the others are dropped. -/
def assessmentsOfJson (j : Json) (offered : List Nat) : Except String (Array Assessment) := do
  let xs ← match j with
    | .arr xs => pure xs
    | _ => throw "'previousComments' must be an array"
  if xs.size > maxAssessments then
    throw s!"'previousComments' holds {xs.size} entries; at most {maxAssessments}"
  let mut out : Array Assessment := #[]
  for (x, i) in xs.zipIdx do
    let at_ := s!"'previousComments' entry {i + 1}"
    let some id := (x.getObjValAs? Nat "id").toOption
      | throw s!"{at_}: 'id' must be the id of a comment `agent show` printed"
    -- One never offered — or offered to another job — is not kept, and not refused: the agent
    -- may have been shown comments the inbox has since forgotten.
    unless offered.contains id do continue
    if out.any (·.id == id) then throw s!"{at_}: comment {id} is reported twice"
    let addressed ← match x.getObjVal? "addressed" with
      | .ok (.bool true) => pure "true"
      | .ok (.bool false) => pure "false"
      | .ok (.str "partial") => pure "partial"
      | _ => throw s!"{at_}: 'addressed' must be true, false or \"partial\""
    let note ← match x.getObjVal? "note" with
      | .error _ | .ok .null => pure ""
      | .ok (.str s) =>
        if s.length > maxNoteChars then
          throw s!"{at_}: 'note' is {s.length} characters; at most {maxNoteChars}"
        pure s
      | .ok _ => throw s!"{at_}: 'note' must be a string"
    out := out.push { id, addressed, note }
  return out

def assessmentsOfRaw (raw : Option String) : Array Assessment :=
  match raw.map Json.parse with
  | some (.ok (.arr xs)) => xs.filterMap fun x => do
    let id ← (x.getObjValAs? Nat "id").toOption
    let addressed ← match x.getObjVal? "addressed" with
      | .ok (.bool b) => some (if b then "true" else "false")
      | .ok (.str s) => some s
      | _ => none
    return { id, addressed, note := (x.getObjValAs? String "note").toOption.getD "" }
  | _ => #[]

/-- The threads the operator started that are not resolved, as an agent re-reviewing `t` is shown
    them: the comment that starts each — whose id the agent reports on — where it is, its status,
    and the replies. -/
def previousComments (me : String) (t : Tracked) : Array Json :=
  t.threads.filterMap fun th => do
    let (st, who) ← threadStatus me th
    guard (st != "resolved")
    let first ← th.comments[0]?
    let replies := (th.comments.extract 1 th.comments.size).map fun c =>
      Json.mkObj [("author", c.author), ("body", c.body), ("at", c.time)]
    return .mkObj [("id", first.id), ("path", th.path),
                   ("line", optJson (fun (n : Nat) => (n : Json)) th.line),
                   ("originalLine", optJson (fun (n : Nat) => (n : Json)) th.originalLine),
                   ("status", st), ("repliedBy", optJson Json.str who), ("body", first.body),
                   ("at", first.time), ("url", first.url), ("replies", .arr replies)]

/-- The ids `previousComments` offers. -/
def offeredIds (me : String) (t : Tracked) : List Nat :=
  (t.threads.filterMap fun th => do
    let (st, _) ← threadStatus me th
    guard (st != "resolved")
    return (← th.comments[0]?).id).toList

/-! ## The store -/

open Db.Query.DSL

def find (owner name : String) (number : Nat) : IO (Option Tracked) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let p ← from Store.InboxPullRow
    guard p.owner = owner
    guard p.name = name
    guard p.number = (number : Int)
    select p
  return rows[0]?.map Tracked.ofRow

def save (t : Tracked) : IO Unit :=
  Store.run <| HasModel.save t.toRow

/-- The pull requests of `owner/name` in the inbox; without their threads unless `threads`. -/
def ofRepo (owner name : String) (threads := true) : IO (Array Tracked) := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let p ← from Store.InboxPullRow
    guard p.owner = owner
    guard p.name = name
    select p
    order_by_desc p.number
  return rows.map (Tracked.ofRow · threads)

/-- Forget pull request `number` of `owner/name`. -/
def remove (owner name : String) (number : Nat) : IO Unit := do
  Store.run do
    let _ ← HasModel.delete (α := Store.InboxPullRow)
      (.and (.eq (.var Store.InboxPullRowIndex.owner .text) (.text owner))
        (.and (.eq (.var Store.InboxPullRowIndex.name .text) (.text name))
              (.eq (.var Store.InboxPullRowIndex.number .int) (.int (number : Int)))))

/-- How far the sync has got with one repository. -/
structure SyncState where
  owner      : String
  name       : String
  searchedAt : Option String := none
  teams      : List String := []
  teamsAt    : Option String := none
  error      : Option String := none
  resetAt    : Option String := none
  /-- Discovery's failures in a row, and when it may be tried again. -/
  failures   : Nat := 0
  retryAt    : Option String := none
  deriving Repr, Inhabited

def SyncState.toJson (s : SyncState) : Json :=
  .mkObj [("owner", s.owner), ("name", s.name), ("searchedAt", optJson Json.str s.searchedAt),
          ("teams", .arr (s.teams.map Json.str).toArray),
          ("teamsAt", optJson Json.str s.teamsAt), ("error", optJson Json.str s.error),
          ("resetAt", optJson Json.str s.resetAt), ("retryAt", optJson Json.str s.retryAt)]

/-- Seconds after its last search in which a repository's sync counts as working, at the least. -/
def followedSeconds : Nat := 1800

/-- Whether the repository's sync works, so that a pull request moved on GitHub is known to have:
    nothing it did last failed or was refused, and it searched since `since`. -/
def SyncState.follows (s : SyncState) (since : String) : Bool :=
  s.error.isNone && s.searchedAt.any (since ≤ ·)

def findSync (owner name : String) : IO SyncState := do
  let rows ← Store.run <| HasModel.fetch <| query% do
    let s ← from Store.InboxSyncRow
    guard s.owner = owner
    guard s.name = name
    select s
  return match rows[0]? with
    | some r => { owner, name, searchedAt := r.searched_at, teams := stringsOfRaw r.teams
                , teamsAt := r.teams_at, error := r.error, resetAt := r.reset_at
                , failures := (r.failures.getD 0).toNat, retryAt := r.retry_at }
    | none => { owner, name }

def saveSync (s : SyncState) : IO Unit := do
  let now ← nowIso
  Store.run <| HasModel.save
    ({ owner := s.owner, name := s.name, searched_at := s.searchedAt
     , teams := some (rawOfStrings s.teams), teams_at := s.teamsAt, error := s.error
     , reset_at := s.resetAt, updated_at := now, failures := some s.failures
     , retry_at := s.retryAt } : Store.InboxSyncRow)

/-! ## As the API answers -/

/-- How long a merged or closed pull request stays in the inbox's *recently closed*, in days. -/
def recentDays : Nat := 14

/-- The job a review of the timeline is: by the marker its body carries, or by GitHub's id of the
    review a job recorded as posted. -/
def jobOfReview (jobs : Array Job) (e : Event) : Option String :=
  e.jobId <|> (e.id.bind fun id => (jobs.find? fun j =>
    (j.postedReview.bind (Json.parse · |>.toOption)).bind (·.getObjValAs? Nat "id" |>.toOption)
      == some id).map (·.id))

private def jobJson (j : Job) : Json :=
  .mkObj [("id", j.id), ("status", j.statusRaw), ("kind", j.kindRaw.getD "review"),
          ("headSha", optJson Json.str j.headSha), ("createdAt", j.createdAt),
          ("updatedAt", j.updatedAt), ("postedUrl", optJson Json.str j.postedUrl),
          ("startedBy", optJson Json.str j.startedBy), ("runFor", optJson Json.str j.runFor),
          ("ruleId", optJson Json.str j.ruleId)]

/-! ### The agent's review of the head -/

/-- What SQLite reads out of a stored review, so that no review is sent or parsed here. -/
structure Verdict where
  decision   : Decision
  severities : List String := []
  comments   : Nat := 0

/-- An agent's last draft of a job: the version of the job it made, when, and what it says; nothing
    when it does not read. -/
structure Draft where
  version : Nat
  time    : String
  verdict : Option Verdict := none

/-- What an agent made of the head: the review shown, and all that keeps it from standing for the
    whole of the latest version (`pick`). -/
structure Shown where
  job            : Job
  verdict        : Verdict
  /-- What other finished agent reviews of the head decided, where that is something else, the
      strictest first; none for one that does not read. -/
  others         : List (Option Decision) := []
  /-- Whether the operator rejected the review that finished last. -/
  newestRejected : Bool := false
  /-- Whether a sub-run of its fan-out failed. -/
  partial_       : Bool := false
  /-- Whether the pull request may have a head the review is not of. -/
  mayBeOutdated  : Bool := false
  /-- Whether another agent review of the head is under way: asked for by somebody unsure. -/
  anotherUnderWay : Bool := false
  /-- What happened on the pull request since the agent drafted it (`sinceDraft`). -/
  since          : Array Event := #[]

/-- Whether it is a plain approval: see the list at `pick`. -/
def Shown.approves (s : Shown) : Bool :=
  s.verdict.decision == .approve && s.others.isEmpty && !s.newestRejected && !s.mayBeOutdated &&
    s.job.incrementalSince.isNone && !s.partial_ && !s.anotherUnderWay && s.since.isEmpty

/-- What happened on pull request `t` from `since` on, the time the agent's review began, as its
    timeline read it: a label added or removed, by anyone; a review — one requesting changes, or of
    comments on the code — by anyone but the operator `me`, bots too; a comment by anyone but the
    operator and the bots (`isBot`); the state changed — merged, closed, reopened, made a draft or
    ready. Not a push: a new head retires the review. -/
def sinceDraft (me : String) (t : Tracked) (since : String) : Array Event :=
  t.events.filter fun e => since ≤ e.time && match e.kind with
    | "labeled" | "unlabeled" | "merged" | "closed" | "reopened" | "convertToDraft"
    | "readyForReview" => true
    | "review" => e.actor != me.toLower
    | "comment" => e.actor != me.toLower && !isBot e.actor
    | _ => false

/-- An event of `sinceDraft` as the API answers it. -/
def sinceJson (e : Event) : Json :=
  .mkObj [("kind", e.kind), ("actor", e.actor), ("at", e.time), ("label", optJson Json.str e.label),
          ("state", optJson Json.str e.state), ("url", optJson Json.str e.url)]

/-! ### Found for the operator -/

/-- The review job by which discovery found a pull request for the operator, among `jobs`, its
    review jobs: the newest a discovery rule, a picker or autoReview made (`ruleId`), unless that
    one was rejected or made stale — then the pull request was dismissed, or moved on without
    the rule finding it again. -/
def foundJob (jobs : Array Job) : Option Job := do
  let j ← (jobs.filter fun j => j.isReview && !j.isRun && j.ruleId.isSome).foldl
    (init := none) fun (best : Option Job) j =>
      if best.any fun b => j.createdAt < b.createdAt || (j.createdAt == b.createdAt && j.id ≤ b.id)
      then best else some j
  guard !j.status?.any ([JobStatus.rejected, .stale].contains ·)
  return j

/-- Which agent review of a pull request its row tells of. -/
inductive Pick where
  /-- One of the head. -/
  | current (shown : Shown)
  /-- One of the head is under way, and none finished. -/
  | inProgress (job : Job)
  /-- One of an older commit, and none of the head. -/
  | older (job : Job)

/-- Whether job `j`'s review is an agent's: a review a person started is not, an agent run of it
    is. -/
def byAgent (j : Job) : Bool := j.isReview && (j.isRun || !j.byPerson)

private def hasStatus (j : Job) (ss : List JobStatus) : Bool := j.status?.any (ss.contains ·)

private def underWay (j : Job) : Bool := hasStatus j [.pending, .queued, .running]

/-- The job `j`'s review went into: for an agent run the one it ran for, when `jobs` has it. -/
private def finalOf (jobs : Array Job) (j : Job) : Option Job :=
  match j.runFor with
  | some id => jobs.find? fun (p : Job) => p.id == id
  | none => some j

/-- Whether the inbox read `t` with `j`'s commit in its timeline. -/
private def inTimeline (t : Tracked) (j : Job) : Bool := t.events.any (·.commit == j.headSha)

/-- Whether `j` is a review job of another commit than the head read of `t`. -/
private def ofOther (t : Tracked) (j : Job) : Bool :=
  j.isReview && j.headSha.isSome && j.headSha != t.headSha

/-- The head to tell of: the one the inbox read of `t`, or that of the newest review job of a commit
    it does not know, made since — or under way and written since, as a job may learn its head only
    when it is queued. A stale job's is one the pull request has left. A guess of what is most
    likely the latest, never one to approve by: `mayHaveMoved` holds whenever it is not `t`'s. -/
def headOf (t : Tracked) (jobs : Array Job) : Option String :=
  let later := jobs.find? fun j => ofOther t j && j.status? != some .stale && !inTimeline t j &&
    t.syncedAt.all fun at_ => at_ ≤ j.createdAt || (underWay j && at_ ≤ j.updatedAt)
  (later.bind (·.headSha)) <|> t.headSha

/-- Whether one of `jobs` says the pull request may have another head than the inbox read of `t`:
    a review job of another commit, whatever its status, made since — or, of a commit the timeline
    does not have, written since, as a job may learn its head late. A commit in the timeline may be
    the head again, by a force-push back, but a job of one that was only written since was retired
    or rejected, which says nothing of the head; nor does an agent run of one, whose commit is its
    draft's, however old. -/
def mayHaveMoved (t : Tracked) (jobs : Array Job) : Bool :=
  jobs.any fun j => ofOther t j && t.syncedAt.all fun at_ =>
    if inTimeline t j then !j.isRun && at_ ≤ j.createdAt
    else at_ ≤ j.createdAt || at_ ≤ j.updatedAt

/-- How much a decision stands in the way of merging; one that does not read more than a comment. -/
private def weight : Option Decision → Nat
  | some .approve => 0
  | some .comment => 1
  | none => 2
  | some .requestChanges => 3

/-- The agent review the row of `t` tells of, among `jobs`, the pull request's with its agent runs,
    newest first. `drafts` is the agent's last draft of a job, `parts` whether a sub-run of its
    fan-out failed, and `followed` whether the repository's sync works (`SyncState.follows`).

    A finished review of the head comes before one under way, and that before an older commit's.
    To tell of the head at all takes one that stands: a draft, approved, posted or merged into a
    person's review — or an agent run that ended `stale` because that review was posted first —
    and in no review that is stale or failed. Of several, the strictest is shown.

    Doubt never reads as an approval. A plain one (`Shown.approves`) needs all of this:

    1. Every finished agent review of the head approves, whatever became of its job and in whatever
       order they were made or finished; one that does not read does not approve. What the operator
       rejected, or an agent run put into a review they rejected, does not count — but it may not
       be the one that finished last.
    2. The platform knows of no other head the pull request may have (`mayHaveMoved`).
    3. The inbox has read it, and that is good: nothing has changed on GitHub since that it knows of,
       the read did not fail, the repository's sync works, and it follows the pull request: by a
       search of the operator's, or, for one discovery found for them (`foundJob`), by a read or
       a check of its `updatedAt` younger than two of the searches' intervals (`foundFresh`).
    4. The review shown is of the whole change: no incremental re-review, and no part of its
       fan-out failed.
    5. No other agent review of the head is under way: pending, queued or running, an agent run
       on the head's review, or a job not queued yet that has no head yet. Somebody unsure asked
       for it.
    6. Nothing happened on the pull request since the agent's review began (`sinceDraft`): no
       label added or removed, no review or comment by somebody else, no change of its state. A
       draft is retired only when the head moves; a reviewer's objection, or a label saying the
       pull request waits for its author, does not move it. -/
def pick (t : Tracked) (followed : Bool) (jobs : Array Job) (drafts : String → Option Draft)
    (parts : String → Bool) (me : String := "") (foundFresh := false) : Option Pick :=
  let head := headOf t jobs
  let ofHead (j : Job) : Bool := head.isSome && j.headSha == head
  let agents := jobs.toList.filter byAgent
  let rejected (j : Job) : Bool := hasStatus j [.rejected] || (finalOf jobs j).any
    (hasStatus · [.rejected])
  let finished := (agents.filter (!underWay ·)).filterMap fun j => (drafts j.id).map (j, ·)
  let (gone, kept) := (finished.filter (ofHead ·.1)).partition (rejected ·.1)
  let standing : List JobStatus := [.draft, .approved, .posted, .merged]
  let stands (j : Job) : Bool :=
    (hasStatus j standing || (j.isRun && hasStatus j [.stale])) &&
      !(finalOf jobs j).any (hasStatus · [.stale, .failed])
  -- The strictest first; of equals one that stands, of the whole change, and the last to finish.
  let rank : Job × Draft × Verdict → List Nat := fun (j, _, v) =>
    [weight (some v.decision), (stands j).toNat, (j.incrementalSince.isNone && !parts j.id).toNat]
  let best := (kept.filterMap fun (j, d) => d.verdict.map (j, d, ·)).foldl (init := none)
    fun (best : Option (Job × Draft × Verdict)) x => match best with
      | none => some x
      | some b => if rank b < rank x || (rank b == rank x && b.2.1.time < x.2.1.time)
        then some x else best
  -- A job not queued yet may not have read its head.
  let underWayHere := agents.filter fun j => underWay j && (ofHead j || j.headSha.isNone)
  let current : Option Pick := do
    guard (kept.any (stands ·.1))
    let (job, _, verdict) ← best
    let decisions := (kept.map fun (_, d) => d.verdict.map (·.decision)).eraseDups
    let others := (decisions.filter (· != some verdict.decision)).mergeSort
      (weight · ≥ weight ·)
    return .current
      { job, verdict, others, partial_ := parts job.id
      , newestRejected := gone.any fun (_, r) => kept.all fun (_, d) => d.time ≤ r.time
      , mayBeOutdated := mayHaveMoved t jobs || t.syncedAt.isNone || t.dirty ||
          t.error.isSome || !followed ||
          (t.state == "open" && t.involvement.isEmpty && ((foundJob jobs).isNone || !foundFresh))
      , anotherUnderWay := !underWayHere.isEmpty
      -- From the start of the first of them: a later one need not have read what came before it.
      , since := sinceDraft me t ((kept.map (·.1.createdAt)).foldl
          (fun a b => if b < a then b else a) ((kept.head?.map (·.1.createdAt)).getD "")) }
  let live := underWayHere.head?.map Pick.inProgress
  let older := (finished.find? fun (j, _) => head.isSome && j.headSha.isSome && !ofHead j &&
    !rejected j && !hasStatus j [.failed]).map fun (j, _) => Pick.older j
  current <|> live <|> older

/-- The reviews incremental re-review `j` follows up, the last one first, among `jobs`. -/
private def followed (jobs : Array Job) (j : Job) : List Job :=
  go jobs.size j
where
  go : Nat → Job → List Job
    | 0, _ => []
    | n + 1, j =>
      if j.incrementalSince.isNone then [] else
      match j.previousJob.bind fun id => jobs.find? fun (p : Job) => p.id == id with
      | some p => p :: go n p
      | none => []

/-- What a job's review says now. -/
private structure Now where
  /-- What GitHub holds of a posted one. -/
  posted  : Option Decision := none
  own     : Option Decision := none
  /-- Whether it holds an agent run's decision offered and not yet taken or set aside. -/
  offered : Bool := false

/-- `x` as an SQL string. -/
private def sqlText (x : String) : String := s!"'{x.replace "'" "''"}'"

/-- `ids` as the list of an SQL `IN`. -/
private def sqlList (ids : List String) : String := "(" ++ ", ".intercalate (ids.map sqlText) ++ ")"

/-- What `f` answers of `xs`, asked for at most 500 at a time: a statement has a greatest length. -/
private partial def inChunks {α β : Type} (xs : List α) (f : List α → Sqlite.M (List β)) :
    Sqlite.M (List β) := do
  if xs.isEmpty then return []
  return (← f (xs.take 500)) ++ (← inChunks (xs.drop 500) f)

/-- The agent's last draft of each of jobs `ids` that has one, not looked into. -/
private def draftsOf (ids : List String) : Sqlite.M (List (String × Draft)) :=
  inChunks ids fun ids => do
    -- SQLite takes `created_at` from the row of the greatest version.
    let rows ← Sqlite.query s!"SELECT job_id, MAX(version) AS version, created_at FROM \
review_revision WHERE author = '{Author.agent.toString}' AND job_id IN {sqlList ids} \
GROUP BY job_id"
    return rows.toList.filterMap fun r => do
      return (← r.text? "job_id",
        { version := ← (← r.text? "version").toNat?, time := ← r.text? "created_at" })

/-- The severity of comment `c`, a row of `json_each`, in SQL: `-` without one, and `?` for one
    `InlineComment.ofJson` would not read. A value that is no object is not looked into: SQLite
    would fail the whole query. -/
private def severitySql : String :=
  let field (k : String) := s!"json_type(c.value, '$.{k}')"
  let known := sqlList (Severity.all.map (·.toString))
  s!"CASE WHEN c.type <> 'object' THEN '?' \
WHEN {field "file"} IS NOT 'text' OR {field "start_line"} IS NOT 'integer' \
OR {field "end_line"} IS NOT 'integer' OR coalesce({field "body"}, 'text') <> 'text' \
OR json_extract(c.value, '$.start_line') < 0 OR json_extract(c.value, '$.end_line') < 0 \
OR coalesce({field "id"}, 'null') NOT IN ('null', 'text') \
OR coalesce({field "category"}, 'null') NOT IN ('null', 'text') \
OR coalesce(json_extract(c.value, '$.side'), 'RIGHT') NOT IN ('RIGHT', 'LEFT') THEN '?' \
WHEN coalesce({field "severity"}, 'null') = 'null' THEN '-' \
WHEN json_extract(c.value, '$.severity') IN {known} THEN json_extract(c.value, '$.severity') \
ELSE '?' END"

/-- What each of `drafts`, a job and a version of it, says; nothing of one `Review.ofJson` would not
    read. -/
private def verdictsOf (drafts : List (String × Nat)) : Sqlite.M (List (String × Verdict)) :=
  inChunks drafts fun drafts => do
    let which := ", ".intercalate <| drafts.map fun (id, v) => s!"({sqlText id}, {v})"
    let rows ← Sqlite.query s!"SELECT job_id, json_extract(review, '$.decision') AS decision, \
json_array_length(review, '$.comments') AS comments, (SELECT group_concat({severitySql}) \
FROM json_each(r.review, '$.comments') AS c) AS severities FROM review_revision AS r \
WHERE (job_id, version) IN (VALUES {which}) AND CASE WHEN json_valid(review) THEN \
json_type(review, '$.body') IS 'text' AND json_type(review, '$.comments') IS 'array' ELSE 0 END"
    return rows.toList.filterMap fun r => do
      let decision ← (Decision.ofJson (← r.text? "decision")).toOption
      let severities := ((r.text? "severities").getD "").splitOn ","
      guard !(severities.contains "?")
      return (← r.text? "job_id",
        { decision, severities, comments := ((r.text? "comments").bind (·.toNat?)).getD 0 })

/-- What the review of each of jobs `ids` says now. -/
private def decisionsNow (ids : List String) : Sqlite.M (Std.HashMap String Now) := do
  let decision (r : Sqlite.Row) : Option Decision :=
    (r.text? "decision").bind fun d => (Decision.ofJson d).toOption
  let own ← inChunks ids fun ids => do
    let rows ← Sqlite.query s!"SELECT id, json_extract(review, '$.decision') AS decision, \
json_type(review, '$.agentSummary') IS NOT NULL AS offered FROM review_job \
WHERE id IN {sqlList ids} AND CASE WHEN json_valid(review) THEN 1 ELSE 0 END"
    return rows.toList.filterMap fun r => do
      return (← r.text? "id", { own := decision r, offered := r.text? "offered" == some "1" : Now })
  let posted ← inChunks ids fun ids => do
    let rows ← Sqlite.query s!"SELECT job_id, json_extract(review, '$.decision') AS decision \
FROM review_revision WHERE job_id IN {sqlList ids} AND author = '{Author.github.toString}' AND \
CASE WHEN json_valid(review) THEN 1 ELSE 0 END ORDER BY version"
    return rows.toList.filterMap fun r => do return (← r.text? "job_id", ← decision r)
  return posted.foldl (init := Std.HashMap.ofList own) fun m (id, d) =>
    m.insert id { m.getD id {} with posted := some d }

/-- Those of `jobs` a sub-run of whose fan-out failed: their review covers a part of the change. -/
private def partialOf (jobs : List Job) : Sqlite.M (List String) := do
  let fanned := jobs.filter (·.fanoutRound.isSome)
  let failed ← inChunks (fanned.map (·.id)) fun ids => do
    let rows ← Sqlite.query s!"SELECT DISTINCT job_id, round FROM fanout_run WHERE \
job_id IN {sqlList ids} AND status IN ('failed', 'cancelled') AND \
NOT (key = 'editor' AND category IS NULL)"
    return rows.toList.filterMap fun r => do
      return (← r.text? "job_id", ← (← r.text? "round").toNat?)
  return (fanned.filter fun j => failed.any fun (id, n) => id == j.id && j.fanoutRound == some n)
    |>.map (·.id)

/-- The row's `agentReview`. -/
private def Pick.toJson (jobs : Array Job) (now : Std.HashMap String Now) (p : Pick) : Json :=
  let decision (d : Option Decision) : Json := optJson Decision.toJson d
  let of (state : String) (j : Job) (rest : List (String × Json)) : Json :=
    .mkObj <| [("state", Json.str state), ("jobId", Json.str j.id),
      ("runFor", optJson Json.str j.runFor), ("status", Json.str j.statusRaw),
      ("headSha", optJson Json.str j.headSha),
      ("incrementalSince", optJson Json.str j.incrementalSince)] ++ rest
  let none_ : List (String × Json) :=
    [("approves", false), ("decision", .null), ("comments", .null), ("severities", .null),
     ("outcome", .null), ("before", .null), ("others", .arr #[]), ("newestRejected", false),
     ("partial", false), ("mayBeOutdated", false), ("anotherUnderWay", false),
     ("sinceDraft", .arr #[])]
  match p with
  | .inProgress j => of "inProgress" j none_
  | .older j => of "older" j none_
  | .current s =>
    let severities := Severity.all.map fun x =>
      (x.toString, Json.num (s.verdict.severities.count x.toString : Nat))
    let outcome : Json := match finalOf jobs s.job with
      | none => .null
      | some f =>
        let n := now.getD f.id {}
        -- A person's draft says nothing before they post it (or approved it, before posting
        -- replaced approving), nor does one with a decision on offer: nobody has decided yet.
        let decided := hasStatus f [.approved, .posted] || f.approvedAt.isSome
          || !(f.byPerson || n.offered)
        let d := if hasStatus f [.posted] then n.posted <|> n.own else n.own
        .mkObj [("status", f.statusRaw), ("decision", if decided then decision d else .null)]
    -- What was approved for each earlier review, whatever it was posted as: the strictest.
    let before := (followed jobs s.job).foldl (init := (none : Option (Job × Option Decision)))
      fun best p =>
        let d := (now.getD p.id {}).own
        if best.any fun (_, b) => weight d ≤ weight b then best else some (p, d)
    of "current" s.job
      [("approves", s.approves), ("decision", s.verdict.decision.toJson),
       ("comments", s.verdict.comments), ("severities", .mkObj severities), ("outcome", outcome),
       ("before", optJson (fun ((p, d) : Job × Option Decision) =>
          .mkObj [("jobId", p.id), ("decision", decision d)]) before),
       ("others", .arr (s.others.map decision).toArray), ("newestRejected", s.newestRejected),
       ("partial", s.partial_), ("mayBeOutdated", s.mayBeOutdated),
       ("anotherUnderWay", s.anotherUnderWay), ("sinceDraft", .arr (s.since.map sinceJson))]

/-- A pull request to tell the agent's review of: its review jobs with their agent runs, newest
    first, and whether its repository's sync works (`SyncState.follows`). -/
structure Asked where
  pull     : Tracked
  /-- The operator, whose own comments are no news to them. -/
  me       : String := ""
  /-- Of one discovery found, whether it was read, or seen unmoved, lately (`pick`'s line 3). -/
  foundFresh : Bool := false
  jobs     : Array Job
  followed : Bool

/-- The agent's review (`pick`) of each of `pulls`; null for one without. A few small queries,
    whatever their number. -/
def agentReviews (pulls : Array Asked) : IO (Array Json) := Store.run do
  let finished (a : Asked) : List Job :=
    (a.jobs.filter fun j => byAgent j && !underWay j).toList
  let drafts ← draftsOf ((pulls.toList.flatMap finished).map (·.id))
  let drafted := Std.HashMap.ofList drafts
  -- What they say is asked only of those of the head.
  let ofHead := pulls.toList.flatMap fun a =>
    let head := headOf a.pull a.jobs
    (finished a).filter fun j => j.headSha.isSome && j.headSha == head && drafted.contains j.id
  let verdicts := Std.HashMap.ofList (← verdictsOf (ofHead.filterMap fun j =>
    (drafted.get? j.id).map fun d => (j.id, d.version)))
  let parts ← partialOf ofHead
  let picks := pulls.map fun a => pick a.pull a.followed a.jobs
    (fun id => (drafted.get? id).map fun d => { d with verdict := verdicts.get? id }) parts.contains
    a.me a.foundFresh
  let now ← decisionsNow <| (pulls.zip picks).toList.flatMap
    fun ((a, p) : Asked × Option Pick) => match p with
      | some (.current s) => s.job.runFor.getD s.job.id :: (followed a.jobs s.job).map (·.id)
      | _ => []
  return (pulls.zip picks).map fun (a, p) => optJson (Pick.toJson a.jobs now) p

/-- What happened on `job`'s pull request since its review began (`sinceDraft`), as the API answers
    it; empty when the inbox does not have the pull request. -/
def sinceDraftOf (me : String) (job : Job) : IO Json := do
  let some t ← find job.owner job.name job.prNumber | return .arr #[]
  return .arr ((sinceDraft me t job.createdAt).map sinceJson)

/-- Whether pull request `t` is one the inbox shows as found for the operator: open, found by
    discovery (`foundJob`), and nothing else of theirs — `state`, `status`'s, is `none`. -/
def isFound (state : String) (t : Tracked) (jobs : Array Job) : Option Job :=
  if state == "none" && t.state == "open" then foundJob jobs else none

/-- A pull request as a row of the inbox: what it is, whose move, why, and how many of the
    operator's threads are open. `jobs` are its review jobs, newest first, and `agent` its agent's
    review (`agentReviews`). One discovery `found` for the operator, with its rule's name, is
    `found`, and says by which job, rule and reason. One of the operator's own says where it goes
    in its tab (`own`: `ownRank`, and whether that is their move). -/
def rowJson (me : String) (teams : List String) (triggers : List Trigger) (jobs : Array Job)
    (agent : Json) (t : Tracked) (found : Option (Job × Option String) := none)
    (leftOut : Option String := none) : Json :=
  let st := status me teams triggers t
  let foundJson : Json := match found with
    | some (j, rule) => .mkObj [("jobId", j.id), ("ruleId", optJson Json.str j.ruleId),
        ("rule", optJson Json.str rule), ("pickReason", optJson Json.str j.pickReason),
        ("at", j.createdAt), ("noLongerMatches", optJson Json.str leftOut)]
    | none => .null
  -- What no longer matches its rule is never a plain approval.
  let agent := if leftOut.isSome && agent != .null then agent.setObjVal! "approves" false
    else agent
  let st := match found with
    | some (j, rule) =>
      let by_ := rule.getD (if j.ruleId == some "autoReview" then "autoReview" else "a rule")
      { st with state := "found", since := some j.createdAt
                reasons := #[{ kind := "found", time := some j.createdAt
                               text := s!"found by {by_}" }] }
    | none => st
  let size : Json := match t.additions, t.deletions, t.changedFiles with
    | some a, some d, some f => .mkObj [("additions", a), ("deletions", d), ("changedFiles", f)]
    | _, _, _ => .null
  let last : Json := match st.lastReview with
    | some e => .mkObj [("at", e.time), ("state", optJson Json.str e.state),
                        ("commit", optJson Json.str e.commit), ("url", optJson Json.str e.url)]
    | none => .null
  .mkObj [("owner", t.owner), ("name", t.name), ("number", t.number), ("title", t.title),
          ("author", t.author), ("prState", t.state), ("draft", t.draft), ("url", t.url),
          ("headSha", optJson Json.str t.headSha),
          ("labels", .arr (t.labels.map (·.toJson))), ("ci", optJson Json.str t.ci),
          ("openedAt", optJson Json.str t.openedAt), ("updatedAt", optJson Json.str t.updatedAt),
          ("closedAt", optJson Json.str t.closedAt),
          ("state", st.state), ("since", optJson Json.str st.since),
          ("reasons", .arr (st.reasons.map (·.toJson))),
          ("requested", optJson Requested.toJson st.requested), ("assigned", st.assigned),
          ("lastReview", last), ("threads", (keptCounts me t).toJson),
          ("involvement", .arr (t.involvement.map Json.str).toArray),
          ("latestJob", optJson jobJson jobs[0]?), ("agentReview", agent),
          ("found", foundJson), ("size", size),
          ("own", if st.state == "mine" then
            let rank := ownRank st.reasons
            .mkObj [("rank", rank), ("needsMe", decide (rank < ownMoves.length))]
            else .null),
          ("syncedAt", optJson Json.str t.syncedAt), ("dirty", t.dirty),
          ("error", optJson Json.str t.error)]

/-- A pull request as its page shows it: its row, its timeline — each review of the operator's
    marked, each review the platform posted linked to its job — its review threads with what
    became of each the operator started and what the agent last said of it, and its jobs. -/
def pullJson (me : String) (teams : List String) (triggers : List Trigger) (jobs : Array Job)
    (agent : Json) (t : Tracked) (found : Option (Job × Option String) := none)
    (leftOut : Option String := none) : Json :=
  let me := me.toLower
  let events := t.events.map fun e =>
    let j := e.toJson.setObjVal! "mine" (e.actor == me && e.kind == "review")
    if e.kind == "review" then j.setObjVal! "jobId" (optJson Json.str (jobOfReview jobs e)) else j
  -- What the agent said last of each comment: the newest job that said anything of it.
  let assessed := jobs.foldl (init := (#[] : Array (Nat × String × Assessment))) fun acc job =>
    (assessmentsOfRaw job.previousCommentsRaw).foldl (init := acc) fun acc a =>
      if acc.any (·.1 == a.id) then acc else acc.push (a.id, job.id, a)
  let threads := t.threads.map fun th =>
    let first := th.comments[0]?
    let (st, who) := match threadStatus me th with
      | some (s, b) => (Json.str s, optJson Json.str b)
      | none => (Json.null, Json.null)
    let assessment : Json := match first.bind fun c => assessed.find? (·.1 == c.id) with
      | some (_, jobId, a) => a.toJson.setObjVal! "jobId" jobId
      | none => .null
    th.toJson.setObjVal! "mine" (first.any (·.author == me))
      |>.setObjVal! "status" st |>.setObjVal! "repliedBy" who
      |>.setObjVal! "assessment" assessment
  (rowJson me teams triggers jobs agent t found leftOut).setObjVal! "events" (.arr events)
    |>.setObjVal! "threads" (.arr threads) |>.setObjVal! "truncated" t.truncated
    |>.setObjVal! "jobs" (.arr (jobs.map jobJson))

end DiffReviewer.Inbox