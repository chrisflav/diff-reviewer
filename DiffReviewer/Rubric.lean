import Lean.Data.Json
import DiffReviewer.Types

open Lean (Json)

/-!
# Rubrics

What a repository's maintainers want a review to look at. A rubric document is a default rubric —
markdown that applies to every pull request of the repository — and a list of **pull request
types**, each with a name, a description that says when it applies, a rubric of its own and the
**categories** its comments are filed under.

The agent is given all of it (`GET /api/agent/v1/…`): it picks the type that fits the pull
request, follows that type's rubric with the default one, and files each comment under one of the
type's categories with a severity. Its submission names the type, which must be one of the
document's (or `null` when there are none), and the job records the type and the version of the
document it was checked against.

A type may also use **concerns**: rubrics of their own, kept once in the document and shared
between types, each a category with a rubric body — correctness, naming, placement. A type lists
the concerns it uses, each with what it adds for that type (`ConcernUse.note`); a concern is then
one of the type's categories (`PrType.allCategories`), and a fan-out's sub-run of it is told its
whole rubric, not a one-line description. **References** are longer documents a rubric points to
by name — a naming convention, a style guide — which the agent is given beside the rubric
(`Rubric.referencesFor`), bounded in size one by one and together.

A type, and the document for its default rubric, may ask to be **reviewed by subagents**
(`subagents: true`): its review is one run, whose agent starts one subagent per category of the
type — a concern's with its whole rubric — and one for the rest, side by side, and composes their
findings into the review (`subagentPlan`, `Workers.subagentInstructions`). As a fan-out does, it
is decided before anything is queued — its run is given a larger budget — so it is the
repository's fixed type's, or the document's. With `fanout` too, `subagents` wins: the review is
not fanned out.

A type, and the document for its default rubric, may ask for **fan-out** (`fanout: true`): its
reviews are run as one sub-run per category plus one by the default rubric, side by side, and
merged (`DiffReviewer.Fanout`). The agent picks a pull request's type while it reviews, so a
fan-out needs the type before anything is queued: it is the repository's fixed type
(`Repo.prType`), when it sets one (`fanoutPlan`).

As reviews do, a document keeps the fields this build does not know — on the document, a type or
a category — in `extra`, and writes them back: a document a newer build (or a newer front-end)
wrote passes through this one, a `PUT` included, without losing them.

A document is stored whole and versioned: every change is a new version, and the old ones are
kept. A job's review is only understood next to the rubric it was written to, and calibration
(M3, M4) compares reviews across rubric changes; a rubric edited in place would lose both.
-/

namespace DiffReviewer

structure Category where
  name        : String
  description : String := ""
  /-- The fields this build does not know, written back as they were read. -/
  extra       : List (String × Json) := []
  deriving Repr, BEq

/-- A concern a type uses, by name, with what the type adds to its rubric. -/
structure ConcernUse where
  name  : String
  /-- The type's addition to the concern's rubric, in markdown; empty for none. -/
  note  : String := ""
  extra : List (String × Json) := []
  deriving Repr, BEq

structure PrType where
  name        : String
  /-- When the type applies, for the agent choosing one. -/
  description : String := ""
  /-- How to review a pull request of this type, in markdown; on top of the default rubric. -/
  rubric      : String := ""
  categories  : List Category := []
  /-- Whether a review of this type is run as one sub-run per category, plus the default. -/
  fanout      : Bool := false
  /-- Whether the merge of a review of this type that fans out is gone over by an editor
      (`DiffReviewer.Edit`). -/
  edit        : Bool := false
  /-- Whether a review of this type is one run that reviews by subagents, one per category and
      one for the rest; over `fanout`. -/
  subagents   : Bool := false
  /-- The concerns of the document it uses, in order: categories with a rubric of their own. -/
  concerns    : List ConcernUse := []
  /-- The references its rubric points to. -/
  references  : List String := []
  extra       : List (String × Json) := []
  deriving Repr, BEq

/-- A rubric of one concern, shared by the types that use it: a category with a body. -/
structure Concern where
  name        : String
  /-- What belongs in it, in a line: its description as a category. -/
  description : String := ""
  /-- How to review for it, in markdown: best an ordered checklist. -/
  rubric      : String := ""
  /-- The references it points to, by name. -/
  references  : List String := []
  extra       : List (String × Json) := []
  deriving Repr, BEq

/-- A document a rubric points to by name, given to the agent beside the rubric. -/
structure Reference where
  name        : String
  /-- What it is for, in a line. -/
  description : String := ""
  text        : String := ""
  extra       : List (String × Json) := []
  deriving Repr, BEq

