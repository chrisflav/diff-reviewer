import Lean.Data.Json
import DiffReviewer.Oidc

open Lean (Json)

/-!
# What `agent fetch-build`, `agent try-suggestion` and `agent try-lean` came to

Each of the three reports a small outcome to the platform once it is done (`POST …/outcomes`),
bound to the job as the other agent routes are: `fetch-build` its exit code, how long it took, a
short error class and the last lines of its output, `try-suggestion` and `try-lean` their exit code
and how long they took. The platform keeps them per job, and the job's page says from them whether
the build was fetched and how many suggestions compiled: why a suggestion is "Untested.".

`try-suggestion` also names what it checked, by `suggestionHash` — of the file, the lines and the
suggestion's text — and `fetch-build` says that it comes of a CLI that does (`hashesSuggestions`):
`agent submit` then takes only a suggestion whose last check compiled (`Checks.refusals`). An
older CLI says neither, and its run's suggestions are taken unchecked.

The agent is shown nothing of it: the report is sent quietly, and nothing it answers is printed —
but for a warning when a report of the build or of a suggestion's check could not be kept after a
few tries, since `agent submit` may then refuse what that check passed.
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
  | tryLean
  deriving Repr, BEq, DecidableEq

def Kind.toString : Kind → String
  | .fetchBuild => "fetch-build"
  | .trySuggestion => "try-suggestion"
  | .tryLean => "try-lean"

instance : ToString Kind := ⟨Kind.toString⟩

def Kind.ofString? : String → Option Kind
  | "fetch-build" => some .fetchBuild
  | "try-suggestion" => some .trySuggestion
  | "try-lean" => some .tryLean
  | _ => none

/-- The error classes `agent fetch-build` reports: `ok`; `setup` (no Lake project, no `HOME`, a
    `--repo` that is no `owner/name`, a `.lake` that links out); `no-sandbox` (no `bwrap`, or the
    sandbox did not start); `toolchain` (the pinned toolchain is refused, or elan could not install
    it); `dns` and `network` (the cache tool failed, and the probe before it found a host that does
    not resolve, or cannot be reached); `timeout`; `cache-get-failed` (it failed otherwise);
    `no-oleans` (it succeeded, but left no object file of the project's own); and `no-build` (it
    succeeded, but the build serves nothing of the pull request: it lacks what the changed files
    import, or is too thin to be the project's — the pull request's CI made no build of its
    head). The platform keeps
    any class of this shape, so that a newer command's is kept by an older platform too. -/
def errorClasses : List String :=
  ["ok", "setup", "no-sandbox", "toolchain", "dns", "network", "timeout", "cache-get-failed",
   "no-oleans", "no-build"]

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

/-- `bytes` in lower-case hexadecimal. -/
def hex (bytes : ByteArray) : String :=
  let digit (n : Nat) : Char := "0123456789abcdef".toList[n]!
  String.ofList (bytes.toList.flatMap fun b => [digit (b.toNat / 16), digit (b.toNat % 16)])

/-- What names a suggestion `try-suggestion` checked, and a review's comment carries: the SHA-256,
    in hexadecimal, of the JSON array `[file, start, stop, text]` — `file` the path from the
    repository's root, as a comment names it, lines `start`..`stop` the range it replaces, and
    `text` the suggestion, as it is applied. -/
