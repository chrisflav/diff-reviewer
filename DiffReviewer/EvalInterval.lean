import Lean.Data.Json
import DiffReviewer.Score

open Lean (Json)

/-!
# How sure a recall is

A run of thirty samples asks thirty pull requests what the agent is worth, and another thirty would
have said something else. The interval says how much else: the **bootstrap** draws as many pull
requests from the run's as it has, with replacement, works recall out again, and does so
`resamples` times; the middle 95% of what comes out is the interval. Pull requests are drawn, not
comments: the comments of one stand or fall together, and drawn one by one they would make the
interval too narrow. For the difference of two runs the same pull requests are drawn for both, so
that what makes a pull request hard for both cancels.

It is honest only with enough of them. Over 2 pull requests a nominal 95% covers 51%, over 5 it
covers 84%, over 10 90%, over 30 94%: with few, what the draws cannot show is what the pull requests
not seen would have said. So there is none below `minPulls`, and below `soundPulls` it is marked
`approximate`. A pull request with no comment that counts says nothing, and is not one of them.

The draws come of a generator of fixed seed, over the pull requests in the order of their numbers:
the same verdicts give the same interval every time it is read.
-/

namespace DiffReviewer.EvalInterval

/-- The fewest pull requests an interval is given for. -/
def minPulls : Nat := 5

/-- The fewest for which it is not marked approximate. -/
def soundPulls : Nat := 15

/-- What one pull request says of recall: the half-points earned on its comments, and how many
    comments there are. -/
structure Cluster where
  credit   : Nat := 0
  comments : Nat := 0
  deriving Repr, BEq, Inhabited

def Cluster.add (a b : Cluster) : Cluster :=
  { credit := a.credit + b.credit, comments := a.comments + b.comments }

/-- How many times the pull requests are drawn. -/
def resamples : Nat := 2000

/-- The seed of the draws. -/
def seed : UInt64 := 0x5eed0f0e7a1ab1e5

/-- The next state of the generator (splitmix64's increment), and the number drawn from it. -/
def next (s : UInt64) : UInt64 × UInt64 :=
  let s := s + 0x9e3779b97f4a7c15
  let z := (s ^^^ (s >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  (s, z ^^^ (z >>> 31))

/-- `cs`, the clusters of each sample with its pull request, as one cluster a pull request, by its
    number. -/
def byPull {α : Type} (add : α → α → α) (cs : List (Nat × α)) : Array α :=
  let merged := cs.foldl (init := ([] : List (Nat × α))) fun acc (pr, c) =>
    if acc.any (·.1 == pr) then acc.map fun (p, d) => if p == pr then (p, add d c) else (p, d)
    else acc ++ [(pr, c)]
  (merged.toArray.qsort (·.1 < ·.1)).map (·.2)

/-- Recall in ten-thousandths; `none` with no comments. -/
def Cluster.recall (c : Cluster) : Option Int :=
  if c.comments == 0 then none
  else some (((c.credit * 20000 + 2 * c.comments) / (4 * c.comments) : Nat) : Int)

/-- The middle 95% of `stat` over the draws of `cs`, in its units: `none` with fewer than `minPulls`
    pull requests, or when no draw has a value. -/
def interval {α : Type} [Inhabited α] (cs : Array α) (add : α → α → α) (zero : α)
    (stat : α → Option Int) : Option (Int × Int) := Id.run do
  if cs.size < minPulls then return none
  let mut s := seed
  let mut out : Array Int := Array.mkEmpty resamples
  for _ in [0:resamples] do
    let mut sum := zero
    for _ in [0:cs.size] do
      let (s', r) := next s
      s := s'
      sum := add sum cs[r.toNat % cs.size]!
    if let some v := stat sum then out := out.push v
  if out.isEmpty then return none
  let sorted := out.qsort (· < ·)
  let cut := sorted.size / 40
  return some (sorted[cut]!, sorted[sorted.size - 1 - cut]!)

private def fraction (n : Int) : Json := .num ⟨n, 4⟩

/-- An interval over `pulls` pull requests as the API gives it: `low` and `high` null when there is
    none, and whether it is `approximate`. -/
private def fields (pulls : Nat) (i : Option (Int × Int)) : List (String × Json) :=
  [("low", (i.map (fraction ·.1)).getD .null), ("high", (i.map (fraction ·.2)).getD .null),
   ("pulls", pulls), ("approximate", i.isSome && pulls < soundPulls)]

/-- The pull requests of `cs` that have a comment that counts. -/
def clusters (cs : List (Nat × Cluster)) : Array Cluster :=
  (byPull Cluster.add cs).filter (·.comments > 0)

/-- The interval of recall over the pull requests of `cs`. -/
def ofRecall (cs : List (Nat × Cluster)) : Option (Int × Int) :=
  interval (clusters cs) Cluster.add {} Cluster.recall

/-- `ofRecall` as the API gives it: `{"low", "high", "pulls", "approximate"}`. -/
def recallJson (cs : List (Nat × Cluster)) : Json :=
  .mkObj (fields (clusters cs).size (ofRecall cs))

/-- What two runs say of the same pull request. -/
abbrev Pair := Cluster × Cluster

def Pair.add (x y : Pair) : Pair := (x.1.add y.1, x.2.add y.2)

/-- Recall of the second less recall of the first; `none` when either has none. -/
def difference (p : Pair) : Option Int := return (← p.2.recall) - (← p.1.recall)

/-- The difference of two runs' recall over the pull requests of `ps`, both runs' of each, with its
    interval: `{"value", "low", "high", "pulls", "approximate"}`, or `null` with no comment. -/
def differenceJson (ps : List (Nat × Pair)) : Json :=
  let cs := (byPull Pair.add ps).filter fun p => p.1.comments + p.2.comments > 0
  match difference (cs.foldl Pair.add ({}, {})) with
  | some d => .mkObj (("value", fraction d) ::
      fields cs.size (interval cs Pair.add ({}, {}) difference))
  | none => .null

end DiffReviewer.EvalInterval