structure Rubric where
  /-- How to review any pull request of the repository, in markdown. -/
  defaultRubric : String := ""
  prTypes       : List PrType := []
  /-- Whether every review of the repository is run as sub-runs, one per category of its type
      plus the default. -/
  fanout        : Bool := false
  /-- Whether the merge of every review that fans out is gone over by an editor. -/
  edit          : Bool := false
  /-- Whether every review of the repository is one run that reviews by subagents. -/
  subagents     : Bool := false
  /-- The concerns the types may use, in the order they are listed in. -/
  concerns      : List Concern := []
  /-- The references, by name. -/
  references    : List Reference := []
  /-- The references the default rubric points to. -/
  defaultReferences : List String := []
  extra         : List (String × Json) := []
  deriving Repr, BEq

-- The unknown fields first, so that a known field is never shadowed by one of them. `fanout` and
-- `edit` are written only when they are on, so that a document that never asked for either reads
-- back as it was.

/-- `[("fanout", true)]` when `on`, and nothing otherwise. -/
private def fanoutField (on : Bool) : List (String × Json) :=
  if on then [("fanout", true)] else []

/-- `[("edit", true)]` when `on`, and nothing otherwise. -/
private def editField (on : Bool) : List (String × Json) :=
  if on then [("edit", true)] else []

/-- `[("subagents", true)]` when `on`, and nothing otherwise. -/
private def subagentsField (on : Bool) : List (String × Json) :=
  if on then [("subagents", true)] else []

def Category.toJson (c : Category) : Json :=
  let known : List (String × Json) := [("name", c.name), ("description", c.description)]
  .mkObj (c.extra ++ known)

/-- `[(k, xs)]` when `xs` is not empty, and nothing otherwise: the fields a document written before
    concerns and references does not have are not written for it, so that it reads back as it
    was. -/
private def listField (k : String) (xs : List Json) : List (String × Json) :=
  if xs.isEmpty then [] else [(k, .arr xs.toArray)]

private def namesField (k : String) (xs : List String) : List (String × Json) :=
  listField k (xs.map Json.str)

def ConcernUse.toJson (u : ConcernUse) : Json :=
  .mkObj (u.extra ++ ([("name", u.name), ("note", u.note)] : List (String × Json)))

def Concern.toJson (c : Concern) : Json :=
  let known : List (String × Json) :=
    [("name", c.name), ("description", c.description), ("rubric", c.rubric)]
  .mkObj (c.extra ++ known ++ namesField "references" c.references)

def Reference.toJson (r : Reference) : Json :=
  .mkObj (r.extra ++
    ([("name", r.name), ("description", r.description), ("text", r.text)] : List (String × Json)))

def PrType.toJson (t : PrType) : Json :=
  let known : List (String × Json) :=
    [("name", t.name), ("description", t.description), ("rubric", t.rubric),
     ("categories", .arr (t.categories.map Category.toJson).toArray)]
  .mkObj (t.extra ++ known ++ fanoutField t.fanout ++ editField t.edit ++
    subagentsField t.subagents ++ listField "concerns" (t.concerns.map ConcernUse.toJson) ++
    namesField "references" t.references)

def Rubric.toJson (r : Rubric) : Json :=
  let known : List (String × Json) :=
    [("defaultRubric", r.defaultRubric), ("prTypes", .arr (r.prTypes.map PrType.toJson).toArray)]
  .mkObj (r.extra ++ known ++ fanoutField r.fanout ++ editField r.edit ++
    subagentsField r.subagents ++ listField "concerns" (r.concerns.map Concern.toJson) ++
    listField "references" (r.references.map Reference.toJson) ++
    namesField "defaultReferences" r.defaultReferences)

/-- Field `k` of `j`, a string; absent is `""`. `null` is refused rather than read as empty: a
    document that says `null` where a rubric goes is a mistake, not an empty rubric. -/
private def strField (j : Json) (k : String) (what : String) : Except String String :=
  match j.getObjVal? k with
  | .error _ => .ok ""
  | .ok (.str s) => .ok s
  | .ok _ => .error s!"{what}: '{k}' must be a string"

/-- Field `k` of `j`, an array; absent is empty, and `null` refused, as by `strField`. -/
private def arrField (j : Json) (k : String) (what : String) : Except String (List Json) :=
  match j.getObjVal? k with
  | .error _ => .ok []
  | .ok (.arr xs) => .ok xs.toList
  | .ok _ => .error s!"{what}: '{k}' must be an array"

/-- Field `k` of `j`, a boolean; absent is `false`, and `null` refused, as by `strField`. -/
private def boolField (j : Json) (k : String) (what : String) : Except String Bool :=
  match j.getObjVal? k with
  | .error _ => .ok false
  | .ok (.bool b) => .ok b
  | .ok _ => .error s!"{what}: '{k}' must be true or false"

/-- Field `k` of `j`, an array of strings; absent is empty, and `null` refused, as by `strField`. -/
private def namesFieldOf (j : Json) (k : String) (what : String) :
    Except String (List String) := do
  (← arrField j k what).mapM fun
    | .str s => pure s
    | _ => throw s!"{what}: '{k}' must list names"

