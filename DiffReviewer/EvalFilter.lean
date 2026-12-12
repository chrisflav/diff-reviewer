import Lean.Data.Json
import DiffReviewer.Score

open Lean (Json)

/-!
# The eval set's pre-filter

Which calibration samples are worth a curator's time: a cheap, deterministic reading of a sample's
human review and the size of its diff, made before any agent runs. It reads nothing but the
sample's comments, its review body and state, and the diff's size, so the same sample always gets
the same assessment, by the same `filterVersion`.

**A comment** is read without its code: fenced blocks (a `suggestion` among them) and quoted lines
are taken out, and what is left — the prose — is what the rules look at.

- a *command*: a line of it is a bors or maintainer command (`bors r+`, `maintainer merge`,
  `delegate`, a label like `awaiting-author`);
- *thanks*: a few words of thanks or approval and nothing else;
- *external*: it points elsewhere — Zulip, another pull request, a discussion — for what it means;
- *trivial*: short, and about a typo, spacing, a line's length or the like;
- *substantive*: none of those, and it says something: six words or more, or a topic below, or a
  suggestion with a few words of why.

Each substantive comment is given the **topics** its words point to — correctness, generality,
duplication of what the library has, API design, missing lemmas, proof structure, documentation,
organisation — as a rough guide to what the review is about, never as a category of the rubric.

**Passes** when the sample is a `full` or `partial` one, has at least `minSubstantive` substantive
comments and at most `maxComments` comments, at most half of them external, few dropped
(`2 * dropped ≤ kept`: the comments are anchored to the diff), and a diff of at least `minLines`
and at most `maxLines` changed lines in at most `maxFiles` files. A sample that fails says why
(`reasons`).

**Ranked** by `score`: substantive comments count most, then the distinct topics among them, a
request for changes, and a review body with something to say; external, trivial and command
comments count against it, as does a diff past the comfortable size. The curator reads the
best-ranked candidates; the ranking is a pre-filter, not a judgement.
-/

namespace DiffReviewer.EvalFilter

open Score (HumanComment)

/-- The version of the rules below: an assessment of another version is made again. -/
def filterVersion : Nat := 2

/-- The fewest substantive comments a candidate has. -/
def minSubstantive : Nat := 2

/-- The most comments a candidate has: what one judge run reads comfortably. -/
def maxComments : Nat := 40

/-- The bounds on the diff: changed lines (added and removed) and files. -/
def minLines : Nat := 5
def maxLines : Nat := 800
def maxFiles : Nat := 20

/-- Changed lines past which a candidate ranks lower, while still passing. -/
def comfortableLines : Nat := 400

/-- The size of a diff, read from its text. -/
structure DiffStats where
  files     : Nat := 0
  additions : Nat := 0
  deletions : Nat := 0
  /-- Each file's path and its changed lines, in the diff's order. -/
  perFile   : List (String × Nat) := []
  deriving Repr, BEq, Inhabited

def DiffStats.lines (d : DiffStats) : Nat := d.additions + d.deletions

/-- Where most of the change is: the first two components of the path of the file with the most
    changed lines (`Mathlib/Algebra`), or the whole path of a top-level file. -/
def DiffStats.area (d : DiffStats) : String :=
  match d.perFile.foldl (fun (best : Option (String × Nat)) (p, n) =>
      match best with
      | some (_, m) => if n > m then some (p, n) else best
      | none => some (p, n)) none with
  | some (p, _) =>
    match p.splitOn "/" with
    | a :: b :: _ :: _ => s!"{a}/{b}"
    | a :: _ :: [] => a
    | _ => p
  | none => ""

def DiffStats.toJson (d : DiffStats) : Json :=
  .mkObj [("files", d.files), ("additions", d.additions), ("deletions", d.deletions),
          ("area", d.area)]

/-- The path a `diff --git a/X b/Y` line names on its new side. -/
private def newPath (line : String) : String :=
  match line.splitOn " b/" with
  | [] | [_] => ""
  | parts => parts.getLast!

