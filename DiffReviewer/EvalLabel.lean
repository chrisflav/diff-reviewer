import Lean.Data.Json

open Lean (Json)

/-!
# What a person's comment is worth as ground truth

An eval set takes a trusted reviewer's comments for what a review should have said, and not all of
them are: one was overruled in its thread, one is wrong of that pull request, one is disputed, one
asks for what is another pull request's, one says again what the next one says. Counted, they pull
recall down, and punish the agent that got it right. So an item of the set **labels** its sample's
comments, by id; a comment it does not label is `valid`.

Only `valid` comments count. A `repeat` counts with the comment it repeats (`of`), as one, caught
if either is (`EvalJudge.Judgement.counted`). The rest are still shown to the judge, marked, so that
an agent comment making such a point is matched to it, and is neither a catch nor a wrong extra.
The labels are frozen with a version, so that all its runs are scored by the same ones.
-/

namespace DiffReviewer.EvalLabel

/-- What a comment of the person's is as ground truth. -/
inductive Kind where
  | valid
  /-- Argued over, and not settled for the person. -/
  | disputed
  /-- Wrong of this pull request. -/
  | wrong
  /-- Not this pull request's to do. -/
  | outOfScope
  /-- Says again what another comment says. -/
  | repeat
  deriving Repr, BEq, DecidableEq, Inhabited

def Kind.toString : Kind → String
  | .valid => "valid"
  | .disputed => "disputed"
  | .wrong => "wrong"
  | .outOfScope => "outOfScope"
  | .repeat => "repeat"

def Kind.all : List Kind := [.valid, .disputed, .wrong, .outOfScope, .repeat]

def Kind.ofString? (s : String) : Option Kind := Kind.all.find? (·.toString == s)

/-- The longest reason for a label, in characters. -/
def maxReasonChars : Nat := 300

structure Label where
  /-- GitHub's id of the comment. -/
  id     : Nat
  kind   : Kind
  /-- The comment a `repeat` repeats. -/
  of     : Option Nat := none
  /-- Why; none only for `valid`. -/
  reason : String := ""
  deriving Repr, BEq

def Label.toJson (l : Label) : Json :=
  .mkObj ([("id", (l.id : Json)), ("label", (l.kind.toString : Json)),
           ("reason", (l.reason : Json))] ++ (l.of.map fun n => [("of", (n : Json))]).getD [])

def Label.ofJson (j : Json) : Except String Label := do
  let some id := (j.getObjValAs? Nat "id").toOption
    | throw "'id' must be the id of a comment of the sample"
  let some kind := (j.getObjValAs? String "label").toOption.bind Kind.ofString?
    | throw s!"comment {id}: 'label' must be one of \
{", ".intercalate (Kind.all.map (·.toString))}"
  let of ← match j.getObjVal? "of" with
    | .error _ | .ok .null => pure none
    | .ok v => match v.getNat? with
      | .ok n => pure (some n)
      | .error _ => throw s!"comment {id}: 'of' must be the id of a comment"
  let reason ← match j.getObjVal? "reason" with
    | .error _ | .ok .null => pure ""
    | .ok (.str s) => pure s.trimAscii.toString
    | .ok _ => throw s!"comment {id}: 'reason' must be a string"
  return { id, kind, of, reason }

def listJson (ls : List Label) : Json := .arr (ls.map Label.toJson).toArray

def listOfJson (j : Json) : Except String (List Label) := do
  let some xs := j.getArr?.toOption | throw "'labels' must be an array of {\"id\", \"label\"}"
  xs.toList.zipIdx.mapM fun (x, i) =>
    (Label.ofJson x).mapError (s!"'labels' entry {i + 1}: " ++ ·)

/-- The label of comment `id`: `valid` when `ls` has none. -/
def kindOf (ls : List Label) (id : Nat) : Kind := ((ls.find? (·.id == id)).map (·.kind)).getD .valid

/-- The comment `id` counts as: itself, or for a `repeat` the one it repeats; `none` for a comment
    that does not count. -/
def countsAs (ls : List Label) (id : Nat) : Option Nat :=
  match ls.find? (·.id == id) with
  | none => some id
  | some l => match l.kind with
    | .valid => some id
    | .repeat => l.of
    | _ => none

/-- Whether any of `ls` says more than that a comment counts, as one without a label does. -/
def labelled (ls : List Label) : Bool := ls.any (·.kind != .valid)

/-- `ls` for the comments `ids` alone, some of a sample's. A repeat of one not among them stands for
    it, so that the point they make still counts, once: the first does, and the rest repeat that. -/
def restrict (ls : List Label) (ids : List Nat) : List Label := Id.run do
  let mut stands : List (Nat × Nat) := []
  let mut out : List Label := []
  for l in ls.filter (ids.contains ·.id) do
    match l.of with
    | some n =>
      if ids.contains n then out := out ++ [l]
      else match stands.lookup n with
        | some first => out := out ++ [{ l with of := some first }]
        | none =>
          stands := (n, l.id) :: stands
          out := out ++ [{ l with kind := .valid, of := none }]
    | none => out := out ++ [l]
  return out

/-- Why `ls` cannot label the comments `ids` of a sample: each label is of one of them, and each has
    one at most; all but `valid` say why, in at most `maxReasonChars`; and a `repeat`, and nothing
    else, names another comment of the sample that counts itself, so is neither a repeat nor left
    out. -/
def check (ls : List Label) (ids : List Nat) : Except String Unit := do
  for l in ls do
    let at_ := s!"comment {l.id}"
    unless ids.contains l.id do throw s!"{at_} is not a comment of the sample"
    if (ls.filter (·.id == l.id)).length > 1 then throw s!"{at_} is labelled twice"
    if l.reason.length > maxReasonChars then
      throw s!"{at_}: the reason has {l.reason.length} characters; at most {maxReasonChars}"
    if l.kind != .valid && l.reason.isEmpty then
      throw s!"{at_}: say why it is {l.kind.toString}, in 'reason'"
    match l.kind, l.of with
    | .repeat, none => throw s!"{at_}: a repeat names the comment it repeats, in 'of'"
    | .repeat, some n =>
      if n == l.id then throw s!"{at_} repeats itself"
      unless ids.contains n do throw s!"{at_}: 'of' names {n}, not a comment of the sample"
      unless kindOf ls n == .valid do
        throw s!"{at_}: 'of' names comment {n}, which is {(kindOf ls n).toString} and does not \
count itself; name one that does"
    | _, some _ => throw s!"{at_}: 'of' is for a repeat"
    | _, none => pure ()

end DiffReviewer.EvalLabel