import DiffReviewer.Types

/-!
# Which lines a review may comment on

GitHub takes an inline comment only on a line the pull request's diff shows: on the right-hand
side, a line of a hunk of the file's new version (an added line or a context line); on the left-hand
side, one of its old version (a removed line or a context line). A comment
anywhere else makes GitHub refuse the whole review (`422`). So a review is checked against the diff
before it is accepted from the agent and again before it is posted, and the error says which
comment and which hunks there are, which is what the agent needs to fix it.

For the right-hand side only what this needs is parsed: each file's new path (`+++ b/…`, unquoted
when git quoted it) and its hunks (`@@ -a,b +c,d @@`), giving the right-hand lines `c .. c+d-1`. A
hunk's lines are counted off its header, so that inside a hunk a removed line reading `-- x` or an
added one reading `++ x` is content, never a file header.

A note for the agent is anchored to lines of either side, and keeps their text: `sideHunks` reads
each hunk's lines on one side, and `linesAt` the text of lines that one hunk shows.
-/

namespace DiffReviewer.Diff

/-- A path as git writes it in a header: as it is, or — holding a space, a quote, a control
    character or a byte past ASCII — in double quotes with C escapes, a non-ASCII byte as `\ooo`. -/
def unquote (s : String) : String := Id.run do
  unless s.length ≥ 2 && s.startsWith "\"" && s.endsWith "\"" do return s
  let cs := ((s.drop 1).dropEnd 1).toString.toList
  let mut out : ByteArray := .empty
  let mut i := 0
  while h : i < cs.length do
    let c := cs[i]
    if c == '\\' && i + 1 < cs.length then
      let n := cs[i + 1]!
      let octal (d : Char) : Bool := '0' ≤ d && d ≤ '7'
      if octal n && (cs[i + 2]?.any octal) && (cs[i + 3]?.any octal) then
        let v := (n.toNat - 48) * 64 + (cs[i + 2]!.toNat - 48) * 8 + (cs[i + 3]!.toNat - 48)
        out := out.push v.toUInt8
        i := i + 4
      else
        let e := match n with
          | 'n' => '\n' | 't' => '\t' | 'r' => '\r' | 'a' => '\x07' | 'b' => '\x08'
          | 'f' => '\x0c' | 'v' => '\x0b' | c => c
        out := out ++ (String.singleton e).toUTF8
        i := i + 2
    else
      out := out ++ (String.singleton c).toUTF8
      i := i + 1
  return (String.fromUTF8? out).getD s

/-- `a[,b]` of a hunk header: the start and the count, which is 1 when it is left out. -/
private def range? (s : String) : Option (Nat × Nat) :=
  match (s.splitOn ",").map String.toNat? with
  | [some a] => some (a, 1)
  | [some a, some b] => some (a, b)
  | _ => none

/-- Each file of a unified diff, with the right-hand line ranges of its hunks. A deleted file
    (`+++ /dev/null`) has none. -/
