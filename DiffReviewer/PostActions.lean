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
  /-- Close the pull request. -/
  | close
  deriving Repr, BEq, DecidableEq, Inhabited

def Kind.toString : Kind → String
  | .addLabel => "addLabel"
  | .removeLabel => "removeLabel"
  | .comment => "comment"
  | .close => "close"

def Kind.ofString? : String → Option Kind
  | "addLabel" => some .addLabel
  | "removeLabel" => some .removeLabel
  | "comment" => some .comment
  | "close" => some .close
  | _ => none

/-- Where an action of a kind runs among a review's actions: the comment first, so that it is
    there before the pull request is closed, then the labels, then the closing. -/
def Kind.rank : Kind → Nat
  | .comment => 0
  | .removeLabel => 1
  | .addLabel => 2
  | .close => 3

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
  /-- The repository's preset it was taken from (`Preset`), on a review's actions. -/
  preset : Option String := none
  deriving Repr, BEq, Inhabited

def Action.toJson (a : Action) : Json :=
  .mkObj [("id", a.id), ("name", a.name), ("kind", a.kind.toString),
    ("label", if a.kind == .addLabel || a.kind == .removeLabel then Json.str a.label else .null),
    ("body", if a.kind == .comment then Json.str a.body else .null),
    ("trigger", (a.trigger.map Decision.toJson).getD .null),
    ("preset", (a.preset.map Json.str).getD .null)]

/-- Whether two actions do the same on GitHub: the same kind, label and text. -/
def Action.same (a b : Action) : Bool :=
  a.kind == b.kind && a.label == b.label && a.body == b.body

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
    | throw s!"action {id}: 'kind' is addLabel, removeLabel, comment or close"
  let preset := match j.getObjVal? "preset" with
    | .ok (.str s) => some s
    | _ => none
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
    return { id, name, kind, body, trigger, preset }
  | .close =>
    if trigger.isSome then
      throw s!"action {id}: closing is never preselected ('trigger' must be null)"
    return { id, name, kind, preset }
  | _ =>
    let label ← str "label"
    unless 0 < label.length && label.length ≤ maxLabelChars && label.all labelChar do
      throw s!"action {id}: 'label' is 1 to {maxLabelChars} of letters, digits, '-', '_' and \
'.', not '{label}'"
    if label == "." || label == ".." then
      throw s!"action {id}: 'label' is not '.' or '..', which a path would resolve"
    return { id, name, kind, label, trigger, preset }

/-- Read a repository's list, checked: at most `maxActions`, ids unique. -/
def listOfJson (j : Json) : Except String (List Action) := do
  let some xs := j.getArr?.toOption | throw "'postActions' must be an array of actions"
  if xs.size > maxActions then
    throw s!"'postActions' lists {xs.size} actions; at most {maxActions}"
  let as ← xs.toList.mapM Action.ofJson
  let ids := as.map (·.id)
  if ids.eraseDups.length != ids.length then throw "two actions have the same 'id'"
  return as

/-! ## As stored

A stored list is kept as it is. An entry this build does not read — written by another, or valid
under rules since tightened — is not dropped: it is shown as invalid (`Invalid`), never offered,
picked or run, and written back as it was whenever the list around it is. Only the operator's
writing a new list replaces it. -/

/-- An entry of a stored list that does not read: its place in the list, what it is, and why. -/
structure Invalid where
  index : Nat
  raw : Json
  why : String

def Invalid.toJson (x : Invalid) : Json :=
  .mkObj [("index", x.index), ("raw", x.raw), ("why", x.why)]

/-- The entries of stored list `raw`, each as `read` reads it, or as it is when it does not read.
    A column that is not a JSON array is one entry that does not read. -/
def entriesOfRaw {α : Type} (read : Json → Except String α) (raw : Option String) :
    Array (Except Invalid α) :=
  match raw with
  | none => #[]
  | some s => match Json.parse s with
    | .ok (.arr xs) =>
      xs.mapIdx fun i x => (read x).mapError fun why => { index := i, raw := x, why }
    | .ok j => #[.error { index := 0, raw := j, why := "the stored list is not an array" }]
    | .error e =>
      #[.error { index := 0, raw := .str s, why := s!"the stored list is not JSON: {e}" }]