/-- The size of unified diff `diff`, by its `diff --git` headers and its `+` and `-` lines. -/
def statsOf (diff : String) : DiffStats := Id.run do
  let mut files : Array (String × Nat) := #[]
  let mut adds := 0
  let mut dels := 0
  let mut inHeader := false
  for line in diff.splitOn "\n" do
    if line.startsWith "diff --git " then
      files := files.push (newPath line, 0)
      inHeader := true
    else if line.startsWith "@@" then
      inHeader := false
    else if !inHeader then
      let bump := line.startsWith "+" || line.startsWith "-"
      if bump then
        if line.startsWith "+" then adds := adds + 1 else dels := dels + 1
        if let some (p, n) := files.back? then
          files := files.pop.push (p, n + 1)
  return { files := files.size, additions := adds, deletions := dels, perFile := files.toList }

/-- `s` without its fenced blocks and its quoted lines: the prose of a comment. Answers the prose
    and whether a fenced block was a `suggestion`. -/
def prose (s : String) : String × Bool := Id.run do
  let mut out : Array String := #[]
  let mut inFence := false
  let mut suggestion := false
  for line in s.splitOn "\n" do
    let t := line.trimAscii.toString
    if t.startsWith "```" then
      if !inFence && (t.drop 3).trimAscii.toString.startsWith "suggestion" then suggestion := true
      inFence := !inFence
      continue
    if inFence || t.startsWith ">" then continue
    out := out.push t
  return ("\n".intercalate out.toList, suggestion)

/-- The words of `s`: its runs of letters, digits and apostrophes. -/
def words (s : String) : List String :=
  let norm := s.toList.map fun c => if c.isAlphanum || c == '\'' then c.toLower else ' '
  (String.ofList norm).splitOn " " |>.filter (!·.isEmpty)

/-- Whether `needle` is in `hay` at a word's start: not inside a word (`api` is not in `rapid`).
    A needle of five characters or fewer must end a word too (`bug` is not in `debugging`); a
    longer one may be a stem (`generali` in `generalise`, `generalize`). -/
def containsWord (hay needle : String) : Bool := Id.run do
  let parts := hay.splitOn needle
  if parts.length ≤ 1 then return false
  let isWordChar (c : Char) : Bool := c.isAlphanum || c == '_'
  let startsWord := needle.front |> isWordChar
  let endsWord := needle.back |> isWordChar
  let mut before := parts[0]!
  for after in parts.drop 1 do
    let okStart := !startsWord || before.isEmpty || !isWordChar before.back
    let okEnd := !endsWord || needle.length > 5 || after.isEmpty || !isWordChar after.front
    if okStart && okEnd then return true
    before := before ++ needle ++ after
  return false

private def containsAny (hay : String) (needles : List String) : Bool :=
  needles.any (containsWord hay ·)

/-- Whether line `t` (lower case, trimmed) is a bors or maintainer command, or a label set by
    hand. -/
def isCommandLine (t : String) : Bool :=
  ["bors ", "@bors", "maintainer merge", "maintainer delegate", "delegate", "!bench", "!radar",
   "awaiting-author", "-awaiting-author", "awaiting-zulip", "please-adopt", "help-wanted"].any
    (t.startsWith ·)

/-- What a comment or a review body points elsewhere with. -/
def externalMarkers : List String :=
  ["zulip", "zulipchat", "github.com/leanprover-community/", "/pull/", "as discussed",
   "see the discussion", "discussed on", "discussed in", "other pr", "another pr", "the other pr",
   "previous pr", "follow-up pr", "follow up pr"]

/-- Whether `s` (lower case) names another pull request or issue by number: `#1234` or longer. -/
def namesNumber (s : String) : Bool := Id.run do
  let cs := s.toList.toArray
  for i in [0:cs.size] do
    if cs[i]! == '#' then
      let mut n := 0
      let mut j := i + 1
      while j < cs.size && cs[j]!.isDigit do
        n := n + 1
        j := j + 1
      if n ≥ 4 then return true
  return false

/-- Words of a comment that is about the surface only. -/
def trivialMarkers : List String :=
  ["typo", "spelling", "whitespace", "spacing", "indentation", "indent", "line too long",
   "long line", "line length", "100 characters", "formatting", "missing space", "extra space",
   "full stop", "period at the end", "capitalis", "capitaliz", "backtick", "trailing",
   "newline", "blank line", "empty line", "style:", "nit: space"]

