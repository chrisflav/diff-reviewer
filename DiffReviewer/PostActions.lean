import Lean.Data.Json
import DiffReviewer.Types

open Lean (Json)

/-!
# Post-review actions

What a repository does on a pull request once a review of it is posted, beside the review: add a
label, remove one, or post a comment of a fixed text. mathlib4, say, adds `awaiting-author` after
a request for changes, and comments "Thanks!" and `maintainer merge` after an approval.

A repository lists its actions (`Repo.postActions`), each with a name the operator reads and, for
a label's, optionally the decision that preselects it. A comment is never preselected: each needs
its own tick, so that approving without looking never posts text under the operator's name. Nothing
runs on its own: approving a review is where the operator picks which of them run, seeing the label
or the whole text each sends. The approval sends the actions as the operator saw them; they must
be the repository's as they are (`pick`), or the approval is refused, and they are copied onto the
job (`Job.postActions`, `Run`), so that what was approved is what runs whatever the repository's
list says later. Any move of the job but its post drops them. They run after the review was
posted, in the repository's order, each once, a failed one not stopping the rest
(`DiffReviewer.Workers.runPostActions`).

A comment's text is printable ASCII and line breaks: nothing invisible or reordering — no control,
format or bidirectional character — can hide in what the operator approves, and it is what the
proxy can pin.

What GitHub is sent is fixed by the action: a label's name, or the comment's text followed by the
job's hidden marker, by which the comment is found again. The deployment's GitHub proxy pins the
same values (kleis, `castor/diff-reviewer.nix` in chrisflav/nixos-config): an action the platform
lists and the proxy does not is refused there, and the job says so.
-/

namespace DiffReviewer.PostActions

/-- What an action does. -/
inductive Kind where
  | addLabel
  | removeLabel
  | comment
  deriving Repr, BEq, DecidableEq, Inhabited

def Kind.toString : Kind → String
  | .addLabel => "addLabel"
  | .removeLabel => "removeLabel"
  | .comment => "comment"

def Kind.ofString? : String → Option Kind
  | "addLabel" => some .addLabel
  | "removeLabel" => some .removeLabel
  | "comment" => some .comment
  | _ => none

/-- The most actions a repository lists. -/
def maxActions : Nat := 10

/-- The longest name an action is shown by. -/
def maxNameChars : Nat := 80

/-- The longest label name: GitHub's own limit is 50. -/
def maxLabelChars : Nat := 50

/-- The longest comment an action posts, before the marker. -/
def maxBodyChars : Nat := 8000

/-- One action of a repository. -/
structure Action where
  /-- Unique in the repository's list, `[a-z0-9-]`: what approving names it by. -/
  id : String
  /-- What the operator reads. -/
  name : String
  kind : Kind
  /-- The label added or removed; the empty string for a comment. -/
  label : String := ""
  /-- The comment's text; the empty string for a label. -/
  body : String := ""
  /-- The decision that preselects it at approval, if any: a label's only. -/
  trigger : Option Decision := none
  deriving Repr, BEq, Inhabited

def Action.toJson (a : Action) : Json :=
  .mkObj [("id", a.id), ("name", a.name), ("kind", a.kind.toString),
    ("label", if a.kind == .comment then .null else Json.str a.label),
    ("body", if a.kind == .comment then Json.str a.body else .null),
    ("trigger", (a.trigger.map Decision.toJson).getD .null)]

/-- Whether `c` may be in a label's name: what the GitHub proxy can match exactly in the path of a
    label's removal, which a space or any other character it would percent-encode would not be. -/
def labelChar (c : Char) : Bool := c.isAlphanum || c == '-' || c == '_' || c == '.'

/-- Whether `c` may be in a comment's text: printable ASCII, or a line break. -/
def bodyChar (c : Char) : Bool := c == '\n' || (32 ≤ c.toNat && c.toNat < 127)

/-- Whether `c` may be in an action's id. -/
private def idChar (c : Char) : Bool := c.isLower || c.isDigit || c == '-'

/-- Read one action, checked. -/
def Action.ofJson (j : Json) : Except String Action := do
  let str (k : String) : Except String String := match j.getObjVal? k with
    | .ok (.str s) => pure s
    | .ok .null | .error _ => pure ""
    | .ok _ => throw s!"'{k}' must be a string"
  let id ← str "id"
  unless 0 < id.length && id.length ≤ 40 && id.all idChar do
    throw s!"an action's 'id' is 1 to 40 of a-z, 0-9 and '-', not '{id}'"
  let name := (← str "name").trimAscii.toString
  unless 0 < name.length && name.length ≤ maxNameChars do
    throw s!"action {id}: 'name' is 1 to {maxNameChars} characters"
  let some kind := Kind.ofString? (← str "kind")
    | throw s!"action {id}: 'kind' is addLabel, removeLabel or comment"
  let trigger ← match j.getObjVal? "trigger" with
    | .ok .null | .error _ => pure none
    | .ok t => match Decision.ofJson t with
      | .ok d => pure (some d)
      | .error _ => throw s!"action {id}: 'trigger' is comment, approve, request_changes or null"
  match kind with
  | .comment =>
    let body ← str "body"
    if body.trimAscii.isEmpty then throw s!"action {id}: a comment says something ('body')"
    if body.length > maxBodyChars then
      throw s!"action {id}: 'body' is {body.length} characters; at most {maxBodyChars}"
    unless body.all bodyChar do
      throw s!"action {id}: 'body' is printable ASCII and line breaks: no other character, \
which could not be told apart or seen, nor matched by the GitHub proxy"
    if trigger.isSome then
      throw s!"action {id}: a comment is never preselected ('trigger' must be null): each is \
ticked by hand"
    return { id, name, kind, body, trigger }
  | _ =>
    let label ← str "label"
    unless 0 < label.length && label.length ≤ maxLabelChars && label.all labelChar do
      throw s!"action {id}: 'label' is 1 to {maxLabelChars} of letters, digits, '-', '_' and \
'.', not '{label}'"
    if label == "." || label == ".." then
      throw s!"action {id}: 'label' is not '.' or '..', which a path would resolve"
    return { id, name, kind, label, trigger }

