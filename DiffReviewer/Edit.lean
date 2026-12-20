import Lean.Data.Json
import DiffReviewer.Types

open Lean (Json)

/-!
# What the editor of a fan-out does

The sub-runs of a fan-out (`DiffReviewer.Fanout`) review side by side, none knowing what the
others found: together they find more than one run does, say some of it twice, and say more that is
not worth a person's time. A rubric that sets `edit: true` beside `fanout` has one more run read
the merged review as a whole, the **editor**, before it becomes the job's draft.

The editor only decides. For every comment of the merged review it says `keep`, `drop` or `merge`
(into another comment, which is kept), and it writes the review's summary and decision. It never
rewrites a comment: those kept are in the draft unchanged, in order, under their ids — so what
became of each suggestion's check (`DiffReviewer.Checks`) still holds of it. Those dropped and
merged stay with the job, each with why, where a person may read them and put one back.

What the platform knows it says itself, whatever the editor wrote (`complete`): which part of the
change nobody reviewed, and how many comments were cut. The editor is given every comment, up to
`maxGiven`, and the draft is cut to what a review may carry only after the edit, so that a duplicate
does not push out a comment of its own.

`State` is what the platform keeps of it, on the editor's sub-run: the review it was given, who
wrote each comment, and, once it submitted, its `Submission`. `State.check` says why a submission
is refused, in words its agent can act on.
-/

namespace DiffReviewer.Edit

/-- What the editor does with a comment. -/
inductive Action where
  | keep
  | drop
  | merge
  deriving Repr, BEq, Inhabited

def Action.toString : Action → String
  | .keep => "keep"
  | .drop => "drop"
  | .merge => "merge"

def Action.ofString? : String → Option Action
  | "keep" => some .keep
  | "drop" => some .drop
  | "merge" => some .merge
  | _ => none

/-- The longest reason for dropping or merging a comment, in characters. -/
def maxReasonChars : Nat := 300

/-- The editor's decision on one comment. -/
structure Entry where
  id     : String
  action : Action
  /-- The kept comment this one is merged into. -/
  into   : Option String := none
  /-- Why it is dropped or merged. -/
  reason : Option String := none
  deriving Repr, BEq

/-- What the editor submits. -/
structure Submission where
  summary  : String
  decision : Decision
  entries  : List Entry
  deriving Repr, BEq

def Entry.toJson (e : Entry) : Json :=
  let opt (k : String) : Option String → List (String × Json)
    | some s => [(k, (s : Json))]
    | none => []
  .mkObj ([("id", (e.id : Json)), ("action", (e.action.toString : Json))] ++ opt "into" e.into ++
    opt "reason" e.reason)

/-- Field `k` of `j`, a string, trimmed; absent, `null` or blank is `none`. -/
private def textField (j : Json) (k : String) : Except String (Option String) :=
  match j.getObjVal? k with
  | .error _ | .ok .null => .ok none
  | .ok (.str s) =>
    let s := s.trimAscii.toString
    .ok (if s.isEmpty then none else some s)
  | .ok _ => .error s!"'{k}' must be a string"

def Entry.ofJson (j : Json) : Except String Entry := do
  let some id ← textField j "id" | throw "it names no 'id', the comment it is about"
  let some a ← textField j "action" | throw s!"comment '{id}' has no 'action'"
  let some action := Action.ofString? a
    | throw s!"comment '{id}': unknown action '{a}'; it is one of keep, drop, merge"
  return { id, action, into := ← textField j "into", reason := ← textField j "reason" }

def Submission.toJson (s : Submission) : Json :=
  .mkObj [("summary", s.summary), ("decision", s.decision.toJson),
          ("comments", .arr (s.entries.map Entry.toJson).toArray)]

