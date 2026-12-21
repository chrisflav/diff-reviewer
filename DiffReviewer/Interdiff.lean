import DiffReviewer.Diff
import DiffReviewer.Workers

open Lean (Json)

/-!
# What the author changed since a review

The pull request's diff at the commit reviewed, `B₀...since` (`B₀` the merge base of the base
branch and `since`), and its diff now, `B₁...head`, are two versions of the same change. What the
author did since the review is the difference between them, not the diff `since...head`: when he
merged the base branch into his branch, or rebased it, that diff holds every change the base
branch had in between.

So the interdiff is taken file by file, over the files either version of the pull request touches;
a file neither touches is the same in `since` as in `B₀` and in `head` as in `B₁`, so whatever
changed in it came from the base. For each such file there are four versions, `B₀`, `since`, `B₁`
and `head`:

* where the base did not change the file (`B₀ = B₁`), the interdiff is the diff of `since` and
  `head`, exactly;
* where it did, the author's old change (`B₀ → since`) is carried onto the new base as a
  three-way merge would carry it, and the interdiff is the diff of that and `head`. A change of
  the author that touches or adjoins one of the base's is not carried: the file is named, with
  why, and not diffed, so that no change of the base is ever shown as the author's.

`since` and `head` are read whole (`GitHub.Client.fileAt`); `B₀` and `B₁` are had from them by
undoing the two pull request diffs, which are read as the job pages read theirs
(`Workers.fetchDiff`, cached). A file whose two pull request diffs name the same blobs on both
sides is the same change, and is not read at all.
-/

namespace DiffReviewer.Interdiff

/-! ## Lines -/

/-- A file's lines. A last line not ended by a newline carries `noEol` at its end, so that it is
    never equal to the same line ended by one, and a diff says `\ No newline at end of file`. -/
abbrev Lines := Array String

/-- What marks a last line without a newline: NUL, which no text file holds. -/
def noEol : String := "\x00"

def linesOf (s : String) : Lines :=
  if s.isEmpty then #[] else
  let parts := (s.splitOn "\n").toArray
  if s.endsWith "\n" then parts.pop
  else parts.modify (parts.size - 1) (· ++ noEol)

def Lines.text (ls : Lines) : String := Id.run do
  let mut out := ""
  for l in ls do
    out := out ++ if l.endsWith noEol then (l.dropEnd 1).toString else l ++ "\n"
  return out

/-- Whether a file is binary: a line of it holds a NUL, as git judges. -/
def isBinary (ls : Lines) : Bool :=
  ls.any fun l => (if l.endsWith noEol then (l.dropEnd 1).toString else l).contains '\x00'

/-! ## Diffs of lines -/

/-- A run of lines that differ: `a[a0, a1)` is replaced by `b[b0, b1)`. -/
structure Chunk where
  a0 : Nat
  a1 : Nat
  b0 : Nat
  b1 : Nat
  deriving Repr, BEq, Inhabited

/-- The most edits Myers' search goes to before it gives up and takes the region between the
    common prefix and suffix as one change: a correct diff still, only not the shortest. -/
def maxEdits : Nat := 2000

/-- The pairs of equal lines of a shortest edit script from `a` to `b`, by Myers' algorithm, in
    order; `none` past `maxEdits` edits. -/
def myers (a b : Array String) : Option (Array (Nat × Nat)) := Id.run do
  let n : Int := a.size
  let m : Int := b.size
  let off : Int := n + m + 1
  let mut v : Array Int := Array.replicate (2 * (a.size + b.size) + 3) 0
  -- `hist[d]` is `v` after `d` edits, for `k` from `-d` to `d`.
  let mut hist : Array (Array Int) := #[]
  let mut done : Option Nat := none
  for d in [0:min (a.size + b.size) maxEdits + 1] do
    let dI : Int := d
    for i in [0:d + 1] do
      let k : Int := -dI + 2 * i
      let idx := (k + off).toNat
      let mut x : Int :=
        if k == -dI || (k != dI && v[idx - 1]! < v[idx + 1]!) then v[idx + 1]! else v[idx - 1]! + 1
      let mut y : Int := x - k
      while x < n && y < m && 0 ≤ y && a[x.toNat]! == b[y.toNat]! do
        x := x + 1
        y := y + 1
      v := v.set! idx x
      if x ≥ n && y ≥ m && done.isNone then done := some d
    hist := hist.push ((List.range (2 * d + 1)).toArray.map fun (i : Nat) =>
      v[(off - dI + (i : Int)).toNat]!)
    if done.isSome then break
  let some dEnd := done | return none
  let mut x : Int := n
  let mut y : Int := m
  let mut pairs : Array (Nat × Nat) := #[]
  for j in [0:dEnd + 1] do
    let d := dEnd - j
    if d == 0 then
      while x > 0 && y > 0 do
        pairs := pairs.push ((x - 1).toNat, (y - 1).toNat)
        x := x - 1
        y := y - 1
      break
    let dI : Int := d
    let prev := hist[d - 1]!
    let get (k : Int) : Int := prev[(k + dI - 1).toNat]!
    let k := x - y
    let prevK := if k == -dI || (k != dI && get (k - 1) < get (k + 1)) then k + 1 else k - 1
    let prevX := get prevK
    let prevY := prevX - prevK
    while x > prevX && y > prevY do
      pairs := pairs.push ((x - 1).toNat, (y - 1).toNat)
      x := x - 1
      y := y - 1
    x := prevX
    y := prevY
  return some pairs.reverse