def rightHunks (diff : String) : List (String × List (Nat × Nat)) := Id.run do
  let mut files : Array (String × Array (Nat × Nat)) := #[]
  -- The lines of the current hunk still to come, on the old side and the new.
  let mut oldLeft := 0
  let mut newLeft := 0
  for line in diff.splitOn "\n" do
    if oldLeft > 0 || newLeft > 0 then
      if line.startsWith "\\" then continue
      if line.startsWith "-" then oldLeft := oldLeft - 1
      else if line.startsWith "+" then newLeft := newLeft - 1
      else
        oldLeft := oldLeft - 1
        newLeft := newLeft - 1
      continue
    if line.startsWith "+++ " then
      let path := unquote (line.drop 4).toString.trimAscii.toString
      let path := if path.startsWith "b/" then (path.drop 2).toString else path
      files := files.push (path, #[])
    else if line.startsWith "@@ " && !files.isEmpty then
      -- `@@ -a[,b] +c[,d] @@ …`
      let words := line.splitOn " "
      let side (sign : String) : Option (Nat × Nat) :=
        (words.find? (·.startsWith sign)).bind fun w => range? (w.drop 1).toString
      let some (_, oldCount) := side "-" | continue
      let some (start, count) := side "+" | continue
      oldLeft := oldCount
      newLeft := count
      if count == 0 then continue
      let (p, hs) := files.back!
      files := files.pop.push (p, hs.push (start, start + count - 1))
  return files.toList.map fun (p, hs) => (p, hs.toList)

private def showHunks : List (Nat × Nat) → String
  | [] => "none"
  | hs => ", ".intercalate (hs.map fun (a, b) => s!"{a}-{b}")

/-- One hunk of a file on one side of a diff: the number of its first line on that side, and the
    text of each of its lines there. -/
structure SideHunk where
  start : Nat
  lines : Array String
  /-- Of each of `lines`, whether the diff changes it: removed on the old side, added on the new. -/
  changed : Array Bool := #[]
  deriving Repr, Inhabited

/-- A path of a `---` or `+++` header, without git's `a/` or `b/`. -/
private def headerPath (rest : String) : String :=
  let path := unquote rest.trimAscii.toString
  if path.startsWith "a/" || path.startsWith "b/" then (path.drop 2).toString else path

/-- Each file of a unified diff, named by its new path — or its old one, when the diff deletes
    it — with its hunks on the old side (`left`) or on the new, each with its lines' text. A side a
    hunk shows no line of (`-a,0`, `+c,0`) has no hunk there. -/
def sideHunks (diff : String) (left : Bool) : List (String × List SideHunk) := Id.run do
  let mut files : Array (String × Array SideHunk) := #[]
  let mut oldPath : Option String := none
  let mut oldLeft := 0
  let mut newLeft := 0
  for line in diff.splitOn "\n" do
    if oldLeft > 0 || newLeft > 0 then
      if line.startsWith "\\" then continue
      let isOld := !line.startsWith "+"
      let isNew := !line.startsWith "-"
      if isOld then oldLeft := oldLeft - 1
      if isNew then newLeft := newLeft - 1
      if (left && isOld) || (!left && isNew) then
        if let some (p, hs) := files.back? then
          if let some h := hs.back? then
            let text := (line.drop 1).toString
            let h := { h with lines := h.lines.push text
                              changed := h.changed.push (isOld != isNew) }
            files := files.pop.push (p, hs.pop.push h)
      continue
    if line.startsWith "--- " then
      oldPath := some (headerPath (line.drop 4).toString)
    else if line.startsWith "+++ " then
      let path := headerPath (line.drop 4).toString
      files := files.push ((if path == "/dev/null" then oldPath.getD path else path), #[])
    else if line.startsWith "@@ " && !files.isEmpty then
      let words := line.splitOn " "
      let side (sign : String) : Option (Nat × Nat) :=
        (words.find? (·.startsWith sign)).bind fun w => range? (w.drop 1).toString
      let some (oldStart, oldCount) := side "-" | continue
      let some (newStart, newCount) := side "+" | continue
      oldLeft := oldCount
      newLeft := newCount
      let (start, count) := if left then (oldStart, oldCount) else (newStart, newCount)
      if count == 0 then continue
      let (p, hs) := files.back!
      files := files.pop.push (p, hs.push { start, lines := #[] })
  return files.toList.map fun (p, hs) => (p, hs.toList)

/-- The text of lines `start`..`stop` of `file` on the old side of `diff` (`left`) or the new,
    when one hunk shows them all; why not, otherwise. -/
def linesAt (diff file : String) (left : Bool) (start stop : Nat) :
    Except String (List String) := do
  let side := if left then "old" else "new"
  -- More than one entry when the file's type changed: one deletes it, the other adds it.
  let entries := (sideHunks diff left).filter (·.1 == file)
  if entries.isEmpty then throw s!"the diff does not change {file}"
  let hunks := entries.flatMap (·.2)
  let within (h : SideHunk) : Bool := h.start ≤ start && stop < h.start + h.lines.size
  match hunks.find? within with
  | some h => return (h.lines.extract (start - h.start) (stop + 1 - h.start)).toList
  | none =>
    throw s!"lines {start}-{stop} of {file} are not all in one hunk of the diff's {side} side; its \
hunks there are lines {showHunks (hunks.map fun h => (h.start, h.start + h.lines.size - 1))}"

/-- How an error names comment `c`, the `i`th from 0. -/
private def nameOf (c : InlineComment) (i : Nat) : String :=
  s!"comment {i + 1} ({c.file}:{c.range.startLine}-{c.range.endLine}\
{if c.side == .left then " of the old side" else ""})"

/-- Why `r` has a comment GitHub would refuse against `diff`, if it has one: on a file the diff
    does not touch, or on lines no single hunk of it shows on the comment's side. -/
def check (r : Review) (diff : String) : Except String Unit := do
  let right := rightHunks diff
  let left := if r.comments.any (·.side == .left) then
      (sideHunks diff true).map fun (p, hs) =>
        (p, hs.map fun h => (h.start, h.start + h.lines.size - 1))
    else []
  for (c, i) in r.comments.zipIdx do
    let (files, side) := if c.side == .left then (left, "old") else (right, "new")
    let some (_, hunks) := files.find? (·.1 == c.file)
      | throw s!"{nameOf c i}: the diff does not change {c.file}\
{if c.side == .right && (sideHunks diff true).any (·.1 == c.file) then
  ", but deletes it: a comment on it has 'side' LEFT and the lines it had" else ""}"
    unless hunks.any (fun (a, b) => a ≤ c.range.startLine && c.range.endLine ≤ b) do
      throw s!"{nameOf c i}: the lines are not all in one hunk of the diff's {side} side; its \
hunks there are lines {showHunks hunks}"

/-- Whether `part` is a run of consecutive elements of `whole`. -/
private def isRunOf {α : Type} [BEq α] (part whole : List α) : Bool :=
  part.isPrefixOf whole || match whole with
    | [] => false
    | _ :: rest => isRunOf part rest

/-- Why `r` has a comment off the changes `since`, a part of the pull request's diff `full`, if it
    has one. The new side of both is the head's, so a comment there is `check`ed against `since`.
    The old side is not: `full`'s is the base's, whose line numbers a comment names, and `since`'s
    the head reviewed before. So a comment there is on the changes when a hunk of theirs shows the
    same lines, by their text, and removes those that `full` removes, one of them at least: a line
    that reads the same and is still there is another. -/
def checkSince (r : Review) (full since : String) : Except String Unit := do
  check { r with comments := r.comments.filter (·.side == .right) } since
  if r.comments.all (·.side == .right) then return
  let whole := sideHunks full true
  let sides := sideHunks since true
  for (c, i) in r.comments.zipIdx do
    if c.side == .right then continue
    let (a, b) := (c.range.startLine, c.range.endLine)
    let _ ← (linesAt full c.file true a b).mapError (s!"{nameOf c i}: " ++ ·)
    let marked (h : SideHunk) := h.lines.zip h.changed
    let lines := whole.findSome? fun (p, hs) => if p != c.file then none else
      (hs.find? fun h => h.start ≤ a && b < h.start + h.lines.size).map fun h =>
        ((marked h).extract (a - h.start) (b + 1 - h.start)).toList
    let found := lines.any fun ls => ls.any (·.2) && sides.any fun (p, hs) =>
      p == c.file && hs.any fun h => isRunOf ls (marked h).toList
    unless found do
      throw s!"{nameOf c i}: the changes do not remove these lines"

/-- Why a comment of `r` on the old side is not on the same lines in `now` as in `was`, two diffs of
    one head from different bases, if one is not: GitHub numbers the old side by the base the pull
    request has when a review is posted. -/
def checkBase (r : Review) (was now : String) : Except String Unit := do
  for (c, i) in r.comments.zipIdx do
    if c.side == .right then continue
    let at_ (diff : String) := (linesAt diff c.file true c.range.startLine c.range.endLine).toOption
    let there := at_ now
    unless there.isSome && there == at_ was do
      throw s!"{nameOf c i} is not on the lines it was written on"

end DiffReviewer.Diff