/-- The `edit` of a submission. -/
def Submission.ofJson (j : Json) : Except String Submission := do
  unless j.getObj?.isOk do throw "it must be an object with 'summary', 'decision' and 'comments'"
  let some summary := (j.getObjValAs? String "summary").toOption
    | throw "'summary' must be a string, the review's summary"
  let decision ← match j.getObjVal? "decision" with
    | .ok d => (Decision.ofJson d).mapError fun _ =>
        "'decision' must be one of comment, approve, request_changes"
    | .error _ => throw "it has no 'decision': comment, approve or request_changes"
  let some entries := (j.getObjVal? "comments").toOption.bind (·.getArr?.toOption)
    | throw "'comments' must be an array, with an entry for every comment of the merged review"
  let entries ← entries.toList.zipIdx.mapM fun (e, i) =>
    (Entry.ofJson e).mapError (s!"entry {i + 1} of 'comments': " ++ ·)
  return { summary, decision, entries }

/-- The most comments an editor is given: past it the least severe are cut before it sees them. -/
def maxGiven : Nat := 400

/-- `r` as it becomes a draft: its comments cut to `cap`, the least severe first, and its summary
    followed by `notes`, what the platform says itself, and by how many were cut — `earlier`, which
    were cut before, among them. A line the summary has already, word for word, is not repeated.
    Answers the comments cut now too. -/
def complete (r : Review) (notes : List String) (cap : Nat := maxInlineComments)
    (earlier : List InlineComment := []) : Review × List InlineComment :=
  let (comments, dropped) := splitAtCap r.comments cap
  let all := dropped ++ earlier
  let cutNote := if all.isEmpty then [] else
    let parts := (bySeverity all).map fun (sev, k) =>
      s!"{(sev.map (·.toString)).getD "no severity"}: {k}"
    [s!"_{all.length} comment(s) were dropped to stay within {cap} inline comments, the least \
severe first ({", ".intercalate parts})._"]
  let said (line : String) : Bool := (r.body.splitOn line).length > 1
  let lines := (notes ++ cutNote).filter (!said ·)
  let body := "\n\n".intercalate ((if r.body.isEmpty then [] else [r.body]) ++ lines)
  ({ r with comments, body }, dropped)

/-- What the platform keeps of an edit. -/
structure State where
  /-- The merge of the sub-runs' reviews the editor is given, every comment with its id: without
      what the platform adds to the summary (`notes`), and not cut to what a review may carry. -/
  merged      : Review
  /-- The key of the sub-run that wrote each comment, by the comment's id. -/
  origins     : List (String × String) := []
  /-- The keys of the sub-runs that failed, whose part of the change nobody reviewed. -/
  notReviewed : List String := []
  /-- What the platform says in the summary itself: that those parts were not reviewed. -/
  notes       : List String := []
  /-- The comments past `maxGiven`, which the editor was not given. -/
  cut         : List InlineComment := []
  /-- Since when the editor has waited to be queued, this time. -/
  pendingSince : Option String := none
  /-- What the editor submitted. -/
  submission  : Option Submission := none
  deriving Repr, BEq

def State.toJson (s : State) : Json :=
  .mkObj ([("merged", s.merged.toJson),
           ("origins", .mkObj (s.origins.map fun (i, k) => (i, (k : Json)))),
           ("notReviewed", .arr (s.notReviewed.map Json.str).toArray),
           ("notes", .arr (s.notes.map Json.str).toArray),
           ("cut", .arr (s.cut.map InlineComment.toJson).toArray)] ++
    (s.pendingSince.map fun t => [("pendingSince", (t : Json))]).getD [] ++
    (s.submission.map fun e => [("edit", e.toJson)]).getD [])