def Category.ofJson (j : Json) (what : String) : Except String Category := do
  let some name := (j.getObjValAs? String "name").toOption
    | throw s!"{what} must have a 'name'"
  return { name, description := ← strField j "description" what
         , extra := unknownFields j ["name", "description"] }

def ConcernUse.ofJson (j : Json) (what : String) : Except String ConcernUse := do
  let some name := (j.getObjValAs? String "name").toOption
    | throw s!"{what} must have a 'name'"
  return { name, note := ← strField j "note" s!"{what} ('{name}')"
         , extra := unknownFields j ["name", "note"] }

def Concern.ofJson (j : Json) (what : String) : Except String Concern := do
  let some name := (j.getObjValAs? String "name").toOption
    | throw s!"{what} must have a 'name'"
  let what := s!"{what} ('{name}')"
  return { name, description := ← strField j "description" what
         , rubric := ← strField j "rubric" what, references := ← namesFieldOf j "references" what
         , extra := unknownFields j ["name", "description", "rubric", "references"] }

def Reference.ofJson (j : Json) (what : String) : Except String Reference := do
  let some name := (j.getObjValAs? String "name").toOption
    | throw s!"{what} must have a 'name'"
  let what := s!"{what} ('{name}')"
  return { name, description := ← strField j "description" what, text := ← strField j "text" what
         , extra := unknownFields j ["name", "description", "text"] }

def PrType.ofJson (j : Json) (what : String) : Except String PrType := do
  let some name := (j.getObjValAs? String "name").toOption
    | throw s!"{what} must have a 'name'"
  let what := s!"{what} ('{name}')"
  let categories ← (← arrField j "categories" what).zipIdx.mapM fun (c, i) =>
    Category.ofJson c s!"{what}, category {i + 1}"
  let concerns ← (← arrField j "concerns" what).zipIdx.mapM fun (u, i) =>
    ConcernUse.ofJson u s!"{what}, concern {i + 1}"
  return { name, description := ← strField j "description" what
         , rubric := ← strField j "rubric" what, categories, fanout := ← boolField j "fanout" what
         , edit := ← boolField j "edit" what, subagents := ← boolField j "subagents" what
         , concerns, references := ← namesFieldOf j "references" what
         , extra := unknownFields j ["name", "description", "rubric", "categories", "fanout",
                                     "edit", "subagents", "concerns", "references"] }

/-- The document in `j`. `ignore` names fields that are not the document's — the `version` a write
    carries beside it — and are neither read nor kept. -/
def Rubric.ofJson (j : Json) (ignore : List String := []) : Except String Rubric := do
  unless j.getObj?.isOk do throw "the rubric document must be an object"
  let prTypes ← (← arrField j "prTypes" "the document").zipIdx.mapM fun (t, i) =>
    PrType.ofJson t s!"pull request type {i + 1}"
  let concerns ← (← arrField j "concerns" "the document").zipIdx.mapM fun (c, i) =>
    Concern.ofJson c s!"concern {i + 1}"
  let references ← (← arrField j "references" "the document").zipIdx.mapM fun (r, i) =>
    Reference.ofJson r s!"reference {i + 1}"
  return { defaultRubric := ← strField j "defaultRubric" "the document", prTypes
         , fanout := ← boolField j "fanout" "the document"
         , edit := ← boolField j "edit" "the document"
         , subagents := ← boolField j "subagents" "the document", concerns, references
         , defaultReferences := ← namesFieldOf j "defaultReferences" "the document"
         , extra := unknownFields j (["defaultRubric", "prTypes", "fanout", "edit", "subagents",
                                      "concerns", "references", "defaultReferences"] ++ ignore) }

/-- `j` without the fields `ks`, and those fields: what is not an object has none. -/
private def splitFields (j : Json) (ks : List String) : Json × List (String × Json) :=
  match j.getObj? with
  | .ok kvs =>
    let all := kvs.toList
    (Json.mkObj (all.filter (!ks.contains ·.1)), all.filter (ks.contains ·.1))
  | .error _ => (j, [])

/-- The document in `j` as a reader before concerns and references kept it: such a reader knew
    none of `concerns`, `references` and `defaultReferences`, so whatever it kept under them is
    front matter of a directory in the later layout, in a shape this reader does not read (a
    type's `concerns` an object, the document's `references` names). It is left out, rather than
    refusing the document or keeping it where it would be written back in that shape: what is read
    is the document without its concerns and references, until the commit is read again. -/
def Rubric.ofOlderJson (j : Json) (ignore : List String := []) : Except String Rubric := do
  let (top, _) := splitFields j ["concerns", "references", "defaultReferences"]
  let top := match top.getObjVal? "prTypes" with
    | .ok (.arr ts) => top.setObjVal! "prTypes"
        (.arr (ts.map fun t => (splitFields t ["concerns", "references"]).1))
    | _ => top
  Rubric.ofJson top ignore

/-- The most pull request types a document may name, and categories a type may. -/
def maxPrTypes : Nat := 50