/-- Read a repository's list, checked: at most `maxActions`, ids unique. -/
def listOfJson (j : Json) : Except String (List Action) := do
  let some xs := j.getArr?.toOption | throw "'postActions' must be an array of actions"
  if xs.size > maxActions then
    throw s!"'postActions' lists {xs.size} actions; at most {maxActions}"
  let as ← xs.toList.mapM Action.ofJson
  let ids := as.map (·.id)
  if ids.eraseDups.length != ids.length then throw "two actions have the same 'id'"
  return as

/-- A repository's list as its column keeps it; anything unreadable is none. -/
def listOfRaw (raw : Option String) : List Action :=
  match raw.map Json.parse with
  | some (.ok j) => (listOfJson j).toOption.getD []
  | _ => []

def listToRaw (as : List Action) : String := (Json.arr (as.map Action.toJson).toArray).compress

/-! ## On a job -/

/-- Where an action of a job stands. -/
inductive State where
  /-- Picked, not run yet. -/
  | pending
  /-- Done: GitHub has it. Never run again. -/
  | done
  /-- GitHub (or the proxy) refused it, or whether it was done is not known; `error` says which. -/
  | failed
  deriving Repr, BEq, DecidableEq, Inhabited

def State.toString : State → String
  | .pending => "pending"
  | .done => "done"
  | .failed => "failed"

def State.ofString? : String → Option State
  | "pending" => some .pending
  | "done" => some .done
  | "failed" => some .failed
  | _ => none

/-- One action picked at approval, as the job keeps it: the action as it was then, and what became
    of it. -/
structure Run where
  action : Action
  state : State := .pending
  /-- Why it failed, as GitHub or the proxy said. -/
  error : Option String := none
  /-- When its request was last sent and its outcome not yet known: the claim, as a post's
      (`post_started_at`). Cleared once the outcome is known. -/
  startedAt : Option String := none
  /-- When it was done. -/
  doneAt : Option String := none
  /-- The comment it posted, on GitHub. -/
  url : Option String := none
  deriving Repr, Inhabited

def Run.toJson (r : Run) : Json :=
  r.action.toJson.mergeObj <| .mkObj [("state", r.state.toString),
    ("error", (r.error.map Json.str).getD .null),
    ("startedAt", (r.startedAt.map Json.str).getD .null),
    ("doneAt", (r.doneAt.map Json.str).getD .null), ("url", (r.url.map Json.str).getD .null)]

def Run.ofJson (j : Json) : Except String Run := do
  let action ← Action.ofJson j
  let opt (k : String) : Option String := (j.getObjValAs? String k).toOption
  let some state := opt "state" >>= State.ofString? | throw "a run's 'state' is unknown"
  return { action, state, error := opt "error", startedAt := opt "startedAt"
         , doneAt := opt "doneAt", url := opt "url" }

/-- A job's actions as its column keeps them; anything unreadable is none. -/
def runsOfRaw (raw : Option String) : Array Run :=
  match raw.map Json.parse with
  | some (.ok (.arr xs)) => xs.filterMap (Run.ofJson · |>.toOption)
  | _ => #[]

def runsToRaw (rs : Array Run) : String := (Json.arr (rs.map Run.toJson)).compress

/-- The actions `seen` that an approval picked, as the operator saw them, in the order of `list`,
    the repository's list as it is now, as runs. Each must be in `list` as it was seen: one gone,
    or changed since the page read it, is refused, so that nothing runs that the operator did not
    see. -/
def pick (list : List Action) (seen : List Action) : Except String (Array Run) := do
  for a in seen do
    match list.find? (·.id == a.id) with
    | none => throw s!"the repository has no post-review action '{a.id}' any more; reload the page"
    | some now =>
      unless now == a do
        throw s!"the repository's post-review action '{a.id}' changed since the page read it; \
reload the page and look at it again"
  let ids := seen.map (·.id)
  return (list.filter (ids.contains ·.id)).toArray.map ({ action := · })

/-- What GitHub is sent for a comment action of job `jobId`: its text, then the job's marker, which
    is all the proxy lets follow it. -/
def commentText (body marker : String) : String := body ++ "\n\n" ++ marker

end DiffReviewer.PostActions