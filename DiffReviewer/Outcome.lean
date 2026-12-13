import Lean.Data.Json

open Lean (Json)

/-!
# What `agent fetch-build` and `agent try-suggestion` came to, for the operator

Each of the two reports a small outcome to the platform once it is done (`POST …/outcomes`), bound
to the job as the other agent routes are: `fetch-build` its exit code, how long it took, a short
error class and the last lines of its output, `try-suggestion` its exit code and how long it took.
The platform keeps them per job, and the job's page says from them whether the build was fetched
and how many suggestions compiled: why a suggestion is "Untested.".

The agent is shown nothing of it: the report is sent quietly, and nothing it answers is printed.
An older platform answers `404`, which is ignored like any other failure.

The lines are the pull request's to write — `lake exe cache get` elaborates its `lakefile.lean` —
so both sides bound them (`maxLines` of at most `maxLineChars` characters) and drop what is not
text (`cleanLine`): escape sequences and control characters. The page shows them as text.
-/

namespace DiffReviewer.Outcome

/-- Which command reported. -/
inductive Kind where
  | fetchBuild
  | trySuggestion
  deriving Repr, BEq, DecidableEq

def Kind.toString : Kind → String
  | .fetchBuild => "fetch-build"
  | .trySuggestion => "try-suggestion"

instance : ToString Kind := ⟨Kind.toString⟩

def Kind.ofString? : String → Option Kind
  | "fetch-build" => some .fetchBuild
  | "try-suggestion" => some .trySuggestion
  | _ => none

