import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server
import DiffReviewerTest.Workers
import DiffReviewerTest.FakeGit
import DiffReviewerTest.Fanout

open Lean (Json)
open DiffReviewer
open DiffReviewer.Server
open DiffReviewerTest.Server
open DiffReviewerTest.Workers
open DiffReviewerTest.Fanout (asJob has)

/-!
# Concerns and references

A rubric directory's `concerns/` and `references/`: read, checked and written back; a concern a
category of the types that use it; what a run is given of them — one run every concern of its
type in order, a fan-out's sub-run its own concern's rubric — the references beside, whole or on
request, and the size of it all; and a snapshot an older reader kept, read again.
-/

namespace DiffReviewerTest.Concerns

open RubricFiles in
private def errorsOf (files : List (String × String)) : List String :=
  match parseDir (files.map fun (path, content) => { path, content }) with
  | .ok _ => []
  | .error es => es.toList.map FileError.render

open RubricFiles in
private def parsed (files : List (String × String)) : Option Parsed :=
  (parseDir (files.map fun (path, content) => { path, content })).toOption

/-- A directory with two concerns, two references and two types using them. -/
def files : List (String × String) :=
  [("rubric.md", "---\ntypes: [feature, rename]\nreferences: [style]\n---\nBe careful.\n"),
   ("types/feature.md", "---\ndescription: New things.\ncategories:\n  style: Layout.\n\
concerns:\n  correctness:\n  naming: |\n    Check every new name.\nreferences: [style]\n---\n\
Feature rubric.\n"),
   ("types/rename.md", "---\ndescription: Renames.\nconcerns: [naming]\n---\nRename rubric.\n"),
   ("concerns/naming.md", "---\ndescription: Against the naming convention.\n\
references:\n  - naming\n---\n1. Read the conclusion.\n2. Check `of_`.\n"),
   ("concerns/correctness.md", "---\ndescription: Wrong, or proves the wrong thing.\n---\n\
1. Try to break each statement.\n"),
   ("references/naming.md", "---\ndescription: The naming convention.\n---\n\
`C_of_A_of_B`.\n"),
   ("references/style.md", "The style guide.\n")]

/-- The files read: concerns and references by their files' names, a type's concerns as a list
    or as a mapping of notes, and what each points to; a concern is a category of the types that
    use it; fan-out runs one sub-run per concern; and what is wrong, each in its file. -/