def maxCategories : Nat := 50

/-- The longest name of a type or a category. -/
def maxRubricNameLength : Nat := 100

/-- The longest rubric, default or a type's, in bytes. -/
def maxRubricBytes : Nat := 65536

/-- The longest style notes, in bytes: a page of guidance, not a second rubric. -/
def maxStyleNotesBytes : Nat := 16384

/-- The most concerns a document may hold, the longest rubric of one, in bytes, and the most all
    of them may hold together: a concern is a page of checks, and a review of no fan-out is given
    every concern of its type at once. -/
def maxConcerns : Nat := 30

def maxConcernBytes : Nat := 32768

def maxConcernsTotalBytes : Nat := 131072

/-- The longest note a type adds to a concern, in bytes. -/
def maxConcernNoteBytes : Nat := 16384

/-- The most references a document may hold, the longest one, in bytes, and the most all of them
    may hold together: what an agent may be given beside the rubric. -/
def maxReferences : Nat := 30

def maxReferenceBytes : Nat := 32768

def maxReferencesTotalBytes : Nat := 131072

/-- The categories of type `t` under `r`: its own, then one per concern it uses, described as the
    concern is. -/
def Rubric.allCategories (r : Rubric) (t : PrType) : List Category :=
  t.categories ++ t.concerns.map fun u =>
    let c := r.concerns.find? (·.name == u.name)
    { name := u.name, description := (c.map (·.description)).getD "" }

def Rubric.findConcern? (r : Rubric) (name : String) : Option Concern :=
  r.concerns.find? (·.name == name)

def Rubric.findReference? (r : Rubric) (name : String) : Option Reference :=
  r.references.find? (·.name == name)

/-- The longest description of a concern or a reference, in bytes: a line of what it is for, which
    every run is given. -/
def maxDescriptionBytes : Nat := 1024

/-- What is wrong with a document, and the file of a rubrics directory it is in (`""`: none in
    particular). -/
structure RubricProblem where
  file    : String := ""
  message : String
  deriving Repr, BEq

/-- Everything that makes `r` not a document to store: a type, category, concern or reference
    without a name, or with one another has; a concern or reference named that the document does
    not hold; a plain category with the name of a concern, in any type; or past the bounds above.
    Each is placed in the file of a rubrics directory it would be in. -/
def Rubric.problems (r : Rubric) : Array RubricProblem := Id.run do
  let mut out : Array RubricProblem := #[]
  let name (what n : String) : Option String :=
    if n.trimAscii.isEmpty then some s!"{what} has an empty name"
    else if n.length > maxRubricNameLength then
      some s!"{what}'s name is longer than {maxRubricNameLength} characters"
    else none
  let sizeOf (bound : Nat) (what s : String) : Option String :=
    if s.utf8ByteSize > bound then some s!"{what} is longer than {bound} bytes" else none
  let refs (what : String) (ns : List String) : List String :=
    (ns.eraseDups.filterMap fun n =>
      if (r.findReference? n).isNone then
        some s!"{what} points to the reference '{n}', which the document does not hold"
      else none) ++
    (ns.eraseDups.filterMap fun n =>
      if (ns.filter (· == n)).length > 1 then some s!"{what} names the reference '{n}' twice"
      else none)
  let add (out : Array RubricProblem) (file : String) (ms : List String) :=
    out ++ (ms.map fun message => { file, message : RubricProblem }).toArray
  out := add out "rubric.md" ((sizeOf maxRubricBytes "the default rubric" r.defaultRubric).toList
    ++ refs "the default rubric" r.defaultReferences)
  if r.concerns.length > maxConcerns then
    out := add out "" [s!"the document holds {r.concerns.length} concerns; at most {maxConcerns}"]
  for (c, i) in r.concerns.zipIdx do
    out := add out s!"concerns/{c.name}.md" ((name s!"concern {i + 1}" c.name).toList
      ++ (if (r.concerns.filter (·.name == c.name)).length > 1 then
          [s!"two concerns are called '{c.name}'"] else [])
      ++ (sizeOf maxDescriptionBytes s!"the description of the concern '{c.name}'"
          c.description).toList
      ++ (sizeOf maxConcernBytes s!"the rubric of the concern '{c.name}'" c.rubric).toList
      ++ refs s!"the concern '{c.name}'" c.references)
  let concernBytes := r.concerns.foldl (· + ·.rubric.utf8ByteSize) 0
  if concernBytes > maxConcernsTotalBytes then
    out := add out "" [s!"the concerns' rubrics hold {concernBytes} bytes together; at most \
{maxConcernsTotalBytes}"]
  if r.references.length > maxReferences then
    out := add out ""
      [s!"the document holds {r.references.length} references; at most {maxReferences}"]
  for (x, i) in r.references.zipIdx do
    out := add out s!"references/{x.name}.md" ((name s!"reference {i + 1}" x.name).toList
      ++ (if (r.references.filter (·.name == x.name)).length > 1 then
          [s!"two references are called '{x.name}'"] else [])
      ++ (sizeOf maxDescriptionBytes s!"the description of the reference '{x.name}'"
          x.description).toList
      ++ (sizeOf maxReferenceBytes s!"the reference '{x.name}'" x.text).toList)
  let referenceBytes := r.references.foldl (· + ·.text.utf8ByteSize) 0
  if referenceBytes > maxReferencesTotalBytes then
    out := add out "" [s!"the references hold {referenceBytes} bytes together; at most \
{maxReferencesTotalBytes}"]
  if r.prTypes.length > maxPrTypes then
    out := add out ""
      [s!"the document names {r.prTypes.length} pull request types; at most {maxPrTypes}"]
  for (t, i) in r.prTypes.zipIdx do
    let n := t.categories.length + t.concerns.length
    let mut ms := (name s!"pull request type {i + 1}" t.name).toList
      ++ (if (r.prTypes.filter (·.name == t.name)).length > 1 then
          [s!"two pull request types are called '{t.name}'"] else [])
      ++ (sizeOf maxRubricBytes s!"the rubric of '{t.name}'" t.rubric).toList
      ++ refs s!"'{t.name}'" t.references
      ++ (if n > maxCategories then
          [s!"'{t.name}' names {n} categories and concerns; at most {maxCategories}"] else [])
    for (c, j) in t.categories.zipIdx do
      ms := ms ++ (name s!"category {j + 1} of '{t.name}'" c.name).toList
      if (t.categories.filter (·.name == c.name)).length > 1 &&
          t.categories.findIdx? (·.name == c.name) == some j then
        ms := ms ++ [s!"'{t.name}' has two categories called '{c.name}'"]
      if (r.findConcern? c.name).isSome then
        ms := ms ++ [s!"'{t.name}' has a category called '{c.name}', the name of a concern: a \
concern is a category of the types that use it already, and comments under the two could not be \
told apart; rename the category"]
    for (u, j) in t.concerns.zipIdx do
      if (r.findConcern? u.name).isNone then
        ms := ms ++ [s!"'{t.name}' uses the concern '{u.name}', which the document does not hold"]
      if (t.concerns.filter (·.name == u.name)).length > 1 &&
          t.concerns.findIdx? (·.name == u.name) == some j then
        ms := ms ++ [s!"'{t.name}' uses the concern '{u.name}' twice"]
      ms := ms ++ (sizeOf maxConcernNoteBytes s!"what '{t.name}' adds to the concern '{u.name}'"
        u.note).toList
    out := add out s!"types/{t.name}.md" ms
  return out