/-- Whole comments that say thanks or approve, and nothing else. -/
def thanksWords : List String :=
  ["thanks", "thank", "you", "lgtm", "nice", "great", "looks", "good", "to", "me", "ok", "okay",
   "cool", "done", "sure", "yes", "agreed", "perfect", "much", "better", "now", "this", "is",
   "very", "a", "lot", "indeed", "fine", "+1", "approve", "approved"]

/-- The topics, each with the words that point to it. A comment may have several. -/
def topics : List (String × List String) :=
  [("correctness", ["wrong", "incorrect", "not true", "false", "counterexample", "doesn't hold",
      "does not hold", "bug", "mistake", "isn't right", "is not right", "fails", "unsound",
      "misleading"]),
   ("generality", ["generali", "more general", "weaken", "drop the assumption", "unnecessary",
      "don't need", "do not need", "not needed", "isn't needed", "is not needed", "redundant",
      "assumption", "hypothes", "typeclass", "type class", "only need", "too specific",
      "specialis", "specializ"]),
   ("duplication", ["already exist", "already have", "already in mathlib", "exists in mathlib",
      "we have", "duplicate", "special case of", "follows from", "is just", "already proved",
      "already a lemma", "exists already", "same as", "mathlib has"]),
   ("api", ["api", "simp lemma", "@[simp]", "simp normal form", "simp-normal", "naming",
      "should be called", "rename", "name should", "convention", "namespace", "implicit",
      "explicit", "instance", "coercion", "abbrev", "structure", "class", "definition",
      "definitional", "defeq", "simps", "ext lemma", "notation", "argument order"]),
   ("missing-lemma", ["missing", "add a lemma", "also add", "should also", "could you add",
      "can you add", "would be nice to have", "the converse", "iff version", "api lemma",
      "add the", "worth adding", "for completeness"]),
   ("proof", ["golf", "proof", "tactic", "simp only", "nonterminal", "omega", "by simp",
      "term mode", "refine", "aesop", "decide", "fun_prop", "positivity", "gcongr", "calc",
      "heartbeat", "slow", "performance", "maxheartbeats", "rfl", "exact", "obtain", "rcases",
      "induction"]),
   ("documentation", ["docstring", "doc-string", "doc string", "documentation", "module doc",
      "references", "explain", "comment explaining"]),
   ("organisation", ["move this", "move it", "should go", "belongs in", "wrong file", "import",
      "split", "section", "variable", "file"])]

/-- How one comment reads to the pre-filter. -/
structure CommentClass where
  command     : Bool := false
  thanks      : Bool := false
  external    : Bool := false
  trivial     : Bool := false
  substantive : Bool := false
  suggestion  : Bool := false
  topics      : List String := []
  words       : Nat := 0
  deriving Repr, BEq, Inhabited

/-- Read one comment's body: see the module's description. -/
def classify (body : String) : CommentClass := Id.run do
  let (text, suggestion) := prose body
  let lower := text.toLower
  let ws := words lower
  let lines := (lower.splitOn "\n").map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  let command := lines.any isCommandLine
  let thanks := !ws.isEmpty && ws.length ≤ 8 && ws.all (thanksWords.contains ·) && !suggestion
  let external := containsAny lower externalMarkers || namesNumber lower
  let tops := (topics.filter fun (_, ms) => containsAny lower ms).map (·.1)
  let trivial := !command && ws.length ≤ 15 && containsAny lower trivialMarkers &&
    !tops.any (["correctness", "generality", "duplication", "missing-lemma"].contains ·)
  let says := ws.length ≥ 6 || !tops.isEmpty || (suggestion && ws.length ≥ 3)
  let substantive := !command && !thanks && !trivial && says
  return { command, thanks, external, trivial, substantive, suggestion
         , topics := if substantive then tops else [], words := ws.length }

/-- What the pre-filter is given of a sample. -/
structure Input where
  state    : String
  body     : String
  comments : List HumanComment
  scope    : String
  /-- Comments dropped for being on the old side or not anchored to the commit. -/
  dropped  : Nat
  diff     : DiffStats