/-- The runs of lines that differ between `a` and `b`, in order: what is not common prefix or
    suffix is diffed by `myers`, and taken as one change when that gives up. -/
def chunks (a b : Array String) : Array Chunk := Id.run do
  let mut p := 0
  while p < a.size && p < b.size && a[p]! == b[p]! do p := p + 1
  let mut s := 0
  while s < a.size - p && s < b.size - p && a[a.size - 1 - s]! == b[b.size - 1 - s]! do
    s := s + 1
  let a' := a.extract p (a.size - s)
  let b' := b.extract p (b.size - s)
  if a'.isEmpty && b'.isEmpty then return #[]
  let whole : Array Chunk := #[{ a0 := p, a1 := a.size - s, b0 := p, b1 := b.size - s }]
  if a'.isEmpty || b'.isEmpty then return whole
  let some pairs := myers a' b' | return whole
  let mut out : Array Chunk := #[]
  let mut i := 0
  let mut j := 0
  for (x, y) in pairs.push (a'.size, b'.size) do
    if x > i || y > j then out := out.push { a0 := p + i, a1 := p + x, b0 := p + j, b1 := p + y }
    i := x + 1
    j := y + 1
  return out

/-- Lines of context around a change. -/
def context : Nat := 3

private def emit (sign : String) (line : String) : String :=
  if line.endsWith noEol then
    s!"{sign}{(line.dropEnd 1).toString}\n\\ No newline at end of file\n"
  else s!"{sign}{line}\n"

/-- The hunks of the unified diff from `a` to `b`, `context` lines around each change. -/
def hunks (a b : Lines) : String := Id.run do
  let cs := chunks a b
  if cs.isEmpty then return ""
  -- Changes closer than twice the context share a hunk.
  let mut groups : Array (Array Chunk) := #[]
  for c in cs do
    match groups.back? with
    | some g =>
      if c.a0 - g.back!.a1 ≤ 2 * context then groups := groups.pop.push (g.push c)
      else groups := groups.push #[c]
    | none => groups := groups.push #[c]
  let mut out := ""
  for g in groups do
    let first := g[0]!
    let last := g.back!
    let aFrom := first.a0 - min context first.a0
    let bFrom := first.b0 - (first.a0 - aFrom)
    let aTo := min a.size (last.a1 + context)
    let bTo := last.b1 + (aTo - last.a1)
    let start (from_ count : Nat) := if count == 0 then from_ else from_ + 1
    out := out ++ s!"@@ -{start aFrom (aTo - aFrom)},{aTo - aFrom} \
+{start bFrom (bTo - bFrom)},{bTo - bFrom} @@\n"
    let mut i := aFrom
    for c in g do
      for k in [i:c.a0] do out := out ++ emit " " a[k]!
      for k in [c.a0:c.a1] do out := out ++ emit "-" a[k]!
      for k in [c.b0:c.b1] do out := out ++ emit "+" b[k]!
      i := c.a1
    for k in [i:aTo] do out := out ++ emit " " a[k]!
  return out

/-- `pre ++ path` as git writes a name in a diff's headers: as it is, or — holding a control
    character, a quote or a backslash — in double quotes with C escapes, so that no name can
    end a header line and write lines of its own. `Diff.unquote`, and the front-end's reader,
    read it back. -/