/-- Why `r` is not a document to store, if it is not: every one of its `problems`, together. -/
def Rubric.validate (r : Rubric) : Except String Unit :=
  match (r.problems.map (·.message)).toList with
  | [] => .ok ()
  | ms => .error ("; ".intercalate ms)

def Rubric.findType? (r : Rubric) (name : String) : Option PrType :=
  r.prTypes.find? (·.name == name)

/-- Every category of the document, its concerns' included, each once, in the order of the types:
    what a review of no type may file its comments under. -/
def Rubric.everyCategory (r : Rubric) : List Category :=
  (r.prTypes.flatMap r.allCategories).foldl
    (fun acc c => if acc.any (·.name == c.name) then acc else acc ++ [c]) []

/-- The categories a comment of a review of type `prType` may be filed under: the type's, its
    concerns' included — none, for a type that lists none, and then a category is free text, as
    the agent is told. A review of no type the document names (a job reviewed by hand) may use any
    category of the document, or free text if it names none. Empty means free text. -/
def Rubric.categoriesFor (r : Rubric) (prType : Option String) : List String :=
  match prType.bind r.findType? with
  | some t => (r.allCategories t).map (·.name)
  | none => r.everyCategory.map (·.name)

/-- The concern a category named `name` of a review of type `prType` is, with what the type adds
    to it; `none` when it is a plain category (or none). A review of no type takes the concern of
    that name without a note. -/
def Rubric.concernOf (r : Rubric) (prType : Option String) (name : String) :
    Option (Concern × String) := do
  let c ← r.findConcern? name
  match prType.bind r.findType? with
  | some t => let u ← t.concerns.find? (·.name == name); return (c, u.note)
  | none => if r.prTypes.any (·.concerns.any (·.name == name)) then return (c, "") else none

/-- The concerns a review of type `prType` is given, in order, each with what the type adds to it:
    the type's; for a review of no type, every concern a type uses, in the order of the types, with
    no note (the notes are with the types). -/
def Rubric.concernsFor (r : Rubric) (prType : Option String) : List (Concern × String) :=
  match prType.bind r.findType? with
  | some t => t.concerns.filterMap fun u => (r.findConcern? u.name).map (·, u.note)
  | none =>
    let names := (r.prTypes.flatMap (·.concerns.map (·.name))).eraseDups
    names.filterMap fun n => (r.findConcern? n).map (·, "")