/-- Stored entries `es` as their column keeps them: one that does not read, as it was. -/
def entriesToRaw {α : Type} (toJson : α → Json) (es : Array (Except Invalid α)) : String :=
  (Json.arr (es.map fun | .ok a => toJson a | .error x => x.raw)).compress

/-- The entries that do not read. -/
def invalidOf {α : Type} (es : Array (Except Invalid α)) : Array Invalid :=
  es.filterMap fun | .error x => some x | .ok _ => none

/-- A repository's stored list, entry by entry: past `maxActions`, or of an id an earlier entry
    has, an entry does not read either. -/
def listEntriesOfRaw (raw : Option String) : Array (Except Invalid Action) := Id.run do
  let mut out := #[]
  let mut ids : List String := []
  for e in entriesOfRaw Action.ofJson raw do
    match e with
    | .error x => out := out.push (.error x)
    | .ok a =>
      let i := out.size
      if i ≥ maxActions then
        out := out.push (.error { index := i, raw := a.toJson, why := s!"past the \
{maxActions} actions a repository lists" })
      else if ids.contains a.id then
        out := out.push (.error { index := i, raw := a.toJson, why := s!"an earlier action has \
the id '{a.id}'" })
      else
        ids := a.id :: ids
        out := out.push (.ok a)
  return out

/-- A repository's actions as its column keeps them, those that read. -/
def listOfRaw (raw : Option String) : List Action :=
  (listEntriesOfRaw raw).toList.filterMap (·.toOption)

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

/-- A job's stored actions, entry by entry: one that does not read is kept and never run. -/
def runEntriesOfRaw (raw : Option String) : Array (Except Invalid Run) :=
  entriesOfRaw Run.ofJson raw

/-- A job's actions as its column keeps them, those that read. -/
def runsOfRaw (raw : Option String) : Array Run :=
  (runEntriesOfRaw raw).filterMap (·.toOption)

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

/-! ## Presets

A repository's triage presets (`Repo.presets`): each a name the operator reads and what it does —
a comment of a fixed text, labels to add and to remove, and whether to close the pull request. A
review's actions are taken from them, by the operator with one click or by the agent in its
submission (`plan`): a preset stands for its actions (`Preset.actions`), and an action of a review
is always one of some preset's, so that nothing is posted that the repository did not list. -/

/-- The most presets a repository lists. -/
def maxPresets : Nat := 20

/-- The most labels a preset adds, or removes. -/
def maxPresetLabels : Nat := 5

/-- The most actions a review holds. -/
def maxPlanned : Nat := 20

/-- One triage preset of a repository. -/
structure Preset where
  /-- Unique in the repository's list, `[a-z0-9-]`: what a review's actions name it by. -/
  id : String
  /-- What the operator reads. -/
  name : String
  /-- The comment it posts; empty for none. -/
  message : String := ""
  addLabels : List String := []
  removeLabels : List String := []
  /-- Whether it closes the pull request. -/
  close : Bool := false
  deriving Repr, BEq, Inhabited

def Preset.toJson (p : Preset) : Json :=
  .mkObj [("id", p.id), ("name", p.name), ("message", p.message),
    ("addLabels", .arr (p.addLabels.map Json.str).toArray),
    ("removeLabels", .arr (p.removeLabels.map Json.str).toArray), ("close", p.close)]

/-- What preset `p` does, as actions, in the order they run (`Kind.rank`). -/
def Preset.actions (p : Preset) : List Action :=
  let of (kind : Kind) (label body : String) (what : String) : Action :=
    { id := p.id, name := s!"{p.name}: {what}", kind, label, body, preset := some p.id }
  (if p.message.isEmpty then [] else [of .comment "" p.message "comment"]) ++
  p.removeLabels.map (fun l => of .removeLabel l "" s!"remove {l}") ++
  p.addLabels.map (fun l => of .addLabel l "" s!"add {l}") ++
  (if p.close then [of .close "" "" "close"] else [])