/-- What the pre-filter says of a sample. -/
structure Assessment where
  version     : Nat := filterVersion
  passed      : Bool
  score       : Int
  reasons     : List String
  kept        : Nat
  substantive : Nat
  trivial     : Nat
  external    : Nat
  commands    : Nat
  thanks      : Nat
  suggestions : Nat
  /-- The distinct topics of the substantive comments, most frequent first. -/
  topics      : List String
  /-- The substantive comments' ids. -/
  substantiveIds : List Nat
  diff        : DiffStats
  deriving Repr, Inhabited

def Assessment.toJson (a : Assessment) : Json :=
  .mkObj [("version", a.version), ("passed", a.passed), ("score", a.score),
          ("reasons", .arr (a.reasons.map Json.str).toArray), ("kept", a.kept),
          ("substantive", a.substantive), ("trivial", a.trivial), ("external", a.external),
          ("commands", a.commands), ("thanks", a.thanks), ("suggestions", a.suggestions),
          ("topics", .arr (a.topics.map Json.str).toArray),
          ("substantiveIds", .arr (a.substantiveIds.map fun (n : Nat) => (n : Json)).toArray),
          ("diff", a.diff.toJson), ("lines", a.diff.lines), ("area", a.diff.area)]

/-- The topics of `cs`, distinct, most frequent first (ties in `topics` order). -/
private def rankTopics (cs : List CommentClass) : List String :=
  let counts := topics.map fun (t, _) =>
    (t, (cs.filter fun (c : CommentClass) => c.topics.contains t).length)
  let present := counts.filter (·.2 > 0)
  (present.toArray.qsort (fun a b => a.2 > b.2)).toList.map (·.1)

/-- Assess `i`: see the module's description. -/
def assess (i : Input) : Assessment := Id.run do
  let classes := i.comments.map (classify ·.body)
  let count (p : CommentClass → Bool) := (classes.filter p).length
  let kept := i.comments.length
  let substantive := count (·.substantive)
  let trivial := count (·.trivial)
  let external := count (·.external)
  let commands := count (·.command)
  let thanks := count (·.thanks)
  let suggestions := count (·.suggestion)
  let bodyClass := classify i.body
  let tops := rankTopics (classes.filter (·.substantive))
  let lines := i.diff.lines
  let mut reasons : List String := []
  if i.scope == "decision" then
    reasons := reasons ++ ["an approval or request for changes that says nothing else"]
  if substantive < minSubstantive then
    reasons := reasons ++ [s!"{substantive} substantive comment(s), fewer than {minSubstantive}"]
  if kept > maxComments then
    reasons := reasons ++ [s!"{kept} comments, more than {maxComments}"]
  if 2 * external > kept && kept > 0 then
    reasons := reasons ++ [s!"{external} of {kept} comments point elsewhere (Zulip, other pull \
requests)"]
  if 2 * i.dropped > kept then
    reasons := reasons ++ [s!"{i.dropped} comment(s) dropped (old side, or not anchored to the \
commit) against {kept} kept"]
  if lines < minLines then
    reasons := reasons ++ [s!"a diff of {lines} changed line(s), fewer than {minLines}"]
  if lines > maxLines then
    reasons := reasons ++ [s!"a diff of {lines} changed lines, more than {maxLines}"]
  if i.diff.files > maxFiles then
    reasons := reasons ++ [s!"a diff of {i.diff.files} files, more than {maxFiles}"]
  let plus := 3 * substantive + 2 * tops.length +
    (if i.state == "CHANGES_REQUESTED" then 2 else 0) +
    (if bodyClass.substantive && !bodyClass.command then min 3 (bodyClass.words / 20) else 0)
  let minus := 2 * external + trivial + commands + thanks +
    (if lines > comfortableLines then (lines - comfortableLines) / 100 else 0) +
    (if bodyClass.external then 1 else 0)
  return { passed := reasons.isEmpty, score := (plus : Int) - (minus : Int), reasons, kept
         , substantive, trivial, external, commands, thanks, suggestions, topics := tops
         , substantiveIds := (i.comments.zip classes).filterMap fun (c, k) =>
             if k.substantive then some c.id else none
         , diff := i.diff }

end DiffReviewer.EvalFilter