/-- The references a run is given, in the document's order: those the default rubric points to,
    and those of the type `prType` (of every type, for a review of no type) and of `concerns`. -/
def Rubric.referencesFor (r : Rubric) (prType : Option String) (concerns : List Concern) :
    List Reference :=
  let typeRefs := match prType.bind r.findType? with
    | some t => t.references
    | none => r.prTypes.flatMap (·.references)
  let named := r.defaultReferences ++ typeRefs ++ concerns.flatMap (·.references)
  r.references.filter fun x => named.contains x.name

/-- What a fan-out review is run as: the type its sub-runs are of, the categories, one sub-run
    each beside the default's, and whether an editor goes over their merge. -/
structure FanoutPlan where
  prType     : Option String
  categories : List Category
  edit       : Bool := false
  deriving Repr, BEq

/-- How many of the plan's sub-runs review: one per category, and the default. -/
def FanoutPlan.reviews (p : FanoutPlan) : Nat := p.categories.length + 1

/-- How many sub-runs the plan makes, each charged as one: those that review, and the editor. -/
def FanoutPlan.size (p : FanoutPlan) : Nat := p.reviews + if p.edit then 1 else 0

/-- How a review under `r` is fanned out, or `none` when it is one run. `fixed` is the type the
    repository fixes for its reviews (`Repo.prType`): the agent picks a type only while it
    reviews, and a fan-out has to know it before anything is queued. It fans out when the fixed
    type asks for it, or when the document does (`fanout` beside the default rubric); its
    categories are the fixed type's, its concerns included, or — with no type fixed, or one the
    document no longer names — every category of the document, as a review of no type may use. It
    is edited when either asks for that (`edit`), which by itself fans nothing out. -/
def Rubric.fanoutPlan (r : Rubric) (fixed : Option String) : Option FanoutPlan :=
  let t := fixed.bind r.findType?
  -- Reviewed by subagents instead: one run (`subagentPlan`).
  if r.subagents || t.any (·.subagents) then none
  else if !(r.fanout || t.any (·.fanout)) then none
  else
    let categories := match t with
      | some t => r.allCategories t
      | none => r.everyCategory
    some { prType := t.map (·.name), categories, edit := r.edit || t.any (·.edit) }

/-- What a review by subagents is run as: the type its parts are of — the repository's fixed type,
    or `none`, for the agent to pick — and, of a fixed type, its categories, one subagent each
    beside the one for the rest (`general`). -/
structure SubagentPlan where
  prType     : Option String
  categories : List Category
  deriving Repr, BEq

/-- Whether a review under `r` is one run that reviews by subagents, and how: when the fixed type
    asks for it (`subagents`), or the document does, as for `fanoutPlan` — over `fanout`, which
    then makes no fan-out. With no type fixed, or one the document no longer names, the agent
    picks the type and reviews by its categories. -/
def Rubric.subagentPlan (r : Rubric) (fixed : Option String) : Option SubagentPlan :=
  let t := fixed.bind r.findType?
  if !(r.subagents || t.any (·.subagents)) then none
  else some { prType := t.map (·.name), categories := (t.map r.allCategories).getD [] }

/-- Why `prType` is not a type a submission under `r` may name, if it is not: one of the
    document's types, or `null` when it names none. -/
def Rubric.checkPrType (r : Rubric) (prType : Option String) : Except String Unit :=
  match prType, r.prTypes with
  | none, [] => .ok ()
  | some t, [] =>
    .error s!"'prType' is '{t}', but the repository's rubric names no pull request types; send null"
  | none, ts =>
    .error s!"'prType' must name the type of the pull request, one of \
{", ".intercalate (ts.map (·.name))}"
  | some t, ts =>
    if ts.any (·.name == t) then .ok ()
    else .error s!"'{t}' is not a pull request type of the repository's rubric; it is one of \
{", ".intercalate (ts.map (·.name))}"

/-! ## What a run is given -/

/-- Type `t` as an agent is shown it: its categories with its concerns among them, which it files
    its comments under, and the names of its concerns and references, whose text it is given
    beside (`concernsMarkdown`, `referencesFor`). -/
def Rubric.agentTypeJson (r : Rubric) (t : PrType) : Json :=
  .mkObj ([("name", (t.name : Json)), ("description", t.description), ("rubric", t.rubric),
           ("categories", .arr ((r.allCategories t).map Category.toJson).toArray)] ++
    fanoutField t.fanout ++ subagentsField t.subagents ++
    namesField "concerns" (t.concerns.map (·.name)) ++
    namesField "references" t.references)

/-- One concern as a section of a run's instructions: its rubric, with what the types it is given
    for add to it. -/
