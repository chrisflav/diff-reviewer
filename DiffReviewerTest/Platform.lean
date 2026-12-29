import DiffReviewer
import DiffReviewerTest.Basic

open Lean (Json)
open DiffReviewer

namespace DiffReviewerTest.Platform

def reviewRoundTrips : Test := do
  let r : Review :=
    { decision := .requestChanges, body := "Two things."
    , comments := [{ file := "A.lean", range := { startLine := 3, endLine := 5 }, body := "rename"
                   , suggestion := some "def foo := 1" }] }
  match Review.ofJsonString r.toJsonString with
  | .ok back => return check (back == r) "a review read back differs from the one written"
  | .error e => return #[s!"a review did not read back: {e}"]

def isoOfEpochIsUtc : Test := do
  return checkEq (isoOfEpoch 0) "1970-01-01T00:00:00Z" "the epoch"
    ++ checkEq (isoOfEpoch 951782400) "2000-02-29T00:00:00Z" "a leap day"
    ++ checkEq (isoOfEpoch 1792866501) "2026-10-24T18:28:21Z" "a recent instant"

def slugPartsAreChecked : Test := do
  return check (validSlugPart "mathlib4") "a plain name"
    ++ check (validSlugPart "lean-biscuit.v2") "dashes and dots"
    ++ check (!validSlugPart "") "the empty name"
    ++ check (!validSlugPart "..") "a parent directory"
    ++ check (!validSlugPart ".hidden") "a leading dot"
    ++ check (!validSlugPart "a/b") "a separator"

def transitionsAreTheOnesAPersonMakes : Test := do
  return check (!JobStatus.draft.personCanMove .approved) "a draft is posted, not approved"
    ++ check (!JobStatus.approved.personCanMove .posted) "posting is the platform's"
    ++ check (!JobStatus.pending.personCanMove .approved) "nothing to approve before a draft"
    ++ check (!JobStatus.running.personCanEdit) "not while the agent writes"
    ++ check (!JobStatus.posted.personCanEdit) "a posted review is history"
    ++ check (JobStatus.failed.personCanMove .pending) "a failed run is retried"
    ++ check (!JobStatus.running.personCanMove .failed) "failing a run is the platform's"
    ++ check (!JobStatus.failed.personCanMove .draft) "a failed run has no draft"
    ++ checkEq (JobStatus.ofString? "failed") (some .failed) "the new status reads back"

/-- A model change without a migration fails here rather than on a deployment. -/
def theMigrationsBuildTheDeclaredSchema : Test := do
  match Db.Migration.planSteps Store.migrations Store.target with
  | .error e => return #[s!"the schema could not be diffed: {e}"]
  | .ok []   => return #[]
  | .ok steps => return #[s!"the declared schema is {steps.length} step(s) ahead of the \
migrations; add a migration to `DiffReviewer.Store.migrations`"]

/-- A database `0001` built, with a row in it, is brought up to date on first use and its rows
    read as they were, with the new columns' defaults. -/
def anOldDatabaseIsMigrated : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate [Store.migration0001] 0
    let db ← read
    SQLite.exec db "INSERT INTO repo (owner, name, mode, created_at) VALUES \
('acme', 'widgets', 'direct', '2026-01-01T00:00:00Z')"
    SQLite.exec db "INSERT INTO review_job (id, owner, name, pr_number, head_sha, status, \
queue_entry, review, version, created_at, updated_at) VALUES ('j1', 'acme', 'widgets', 7, NULL, \
'draft', NULL, NULL, 3, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')"
  let repos ← Platform.listRepos
  let some job ← Platform.findJob "j1" | return #["the old job is gone"]
  return checkEq (repos.map (·.slug)) #["acme/widgets"] "the old repository"
    ++ check (repos.all (!·.autoReview)) "autoReview is off for an old row"
    ++ check (repos.all (·.mode == .direct)) "the old mode"
    ++ check (repos.all (·.version == 1)) "an old repository's settings are at version 1"
    ++ check (repos.all (·.trustedReviewers.isEmpty)) "and trust nobody"
    ++ check job.isReview "an old job is a review"
    ++ checkEq job.version 3 "the old job's version"
    ++ checkEq job.attempts 0 "no attempts for an old job"
    ++ checkEq job.rubricVersion none "no rubric version: reviewed before rubrics"
    ++ checkEq job.directPosts 0 "no posts by the platform"
    ++ checkEq job.postDirect false "no post of the platform's to make again"
    ++ checkEq (← Platform.revisions "j1").size 0 "no history"
    ++ checkEq job.rubricSha none "pinned to no commit of a rubrics repository"
    ++ check (← Rubrics.current "acme" "widgets").isNone "no rubric"

/-- A pull request's labels are read cut down: a colour is six hexadecimal digits or none, a label
    without a name is dropped, names and descriptions are capped, and so is their number. -/