/-- Why `l` is no label an action may name, if it is not. -/
private def labelProblem (l : String) : Option String :=
  if !(0 < l.length && l.length ≤ maxLabelChars && l.all labelChar) then
    some s!"a label is 1 to {maxLabelChars} of letters, digits, '-', '_' and '.', not '{l}'"
  else if l == "." || l == ".." then some "a label is not '.' or '..', which a path would resolve"
  else none

/-- Read one preset, checked. -/
def Preset.ofJson (j : Json) : Except String Preset := do
  let str (k : String) : Except String String := match j.getObjVal? k with
    | .ok (.str s) => pure s
    | .ok .null | .error _ => pure ""
    | .ok _ => throw s!"'{k}' must be a string"
  let labels (k : String) : Except String (List String) := match j.getObjVal? k with
    | .ok .null | .error _ => pure []
    | .ok (.arr xs) => xs.toList.mapM fun x => match x with
      | .str s => pure s
      | _ => throw s!"'{k}' must be an array of label names"
    | .ok _ => throw s!"'{k}' must be an array of label names"
  let id ← str "id"
  unless 0 < id.length && id.length ≤ 40 && id.all idChar do
    throw s!"a preset's 'id' is 1 to 40 of a-z, 0-9 and '-', not '{id}'"
  let name := (← str "name").trimAscii.toString
  unless 0 < name.length && name.length ≤ maxNameChars do
    throw s!"preset {id}: 'name' is 1 to {maxNameChars} characters"
  let message ← str "message"
  let message := if message.trimAscii.isEmpty then "" else message
  if message.length > maxBodyChars then
    throw s!"preset {id}: 'message' is {message.length} characters; at most {maxBodyChars}"
  unless message.all bodyChar do
    throw s!"preset {id}: 'message' is printable ASCII and line breaks: no other character, \
which could not be told apart or seen, nor matched by the GitHub proxy"
  let addLabels := (← labels "addLabels").eraseDups
  let removeLabels := (← labels "removeLabels").eraseDups
  for l in addLabels ++ removeLabels do
    if let some why := labelProblem l then throw s!"preset {id}: {why}"
  if addLabels.length > maxPresetLabels || removeLabels.length > maxPresetLabels then
    throw s!"preset {id}: at most {maxPresetLabels} labels to add and {maxPresetLabels} to remove"
  if addLabels.any removeLabels.contains then
    throw s!"preset {id}: a label is both added and removed"
  let close ← match j.getObjVal? "close" with
    | .ok .null | .error _ => pure false
    | .ok (.bool b) => pure b
    | .ok _ => throw s!"preset {id}: 'close' must be true or false"
  let p : Preset := { id, name, message, addLabels, removeLabels, close }
  if p.actions.isEmpty then
    throw s!"preset {id}: it does nothing; give it a message, a label or 'close'"
  return p

/-- Read a repository's presets, checked: at most `maxPresets`, ids unique. -/
def presetsOfJson (j : Json) : Except String (List Preset) := do
  let some xs := j.getArr?.toOption | throw "'presets' must be an array of presets"
  if xs.size > maxPresets then
    throw s!"'presets' lists {xs.size} presets; at most {maxPresets}"
  let ps ← xs.toList.mapM Preset.ofJson
  let ids := ps.map (·.id)
  if ids.eraseDups.length != ids.length then throw "two presets have the same 'id'"
  return ps

/-- A repository's stored presets, entry by entry, as `listEntriesOfRaw` reads actions. -/
def presetEntriesOfRaw (raw : Option String) : Array (Except Invalid Preset) := Id.run do
  let mut out := #[]
  let mut ids : List String := []
  for e in entriesOfRaw Preset.ofJson raw do
    match e with
    | .error x => out := out.push (.error x)
    | .ok p =>
      let i := out.size
      if i ≥ maxPresets then
        out := out.push (.error { index := i, raw := p.toJson, why := s!"past the \
{maxPresets} presets a repository lists" })
      else if ids.contains p.id then
        out := out.push (.error { index := i, raw := p.toJson, why := s!"an earlier preset has \
the id '{p.id}'" })
      else
        ids := p.id :: ids
        out := out.push (.ok p)
  return out

def presetsToRaw (ps : List Preset) : String := (Json.arr (ps.map Preset.toJson).toArray).compress