private def concernSection (i : Nat) (c : Concern) (notes : List (String × String))
    (usedBy : Option (List String)) : String :=
  let head := if c.description.trimAscii.isEmpty then s!"## {i}. `{c.name}`"
    else s!"## {i}. `{c.name}`: {c.description}"
  let used := match usedBy with
    | some ts => s!"\n\nFor the types {", ".intercalate (ts.map (s!"`{·}`"))}."
    | none => ""
  let refs := if c.references.isEmpty then "" else
    s!"\n\nReferences: {", ".intercalate (c.references.map (s!"`{·}`"))}."
  let body := if c.rubric.trimAscii.isEmpty then "" else s!"\n\n{c.rubric}"
  let notes := String.join (notes.filterMap fun (t, n) =>
    if n.trimAscii.isEmpty then none else some s!"\n\n### For `{t}`\n\n{n}")
  head ++ used ++ refs ++ body ++ notes

/-- The concerns a review of type `prType` is given, as the markdown its instructions end with: an
    ordered checklist, one section per concern, each with its rubric and what the type adds to it.
    For a review of no type, every concern a type uses, each with the types it is for and what
    each adds. Empty when there are none. With `editing`, for the editor of reviews that were made
    by them, which is told to judge by them rather than to go through them. -/
def Rubric.concernsMarkdown (r : Rubric) (prType : Option String) (editing := false) : String :=
  let cs := r.concernsFor prType
  if cs.isEmpty then "" else
  let t := prType.bind r.findType?
  let intro := if editing then s!"The agents reviewed by {cs.length} concerns: categories with a \
rubric of their own, below." else match t with
    | some t => s!"The type of this review, `{t.name}`, has {cs.length} concerns: categories with \
a rubric of their own, below, in the order to go through them."
    | none => "A pull request type may list `concerns` beside its own `categories`: categories \
with a rubric of their own, below. The type you pick has those its `concerns` name, in that order."
  let how := if editing then "Hold each comment against the concern it is filed under: what a \
check there asks for is a convention of this repository, not taste, however small the point. A \
comment that a check does not support, or speaks against, may be wrong."
    else "Go through them one at a time, in order. For each, read its rubric, work through \
its checks in order against the whole change, and file what you find under its name before you go \
on to the next; skip a check that does not apply. A point that belongs to two concerns is made \
once, under the first. When you have been through all of them, read your comments together \
before you submit: merge two that make one point, drop one that is not worth the author's time, \
and hold each to how reviews of this repository are written."
  let sections := cs.zipIdx.map fun ((c, note), i) =>
    match t with
    | some t => concernSection (i + 1) c [(t.name, note)] none
    | none =>
      let users := r.prTypes.filter (·.concerns.any (·.name == c.name))
      concernSection (i + 1) c
        (users.filterMap fun u => (u.concerns.find? (·.name == c.name)).map (u.name, ·.note))
        (some (users.map (·.name)))
  s!"# The concerns\n\n{intro} {how}\n\n" ++ "\n\n".intercalate sections

/-- What a run of type `prType` (of no type: `none`) is given of the rubric, in bytes: the default
    rubric, the style notes, the types as it is shown them and its concerns; and of the references
    it is given, and how many. What `agent show` adds to it — the fixed instructions, the pull
    request, the examples — is not counted. -/
structure RunSize where
  prType         : Option String
  rubricBytes    : Nat
  concerns       : Nat
  references     : Nat
  referenceBytes : Nat
  deriving Repr, BEq

def RunSize.toJson (s : RunSize) : Json :=
  .mkObj [("prType", (s.prType.map Json.str).getD .null), ("rubricBytes", s.rubricBytes),
          ("concerns", s.concerns), ("references", s.references),
          ("referenceBytes", s.referenceBytes), ("totalBytes", s.rubricBytes + s.referenceBytes)]

def Rubric.runSize (r : Rubric) (styleNotes : String) (prType : Option String) : RunSize :=
  let types := r.prTypes.foldl (fun n t => n + (r.agentTypeJson t).compress.utf8ByteSize) 0
  let cs := r.concernsFor prType
  let refs := r.referencesFor prType (cs.map (·.1))
  { prType
  , rubricBytes := r.defaultRubric.utf8ByteSize + styleNotes.utf8ByteSize + types +
      (r.concernsMarkdown prType).utf8ByteSize
  , concerns := cs.length, references := refs.length
  , referenceBytes := refs.foldl (· + ·.text.utf8ByteSize) 0 }

/-- What a run of each type is given, and one of no type. -/
def Rubric.runSizes (r : Rubric) (styleNotes : String) : List RunSize :=
  r.prTypes.map (r.runSize styleNotes <| some ·.name) ++ [r.runSize styleNotes none]

/-- A size in bytes as a person reads it: `812 B`, `14.2 KiB`. -/
def bytesText (n : Nat) : String :=
  if n < 1024 then s!"{n} B"
  else
    let tenths := (n * 10 + 512) / 1024
    s!"{tenths / 10}.{tenths % 10} KiB"

/-! ## Changes -/

private def change (before after : String) : Json :=
  if before == after then .null else .mkObj [("before", before), ("after", after)]