def concernsAreRead : Test := do
  let dots ← Agent.printReference "acme/widgets" "7" ".."
  let some p := parsed files | return #[s!"the directory does not read: {errorsOf files}"]
  let r := p.rubric
  let f := (r.findType? "feature").getD { name := "" }
  let big := String.ofList (List.replicate 40000 'x')
  let wordy := String.ofList (List.replicate 1100 'w')
  let wide : Rubric := { r with fanout := true }
  return checkEq (r.concerns.map (·.name)) ["correctness", "naming"] "the concerns, by name"
    ++ checkEq (r.references.map (·.name)) ["naming", "style"] "the references, by name"
    ++ checkEq r.defaultReferences ["style"] "the default rubric's references"
    ++ checkEq (f.concerns.map (·.name)) ["correctness", "naming"] "a type's concerns, in order"
    ++ checkEq (f.concerns.map (·.note)) ["", "Check every new name.\n"] "with their notes"
    ++ checkEq ((r.findConcern? "naming").map (·.references)) (some ["naming"])
      "a concern's references"
    ++ checkEq ((r.findReference? "style").map (·.text)) (some "The style guide.")
      "a reference without front matter"
    ++ checkEq (r.categoriesFor (some "feature")) ["style", "correctness", "naming"]
      "a concern is a category of the type, after its own"
    ++ checkEq (r.categoriesFor (some "rename")) ["naming"] "of every type that uses it"
    ++ checkEq (r.categoriesFor none) ["style", "correctness", "naming"] "and of no type, once"
    ++ checkEq (((r.fanoutPlan (some "feature")).map (·.categories.map (·.name))))
      none "no fan-out unless asked for"
    ++ checkEq ((wide.fanoutPlan (some "feature")).map FanoutPlan.size) (some 4)
      "a fan-out runs one sub-run per category and concern, and the default"
    ++ checkEq ((r.concernOf (some "rename") "naming").map (·.2)) (some "")
      "a concern without a note"
    ++ checkEq ((r.concernOf (some "rename") "correctness").map (·.2)) none
      "a concern the type does not use is not its"
    ++ checkEq ((r.referencesFor (some "rename") ((r.concernsFor (some "rename")).map (·.1))).map
        (·.name)) ["naming", "style"] "the references of the default rubric and of its concerns"
    ++ checkEq (errorsOf (files ++ [("types/x.md", "---\nconcerns: [gone]\n---\n")]))
      ["types/x.md:2: 'concerns' names 'gone', but there is no concerns/gone.md"]
      "a concern that is not there, in the type's file, at its key"
    ++ checkEq (errorsOf (files ++
        [("types/x.md", "---\ndescription: X.\nconcerns:\n  naming:\n  gone: |\n" ++
          "    A note.\n---\n")]))
      ["types/x.md:5: 'concerns' names 'gone', but there is no concerns/gone.md"]
      "at its entry, in a mapping"
    ++ checkEq (errorsOf (files ++ [("concerns/x.md", "---\nreferences: [gone]\n---\n")]))
      ["concerns/x.md:2: 'references' names 'gone', but there is no references/gone.md"]
      "a reference that is not there, in the concern's file"
    ++ checkEq (errorsOf (files ++ [("types/x.md", "---\ncategories:\n  naming: x\n\
concerns: [naming]\n---\n")]))
      ["types/x.md: 'x' has a category called 'naming', the name of a concern: a concern is a \
category of the types that use it already, and comments under the two could not be told apart; \
rename the category"] "a concern and a category of one name"
    ++ checkEq (errorsOf (files ++ [("types/x.md", "---\ncategories:\n  correctness: x\n---\n")]))
      ["types/x.md: 'x' has a category called 'correctness', the name of a concern: a concern is \
a category of the types that use it already, and comments under the two could not be told apart; \
rename the category"] "even when another type uses the concern"
    ++ checkEq (errorsOf (files ++ [("concerns/x.md", s!"---\ndescription: {wordy}\n---\n"),
        ("references/y.md", s!"---\ndescription: {wordy}\n---\n")]))
      ["concerns/x.md: the description of the concern 'x' is longer than 1024 bytes",
       "references/y.md: the description of the reference 'y' is longer than 1024 bytes"]
      "descriptions bounded, and every problem said at once, in its file"
    ++ checkEq (errorsOf (files ++ [("concerns/sub/x.md", "")]))
      ["concerns/sub/x.md: concerns/ holds one file per concern, concerns/<concern>.md, and no \
directories"] "a directory under concerns/"
    ++ checkEq (errorsOf (files ++ [("references/x.txt", "")]))
      ["references/x.txt: references/ holds one file per reference, references/<reference>.md"]
      "a file not a reference's"
    ++ checkEq (errorsOf (files ++ [("references/big.md", big)]))
      ["references/big.md:1: the reference 'big' is longer than 32768 bytes"]
      "a reference past its bound"
    ++ checkEq (errorsOf (files ++ (List.range 5).map fun i =>
        (s!"references/r{i}.md", String.ofList (List.replicate 30000 'y'))))
      ["the references hold 150030 bytes together; at most 131072"]
      "the references past their bound together"
    ++ checkEq (errorsOf (files ++ [("concerns/x.md", "---\nname: y\n---\n")]))
      ["concerns/x.md:2: a concern's name is its file's; drop 'name'"] "a name beside the file's"
    ++ checkEq dots 1 "agent reference refuses '..'"