def State.ofJsonString (raw : String) : Except String State := do
  let j ← Json.parse raw
  let merged ← j.getObjVal? "merged" >>= Review.ofJson
  let origins := match (j.getObjVal? "origins").toOption.bind (·.getObj?.toOption) with
    | some kvs => kvs.toList.filterMap fun (i, k) => (i, ·) <$> k.getStr?.toOption
    | none => []
  let strings (k : String) := ((j.getObjValAs? (Array String) k).toOption.getD #[]).toList
  let cut := (((j.getObjVal? "cut").toOption.bind (·.getArr?.toOption)).getD #[]).toList.filterMap
    (InlineComment.ofJson · |>.toOption)
  let submission ← match j.getObjVal? "edit" with
    | .ok e => some <$> Submission.ofJson e
    | .error _ => pure none
  return { merged, origins, notReviewed := strings "notReviewed", notes := strings "notes", cut
         , pendingSince := (j.getObjValAs? String "pendingSince").toOption, submission }

/-- The key of the sub-run that wrote comment `id`. -/
def State.originOf (s : State) (id : String) : Option String := s.origins.lookup id

/-- The comment of the merged review with id `id`. -/
def State.comment? (s : State) (id : String) : Option InlineComment :=
  s.merged.comments.find? (·.id == some id)

/-- The review submission `e` makes of the merged one: the comments it keeps, unchanged and in
    order, under its summary and decision. -/
def State.apply (s : State) (e : Submission) : Review :=
  let kept := (e.entries.filter (·.action == .keep)).map (·.id)
  { decision := e.decision, body := e.summary.trimAscii.toString
  , comments := s.merged.comments.filter fun c => c.id.any kept.contains }

/-- The draft submission `e` makes, as the platform completes it, and what that cut. -/
def State.completed (s : State) (e : Submission) : Review × List InlineComment :=
  complete (s.apply e) s.notes (earlier := s.cut)

/-- The edited draft, once the editor submitted. -/
def State.edited? (s : State) : Option Review := s.submission.map fun e => (s.completed e).1

/-- The comments the platform cut: those the editor was not given, and those past what a review may
    carry, of what it kept or — when it submitted nothing — of the merge. -/
def State.allCut (s : State) : List InlineComment :=
  let now := match s.submission with
    | some e => (s.completed e).2
    | none => (splitAtCap s.merged.comments maxInlineComments).2
  now ++ s.cut

/-- Whether a comment supports a request for changes: what should, or must, be fixed before the
    pull request is merged. -/
def supportsChanges (c : InlineComment) : Bool :=
  c.severity == some .major || c.severity == some .blocker

private def quoted (ids : List String) : String := ", ".intercalate (ids.map (s!"'{·}'"))

/-- Why submission `e` is refused, or the review it makes: an entry for every comment of the
    merged review, once, and for no other; a reason, of at most `maxReasonChars`, for each one
    dropped or merged; a comment merged into a kept one of its file, no less severe; no request for
    changes that no kept comment supports (`supportsChanges`), and no approval over one that does,
    nor of a change part of which went unreviewed; and a review that says something
    (`Review.validate`). -/
def State.check (s : State) (e : Submission) : Except String Review := do
  let ids := s.merged.comments.filterMap (·.id)
  -- First, so that a submission of any length costs no more than the review it is of.
  if e.entries.length > ids.length then
    throw s!"'comments' has {e.entries.length} entries, and the merged review {ids.length} \
comments; give each exactly one"
  let given := e.entries.map (·.id)
  let unknown := (given.filter (!ids.contains ·)).eraseDups
  unless unknown.isEmpty do
    throw s!"the merged review has no comment {quoted unknown}; name its comments by the ids \
`agent show` gives them"
  let twice := (given.filter fun i => (given.filter (· == i)).length > 1).eraseDups
  unless twice.isEmpty do
    throw s!"{quoted twice}: more than one entry; give every comment exactly one"
  let missing := ids.filter (!given.contains ·)
  unless missing.isEmpty do
    throw s!"no entry for {quoted missing}; give every comment of the merged review one, 'keep' \
for those that stay"
  for x in e.entries do
    let at_ := s!"comment '{x.id}'"
    if x.action != .merge && x.into.isSome then
      throw s!"{at_}: 'into' is for the action merge, not {x.action.toString}"
    if x.reason.any (·.length > maxReasonChars) then
      throw s!"{at_}: the reason has {(x.reason.getD "").length} characters; at most \
{maxReasonChars}"
    if x.action == .keep then continue
    if x.reason.isNone then throw s!"{at_}: to {x.action.toString} a comment, give a 'reason'"
    if x.action == .merge then
      let some into := x.into
        | throw s!"{at_}: to merge a comment, name the kept comment it goes 'into'"
      if into == x.id then throw s!"{at_} is merged into itself"
      let some target := e.entries.find? (·.id == into)
        | throw s!"{at_}: 'into' names '{into}', which is no comment of the merged review"
      unless target.action == .keep do
        throw s!"{at_}: 'into' names '{into}', which you {target.action.toString}; merge it into \
a comment you keep"
      unless (s.comment? x.id).map (·.file) == (s.comment? into).map (·.file) do
        throw s!"{at_}: 'into' names '{into}', a comment on another file; merge it into one on \
its own file"
      let rank (id : String) := severityRank ((s.comment? id).bind (·.severity))
      if rank x.id > rank into then
        throw s!"{at_}: it is more severe than '{into}', which it is merged into; keep the more \
severe of the two, and merge the other into it"
  let review := s.apply e
  if e.decision == .requestChanges && !review.comments.any supportsChanges then
    throw "'decision' is request_changes, but no comment you keep is a major or a blocker; \
submit comment, or keep the comment that asks for the changes"
  if e.decision == .approve && review.comments.any supportsChanges then
    throw "'decision' is approve, but you keep a comment that is a major or a blocker; submit \
comment or request_changes"
  if e.decision == .approve && !s.notReviewed.isEmpty then
    throw s!"'decision' is approve, but part of the change went unreviewed (the sub-runs \
{", ".intercalate s.notReviewed} failed); submit comment"
  let (draft, _) := s.completed e
  if let .error why := draft.validate then throw why
  return draft

/-- The comments of the merged review the editor did not keep, in its order, each with the editor's
    entry for it. -/
def State.removed (s : State) (action : Action) : List (InlineComment × Entry) :=
  match s.submission with
  | none => []
  | some e => s.merged.comments.filterMap fun c => do
      let x ← e.entries.find? fun x => c.id == some x.id && x.action == action
      return (c, x)

/-- Every comment the editor did not keep, with its entry for it. -/
def State.left (s : State) : List (InlineComment × Entry) := s.removed .drop ++ s.removed .merge

/-- A comment the editor did not keep, as the job's answer shows it: the `comment` whole, the
    `subRun` that wrote it, the `action`, its `reason`, and for a merged one `into`. -/
private def removedJson (s : State) (c : InlineComment) (e : Entry) : Json :=
  .mkObj ([("action", (e.action.toString : Json)), ("reason", (e.reason.getD "" : Json)),
           ("subRun", ((s.originOf e.id).map Json.str).getD .null), ("comment", c.toJson)] ++
    (e.into.map fun i => [("into", (i : Json))]).getD [])

/-- Why a comment was cut, as `edited` says it. -/
private def cutReason : String :=
  s!"Cut by the platform, not the editor: a review carries at most {maxInlineComments} inline \
comments, and the least severe go first."

/-- `edited` of a job: the comments the editor `dropped` and `merged`, those the platform `cut`, and
    why the editor failed (`error`), when the draft is the merge unedited. -/
def State.editedJson (s : State) (error : Option String) : Json :=
  let list (a : Action) : Json :=
    .arr ((s.removed a).map fun (c, e) => removedJson s c e).toArray
  let cut : Json := .arr (s.allCut.map fun c => .mkObj [("action", "cut"), ("reason", cutReason),
    ("subRun", ((c.id.bind s.originOf).map Json.str).getD .null), ("comment", c.toJson)]).toArray
  .mkObj [("dropped", list .drop), ("merged", list .merge), ("cut", cut),
          ("error", (error.map Json.str).getD .null)]

/-- `editedJson`, counted: what a list of jobs says. -/
def State.countsJson (s : State) (error : Option String) : Json :=
  let dropped := (s.removed .drop).length
  let merged := (s.removed .merge).length
  .mkObj [("kept", s.merged.comments.length - dropped - merged), ("dropped", dropped),
          ("merged", merged), ("cut", s.allCut.length), ("error", (error.map Json.str).getD .null)]

end DiffReviewer.Edit