def labelsAreReadCutDown : Test := do
  let label (name color : String) (description : Json := .null) : Json :=
    .mkObj [("name", name), ("color", color), ("description", description)]
  let many := (List.range 40).toArray.map fun i => label s!"l{i}" "ededed"
  let labels : Array Json := #[
    label "t-algebra" "D4C5F9" "Algebra",
    label "awaiting-author" "#ffffff",
    label "short" "fff",
    label "not hex" "gggggg",
    label "  " "000000",
    label ("x".pushn 'y' 300) "000000" ("d".pushn 'e' 500),
    .mkObj [("color", "000000")],
    label "<b>bold</b>" "0e8a16" ""]
  let pull (ls : Array Json) : Json :=
    .mkObj [("number", 7), ("title", "t"), ("body", Json.null),
            ("head", .mkObj [("sha", "A")]), ("base", .mkObj [("sha", "B")]),
            ("labels", .arr ls)]
  match GitHub.Pull.ofJson (pull labels), GitHub.Pull.ofJson (pull many) with
  | .ok p, .ok q =>
    let ls := p.labels
    return checkEq (ls.map (·.name)).size 6 "labels with a name"
      ++ checkEq ls[0]? (some { name := "t-algebra", color := some "d4c5f9"
                              , description := some "Algebra" }) "a label, its colour lower-cased"
      ++ checkEq (ls.map (·.color)).toList.reduceOption ["d4c5f9", "000000", "0e8a16"]
          "the colours kept: only six hexadecimal digits"
      ++ checkEq (ls[4]?.map (·.name.length)) (some GitHub.maxLabelNameChars) "a long name"
      ++ checkEq (ls[4]?.bind (·.description.map (·.length)))
          (some GitHub.maxLabelDescriptionChars) "a long description"
      ++ checkEq (ls[5]?.map (·.name)) (some "<b>bold</b>") "a name is kept as text"
      ++ checkEq (ls[5]?.bind (·.description)) none "an empty description is none"
      ++ checkEq q.labels.size GitHub.maxLabels "the number of labels"
      ++ checkEq (GitHub.validColor? "AbCdEf") (some "abcdef") "a valid colour"
      ++ checkEq (GitHub.validColor? "abcdef0") none "seven digits"
      ++ checkEq (GitHub.validColor? "red") none "a colour name"
  | .error e, _ | _, .error e => return #[s!"a pull request with labels did not parse: {e}"]

/-- A pull request without `labels` has none, and a job written before `0012` has its labels
    recorded without a new version. -/
def labelsAreKeptOnTheJob : Test := withTempDb do
  let path ← Store.pathRef.get
  Sqlite.runDB path do
    let _ ← Db.Migration.migrate (Store.migrations.take 11) 0
    let db ← read
    SQLite.exec db "INSERT INTO review_job (id, owner, name, pr_number, head_sha, status, \
queue_entry, review, version, created_at, updated_at) VALUES ('j1', 'acme', 'widgets', 7, NULL, \
'draft', NULL, NULL, 3, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')"
    SQLite.exec db "INSERT INTO review_job (id, owner, name, pr_number, head_sha, status, \
queue_entry, review, version, created_at, updated_at, kind) VALUES ('c1', 'acme', 'widgets', 7, \
NULL, 'draft', NULL, NULL, 1, '2026-01-02T00:00:00Z', '2026-01-02T00:00:00Z', 'calibration')"
  let unread ← Platform.jobsWithoutLabels
  let unreadBut ← Platform.jobsWithoutLabels ["j1"]
  let some before ← Platform.findJob "j1" | return #["the old job is gone"]
  let bare := Json.mkObj [("number", 7), ("title", "t"), ("head", .mkObj [("sha", "a")]),
                          ("base", .mkObj [("sha", "b")])]
  let labels : Array GitHub.Label := #[{ name := "WIP", color := some "ff0000" }]
  let wrote ← Platform.setLabels "j1" labels
  let again ← Platform.setLabels "j1" labels
  let some after ← Platform.findJob "j1" | return #["the job is gone"]
  let read ← Platform.jobsWithoutLabels
  let shown := after.toJson.getObjValD "labels"
  return checkEq before.labelsRaw none "an old job's labels"
    ++ checkEq (before.toJson.getObjValD "labels") Json.null "shown as unknown"
    ++ checkEq ((GitHub.Pull.ofJson bare).toOption.map (·.labels.size)) (some 0)
        "a pull request without labels"
    ++ checkEq (unread.map (·.id)) #["j1"] "the review jobs without labels, not calibration's"
    ++ checkEq unreadBut.size 0 "those without labels, but the one tried"
    ++ checkEq read.size 0 "those without labels, once read"
    ++ check wrote "the labels were written"
    ++ check (!again) "the same labels are not written again"
    ++ checkEq after.version 3 "the version, after the labels were written"
    ++ checkEq after.updatedAt before.updatedAt "updatedAt, after the labels were written"
    ++ checkEq (shown.getArrVal? 0 |>.toOption |>.bind (·.getObjValAs? String "color" |>.toOption))
        (some "ff0000") "the colour shown"
    ++ checkEq (shown.getArrVal? 0 |>.toOption |>.map (·.getObjValD "description"))
        (some Json.null) "no description"

def all : List (String × Test) :=
  [("reviewRoundTrips", reviewRoundTrips),
   ("labelsAreReadCutDown", labelsAreReadCutDown),
   ("labelsAreKeptOnTheJob", labelsAreKeptOnTheJob),
   ("isoOfEpochIsUtc", isoOfEpochIsUtc),
   ("slugPartsAreChecked", slugPartsAreChecked),
   ("transitionsAreTheOnesAPersonMakes", transitionsAreTheOnesAPersonMakes),
   ("theMigrationsBuildTheDeclaredSchema", theMigrationsBuildTheDeclaredSchema),
   ("anOldDatabaseIsMigrated", anOldDatabaseIsMigrated)]

end DiffReviewerTest.Platform