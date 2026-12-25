import Lean.Data.Json
import Std.Data.HashSet
import DiffReviewer.Score
import DiffReviewer.EvalFilter
import DiffReviewer.EvalLabel

open Lean (Json)

/-!
# The eval judge's verdicts, and what they add up to

An eval run reviews each sample of a frozen eval set, and a judge — an agent — reads the sample's
diff, the trusted reviewer's comments and the agent's review, and says of **each of the person's
comments** whether the review `caught` it, `partial`ly caught it or `missed` it, naming the agent
comments that did, with a line of why; and of **each agent comment that caught nothing of the
person's** whether it is `valid`, `doubtful` or `wrong`. It also files each of the person's
comments under a category of the rubric and a severity, which the person's comments do not have.
This module is that judgement — checked as it is submitted (`Judgement.ofJson`) — and the
arithmetic on it, with no database.

**Recall** counts a caught comment as one and a partial one as a half: `(caught + partial / 2) /
comments`, kept as whole half-points (`credit`, twice the sum) so that aggregates add counts and
divide last, as calibration's do. It is given overall, by the category and by the severity the
judge gave the person's comments, and per sample. An agent comment beyond what the person said
costs nothing in recall: it is counted apart, as `valid`, `doubtful` or `wrong` — how much of the
noise in a review a person would have to read past.

**Labels** (`DiffReviewer.EvalLabel`) say which of the person's comments count. The judge gives a
verdict for every one; `Judgement.counted` is what the arithmetic is done on: the comments that
count, a repeat with the one it repeats. The others are tallied apart (`Aggregate.excluded`), and an
agent comment that only made such a point is left out of the share of the agent's comments that
caught something, above the line and below it (`agentExcluded`).

**Comparison** of two runs is by the person's comments, which are the same in both when both are
of one frozen version: a comment whose verdict differs has *flipped*, up (towards `caught`) or
down.

**Leaks.** An eval review is never shown the person's review, and the platform gives its agent
nothing of it; but its agent has the network (see the README's Isolation). `leakOf` looks for the
one trace a copy leaves that chance does not: a run of `leakWords` words that an agent comment and
the person's comment share and that the diff does not have — words both could have quoted from the
code are not evidence. A sample it flags is marked, and left out of aggregates unless asked.
-/

namespace DiffReviewer.EvalJudge

open Score (HumanComment)

/-- The most characters of a judge's note on one comment. -/
def maxNoteChars : Nat := 500

/-- The most characters of the judge's summary. -/
def maxSummaryChars : Nat := 4000

/-- What the review did with one of the person's comments. -/
inductive Verdict where
  | caught | partly | missed
  deriving Repr, BEq, DecidableEq, Inhabited

def Verdict.toString : Verdict → String
  | .caught => "caught"
  | .partly => "partial"
  | .missed => "missed"

def Verdict.ofString? : String → Option Verdict
  | "caught" => some .caught
  | "partial" | "partially caught" | "partially_caught" => some .partly
  | "missed" => some .missed
  | _ => none

/-- Half-points: 2 for caught, 1 for partial. -/
def Verdict.credit : Verdict → Nat
  | .caught => 2
  | .partly => 1
  | .missed => 0

/-- What an agent comment beyond the person's is worth. -/
inductive Extra where
  | valid | doubtful | wrong
  deriving Repr, BEq, DecidableEq, Inhabited

def Extra.toString : Extra → String
  | .valid => "valid"
  | .doubtful => "doubtful"
  | .wrong => "wrong"

def Extra.ofString? : String → Option Extra
  | "valid" => some .valid
  | "doubtful" => some .doubtful
  | "wrong" => some .wrong
  | _ => none

/-- The judge's word on one of the person's comments. -/
structure HumanVerdict where
  id       : Nat
  verdict  : Verdict
  agentIds : List String
  category : String
  severity : Severity
  note     : String
  deriving Repr, BEq

/-- The judge's word on one agent comment that caught nothing of the person's. -/
structure ExtraVerdict where
  id      : String
  verdict : Extra
  note    : String
  deriving Repr, BEq, Inhabited

structure Judgement where
  human   : List HumanVerdict
  extra   : List ExtraVerdict
  summary : String := ""
  deriving Repr, BEq

def HumanVerdict.toJson (v : HumanVerdict) : Json :=
  .mkObj [("id", v.id), ("verdict", v.verdict.toString),
          ("agentIds", .arr (v.agentIds.map Json.str).toArray), ("category", v.category),
          ("severity", v.severity.toString), ("note", v.note)]

def ExtraVerdict.toJson (v : ExtraVerdict) : Json :=
  .mkObj [("id", v.id), ("verdict", v.verdict.toString), ("note", v.note)]

def Judgement.toJson (j : Judgement) : Json :=
  .mkObj [("human", .arr (j.human.map HumanVerdict.toJson).toArray),
          ("extra", .arr (j.extra.map ExtraVerdict.toJson).toArray), ("summary", j.summary)]

private def noteOf (j : Json) (at_ : String) : Except String String := do
  let some note := (j.getObjValAs? String "note").toOption
    | throw s!"{at_}: 'note' must say, in a line, why"
  if note.trimAscii.isEmpty then throw s!"{at_}: 'note' is empty"
  if note.length > maxNoteChars then
    throw s!"{at_}: 'note' is longer than {maxNoteChars} characters; one line is enough"
  return note.trimAscii.toString

/-- The judgement in `j`, checked against what the judge was shown: the person's comments
    (`human`, every one judged exactly once), the agent's comment ids (`agent`, each named by the
    verdicts that say it caught something, or judged as an extra exactly once — never both) and
    the rubric's categories (`categories`; none, and a category is a word or two of the judge's
    own). Read in the judge's order, and given back in the person's. -/