/-- A document with concerns and references reads back as itself from the files it renders, and
    a change of them is shown in a diff. -/
def concernsRoundTrip : Test := do
  let some p := parsed files | return #["the directory does not read"]
  let r := p.rubric
  let again := RubricFiles.parseDir (RubricFiles.render r)
  let viaJson := (Rubric.ofJson r.toJson).toOption
  let changed := { r with
    concerns := r.concerns.map fun c =>
      if c.name == "naming" then { c with rubric := "1. Other." } else c
    references := r.references.filter (·.name != "style")
    defaultReferences := [] }
  let d := diffJson r changed
  let bare : Rubric := { r with concerns := [], references := [], defaultReferences := []
                                prTypes := [] }
  return check ((again.toOption.map (·.rubric == r)).getD false) "the files read back the same"
    ++ check (viaJson == some r) "and the JSON"
    ++ checkEq (DiffReviewerTest.Fanout.str? d ["concernsChanged"])
      (some "[{\"description\":null,\"name\":\"naming\",\"references\":null,\"rubric\":\
{\"after\":\"1. Other.\",\"before\":\"1. Read the conclusion.\\n2. Check `of_`.\"}}]")
      "a concern changed"
    ++ checkEq (DiffReviewerTest.Fanout.str? d ["referencesRemoved"]) (some "[\"style\"]")
      "a reference removed"
    ++ checkEq (DiffReviewerTest.Fanout.str? d ["defaultReferences", "after"]) (some "[]")
      "the default rubric's references"
    ++ check (!has bare.toJson.compress "concerns")
      "a document without concerns is written as before"

/-- Files written by hand as chrisflav/review-rubrics#4's are — descriptions double-quoted,
    notes as `|` blocks, a concern used with no note, names plain, front matter this build does not
    know quoted or as a block — written back byte for byte, so
    that an accepted proposal changes only what it changes. (All 29 files of #4 were checked the
    same way when this was written.) -/
def handWrittenFilesWriteBack : Test := do
  let hand : List (String × String) :=
    [("rubric.md", "---\ntypes:\n  - feature\nreferences:\n  - naming\n---\n\nBe careful.\n"),
     ("types/feature.md", "---\ndescription: \"Adds mathematics: new definitions, theorems.\"\n\
categories:\n  tests: \"Missing tests.\"\nconcerns:\n  naming: |\n    Check every new name.\n\n    \
And the old ones it renames.\n  style:\n  scope: |-\n    Two lines,\n    no trailing \
newline.\nreferences:\n  - naming\n---\n\nNew material.\n\n## Definitions\n\nRead them first.\n"),
     ("concerns/naming.md", "---\ndescription: \"Against the convention, or claims more.\"\n\
references:\n  - naming\n---\n\n1. **Neighbours first.** Read the declarations around it.\n2. \
From the conclusion.\n"),
     ("concerns/style.md", "---\ndescription: \"Style.\"\nsource: \"Adapted; changed.\"\n---\n\n\
1. Layout.\n"),
     ("concerns/scope.md", "---\ndescription: \"Too large.\"\n---\n\n1. One topic.\n"),
     ("references/naming.md", "---\ndescription: \"Mathlib naming conventions: casing.\"\n\
source: |\n  Distilled from naming.md,\n  at a commit.\n---\n\
\n# Naming\n\n- `snake_case` for theorems.\n")]
  let some p := parsed hand | return #["the directory does not read"]
  let out := RubricFiles.render p.rubric p.styleNotes
  return hand.toArray.flatMap fun (path, content) =>
    match out.find? (·.path == path) with
    | none => #[s!"{path} is not written"]
    | some f => checkEq f.content content s!"{path} is written back as it was"

/-- Strings a `|` block would not read back as — a first line with text that is indented, after
    an empty one; a tab in a line's indentation — are written quoted, and read back as they were. -/