def quotePath (pre path : String) : String :=
  let p := pre ++ path
  let special (c : Char) := c.toNat < 0x20 || c.toNat == 0x7f || c == '"' || c == '\\'
  if !p.any special then p else
  let hex (n : Nat) : Char := "01234567".toList[n % 8]!
  let esc (c : Char) : String :=
    match c with
    | '"' => "\\\"" | '\\' => "\\\\" | '\n' => "\\n" | '\t' => "\\t" | '\r' => "\\r"
    | c =>
      if special c then String.ofList ['\\', hex (c.toNat / 64), hex (c.toNat / 8), hex c.toNat]
      else c.toString
  "\"" ++ String.join (p.toList.map esc) ++ "\""

/-- The git diff of file `path` from `a` to `b`, each `none` where the file is not. -/
def fileDiff (path : String) (a b : Option Lines) : String :=
  let body := hunks (a.getD #[]) (b.getD #[])
  let qa := quotePath "a/" path
  let qb := quotePath "b/" path
  match a, b with
  | none, some _ =>
    s!"diff --git {qa} {qb}\nnew file mode 100644\n--- /dev/null\n+++ {qb}\n{body}"
  | some _, none =>
    s!"diff --git {qa} {qb}\ndeleted file mode 100644\n--- {qa}\n+++ /dev/null\n{body}"
  | _, _ => s!"diff --git {qa} {qb}\n--- {qa}\n+++ {qb}\n{body}"

/-! ## Three-way -/

/-- `ours` carried onto `theirs`, both changes of `base`: `none` when a change of `ours` touches
    or adjoins one of `theirs`, unless it is the very same change, which is taken once. -/
def merge3 (base ours theirs : Lines) : Option Lines := Id.run do
  let cb := chunks base theirs
  let same (c : Chunk) : Bool := cb.any fun t => t.a0 == c.a0 && t.a1 == c.a1 &&
    ours.extract c.b0 c.b1 == theirs.extract t.b0 t.b1
  let ca := (chunks base ours).filter (!same ·)
  for c in ca do
    for t in cb do
      if c.a0 ≤ t.a1 && t.a0 ≤ c.a1 then return none
  let all := ((ca.map (·, true)) ++ (cb.map (·, false))).qsort (·.1.a0 < ·.1.a0)
  let mut out : Lines := #[]
  let mut i := 0
  for (c, mine) in all do
    out := out ++ base.extract i c.a0
    out := out ++ (if mine then ours else theirs).extract c.b0 c.b1
    i := c.a1
  return some (out ++ base.extract i base.size)

/-- The version of a file at the reviewed commit carried onto the new base: `since` when the base
    did not change the file (`b0 = b1`), the new base's when the author had not changed it
    (`since = b0`), their three-way merge otherwise; `none` when it cannot be carried — the
    author's change and the base's meet, or one deleted the file the other changed. Each `none`
    inside where the file is not. -/
def carry (b0 since b1 : Option Lines) : Option (Option Lines) :=
  if b0 == b1 then some since
  else if since == b0 then some b1
  else match b0, since, b1 with
    | some b, some s, some t => (merge3 b s t).map some
    | _, _, _ => none

/-! ## A pull request's diff, read back -/

/-- One hunk of a unified diff: its old start and its lines, each its sign and text, a line
    without a newline carrying `noEol`. -/
structure Hunk where
  oldStart : Nat
  oldCount : Nat
  newStart : Nat
  newCount : Nat
  lines : Array (Char × String) := #[]
  deriving Repr, Inhabited

/-- One file of a git diff: its paths (`none` for `/dev/null`), its blobs as the `index` line
    abbreviates them, and its hunks. -/
structure FilePatch where
  oldPath : Option String := none
  newPath : Option String := none
  oldBlob : Option String := none
  newBlob : Option String := none
  binary : Bool := false
  /-- A copy: the old path is still there, unchanged. -/
  copy : Bool := false
  /-- The new mode, when the diff says it (`new mode`, `new file mode`). -/
  newMode : Option String := none
  hunks : Array Hunk := #[]
  deriving Repr, Inhabited

private def stripPrefix (p : String) (pre : String) : String :=
  if p.startsWith pre then (p.drop pre.length).toString else p

private def pathOf (s : String) (pre : String) : Option String :=
  let p := Diff.unquote s.trimAscii.toString
  if p == "/dev/null" then none else some (stripPrefix p pre)

/-- The two names of `"a/X" "b/Y"`, quoted as git quotes a name with a control character, a
    quote, a backslash or a byte past ASCII: the first ends at a quote no backslash escapes. -/
private def quotedPair (rest : String) : Option (String × String) := Id.run do
  let cs := rest.toList
  let mut i := 1
  while i < cs.length do
    if cs[i]! == '\\' then i := i + 2
    else if cs[i]! == '"' then
      return some (Diff.unquote (String.ofList (cs.take (i + 1))),
        Diff.unquote (String.ofList (cs.drop (i + 2))))
    else i := i + 1
  return none

/-- The paths of `diff --git a/X b/Y` when they are one path: what is left of a file whose diff
    has no `---`/`+++` (a mode change, an empty file, a rename without change). -/
private def gitLinePath (rest : String) : Option String := do
  let (a, b) ← if rest.startsWith "\"" then quotedPair rest
    else
      let n := (rest.length - 1) / 2
      some ((rest.take n).toString, (rest.drop (n + 1)).toString)
  if a.startsWith "a/" && b.startsWith "b/" && stripPrefix a "a/" == stripPrefix b "b/" then
    some (stripPrefix a "a/")
  else none

private def range? (s : String) : Option (Nat × Nat) :=
  match (s.splitOn ",").map String.toNat? with
  | [some a] => some (a, 1)
  | [some a, some b] => some (a, b)
  | _ => none

/-- The files of a git diff, as GitHub's `.diff` writes them. A hunk is read by its counts, so a
    line of it that looks like a header is content. -/
def parse (diff : String) : Array FilePatch := Id.run do
  let mut files : Array FilePatch := #[]
  let mut cur : Option FilePatch := none
  let mut oldLeft := 0
  let mut newLeft := 0
  for line in diff.splitOn "\n" do
    if line.startsWith "\\" then
      -- `\ No newline at end of file`: of the line before it.
      if let some f := cur then
        if let some h := f.hunks.back? then
          if let some (c, t) := h.lines.back? then
            let h := { h with lines := h.lines.pop.push (c, t ++ noEol) }
            cur := some { f with hunks := f.hunks.pop.push h }
      continue
    if oldLeft > 0 || newLeft > 0 then
      let some f := cur | continue
      let some h := f.hunks.back? | continue
      let c := if line.startsWith "-" then '-' else if line.startsWith "+" then '+' else ' '
      if c == '-' then oldLeft := oldLeft - 1
      else if c == '+' then newLeft := newLeft - 1
      else
        oldLeft := oldLeft - 1
        newLeft := newLeft - 1
      let h := { h with lines := h.lines.push (c, (line.drop 1).toString) }
      cur := some { f with hunks := f.hunks.pop.push h }
      continue
    if line.startsWith "diff --git " then
      if let some f := cur then files := files.push f
      let p := gitLinePath (line.drop 11).toString
      cur := some { oldPath := p, newPath := p }
      continue
    let some f := cur | continue
    if line.startsWith "@@ " then
      let words := line.splitOn " "
      let side (sign : String) : Option (Nat × Nat) :=
        (words.find? (·.startsWith sign)).bind fun w => range? (w.drop 1).toString
      let some (os, oc) := side "-" | continue
      let some (ns, nc) := side "+" | continue
      oldLeft := oc
      newLeft := nc
      cur := some { f with hunks := f.hunks.push { oldStart := os, oldCount := oc
                                                  , newStart := ns, newCount := nc } }
    else if line.startsWith "--- " then
      cur := some { f with oldPath := pathOf (line.drop 4).toString "a/" }
    else if line.startsWith "+++ " then
      cur := some { f with newPath := pathOf (line.drop 4).toString "b/" }
    else if line.startsWith "new file mode " then
      cur := some { f with oldPath := none, newMode := some (line.drop 14).toString }
    else if line.startsWith "deleted file mode" then cur := some { f with newPath := none }
    else if line.startsWith "new mode " then
      cur := some { f with newMode := some (line.drop 9).toString }
    else if line.startsWith "rename from " then
      cur := some { f with oldPath := pathOf (line.drop 12).toString "" }
    else if line.startsWith "rename to " then
      cur := some { f with newPath := pathOf (line.drop 10).toString "" }
    else if line.startsWith "copy from " then
      cur := some { f with oldPath := pathOf (line.drop 10).toString "", copy := true }
    else if line.startsWith "copy to " then
      cur := some { f with newPath := pathOf (line.drop 8).toString "" }
    else if line.startsWith "index " then
      let blobs := ((line.drop 6).toString.splitOn " ").head!.splitOn ".."
      let blob (s : Option String) := s.filter (·.any (· != '0'))
      cur := some { f with oldBlob := blob blobs[0]?, newBlob := blob blobs[1]? }
    else if line.startsWith "Binary files " || line.startsWith "GIT binary patch" then
      cur := some { f with binary := true }
  if let some f := cur then files := files.push f
  return files

/-- The old side of `hunks`, given their new side `new`: `none` when `new` does not read as the
    hunks say it does. -/
def unapply (hunks : Array Hunk) (new : Lines) : Option Lines := Id.run do
  let mut out : Lines := #[]
  let mut pos := 0
  for h in hunks do
    let start := if h.newCount == 0 then h.newStart else h.newStart - 1
    if start < pos || start > new.size then return none
    out := out ++ new.extract pos start
    pos := start
    for (c, t) in h.lines do
      if c == '-' then out := out.push t
      else
        if new[pos]? != some t then return none
        if c == ' ' then out := out.push t
        pos := pos + 1
  return some (out ++ new.extract pos new.size)

/-- Whether two abbreviated blob names name the same blob: one a prefix of the other. -/
def sameBlob (a b : Option String) : Bool :=
  match a, b with
  | some x, some y => x.startsWith y || y.startsWith x
  | none, none => true
  | _, _ => false

/-! ## The view -/

/-- What became of a file both versions of the pull request were compared on, when it is not
    simply shown: `baseToo` (shown, carried onto the base, which changed it too), `conflict` (the
    base changed the lines the author's change is on, or deleted the file), `binary` or
    `unread`. -/
structure Note where
  path : String
  kind : String
  detail : String
  /-- Whether it stands in for a read that failed, and may not be kept. -/
  transient : Bool := false
  deriving Repr, BEq

def Note.toJson (n : Note) : Json :=
  .mkObj [("path", n.path), ("kind", n.kind), ("detail", n.detail)]

/-- What changed since the review. -/
structure Result where
  /-- GitHub's comparison of `since` and `head`: `identical`, `ahead`, or `diverged`. -/
  status : String
  /-- The commits since, but those that came from the base branch. -/
  commits : Array (String × String) := #[]
  /-- `merged` when the base branch was merged into the pull request since, `rebased` when it was
      rebased onto a newer base; `none` when its base is the one reviewed. -/
  baseMoved : Option String := none
  /-- The merge bases at `since` and at `head`. -/
  bases : Option (String × String) := none
  diff : String := ""
  notes : Array Note := #[]
  /-- Why the interdiff is not shown, when it is too large. -/
  tooLarge : Option String := none
  /-- Whether GitHub listed only the newest of the commits, so that some are not in `commits`. -/
  commitsCut : Bool := false
  /-- Whether the answer may be kept: none of it was had in place of what failed. -/
  cacheable : Bool := true
  deriving Repr

/-- Whether `r` may be cached: nothing in it stands in for something that failed. -/
def Result.keep (r : Result) : Bool :=
  r.cacheable && !r.notes.any (·.transient)

def Result.toJson (r : Result) (since head : String) : Json :=
  .mkObj [("since", since), ("head", head), ("status", r.status),
          ("commits", .arr (r.commits.map fun (sha, msg) =>
            .mkObj [("sha", sha), ("message", msg)])),
          ("baseMoved", (r.baseMoved.map Json.str).getD .null),
          ("mergeBases", match r.bases with
            | some (a, b) => .mkObj [("since", a), ("head", b)]
            | none => .null),
          ("diff", r.diff), ("files", .arr (r.notes.map (·.toJson))),
          ("tooLarge", (r.tooLarge.map Json.str).getD .null),
          ("commitsCut", r.commitsCut)]

/-- The most files whose versions are read for one view: two requests each at most. -/
def maxFiles : Nat := 100

/-- Why a file's versions cannot be had: a note's kind and detail. -/
structure Bad where
  kind : String
  detail : String
  transient : Bool := false

/-- One version of the pull request: its diff from its merge base, and its tip, read by path. -/
private structure Version where
  patches : Array FilePatch
  read : String → IO (Except Bad (Option Lines))

private def Version.entryTo (v : Version) (p : String) : Option FilePatch :=
  v.patches.find? (·.newPath == some p)

private def Version.entryFrom (v : Version) (p : String) : Option FilePatch :=
  v.patches.find? (·.oldPath == some p)

/-- The file at `p` at the version's tip, `none` where it is not. -/
private def Version.tip (v : Version) (p : String) : ExceptT Bad IO (Option Lines) := do
  if let some e := v.entryTo p then
    if e.binary then throw { kind := "binary", detail := "a binary file: compare it on GitHub" }
  else if let some e := v.entryFrom p then
    if !e.copy then return none
  let t ← ExceptT.mk (v.read p)
  if (t.map isBinary).getD false then
    throw { kind := "binary", detail := "a binary file: compare it on GitHub" }
  return t

/-- The file at `p` at the version's merge base, `none` where it is not: the tip's, with the
    version's diff of it undone. -/
private def Version.base (v : Version) (p : String) : ExceptT Bad IO (Option Lines) := do
  if let some e := v.entryFrom p then
    if e.binary then throw { kind := "binary", detail := "a binary file: compare it on GitHub" }
    if e.copy then return ← v.tip p
    let tip ← match e.newPath with
      | some n => pure ((← v.tip n).getD #[])
      | none => pure #[]
    match unapply e.hunks tip with
    | some b => return some b
    | none => throw { kind := "unread", detail := "its diff does not read back: compare it on \
GitHub" }
  if (v.entryTo p).isSome then return none
  v.tip p

/-- What `p` is a rename or a copy of in the version, if it is one. -/
private def Version.origin (v : Version) (p : String) : Option String := do
  let e ← v.entryTo p
  let o ← e.oldPath
  if o == p then none else some o

private def Version.adds (v : Version) (p : String) : Bool :=
  (v.entryTo p).any (·.oldPath.isNone)

private def Version.deletes (v : Version) (p : String) : Bool :=
  (v.entryFrom p).any (·.newPath.isNone)

/-- How alike two texts are: twice the lines they share over the lines of both. It is at least
    git's rename score, so it pairs more than git does: a pairing by it is only ever a warning. -/
def similarity (a b : Lines) : Float :=
  if a.isEmpty && b.isEmpty then 1 else
  let changed := (chunks a b).foldl (fun n c => n + (c.a1 - c.a0)) 0
  2 * (a.size - changed).toFloat / (a.size + b.size).toFloat

/-- Whether `p0` and `p1` change `path` the same way: both modify it in place, from the same
    blob to the same blob, as their `index` lines say. -/
private def sameChange (p0 p1 : Array FilePatch) (path : String) : Bool :=
  let at_ (ps : Array FilePatch) := ps.filter fun e => e.oldPath == some path ||
    e.newPath == some path
  match at_ p0, at_ p1 with
  | #[a], #[b] =>
    a.oldPath == some path && a.newPath == some path && b.oldPath == some path &&
      b.newPath == some path && a.oldBlob.isSome && a.newBlob.isSome && b.oldBlob.isSome &&
      b.newBlob.isSome && sameBlob a.oldBlob b.oldBlob && sameBlob a.newBlob b.newBlob &&
      a.newMode == b.newMode
  | _, _ => false

/-- Whether a mode is worth a word: any but a plain file's. -/
private def unusualMode (m : Option String) : Bool := m.any (· != "100644")

/-- The interdiff of the pull request diffs `d0` (`B₀...since`) and `d1` (`B₁...head`), each file
    of them read at `since` and at `head` through `fileAt`: the diff, and what became of the files
    it does not show. `Except` a why, when more than `maxFiles` files are to be read.

    A file is compared with what it came from: a renamed or copied file with its source at each
    merge base, so that a change the base made to the source, carried into the new name by a
    merge, is the base's. A move shown as a deletion and an addition in one version is paired
    with the rename the other version shows. One shown so in both, whose deleted file the base
    changed, is a warning on an added file like it (half its lines) that the author changed
    since, never a diff. A file moved from different sources in the two versions is a conflict.
    The source of a move is no file of its own. A file deleted in both versions is nothing to
    show. -/
def interdiff (fileAt : String → String → IO (Except String (Option String)))
    (since head d0 d1 : String) : IO (Except String (String × Array Note)) := do
  let p0 := parse d0
  let p1 := parse d1
  let pathsOf (ps : Array FilePatch) :=
    ps.toList.flatMap fun e => [e.oldPath, e.newPath].filterMap id
  let paths := ((pathsOf p0 ++ pathsOf p1).eraseDups.toArray.qsort (· < ·)).filter
    (!sameChange p0 p1 ·)
  if paths.size > maxFiles then
    return .error s!"{paths.size} files are to be compared, more than the {maxFiles} read for \
one view"
  let cache ← IO.mkRef (#[] : Array ((String × String) × Except Bad (Option String)))
  let readAt (commit path : String) : IO (Except Bad (Option Lines)) := do
    if let some (_, t) := (← cache.get).find? (·.1 == (commit, path)) then
      return t.map (·.map linesOf)
    -- A file that is not UTF-8 text cannot be had as a string: it will not be, read again, so
    -- the answer that says so may be kept. A read that failed may not.
    let t : Except Bad (Option String) ←
      try pure <| (← fileAt commit path).mapError fun why =>
          { kind := "unread", detail := s!"it could not be read: {why}", transient := true }
      catch e => pure (.error { kind := "unread", detail := s!"it is not UTF-8 text ({e})" })
    cache.modify (·.push ((commit, path), t))
    return t.map (·.map linesOf)
  let v0 : Version := { patches := p0, read := readAt since }
  let v1 : Version := { patches := p1, read := readAt head }
  -- Each path's origin in each version, a move shown as a deletion and an addition paired.
  let mut origins : Array (String × Option String × Option String) := #[]
  for p in paths do
    let mut o0 := v0.origin p
    let mut o1 := v1.origin p
    if let some x := o0 then
      if o1.isNone && v1.adds p && v1.deletes x then o1 := some x
    if let some x := o1 then
      if o0.isNone && v0.adds p && v0.deletes x then o0 := some x
    origins := origins.push (p, o0, o1)
  let sources := origins.toList.flatMap fun (_, a, b) => [a, b].filterMap id
  -- Deleted in both versions, changed by the base, and no move's source: the file added in both
  -- versions most like it may hold it. GitHub shows a deletion and an addition where git did not
  -- take them for a rename, so git's merge did not carry the base's change into it: the pair is
  -- only a warning, a file the author changed since being named, not shown.
  let mut guessed : Array (String × String) := #[]
  for x in paths do
    unless v0.deletes x && v1.deletes x && !sources.contains x do continue
    let .ok (some b0) ← (v0.base x).run | continue
    let .ok (some b1) ← (v1.base x).run | continue
    if b0 == b1 then continue
    let mut best : Option (Nat × Float) := none
    for i in [0:origins.size] do
      let (p, o0, o1) := origins[i]!
      unless o0.isNone && o1.isNone && v0.adds p && v1.adds p do continue
      let .ok (some s) ← (v0.tip p).run | continue
      let sim := similarity b0 s
      if sim ≥ 0.5 && best.all (·.2 < sim) then best := some (i, sim)
    if let some (i, _) := best then
      guessed := guessed.push (origins[i]!.1, x)
  let mut diff := ""
  let mut notes : Array Note := #[]
  for (path, o0, o1) in origins do
    let unit : ExceptT Bad IO (Option String × Array Note) := do
      let s ← v0.tip path
      let h ← v1.tip path
      -- Deleted, or moved away, in both versions: nothing the author changed.
      if s.isNone && h.isNone then return (none, #[])
      if let some (_, x) := guessed.find? (·.1 == path) then
        if s == h then return (none, #[])
        throw { kind := "conflict", detail := s!"the base branch changed {x}, which the pull \
request deletes and which may have moved here: compare it on GitHub" }
      if let (some x, some y) := (o0, o1) then
        if x != y then
          throw { kind := "conflict", detail := s!"it was moved from {x} at the review and from \
{y} now: compare it on GitHub" }
      let b0 ← v0.base (o0.getD path)
      let b1 ← v1.base (o1.getD path)
      let moved := match o0, o1 with
        | some x, _ | _, some x => s!" (moved from {x})"
        | _, _ => ""
      let some r := carry b0 s b1
        | throw { kind := "conflict", detail := if b0.isSome && b1.isSome then
            s!"the base branch changed it{moved} next to the author's change: compare it on GitHub"
            else s!"the base branch added or deleted it{moved}: compare it on GitHub" }
      let mode := match v0.entryTo path, v1.entryTo path with
        | e0, e1 =>
          let m0 := e0.bind (·.newMode)
          let m1 := e1.bind (·.newMode)
          if m0 != m1 && (unusualMode m0 || unusualMode m1) then
            #[{ path, kind := "mode", detail := s!"its mode is {m1.getD "the base's"}, \
{m0.getD "the base's"} at the review" : Note }]
          else #[]
      if r == h then return (none, mode)
      let carried : Array Note := if b0 != b1 then
          #[{ path, kind := "baseToo", detail := s!"the base branch changed it{moved} too: \
the author's change at the review is shown as it applies to the new base" }]
        else #[]
      return (some (fileDiff path r h), carried ++ mode)
    -- The source of a move is the moved file's.
    if sources.contains path then
      if let .ok none ← (v0.tip path).run then
        if let .ok none ← (v1.tip path).run then continue
    match ← unit.run with
    | .error b =>
      notes := notes.push { path, kind := b.kind, detail := b.detail, transient := b.transient }
    | .ok (d, n) =>
      if let some d := d then diff := diff ++ d
      notes := notes ++ n
  return .ok (diff, notes)

/-- The commit `base` and `commit` have in common, from GitHub. -/
private def mergeBase (gh : GitHub.Client) (owner name base commit : String) :
    IO (Except String String) := do
  return (← gh.mergeBase owner name base commit).mapError (·.message)

/-- What changed in `owner/name`'s pull request, whose base branch is at `base`, from `since` to
    `head`: `Except` why GitHub could not be read. A pull request diff, or the interdiff, past
    `maxDiffBytes` is no error: the result says so, with the commits. -/
def changes (s : Workers.Services) (owner name base since head : String) :
    IO (Except String Result) := do
  if since == head then return .ok { status := "identical" }
  let some gh := s.github | return .error Workers.DiffError.unavailable.message
  let cmp ← match ← gh.compare owner name since head with
    | .ok c => pure c
    | .error e => return .error s!"GitHub could not compare {since} with {head}: {e.message}"
  let b0 ← match ← mergeBase gh owner name base since with
    | .ok b => pure b
    | .error why => return .error s!"the merge base of {since} could not be read: {why}"
  let b1 ← match ← mergeBase gh owner name base head with
    | .ok b => pure b
    | .error why => return .error s!"the merge base of {head} could not be read: {why}"
  let moved := b0 != b1
  -- With the base merged in, the commits since are mostly the base's: keep the pull request's,
  -- which GitHub lists the newest 100 of. Past them, the author's older ones are not known.
  let (commits, cut, complete) ← if !moved then
      pure (cmp.commits, decide (cmp.totalCommits > cmp.commits.size), true)
    else match ← gh.compare owner name base head with
      | .ok own =>
        pure (cmp.commits.filter fun c => own.commits.any (·.1 == c.1),
          own.totalCommits > own.commits.size || cmp.totalCommits > cmp.commits.size, true)
      | .error _ => pure (cmp.commits, decide (cmp.totalCommits > cmp.commits.size), false)
  let result : Result := { status := cmp.status, commits, commitsCut := cut, cacheable := complete
                         , bases := some (b0, b1)
                         , baseMoved := if !moved then none
                           else if cmp.status == "ahead" then some "merged" else some "rebased" }
  let read (b h : String) : IO (Except String (Option String)) := do
    match ← Workers.fetchDiff s owner name b h with
    | .ok d => return .ok (some d)
    | .error (.tooLarge _) => return .ok none
    | .error e => return .error e.message
  let tooLarge := s!"the pull request's diff is larger than {s.limits.maxDiffBytes} bytes, the \
most the platform reads (--max-diff-bytes)"
  let d0 ← match ← read base since with
    | .ok (some d) => pure d
    | .ok none => return .ok { result with tooLarge := some tooLarge }
    | .error why => return .error s!"the diff at {since} could not be read: {why}"
  let d1 ← match ← read base head with
    | .ok (some d) => pure d
    | .ok none => return .ok { result with tooLarge := some tooLarge }
    | .error why => return .error s!"the diff at {head} could not be read: {why}"
  let fileAt (commit path : String) : IO (Except String (Option String)) := do
    match ← gh.fileAt owner name path commit with
    -- Thrown, as `interdiff` reads it: it will be no text when read again, either.
    | .error (.notText why) => throw (IO.userError why)
    | r => return r.mapError (·.message)
  match ← interdiff fileAt since head d0 d1 with
  | .error why => return .ok { result with tooLarge := some why }
  | .ok (diff, notes) =>
    if diff.utf8ByteSize > s.limits.maxDiffBytes then
      return .ok { result with notes, tooLarge := some s!"the changes are larger than \
{s.limits.maxDiffBytes} bytes, the most the platform reads (--max-diff-bytes)" }
    return .ok { result with diff, notes }

end DiffReviewer.Interdiff