/-- The presets a repository's post-review actions of before presets stand for: each its own
    preset, under its id and name. A label's `trigger` is dropped: nothing is preselected now, the
    review holds what is posted. -/
def presetsOfActions (as : List Action) : List Preset :=
  as.map fun a => match a.kind with
    | .comment => { id := a.id, name := a.name, message := a.body }
    | .addLabel => { id := a.id, name := a.name, addLabels := [a.label] }
    | .removeLabel => { id := a.id, name := a.name, removeLabels := [a.label] }
    | .close => { id := a.id, name := a.name, close := true }

/-- What mathlib4 starts with (`Repo.presets`), beside its actions of before: the usual triage of
    a pull request, and the two maintainer comments. The GitHub proxy must list each text and label
    exactly (`castor.diffReviewer.postActions`). -/
def mathlibPresets : List Preset :=
  [ { id := "awaiting-author", name := "Awaiting author"
    , message := "Thanks for the PR! I left some comments. Please address them, and remove the \
`awaiting-author` label once you are done."
    , addLabels := ["awaiting-author"] }
  , { id := "split", name := "Please split this PR"
    , message := "This PR does several things at once. Please split it into smaller PRs that \
each do one thing, so that they can be reviewed separately."
    , addLabels := ["awaiting-author"] }
  , { id := "description", name := "Please add a description"
    , message := "Please add a description to this PR: what it does and why, following the \
commit conventions at https://leanprover-community.github.io/contribute/commit.html."
    , addLabels := ["awaiting-author"] }
  , { id := "zulip", name := "Needs a Zulip discussion"
    , message := "This change should be discussed on Zulip before it is reviewed further. Please \
start a thread in the #mathlib4 channel and link it here."
    , addLabels := ["awaiting-zulip"] }
  , { id := "duplicate", name := "Close as duplicate or superseded"
    , message := "Closing this PR: it duplicates, or is superseded by, another one. Thanks for \
the contribution!"
    , close := true }
  , { id := "stale", name := "Close as stale"
    , message := "Closing this PR as it has been inactive for a long time. Feel free to reopen it \
when you pick it up again."
    , close := true }
  , { id := "maintainer-merge", name := "Maintainer merge"
    , message := "Thanks!\nmaintainer merge" }
  , { id := "maintainer-delegate", name := "Maintainer delegate"
    , message := "Thanks!\nmaintainer delegate" } ]

/-- The presets of repository `slug` while it has written none: those its actions of before stand
    for, and for mathlib4, `mathlibPresets` less one of an id or of actions already there. -/
def defaultPresets (slug : String) (legacy : List Action) : List Preset :=
  let old := presetsOfActions legacy
  if slug != "leanprover-community/mathlib4" then old else
  let does (p : Preset) := p.actions.map fun a => (a.kind, a.label, a.body)
  old ++ (mathlibPresets.filter fun p =>
    !old.any fun o => o.id == p.id || does o == does p).take (maxPresets - old.length)

/-! ## A review's actions -/

/-- What a review is to do once it is posted, as asked: each entry `{"preset": id}`, for all that
    preset does, or one action as the page shows it (`Action.toJson`), which must be one of its
    `preset`'s. Answered in the order they run (`Kind.rank`, then as asked), each once. -/
def plan (presets : List Preset) (wanted : Json) : Except String (Array Run) := do
  let some xs := wanted.getArr?.toOption | throw "'actions' must be an array"
  let mut out : Array Action := #[]
  for (x, i) in xs.toList.zipIdx do
    let n := i + 1
    let presetOf (id : String) : Except String Preset :=
      match presets.find? (·.id == id) with
      | some p => pure p
      | none => throw s!"'actions' entry {n}: the repository has no preset '{id}'"
    let some id := (x.getObjValAs? String "preset").toOption
      | throw s!"'actions' entry {n}: name the preset it is of ('preset')"
    let p ← presetOf id
    let as ← if (x.getObjVal? "kind").isOk then
        let a ← (Action.ofJson ((x.setObjVal! "id" p.id).setObjVal! "name"
            ((x.getObjValAs? String "name").toOption.getD p.name))).mapError
          (s!"'actions' entry {n}: " ++ ·)
        match p.actions.find? (·.same a) with
        | some a => pure [a]
        | none => throw s!"'actions' entry {n}: preset '{id}' does not do that; reload the page"
      else pure p.actions
    for a in as do
      unless out.any (·.same a) do out := out.push a
  if out.size > maxPlanned then
    throw s!"'actions' come to {out.size} actions; at most {maxPlanned}"
  let ranked := (List.range 4).flatMap fun r => out.toList.filter (·.kind.rank == r)
  return ranked.toArray.map ({ action := · })