def awkwardNotesReadBack : Test := do
  let some p := parsed files | return #["the directory does not read"]
  let notes := ["\n  foo\nbar", "  indented\nfirst", "a\n\tb\n", "a\n  \tb", "plain\nlines\n"]
  return notes.toArray.flatMap fun n =>
    let r := { p.rubric with prTypes := p.rubric.prTypes.map fun t =>
      { t with concerns := t.concerns.map fun u =>
        if u.name == "naming" then { u with note := n } else u } }
    match RubricFiles.parseDir (RubricFiles.render r p.styleNotes) with
    | .error es => #[s!"{n.quote} does not read back: {es.toList.map RubricFiles.FileError.render}"]
    | .ok q => check (q.rubric == r) s!"{n.quote} reads back as itself"

/-- What a run is given: an ordered section per concern of its type, with the type's notes; for
    no type, each concern once with the types it is for; and its size. -/
def theConcernsAreAChecklist : Test := do
  let some p := parsed files | return #["the directory does not read"]
  let r := p.rubric
  let md := r.concernsMarkdown (some "feature")
  let all := r.concernsMarkdown none
  let pos (s t : String) : Nat := ((s.splitOn t).headD s).length
  let sizes := r.runSizes p.styleNotes
  let none' : Rubric := { r with concerns := [], prTypes := [] }
  return check (has md "## 1. `correctness`: Wrong, or proves the wrong thing.")
      "the first concern, numbered"
    ++ check (has md "## 2. `naming`: Against the naming convention.") "the second"
    ++ check (pos md "## 1." < pos md "## 2.") "in the type's order"
    ++ check (has md "### For `feature`\n\nCheck every new name.") "with the type's note"
    ++ check (has md "References: `naming`.") "and the references it points to"
    ++ check (has md "When you have been through all of them") "then the pass over them all"
    ++ check (has all "For the types `feature`, `rename`.") "for no type: the types of each"
    ++ checkEq (r.concernsMarkdown (some "nope")) all "a type not there is no type"
    ++ checkEq (none'.concernsMarkdown none) ""
      "nothing without concerns"
    ++ checkEq (sizes.map (·.prType)) [some "feature", some "rename", none]
      "a size for each type, and for none"
    ++ checkEq (sizes.map (·.concerns)) [2, 1, 2] "with their concerns"
    ++ checkEq (sizes.map (·.references)) [2, 2, 2] "and references"
    ++ check (sizes.all fun s => s.rubricBytes > r.defaultRubric.utf8ByteSize) "in bytes"

/-- A repository with the concerns' rubric, its type `feature` fixed: the run of no fan-out is
    given every concern of its type in its instructions, the references beside them whole — or,
    served on request, listed — and the size of what it reads; `agent reference` reads one. -/
def aRunIsGivenItsConcerns : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← DiffReviewerTest.FakeGit.withGit (← services gh orch logs)
  let st ← State.new cfg svc
  let some p := parsed files | return #["the directory does not read"]
  let doc := p.rubric.toJson.compress
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" doc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"prType\": \"feature\"}")
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{jobHead}\"}")
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let a (r : Req) := route st (asJob r id)
  let shown ← a (agentReq .get "")
  let j := bodyJson shown
  let instructions := (j.getObjValAs? String "instructions").toOption.getD ""
  let refs := ((j.getObjVal? "references").toOption.bind (·.getArr?.toOption)).getD #[]
  let reference ← a (agentReq .get "/references/naming")
  let missing ← a (agentReq .get "/references/gone")
  let types := ((j.getObjVal? "prTypes").toOption.bind (·.getArr?.toOption)).getD #[]
  let featureCats := (types[0]?.bind fun t => (t.getObjVal? "categories").toOption.bind
    (·.getArr?.toOption)).getD #[]
  let svc' : Workers.Services := { svc with referencesOnRequest := true }
  let onRequest ← State.new cfg svc'
  let listed := bodyJson (← route onRequest (asJob (agentReq .get "") id))
  let listedRefs := ((listed.getObjVal? "references").toOption.bind (·.getArr?.toOption)).getD #[]
  let listedText := (listed.getObjValAs? String "instructions").toOption.getD ""
  let view := bodyJson (← route st (req .get "/api/v1/repos/acme/widgets/rubrics"))
  let runSizes := ((view.getObjVal? "runSizes").toOption.bind (·.getArr?.toOption)).getD #[]
  -- What `rubrics check` and `runSizes` say a run of the fixed type is given, against what it is.
  let some pd := parsed files | return #["the directory does not read"]
  let rs := pd.rubric.runSize pd.styleNotes (some "feature")
  let textBytes := refs.foldl (fun n x =>
    n + ((x.getObjValAs? String "text").toOption.getD "").utf8ByteSize) 0
  let typeBytes := types.foldl (· + ·.compress.utf8ByteSize) 0
  let given' := pd.rubric.defaultRubric.utf8ByteSize + pd.styleNotes.utf8ByteSize + typeBytes +
    (pd.rubric.concernsMarkdown (some "feature")).utf8ByteSize
  return checkStatus shown 200 "agent show"
    ++ checkEq refs.size rs.references "the size: the references a run is given"
    ++ checkEq textBytes rs.referenceBytes "their text"
    ++ checkEq given' rs.rubricBytes "the types, the rubric and the concerns"
    ++ check (has instructions (pd.rubric.concernsMarkdown (some "feature")))
      "the concerns as counted"
    ++ check (has instructions "# The concerns") "the concerns, in the instructions"
    ++ check (has instructions "## 2. `naming`") "every concern of the type"
    ++ check (has instructions "Check every new name.") "with the type's note"
    ++ check (DiffReviewerTest.Fanout.has instructions "# References") "and the references"
    ++ checkEq (refs.toList.filterMap (·.getObjValAs? String "name" |>.toOption))
      ["naming", "style"] "the references the run is given"
    ++ check (refs.all fun x => (x.getObjValAs? String "text").toOption.isSome)
      "whole, by default"
    ++ checkEq (featureCats.toList.filterMap (·.getObjValAs? String "name" |>.toOption))
      ["style", "correctness", "naming"] "the type's categories, its concerns among them"
    ++ check ((j.getObjVal? "promptBytes").toOption.isNone) "the agent is not told its size"
    ++ check ((← logs.get).any fun l => has l "agent show of job" && has l "references")
      "the log says what the agent reads weighs"
    ++ checkStatus reference 200 "agent reference"
    ++ check (has (String.fromUTF8! reference.body) "`C_of_A_of_B`.") "the reference's text"
    ++ check (has reference.contentType "text/markdown") "as markdown"
    ++ checkStatus missing 404 "a reference the rubric does not have"
    ++ check (listedRefs.all fun x => (x.getObjValAs? String "text").toOption.isNone)
      "listed without their text, served on request"
    ++ check (has listedText "diff-reviewer agent reference acme/widgets 7 <name>")
      "and how to read one"
    ++ checkEq runSizes.size 3 "the rubric's API says what a run of each type is given"