def suggestionHash (file : String) (start stop : Nat) (text : String) : String :=
  hex (Oidc.sha256 (Json.arr #[file, start, stop, text]).compress.toUTF8)

/-- A helper's text as it is hashed and compared (`try-suggestion --with`): `\n` line ends, no
    whitespace at the end of a line, and no blank line first or last. -/
def normaliseHelper (text : String) : String :=
  let lines := (text.replace "\r\n" "\n").splitOn "\n" |>.map (·.trimAsciiEnd.toString)
  let lines := lines.dropWhile (·.isEmpty)
  "\n".intercalate (lines.reverse.dropWhile (·.isEmpty)).reverse

/-- What `try-suggestion --with` reports of its helper: the SHA-256, in lower-case hexadecimal, of
    its text `normaliseHelper`d. -/
def helperHash (text : String) : String := hex (Oidc.sha256 (normaliseHelper text).toUTF8)

/-- The contents of the fenced code blocks of a comment's body (`` ``` `` or `` ```lean ``, at
    the start of a line, to the next fence), in order: where a comment writes out a lemma. -/
def codeBlocks (body : String) : List String := Id.run do
  let mut out : List String := []
  let mut current : Option (List String) := none
  for line in (body.replace "\r\n" "\n").splitOn "\n" do
    let fence := line.trimAsciiStart.toString.startsWith "```"
    match current with
    | none => if fence then current := some []
    | some acc =>
      if fence then
        out := out ++ ["\n".intercalate acc]
        current := none
      else current := some (acc ++ [line])
  return out

/-- Whether `h` has the shape of a `suggestionHash`: 64 lower-case hexadecimal digits. -/
def hashOk (h : String) : Bool :=
  h.length == 64 && h.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- One report. -/
structure Report where
  kind : Kind
  exitCode : Nat
  durationMs : Nat
  /-- `fetch-build`'s: one of `errorClasses`. -/
  errorClass : Option String := none
  /-- `fetch-build`'s: the last lines of its output, and, when it failed, what its probe found. -/
  lines : List String := []
  /-- `try-suggestion`'s: `suggestionHash` of what it checked; none from an older CLI. -/
  suggestionHash : Option String := none
  /-- `fetch-build`'s: whether its CLI sends `suggestionHash` with every check, by which each
      suggestion of the run's review is shown what its check came to; false from an older CLI. -/
  hashesSuggestions : Bool := false
  /-- `try-suggestion`'s: `helperHash` of the helper it inserted above the suggestion (`--with`):
      the lemma the comment writes out, which the suggestion uses; none without one. -/
  helperHash : Option String := none
  deriving Repr, BEq

def Report.toJson (r : Report) : Json :=
  .mkObj ([("kind", Json.str r.kind.toString), ("exitCode", (r.exitCode : Json)),
      ("durationMs", (r.durationMs : Json))] ++
    (match r.errorClass with
     | some c => [("errorClass", Json.str c)]
     | none => []) ++
    (if r.lines.isEmpty then [] else [("lines", Json.arr (r.lines.map Json.str).toArray)]) ++
    (match r.suggestionHash with
     | some h => [("suggestionHash", Json.str h)]
     | none => []) ++
    (if r.hashesSuggestions then [("hashesSuggestions", Json.bool true)] else []) ++
    (match r.helperHash with
     | some h => [("helperHash", Json.str h)]
     | none => []))

/-- A report as the platform takes it: a known `kind`, an `exitCode` up to 255, a `durationMs` up
    to a day, and for `fetch-build` an `errorClass` of `classOk`'s shape and at most `maxLines`
    `lines`, each kept as `cleanLine` keeps it, and perhaps `hashesSuggestions`. `try-suggestion`
    carries none of them, but perhaps a `suggestionHash` and a `helperHash` (`hashOk`); `try-lean`
    carries nothing more. -/
def Report.ofJson (j : Json) : Except String Report := do
  let some kind := (j.getObjValAs? String "kind").toOption.bind Kind.ofString?
    | throw "'kind' must be \"fetch-build\", \"try-suggestion\" or \"try-lean\""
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
  let suggestionHash ← match j.getObjVal? "suggestionHash" with
    | .error _ | .ok .null => pure none
    | .ok (.str h) =>
      unless hashOk h do throw "'suggestionHash' must be 64 lower-case hexadecimal digits"
      pure (some h)
    | .ok _ => throw "'suggestionHash' must be a string"
  let hashesSuggestions ← match j.getObjVal? "hashesSuggestions" with
    | .error _ | .ok .null => pure false
    | .ok (.bool b) => pure b
    | .ok _ => throw "'hashesSuggestions' must be true or false"
  if kind != .fetchBuild && (errorClass.isSome || !lines.isEmpty || hashesSuggestions) then
    throw s!"a {kind} report carries no 'errorClass', 'lines' or 'hashesSuggestions'"
  let helperHash ← match j.getObjVal? "helperHash" with
    | .error _ | .ok .null => pure none
    | .ok (.str h) =>
      unless hashOk h do throw "'helperHash' must be 64 lower-case hexadecimal digits"
      pure (some h)
    | .ok _ => throw "'helperHash' must be a string"
  if kind != .trySuggestion && (suggestionHash.isSome || helperHash.isSome) then
    throw s!"a {kind} report carries no 'suggestionHash' or 'helperHash'"
  if kind == .fetchBuild && errorClass.isNone then
    throw "a fetch-build report names its 'errorClass'"
  return { kind, exitCode, durationMs, errorClass, lines := boundLines lines, suggestionHash
           hashesSuggestions, helperHash }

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