/-- The error classes `agent fetch-build` reports: `ok`; `setup` (no Lake project, no `HOME`, a
    `--repo` that is no `owner/name`, a `.lake` that links out); `no-sandbox` (no `bwrap`, or the
    sandbox did not start); `toolchain` (the pinned toolchain is refused, or elan could not install
    it); `dns` and `network` (the cache tool failed, and the probe before it found a host that does
    not resolve, or cannot be reached); `timeout`; `cache-get-failed` (it failed otherwise); and
    `no-oleans` (it succeeded, but left no object file of the project's own). The platform keeps
    any class of this shape, so that a newer command's is kept by an older platform too. -/
def errorClasses : List String :=
  ["ok", "setup", "no-sandbox", "toolchain", "dns", "network", "timeout", "cache-get-failed",
   "no-oleans"]

/-- Whether `c` has the shape of an error class: 1 to 32 of `a-z` and `-`. -/
def classOk (c : String) : Bool :=
  !c.isEmpty && c.length ≤ 32 && c.all fun ch => ('a' ≤ ch && ch ≤ 'z') || ch == '-'

/-- The most lines of output a report carries. -/
def maxLines : Nat := 15

/-- The most characters a line of a report holds. -/
def maxLineChars : Nat := 240

/-- The longest duration a report may name: a day, in milliseconds. -/
def maxDurationMs : Nat := 86400000

/-- `s` without terminal escape sequences — a CSI one (`ESC [ … final`), an OSC one
    (`ESC ] … BEL` or `ESC \`), or any other `ESC` and the character after it. -/
def stripEscapes (s : String) : String := Id.run do
  let cs := s.toList.toArray
  let mut out : Array Char := #[]
  let mut i := 0
  while i < cs.size do
    let c := cs[i]!
    if c != '\x1b' then
      out := out.push c
      i := i + 1
      continue
    let next := cs[i + 1]?.getD ' '
    if next == '[' then
      i := i + 2
      while i < cs.size && !('@' ≤ cs[i]! && cs[i]! ≤ '~') do i := i + 1
      i := i + 1
    else if next == ']' then
      i := i + 2
      while i < cs.size && cs[i]! != '\x07' && cs[i]! != '\x1b' do i := i + 1
      i := i + (if cs[i]?.getD ' ' == '\x1b' then 2 else 1)
    else i := i + 2
  return String.ofList out.toList

/-- One line as a report carries it: what a terminal would show last of it (the text after its
    last carriage return, as a progress bar redraws it), without escape sequences or control
    characters, its ends trimmed, and cut to `maxLineChars`. -/
def cleanLine (line : String) : String :=
  let shown := (line.splitOn "\r").reverse.find? (!·.trimAscii.isEmpty) |>.getD ""
  let text := String.ofList ((stripEscapes shown).toList.filter fun c =>
    c == '\t' || !(c.toNat < 32 || (127 ≤ c.toNat && c.toNat < 160) ||
      -- Bidirectional overrides and isolates: text that reads otherwise than it is.
      (0x202A ≤ c.toNat && c.toNat ≤ 0x202E) || (0x2066 ≤ c.toNat && c.toNat ≤ 0x2069)))
  let text := text.trimAscii.toString
  if text.length ≤ maxLineChars then text
  else String.ofList (text.toList.take (maxLineChars - 1)) ++ "…"

/-- The last `maxLines` lines of `lines` that say something, each `cleanLine`d. -/
def boundLines (lines : List String) : List String :=
  let kept := (lines.map cleanLine).filter (!·.isEmpty)
  kept.drop (kept.length - maxLines)

/-- The last lines of `text` that say something, as `boundLines` keeps them. -/
def lastLinesOf (text : String) : List String :=
  boundLines (text.splitOn "\n")

/-- One report. -/
structure Report where
  kind : Kind
  exitCode : Nat
  durationMs : Nat
  /-- `fetch-build`'s: one of `errorClasses`. -/
  errorClass : Option String := none
  /-- `fetch-build`'s: the last lines of its output, and what its probe found. -/
  lines : List String := []
  deriving Repr, BEq

def Report.toJson (r : Report) : Json :=
  .mkObj ([("kind", Json.str r.kind.toString), ("exitCode", (r.exitCode : Json)),
      ("durationMs", (r.durationMs : Json))] ++
    (match r.errorClass with
     | some c => [("errorClass", Json.str c)]
     | none => []) ++
    (if r.lines.isEmpty then [] else [("lines", Json.arr (r.lines.map Json.str).toArray)]))

/-- A report as the platform takes it: a known `kind`, an `exitCode` up to 255, a `durationMs` up
    to a day, and for `fetch-build` an `errorClass` of `classOk`'s shape and at most `maxLines`
    `lines`, each kept as `cleanLine` keeps it. `try-suggestion` carries neither. -/
def Report.ofJson (j : Json) : Except String Report := do
  let some kind := (j.getObjValAs? String "kind").toOption.bind Kind.ofString?
    | throw "'kind' must be \"fetch-build\" or \"try-suggestion\""
  let some exitCode := (j.getObjValAs? Nat "exitCode").toOption.filter (· ≤ 255)
    | throw "'exitCode' must be an integer from 0 to 255"
  let some durationMs := (j.getObjValAs? Nat "durationMs").toOption.filter (· ≤ maxDurationMs)
    | throw s!"'durationMs' must be an integer from 0 to {maxDurationMs}"
  let errorClass ← match j.getObjVal? "errorClass" with
    | .error _ | .ok .null => pure none
    | .ok (.str c) =>
      unless classOk c do throw "'errorClass' must be 1 to 32 of a-z and -"
      pure (some c)
    | .ok _ => throw "'errorClass' must be a string"
  let lines ← match j.getObjVal? "lines" with
    | .error _ | .ok .null => pure []
    | .ok (.arr ls) =>
      if ls.size > maxLines then throw s!"'lines' holds at most {maxLines} lines"
      ls.toList.mapM fun l => match l with
        | .str s => pure s
        | _ => throw "'lines' must be strings"
    | .ok _ => throw "'lines' must be an array of strings"
  if kind == .trySuggestion && (errorClass.isSome || !lines.isEmpty) then
    throw "a try-suggestion report carries no 'errorClass' or 'lines'"
  if kind == .fetchBuild && errorClass.isNone then
    throw "a fetch-build report names its 'errorClass'"
  return { kind, exitCode, durationMs, errorClass, lines := boundLines lines }

/-- What a `try-suggestion` exit code says of the suggestion: `compiled` (0), `failed` (1) or
    `could not check` (2, or anything else). -/
inductive Check where
  | compiled
  | failed
  | couldNotCheck
  deriving Repr, BEq

def Check.ofExit : Nat → Check
  | 0 => .compiled
  | 1 => .failed
  | _ => .couldNotCheck

end DiffReviewer.Outcome