/-- `{"before", "after"}` of a flag, or `null` when it is the same. -/
private def flagChange (before after : Bool) : Json :=
  if before == after then .null else .mkObj [("before", before), ("after", after)]

private def namesJson {α : Type} (f : α → String) (xs : List α) : Json :=
  .arr (xs.map fun x => Json.str (f x)).toArray

/-- `{"before", "after"}` of a list, or `null` when it is the same. -/
private def listChange (before after : List Json) : Json :=
  if before == after then .null
  else .mkObj [("before", .arr before.toArray), ("after", .arr after.toArray)]

private def namesChange (before after : List String) : Json :=
  listChange (before.map Json.str) (after.map Json.str)

/-- What `after` changes of `before`: the default rubric's text, the references it points to and
    the document's `fanout` and `edit`; the pull request types added, removed and changed — a type
    by its name, changed in its description, its rubric, its `fanout`, its `edit`, its categories
    (added, removed, or with another description), the concerns it uses (with what it adds to each)
    or its references; the concerns and the references added, removed and changed — and the style
    notes, when `notes` has both: what a rubric proposal and a compare of two commits of the rubrics
    repository show. Fan-out is shown on its own: turning it on multiplies the runs a review is
    charged for, and turning it off drops what a person set, so neither may pass unseen. -/
def diffJson (before after : Rubric) (notes : Option (String × String) := none) : Json :=
  let typeChange (b a : PrType) : Option Json :=
    let added := a.categories.filter fun c => !b.categories.any (·.name == c.name)
    let removed := b.categories.filter fun c => !a.categories.any (·.name == c.name)
    let changed := a.categories.filterMap fun c => do
      let old ← b.categories.find? (·.name == c.name)
      if old.description == c.description then none
      else some (Json.mkObj [("name", c.name), ("before", old.description),
                             ("after", c.description)])
    if b.description == a.description && b.rubric == a.rubric && b.fanout == a.fanout &&
        b.edit == a.edit &&
        added.isEmpty && removed.isEmpty && changed.isEmpty && b.concerns == a.concerns &&
        b.references == a.references then none
    else some (.mkObj [("name", a.name), ("description", change b.description a.description),
                       ("rubric", change b.rubric a.rubric),
                       ("fanout", flagChange b.fanout a.fanout),
                       ("edit", flagChange b.edit a.edit),
                       ("categoriesAdded", .arr (added.map Category.toJson).toArray),
                       ("categoriesRemoved", namesJson (·.name) removed),
                       ("categoriesChanged", .arr changed.toArray),
                       ("concerns", listChange (b.concerns.map ConcernUse.toJson)
                         (a.concerns.map ConcernUse.toJson)),
                       ("references", namesChange b.references a.references)])
  let added := after.prTypes.filter fun t => (before.findType? t.name).isNone
  let removed := before.prTypes.filter fun t => (after.findType? t.name).isNone
  let changed := after.prTypes.filterMap fun t => do typeChange (← before.findType? t.name) t
  -- Changed in what is shown of it: front matter this build does not know is not.
  let concernsChanged := after.concerns.filterMap fun c => do
    let o ← before.findConcern? c.name
    if o.description == c.description && o.rubric == c.rubric && o.references == c.references then
      none
    else some (Json.mkObj [("name", c.name), ("description", change o.description c.description),
                           ("rubric", change o.rubric c.rubric),
                           ("references", namesChange o.references c.references)])
  let referencesChanged := after.references.filterMap fun x => do
    let o ← before.findReference? x.name
    if o.description == x.description && o.text == x.text then none
    else some (Json.mkObj [("name", x.name), ("description", change o.description x.description),
                           ("text", change o.text x.text)])
  .mkObj [("defaultRubric", change before.defaultRubric after.defaultRubric),
          ("defaultReferences", namesChange before.defaultReferences after.defaultReferences),
          ("fanout", flagChange before.fanout after.fanout),
          ("edit", flagChange before.edit after.edit),
          ("typesAdded", .arr (added.map PrType.toJson).toArray),
          ("typesRemoved", namesJson (·.name) removed),
          ("typesChanged", .arr changed.toArray),
          ("concernsAdded", .arr ((after.concerns.filter fun c =>
            (before.findConcern? c.name).isNone).map Concern.toJson).toArray),
          ("concernsRemoved", namesJson (·.name) (before.concerns.filter fun c =>
            (after.findConcern? c.name).isNone)),
          ("concernsChanged", .arr concernsChanged.toArray),
          ("referencesAdded", .arr ((after.references.filter fun x =>
            (before.findReference? x.name).isNone).map Reference.toJson).toArray),
          ("referencesRemoved", namesJson (·.name) (before.references.filter fun x =>
            (after.findReference? x.name).isNone)),
          ("referencesChanged", .arr referencesChanged.toArray),
          ("styleNotes", (notes.map fun (b, a) => change b a).getD .null)]

end DiffReviewer