/-- A fan-out's sub-run of a concern is told the concern's whole rubric and the type's note, and
    given only its references; the general one, no concern. -/
def aSubRunIsGivenItsConcern : Test := withTempDb do
  let gh ← FakeGitHub.new #[pull7 jobHead]
  let orch ← FakeOrchestra.new
  let logs ← IO.mkRef #[]
  let svc ← DiffReviewerTest.FakeGit.withGit (← services gh orch logs)
  let st ← State.new cfg svc
  let some p := parsed files | return #["the directory does not read"]
  let r := p.rubric
  let doc : Rubric :=
    { r with prTypes := r.prTypes.map fun (t : PrType) => { t with fanout := t.name == "feature" } }
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" doc.toJson.compress
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"prType\": \"feature\"}")
  let job ← route st (req .post "/api/v1/jobs"
    s!"\{\"owner\": \"acme\", \"name\": \"widgets\", \"prNumber\": 7, \"headSha\": \"{jobHead}\"}")
  let id := (field job "id").getD ""
  Workers.queuePending svc
  let naming := bodyJson (← route st (asJob (agentReq .get "") s!"{id}.naming"))
  let general := bodyJson (← route st (asJob (agentReq .get "") s!"{id}.default"))
  let text (j : Json) := (j.getObjValAs? String "instructions").toOption.getD ""
  let refNames (j : Json) := (((j.getObjVal? "references").toOption.bind
    (·.getArr?.toOption)).getD #[]).toList.filterMap (·.getObjValAs? String "name" |>.toOption)
  let some queued ← Platform.findJob id | return #["the job is gone"]
  return checkEq (queued.statusRaw) "running" "fanned out, its sub-runs started"
    ++ check (has (text naming) "## The rubric of `naming`") "the sub-run's concern"
    ++ check (has (text naming) "2. Check `of_`.") "its whole rubric"
    ++ check (has (text naming) "Check every new name.") "with the type's note"
    ++ check (!has (text naming) "Try to break each statement.") "not another concern's"
    ++ checkEq (refNames naming) ["naming", "style"] "its references, and the type's"
    ++ check (!has (text general) "# The concerns") "the general review, no concern"
    ++ checkEq (refNames general) ["style"] "and the references of the type alone"

/-- A document an older reader kept, without what `concerns/` and `references/` hold, is read
    again when it is wanted, and kept as this reader reads it. -/
def anOlderSnapshotIsReadAgain : Test := withTempDb do
  let svc ← DiffReviewerTest.FakeGit.withGit (← services none none (← IO.mkRef #[]))
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let some p := parsed files | return #["the directory does not read"]
  let sha ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" p.rubric.toJson.compress
  let some row ← Store.run (Rubrics.fetchSnapshotRow sha "acme" "widgets")
    | return #["no snapshot kept"]
  let old := { p.rubric with concerns := [], references := [] }
  let stale : Store.SnapshotRow := { row with document := some old.toJson.compress }
  Store.run (HasModel.save stale)
  let some (gh, src) := svc.rubricsAt | return #["no rubrics repository"]
  let again ← Rubrics.snapshot gh src sha "acme" "widgets"
  let concerns := match again with
    | .ok s => (s.rubric?.toOption.join.map (·.concerns.length)).getD 0
    | .error _ => 0
  let some row' ← Store.run (Rubrics.fetchSnapshotRow sha "acme" "widgets")
    | return #["no snapshot kept"]
  return checkEq concerns 2 "read again, with its concerns"
    ++ check ((row'.document.getD "").splitOn "\"$reader\":2" |>.length |> (· > 1))
      "and kept as this reader read it"

/-- What 0.5.0 kept of a directory in the later layout, as its `rubrics` reader wrote it (its
    `parseDir` and `Rubric.toJson`, run on such a directory): the front matter it did not know
    kept as fields, a type's `concerns` an object, the document's `references` a list of names. -/
def keptBy050 : String :=
  "{\"defaultRubric\":\"The default.\",\"prTypes\":[{\"categories\":[{\"description\":\
\"Missing tests.\",\"name\":\"tests\"}],\"concerns\":{\"naming\":\"Check every new name.\\n\",\
\"style\":null},\"description\":\"New things.\",\"name\":\"feature\",\"references\":[\"naming\"],\
\"rubric\":\"New material.\"}],\"references\":[\"naming\"]}"

/-- A snapshot 0.5.0 kept of the later layout reads, with what it did not know kept unread; a job
    pinned to it reads it again from GitHub, or as it is without GitHub; and the next pass over
    the branch reads the head again, after which the rubric in use has its concerns. -/
def a050SnapshotReads : Test := withTempDb do
  let svc ← DiffReviewerTest.FakeGit.withGit (← services none none (← IO.mkRef #[]))
  let st ← State.new cfg svc
  let _ ← route st (req .put "/api/v1/repos/acme/widgets" "{\"mode\": \"staged\"}")
  let some p := parsed files | return #["the directory does not read"]
  let sha ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" p.rubric.toJson.compress
  let some row ← Store.run (Rubrics.fetchSnapshotRow sha "acme" "widgets")
    | return #["no snapshot kept"]
  Store.run (HasModel.save { row with document := some keptBy050 })
  let lenient := match ← Rubrics.cached sha "acme" "widgets" with
    | some s => match s.rubric? with
      | .ok (some r) =>
        -- Written back well-formed: no type's `concerns` an object, which the web and a
        -- proposal's echo would refuse.
        r.concerns.isEmpty && r.extra.isEmpty && r.prTypes.all (·.extra.isEmpty) &&
          r.prTypes.length == 1 && (Rubric.ofJson r.toJson).toOption == some r
      | _ => false
    | none => false
  let inUse := (← Rubrics.current "acme" "widgets").isSome
  let job : Job := { id := "j", owner := "acme", name := "widgets", prNumber := 1
                   , createdAt := "", updatedAt := "", rubricSha := some sha }
  let offline := match ← Rubrics.ofJob none job with
    | .ok r => (r.rubric.map (·.prTypes.length)) == some 1
    | .error _ => false
  let online := match ← Rubrics.ofJob svc.rubricsAt job with
    | .ok r => (r.rubric.map (·.concerns.length)) == some 2
    | .error _ => false
  -- Kept as 0.5.0 kept it again, for the pass over the branch to heal.
  Store.run (HasModel.save { row with document := some keptBy050 })
  DiffReviewerTest.FakeGit.refresh svc
  let healed := ((← Rubrics.current "acme" "widgets").map (·.concerns.length)) == some 2
  -- A head that does not read leaves the last that did in use: kept as 0.5.0 kept it, it is read
  -- again too.
  let broken : Rubric := { p.rubric with
    prTypes := p.rubric.prTypes.map fun t =>
      { t with concerns := t.concerns ++ [{ name := "gone" }] } }
  let _ ← DiffReviewerTest.FakeGit.commitRubric "acme" "widgets" broken.toJson.compress
  Store.run (HasModel.save { row with document := some keptBy050 })
  let staleGood := ((← Rubrics.current "acme" "widgets").map (·.concerns.length)) == some 0
  DiffReviewerTest.FakeGit.refresh svc
  let goodHealed := ((← Rubrics.current "acme" "widgets").map (·.concerns.length)) == some 2
  return check lenient "it reads, what 0.5.0 kept of concerns and references left out"
    ++ check inUse "the rubric in use reads"
    ++ check offline "a job pinned to it reads it without GitHub"
    ++ check online "and reads it again with GitHub, with its concerns"
    ++ check healed "the pass over the branch reads the head again"
    ++ check staleGood "the last that read, kept as 0.5.0 kept it, is in use"
    ++ check goodHealed "and is read again by the next pass"

def all : List (String × Test) :=
  [("concernsAreRead", concernsAreRead),
   ("concernsRoundTrip", concernsRoundTrip),
   ("handWrittenFilesWriteBack", handWrittenFilesWriteBack),
   ("awkwardNotesReadBack", awkwardNotesReadBack),
   ("theConcernsAreAChecklist", theConcernsAreAChecklist),
   ("aRunIsGivenItsConcerns", aRunIsGivenItsConcerns),
   ("aSubRunIsGivenItsConcern", aSubRunIsGivenItsConcern),
   ("anOlderSnapshotIsReadAgain", anOlderSnapshotIsReadAgain),
   ("a050SnapshotReads", a050SnapshotReads)]

end DiffReviewerTest.Concerns