def Judgement.ofJson (j : Json) (human : List HumanComment) (agent : List String)
    (categories : List String) : Except String Judgement := do
  let some hs := (j.getObjVal? "human").toOption.bind (·.getArr?.toOption)
    | throw "'judgement.human' must be an array with one verdict for each of the person's comments"
  let some es := ((j.getObjVal? "extra").toOption.bind (·.getArr?.toOption)).orElse
      fun _ => if agent.isEmpty then some #[] else none
    | throw "'judgement.extra' must be an array with one verdict for each agent comment that \
caught none of the person's"
  let mut verdicts : List HumanVerdict := []
  for (h, i) in hs.toList.zipIdx do
    let at_ := s!"'judgement.human' entry {i + 1}"
    let some id := (h.getObjValAs? Nat "id").toOption
      | throw s!"{at_}: 'id' must be the id of one of the person's comments"
    unless human.any (·.id == id) do
      throw s!"{at_}: {id} is not the id of one of the person's comments"
    if verdicts.any (·.id == id) then throw s!"{at_}: comment {id} is judged twice"
    let some verdict := (h.getObjValAs? String "verdict").toOption.bind Verdict.ofString?
      | throw s!"{at_}: 'verdict' must be caught, partial or missed"
    let agentIds : Option (List String × Nat) := match h.getObjVal? "agentIds" with
      | .ok (.arr xs) => some (xs.toList.filterMap (fun (x : Json) => x.getStr?.toOption), xs.size)
      | .error _ | .ok .null => some ([], 0)
      | _ => none
    let some (agentIds, given') := agentIds
      | throw s!"{at_}: 'agentIds' must be an array of agent comment ids"
    unless agentIds.length == given' do throw s!"{at_}: 'agentIds' must be strings"
    for a in agentIds do
      unless agent.contains a do throw s!"{at_}: '{a}' is not the id of an agent comment"
    unless agentIds.eraseDups.length == agentIds.length do
      throw s!"{at_}: 'agentIds' names a comment twice"
    if verdict == Verdict.missed && !agentIds.isEmpty then
      throw s!"{at_}: a missed comment names no agent comment; leave 'agentIds' empty"
    if verdict != Verdict.missed && agentIds.isEmpty then
      throw s!"{at_}: a {verdict.toString} comment names the agent comment(s) that caught it, \
in 'agentIds'"
    let some category := (h.getObjValAs? String "category").toOption.map
        (fun (c : String) => c.trimAscii.toString)
      | throw s!"{at_}: 'category' must file the person's comment under a category"
    if categories.isEmpty then
      if category.isEmpty || category.length > maxCategoryLength then
        throw s!"{at_}: 'category' must be 1 to {maxCategoryLength} characters"
    else unless categories.contains category do
      throw s!"{at_}: '{category}' is not a category of the rubric; it is one of \
{", ".intercalate categories}"
    let some severity := (h.getObjValAs? String "severity").toOption.bind Severity.ofString?
      | throw s!"{at_}: 'severity' must be nit, minor, major or blocker"
    let note ← noteOf h at_
    verdicts := verdicts ++ [({ id, verdict, agentIds, category, severity, note } : HumanVerdict)]
  for h in human do
    unless verdicts.any (·.id == h.id) do
      throw s!"'judgement.human' has no verdict for the person's comment {h.id}"
  let named := (verdicts.flatMap (·.agentIds)).eraseDups
  let mut extras : List ExtraVerdict := []
  for (e, i) in es.toList.zipIdx do
    let at_ := s!"'judgement.extra' entry {i + 1}"
    let some id := (e.getObjValAs? String "id").toOption
      | throw s!"{at_}: 'id' must be the id of an agent comment"
    unless agent.contains id do throw s!"{at_}: '{id}' is not the id of an agent comment"
    if named.contains id then
      throw s!"{at_}: agent comment '{id}' caught one of the person's comments; an extra is one \
that caught none"
    if extras.any (·.id == id) then throw s!"{at_}: agent comment '{id}' is judged twice"
    let some verdict := (e.getObjValAs? String "verdict").toOption.bind Extra.ofString?
      | throw s!"{at_}: 'verdict' must be valid, doubtful or wrong"
    let note ← noteOf e at_
    extras := extras ++ [({ id, verdict, note } : ExtraVerdict)]
  for a in agent do
    unless named.contains a || extras.any (·.id == a) do
      throw s!"agent comment '{a}' caught none of the person's comments, and 'judgement.extra' \
has no verdict for it"
  let summary := ((j.getObjValAs? String "summary").toOption.getD "").trimAscii.toString
  if summary.length > maxSummaryChars then
    throw s!"'judgement.summary' is longer than {maxSummaryChars} characters"
  let ordered := human.filterMap fun h => verdicts.find? (·.id == h.id)
  let orderedExtras := agent.filterMap fun a => extras.find? (·.id == a)
  return { human := ordered, extra := orderedExtras, summary }

/-- A judgement as stored, read back without the checks against what the judge was shown: a
    verdict this build does not know is left out. -/
def Judgement.ofStored (j : Json) : Judgement :=
  let arr (k : String) := ((j.getObjVal? k).toOption.bind (·.getArr?.toOption)).getD #[]
  let human := (arr "human").toList.filterMap fun h => do
    let id ← (h.getObjValAs? Nat "id").toOption
    let verdict ← (h.getObjValAs? String "verdict").toOption.bind Verdict.ofString?
    let severity ← (h.getObjValAs? String "severity").toOption.bind Severity.ofString?
    let agentIds := ((h.getObjVal? "agentIds").toOption.bind (·.getArr?.toOption)).getD #[]
    return { id, verdict, severity
           , agentIds := agentIds.toList.filterMap (·.getStr?.toOption)
           , category := (h.getObjValAs? String "category").toOption.getD ""
           , note := (h.getObjValAs? String "note").toOption.getD "" }
  let extra := (arr "extra").toList.filterMap fun e => do
    let id ← (e.getObjValAs? String "id").toOption
    let verdict ← (e.getObjValAs? String "verdict").toOption.bind Extra.ofString?
    return { id, verdict, note := (e.getObjValAs? String "note").toOption.getD "" }
  { human, extra, summary := (j.getObjValAs? String "summary").toOption.getD "" }

/-! ## Recall and extras -/

/-- Recall's counts over some of the person's comments: how many, and the half-points the review
    earned on them. -/
structure Tally where
  comments : Nat := 0
  caught   : Nat := 0
  partly   : Nat := 0
  missed   : Nat := 0
  deriving Repr, BEq, Inhabited

def Tally.credit (t : Tally) : Nat := 2 * t.caught + t.partly

def Tally.add (a b : Tally) : Tally :=
  { comments := a.comments + b.comments, caught := a.caught + b.caught
  , partly := a.partly + b.partly, missed := a.missed + b.missed }

def Tally.ofVerdict (v : Verdict) : Tally :=
  { comments := 1, caught := if v == .caught then 1 else 0
  , partly := if v == .partly then 1 else 0, missed := if v == .missed then 1 else 0 }

/-- `(caught + partial / 2) / comments`, to four decimals; `null` with no comments. -/
def Tally.recall (t : Tally) : Json := Score.ratio t.credit (2 * t.comments)

def Tally.toJson (t : Tally) : Json :=
  .mkObj [("comments", t.comments), ("caught", t.caught), ("partial", t.partly),
          ("missed", t.missed), ("recall", t.recall)]

/-- The extra agent comments' counts. -/
structure Extras where
  valid    : Nat := 0
  doubtful : Nat := 0
  wrong    : Nat := 0
  deriving Repr, BEq, Inhabited

def Extras.total (e : Extras) : Nat := e.valid + e.doubtful + e.wrong

def Extras.add (a b : Extras) : Extras :=
  { valid := a.valid + b.valid, doubtful := a.doubtful + b.doubtful, wrong := a.wrong + b.wrong }

def Extras.toJson (e : Extras) : Json :=
  .mkObj [("total", e.total), ("valid", e.valid), ("doubtful", e.doubtful), ("wrong", e.wrong),
          ("validShare", Score.ratio e.valid e.total)]

/-- What one or more judged samples add up to. -/
structure Aggregate where
  samples    : Nat := 0
  overall    : Tally := {}
  /-- Of the person's comments the pre-filter found substantive (`EvalFilter`): the headline,
      the same comments whatever the judge files them under. -/
  substantive : Tally := {}
  byCategory : List (String × Tally) := []
  bySeverity : List (String × Tally) := []
  extras     : Extras := {}
  /-- The agent comments, all told, and those that caught something of the person's. -/
  agentComments : Nat := 0
  agentMatched  : Nat := 0
  /-- The person's comments that do not count, by their labels: what became of them. -/
  excluded      : Tally := {}
  /-- The agent comments that caught one of those and none that counts. -/
  agentExcluded : Nat := 0
  deriving Repr, Inhabited

private def bump (ts : List (String × Tally)) (k : String) (t : Tally) : List (String × Tally) :=
  if ts.any (·.1 == k) then ts.map fun (k', t') => if k' == k then (k', t'.add t) else (k', t')
  else ts ++ [(k, t)]

/-- `j` with the verdicts of the comments that count under `labels`: each repeat's is put together
    with that of the comment it repeats, under its id, category and severity — the better of the
    two, caught by the agent comments of both. -/
def Judgement.counted (j : Judgement) (labels : List EvalLabel.Label) : Judgement :=
  let together (v : HumanVerdict) : HumanVerdict :=
    let group := j.human.filter fun w => EvalLabel.countsAs labels w.id == some v.id
    let better (b : Verdict) (w : HumanVerdict) : Verdict :=
      if w.verdict.credit > b.credit then w.verdict else b
    { v with verdict := group.foldl better v.verdict
             agentIds := (v.agentIds ++ group.flatMap (·.agentIds)).eraseDups }
  let own := j.human.filter fun v => EvalLabel.countsAs labels v.id == some v.id
  { j with human := own.map together }

/-- The aggregate of one judgement, of a review with `agentComments` inline comments, the person's
    comments `substantive` the pre-filter's substantive ones, counted by `labels`. A comment and its
    repeats are substantive when one of them is. -/
def Judgement.aggregate (j : Judgement) (agentComments : Nat) (substantive : List Nat := [])
    (labels : List EvalLabel.Label := []) : Aggregate := Id.run do
  let counted := j.counted labels
  let mut a : Aggregate := { samples := 1, agentComments }
  let substantive := substantive.filterMap (EvalLabel.countsAs labels)
  for v in counted.human do
    let t := Tally.ofVerdict v.verdict
    let sub := if substantive.contains v.id then a.substantive.add t else a.substantive
    a := { a with overall := a.overall.add t, substantive := sub
                  byCategory := bump a.byCategory v.category t
                  bySeverity := bump a.bySeverity v.severity.toString t }
  let matched := (counted.human.flatMap (·.agentIds)).eraseDups
  let left := j.human.filter fun v => (EvalLabel.countsAs labels v.id).isNone
  let excluded := left.foldl (fun t v => t.add (.ofVerdict v.verdict)) {}
  let agentExcluded := ((left.flatMap (·.agentIds)).eraseDups.filter (!matched.contains ·)).length
  let extras := j.extra.foldl (init := ({} : Extras)) fun e v => match v.verdict with
    | .valid => { e with valid := e.valid + 1 }
    | .doubtful => { e with doubtful := e.doubtful + 1 }
    | .wrong => { e with wrong := e.wrong + 1 }
  return { a with extras, agentMatched := matched.length, excluded, agentExcluded }

def Aggregate.add (a b : Aggregate) : Aggregate :=
  { samples := a.samples + b.samples, overall := a.overall.add b.overall
  , substantive := a.substantive.add b.substantive
  , byCategory := b.byCategory.foldl (fun ts (k, t) => bump ts k t) a.byCategory
  , bySeverity := b.bySeverity.foldl (fun ts (k, t) => bump ts k t) a.bySeverity
  , extras := a.extras.add b.extras, agentComments := a.agentComments + b.agentComments
  , agentMatched := a.agentMatched + b.agentMatched
  , excluded := a.excluded.add b.excluded, agentExcluded := a.agentExcluded + b.agentExcluded }

private def talliesJson (key : String) (ts : List (String × Tally)) (order : List String) :
    Json :=
  let rank (k : String) : Nat := (order.idxOf? k).getD order.length
  let sorted := (ts.toArray.qsort fun x y => rank x.1 < rank y.1 || (rank x.1 == rank y.1 &&
    x.1 < y.1)).toList
  .arr (sorted.map fun (k, t) => (t.toJson.setObjVal! key k)).toArray

def Aggregate.toJson (a : Aggregate) : Json :=
  .mkObj [("samples", a.samples), ("overall", a.overall.toJson),
          ("substantive", a.substantive.toJson),
          ("matchedShare", Score.ratio a.agentMatched (a.agentComments - a.agentExcluded)),
          ("byCategory", talliesJson "category" a.byCategory []),
          ("bySeverity", talliesJson "severity" a.bySeverity
            ((Severity.all.map (·.toString)).reverse)),
          ("extras", a.extras.toJson), ("agentComments", a.agentComments),
          ("agentMatched", a.agentMatched),
          ("excluded", .mkObj [("count", a.excluded.comments), ("caught", a.excluded.caught),
            ("partial", a.excluded.partly), ("missed", a.excluded.missed),
            ("agentComments", a.agentExcluded)])]

/-! ## Comparing two runs -/

/-- Whether verdict `b` is better than `a`: nearer `caught`. -/
def Verdict.better (a b : Verdict) : Bool := b.credit > a.credit

/-- One of the person's comments judged in both runs, with its two verdicts. -/
structure Flip where
  sampleId : String
  id       : Nat
  before   : Verdict
  after    : Verdict
  deriving Repr, BEq

def Flip.toJson (f : Flip) : Json :=
  .mkObj [("sampleId", f.sampleId), ("commentId", f.id), ("a", f.before.toString),
          ("b", f.after.toString), ("direction", if f.before.better f.after then "up" else "down")]

/-- The flips between judgement `a` and judgement `b` of sample `sampleId`: each of the person's
    comments both judged whose verdict differs, in the person's order. -/
def flips (sampleId : String) (a b : Judgement) : List Flip :=
  a.human.filterMap fun va => do
    let vb ← b.human.find? (·.id == va.id)
    if va.verdict == vb.verdict then none
    else some { sampleId, id := va.id, before := va.verdict, after := vb.verdict }

/-! ## Leaks -/

/-- How many words in a row two comments must share, the diff not having them, to be flagged. -/
def leakWords : Nat := 8

/-- The runs of `n` consecutive words of `ws`, each joined by a space. -/
def ngrams (n : Nat) (ws : List String) : List String := Id.run do
  let arr := ws.toArray
  if arr.size < n then return []
  let mut out : Array String := #[]
  for i in [0:arr.size - n + 1] do
    out := out.push (" ".intercalate (arr.extract i (i + n)).toList)
  return out.toList

/-- The words of a comment's prose: its fenced blocks (code, suggestions) and quoted lines left
    out, as `EvalFilter.prose` reads it. Code both reviews propose is no leak: the diff, the
    library and the obvious fix share it. -/
private def commentWords (body : String) : List String :=
  EvalFilter.words (EvalFilter.prose body).1

/-- What the leak check found: each agent comment that shares a run of `leakWords` words with one
    of the person's comments that the diff does not have, with the first such run. -/
structure Leak where
  agentId : String
  humanId : Nat
  words   : String
  deriving Repr, BEq

def Leak.toJson (l : Leak) : Json :=
  .mkObj [("agentId", l.agentId), ("humanId", l.humanId), ("words", l.words)]

/-- Look for leaks of `human` into `agent`, against `diff`: see the module's description. -/
def leakOf (diff : String) (human : List HumanComment) (agent : List InlineComment) :
    List Leak := Id.run do
  let fromDiff : Std.HashSet String :=
    Std.HashSet.ofList (ngrams leakWords (EvalFilter.words diff))
  let humanGrams := human.map fun h =>
    (h.id, Std.HashSet.ofList ((ngrams leakWords (commentWords h.body)).filter
      (!fromDiff.contains ·)))
  let mut out : List Leak := []
  for a in agent do
    let some aid := a.id | continue
    let grams := ngrams leakWords (commentWords a.body)
    let hit := humanGrams.findSome? fun (hid, hs) =>
      (grams.find? (hs.contains ·)).map (hid, ·)
    if let some (hid, w) := hit then out := out ++ [{ agentId := aid, humanId := hid, words := w }]
  return out

end DiffReviewer.EvalJudge