/-- What a review's stored actions are as their entries of `plan`: each its whole action. -/
def wantedOf (rs : Array Run) : Json := .arr (rs.map (·.action.toJson))

/-! ## What the GitHub proxy lets through

The deployment's proxy pins every label and text an action may send, per repository
(`castor.diffReviewer.postActions` in chrisflav/nixos-config). The platform is given the same
list (`--post-allowlist`, a JSON file the deployment writes from that option), so that a preset
it would refuse is shown as such, and a review is not posted with an action it would refuse. -/

/-- What the proxy lets one repository do. -/
structure Allowed where
  addLabels : List String := []
  removeLabels : List String := []
  comments : List String := []
  close : Bool := false
  deriving Repr, Inhabited

/-- Per repository, `owner/name` in lower case. -/
abbrev Allowlist := List (String × Allowed)

/-- Read the list: `{"owner/name": {"addLabels": [...], "removeLabels": [...], "comments": [...],
    "close": true}, ...}`, each key optional, as the deployment's option has them. -/
def allowlistOfJson (j : Json) : Except String Allowlist := do
  let some kvs := (j.getObj?).toOption
    | throw "the post allowlist must be an object of repositories"
  let strs (o : Json) (k : String) : Except String (List String) := match o.getObjVal? k with
    | .error _ | .ok .null => pure []
    | .ok (.arr xs) => xs.toList.mapM fun x => match x with
      | .str s => pure s
      | _ => throw s!"'{k}' must be an array of strings"
    | .ok _ => throw s!"'{k}' must be an array of strings"
  kvs.toList.mapM fun ⟨slug, o⟩ => do
    let close ← match o.getObjVal? "close" with
      | .error _ | .ok .null => pure false
      | .ok (.bool b) => pure b
      | .ok _ => throw s!"{slug}: 'close' must be true or false"
    return (slug.toLower, { addLabels := ← strs o "addLabels"
                          , removeLabels := ← strs o "removeLabels"
                          , comments := ← strs o "comments", close })

/-- What a repository's post-review actions of before did, as a proxy's list: what the GitHub
    proxy was set up to let through for it, when the deployment names no list of its own. -/
def allowedOfActions (as : List Action) : Allowed :=
  { addLabels := (as.filter (·.kind == .addLabel)).map (·.label)
    removeLabels := (as.filter (·.kind == .removeLabel)).map (·.label)
    comments := (as.filter (·.kind == .comment)).map (·.body)
    close := false }

/-- Why the proxy of `list` would refuse action `a` on repository `slug`, if it would; nothing
    when no list is given. -/
def refusal (list : Option Allowlist) (slug : String) (a : Action) : Option String := do
  let list ← list
  let some x := list.lookup slug.toLower
    | some s!"the GitHub proxy lists no post-review action for {slug}"
  match a.kind with
  | .addLabel =>
    if x.addLabels.contains a.label then none
    else some s!"the GitHub proxy does not let the label '{a.label}' be added"
  | .removeLabel =>
    if x.removeLabels.contains a.label then none
    else some s!"the GitHub proxy does not let the label '{a.label}' be removed"
  | .comment =>
    if x.comments.contains a.body then none
    else some "the GitHub proxy does not list this comment's text"
  | .close => if x.close then none else some "the GitHub proxy does not let the PR be closed"

/-- Why the proxy would refuse preset `p`'s actions, each once. -/
def presetRefusals (list : Option Allowlist) (slug : String) (p : Preset) : List String :=
  (p.actions.filterMap (refusal list slug)).eraseDups

end DiffReviewer.PostActions