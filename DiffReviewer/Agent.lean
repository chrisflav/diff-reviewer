import DiffReviewer.Types
import DiffReviewer.Http
import Lean.Data.Json

open Lean (Json)

/-!
# The agent's side: `diff-reviewer agent show|diff|submit|proposal|try-suggestion`

What a reviewing agent runs inside its orchestra sandbox. `agent try-suggestion` checks a
suggestion where the agent runs (see its section); each other subcommand is one request to the
platform's agent API (`/api/agent/v1/repos/{owner}/{name}/pulls/{pr}…`), made with curl so that it
goes through the proxy and CA bundle the sandbox is set up with. `agent proposal show|submit` are
a rubric proposal's, of the repository and the job
(`/api/agent/v1/repos/{owner}/{name}/proposals/{jobId}`): the job is in the path, so `--job` is
required.

The platform's address and token come from `~/.config/diff-reviewer/agent.json`
(`{"url": …, "token": …}`), which kleis's setup writes, and `DIFF_REVIEWER_URL` and
`DIFF_REVIEWER_TOKEN` override either. In a sandbox the token is the placeholder `kleis`: kleis
strips it and sends the real agent token on, so the agent never holds a credential of the platform.
-/

namespace DiffReviewer.Agent

structure Config where
  url   : String
  token : String

/-- The configuration, from the file's contents (when there is a file) and the environment, which
    wins. -/
def resolve (file : Option Json) (envUrl envToken : Option String) : Except String Config := do
  let fromFile (k : String) : Option String :=
    file.bind (·.getObjValAs? String k |>.toOption) |>.filter (!·.isEmpty)
  let some url := envUrl.filter (!·.isEmpty) <|> fromFile "url"
    | throw "no platform URL: set \"url\" in ~/.config/diff-reviewer/agent.json or \
DIFF_REVIEWER_URL"
  let some token := envToken.filter (!·.isEmpty) <|> fromFile "token"
    | throw "no token: set \"token\" in ~/.config/diff-reviewer/agent.json or DIFF_REVIEWER_TOKEN"
  return { url := (url.dropEndWhile (· == '/')).toString, token }

def configPath : IO (Option System.FilePath) := do
  return (← IO.getEnv "HOME").map (· / ".config" / "diff-reviewer" / "agent.json")

def loadConfig : IO (Except String Config) := do
  let file ← match ← configPath with
    | some p =>
      if ← p.pathExists then
        match Json.parse (← IO.FS.readFile p) with
        | .ok j => pure (some j)
        | .error e => return .error s!"{p} is not JSON: {e}"
      else pure none
    | none => pure none
  return resolve file (← IO.getEnv "DIFF_REVIEWER_URL") (← IO.getEnv "DIFF_REVIEWER_TOKEN")

/-- `owner/name` as its two halves. -/
def splitSlug (slug : String) : Option (String × String) :=
  match slug.splitOn "/" with
  | [o, n] => if o.isEmpty || n.isEmpty then none else some (o, n)
  | _ => none

/-- What `submit` sends, read from the file the agent wrote and checked as the platform will check
    it, so that a mistake is reported before a request is made. -/
def parseSubmission (contents : String) : Except String Json := do
  let j ← (Json.parse contents).mapError (s!"the submission is not JSON: " ++ ·)
  let some head := (j.getObjValAs? String "headSha").toOption
    | throw "the submission must name the \"headSha\" that was reviewed"
  if head.isEmpty then throw "\"headSha\" is empty"
  match j.getObjVal? "prType" with
  | .error _ | .ok .null | .ok (.str _) => pure ()
  | .ok _ => throw "\"prType\" must be a string or null"
  let review ← (j.getObjVal? "review" >>= Review.ofJson).mapError
    (s!"\"review\" is not a review: " ++ ·)
  review.validate.mapError (s!"\"review\": " ++ ·)
  return j

private def fail (msg : String) : IO UInt32 := do
  IO.eprintln s!"error: {msg}"
  return 1

/-- One request to the agent API about pull request `pr` of `slug`; `suffix` is `""`, `/diff` or
    `/review`. `job` is the job the agent's prompt named (`--job`), sent as `X-Diff-Reviewer-Job`
    so that the platform can tell this run from an older one of the same pull request. -/
def request (cfg : Config) (method slug pr suffix : String) (body : Option String := none)
    (job : Option String := none) : IO (Except String Http.Response) := do
  let some (owner, name) := splitSlug slug | return .error s!"'{slug}' is not owner/name"
  let some _ := pr.toNat? | return .error s!"'{pr}' is not a pull request number"
  let headers := [("Authorization", s!"Bearer {cfg.token}"), ("Accept", "application/json")] ++
    (if body.isSome then [("Content-Type", "application/json")] else []) ++
    (job.map (fun j => ("X-Diff-Reviewer-Job", j))).toList
  let url := s!"{cfg.url}/api/agent/v1/repos/{owner}/{name}/pulls/{pr}{suffix}"
  return (← Http.send { method, url, headers, body }).mapError (·.message)

/-- What `submit` says on standard error of an accepted review, beside the JSON on standard
    output: the answer's `message`, the one line a person reads. -/
def submittedLines (answer : Json) : List String :=
  (answer.getObjValAs? String "message").toOption.toList

/-- Make one request and print its answer; answers the exit code. With `summary`, an accepted
    answer is also said in a line on standard error (`submittedLines`). -/
private def call (method slug pr suffix : String) (body : Option String) (pretty : Bool)
    (job : Option String) (summary := false) : IO UInt32 := do
  let cfg ← match ← loadConfig with
    | .ok c => pure c
    | .error e => return ← fail e
  match ← request cfg method slug pr suffix body job with
  | .error e => fail e
  | .ok r =>
    let shown := if pretty then ((Json.parse r.body).toOption.map (·.pretty)).getD r.body
      else r.body
    if 200 ≤ r.status && r.status < 300 then
      -- A diff ends in its own newline; JSON does not.
      if pretty then IO.println shown else IO.print shown
      if summary then
        if let .ok j := Json.parse r.body then
          for line in submittedLines j do IO.eprintln line
      return 0
    fail s!"the platform answered {r.status}: {shown}"

def showPull (slug pr : String) (job : Option String := none) : IO UInt32 :=
  call "GET" slug pr "" none true job

/-- Print the diff under review; with `since`, an incremental re-review's diff of the changes since
    its previous review, which the platform answers only for the head that review was of. -/
def printDiff (slug pr : String) (job : Option String := none) (since : Option String := none) :
    IO UInt32 := do
  match since with
  | none => call "GET" slug pr "/diff" none false job
  | some sha =>
    unless !sha.isEmpty && sha.all (fun c => c.isDigit || ('a' ≤ c.toLower && c.toLower ≤ 'f')) do
      return ← fail s!"'{sha}' is not a commit id"
    call "GET" slug pr s!"/diff?since={sha.toLower}" none false job

/-- Submit the review in `path` (`-` for standard input). -/
def submit (slug pr path : String) (job : Option String := none) : IO UInt32 := do
  let contents ← if path == "-" then (← IO.getStdin).readToEnd else IO.FS.readFile path
  match parseSubmission contents with
  | .error e => fail e
  | .ok j => call "POST" slug pr "/review" (some j.compress) true job (summary := true)

/-- One request to the agent API about rubric proposal job `job` of `slug`. -/
def proposalRequest (cfg : Config) (method slug job : String) (body : Option String := none) :
    IO (Except String Http.Response) := do
  let some (owner, name) := splitSlug slug | return .error s!"'{slug}' is not owner/name"
  unless !job.isEmpty && job.all (fun c => c.isAlphanum || c == '-' || c == '_' || c == '.') do
    return .error s!"'{job}' is not a job id"
  let headers := [("Authorization", s!"Bearer {cfg.token}"), ("Accept", "application/json")] ++
    (if body.isSome then [("Content-Type", "application/json")] else [])
  let url := s!"{cfg.url}/api/agent/v1/repos/{owner}/{name}/proposals/{job}"
  return (← Http.send { method, url, headers, body }).mapError (·.message)

private def callProposal (method slug job : String) (body : Option String) : IO UInt32 := do
  let cfg ← match ← loadConfig with
    | .ok c => pure c
    | .error e => return ← fail e
  match ← proposalRequest cfg method slug job body with
  | .error e => fail e
  | .ok r =>
    let shown := ((Json.parse r.body).toOption.map (·.pretty)).getD r.body
    if 200 ≤ r.status && r.status < 300 then
      IO.println shown
      return 0
    fail s!"the platform answered {r.status}: {shown}"

/-- What a rubric proposal is to be written from. -/
def showProposal (slug job : String) : IO UInt32 :=
  callProposal "GET" slug job none

/-- What `proposal submit` sends, read from the file the agent wrote: an object with a `rubric`
    object and a `rationale`, checked before a request is made. The platform checks the rest — the
    `baseSha`, when it is given, among it. -/
def parseProposal (contents : String) : Except String Json := do
  let j ← (Json.parse contents).mapError (s!"the proposal is not JSON: " ++ ·)
  unless ((j.getObjVal? "rubric").toOption.bind (·.getObj?.toOption)).isSome do
    throw "the proposal must carry the whole \"rubric\" document, as an object"
  if (j.getObjValAs? String "rationale").toOption.isNone then
    throw "the proposal must carry a \"rationale\""
  return j

/-- Submit the proposal in `path` (`-` for standard input). -/
def submitProposal (slug path job : String) : IO UInt32 := do
  let contents ← if path == "-" then (← IO.getStdin).readToEnd else IO.FS.readFile path
  match parseProposal contents with
  | .error e => fail e
  | .ok j => callProposal "POST" slug job (some j.compress)

/-! ## `agent try-suggestion`

A suggestion checked before it is submitted: the file with the suggestion applied, written to a
scratch directory, never to the checkout (which may be read-only), and elaborated as the
repository would. For a Lake project that is `lean` on the patched copy with `LEAN_PATH` the
checkout's build, as `lake env` sets it — but not through `lake env`, which elaborates a
`lakefile.lean` into `.lake/` and may fetch missing packages, which a read-only checkout refuses.
A checkout with no build is reported, not built: building is the agent's call to make. -/

/-- `contents` with lines `start`..`stop` (from 1, both included) replaced by `suggestion`, as
    GitHub applies a suggestion: an empty one deletes them. -/
def applySuggestion (contents : String) (start stop : Nat) (suggestion : String) :
    Except String String := do
  let pieces := contents.splitOn "\n"
  -- A file that ends in a newline has an empty last piece, which is no line.
  let endsInNewline := pieces.length > 1 && pieces.getLast? == some ""
  let lines := if endsInNewline then pieces.dropLast else pieces
  unless 1 ≤ start && start ≤ stop && stop ≤ lines.length do
    throw s!"lines {start}-{stop} are not lines of the file, which has {lines.length}"
  let new := if suggestion.isEmpty then [] else suggestion.splitOn "\n"
  let out := lines.take (start - 1) ++ new ++ lines.drop stop
  return "\n".intercalate out ++ (if endsInNewline then "\n" else "")

/-- The innermost directory holding `dir` (itself included) with a `lakefile.lean` or a
    `lakefile.toml`: the Lake project a file of `dir` belongs to. -/
partial def findLakeRoot (dir : System.FilePath) : IO (Option System.FilePath) := do
  if (← (dir / "lakefile.lean").pathExists) || (← (dir / "lakefile.toml").pathExists) then
    return some dir
  match dir.parent with
  | some p => if p == dir then return none else findLakeRoot p
  | none => return none

/-- The `LEAN_PATH` of the Lake project at `root`, as far as it is built: its own build's
    `.lake/build/lib/lean` and each package's, the ones that exist. -/
def leanPathOf (root : System.FilePath) : IO (List System.FilePath) := do
  let own := root / ".lake" / "build" / "lib" / "lean"
  let pkgs := root / ".lake" / "packages"
  let mut out := if ← own.isDir then [own] else []
  if ← pkgs.isDir then
    let entries := (← pkgs.readDir).qsort (·.fileName < ·.fileName)
    for e in entries do
      let lib := e.path / ".lake" / "build" / "lib" / "lean"
      if ← lib.isDir then out := out ++ [lib]
  return out

/-- `text` with every occurrence of `old` replaced by `new`. -/
private def replaceAll (text old new : String) : String :=
  new.intercalate (text.splitOn old)

/-- What checking a suggestion came to. -/
inductive TryOutcome where
  /-- It could not be checked, and why. -/
  | cannot (why : String)
  /-- The checker ran: whether it found no error, and what it said. -/
  | checked (ok : Bool) (said : String)
  deriving Repr, BEq

/-- `lean` on `patched`, written into the scratch directory `dir` under `file`'s name, at the
    project `root` with `leanPath`; what it said names the copy as `file`. -/
private def runLean (dir root : System.FilePath) (leanPath : List System.FilePath)
    (file patched : String) : IO TryOutcome := do
  let copy := dir / ((file : System.FilePath).fileName.getD "Suggestion.lean")
  IO.FS.writeFile copy patched
  let out ← try
      IO.Process.output { cmd := "lean", args := #[copy.toString], cwd := root
                          env := #[("LEAN_PATH", some (System.SearchPath.toString leanPath))] }
    catch e => return .cannot s!"`lean` did not run: {e}"
  return .checked (out.exitCode == 0) (replaceAll (out.stdout ++ out.stderr) copy.toString file)

/-- Check `suggestion` for lines `start`..`stop` of `file`: elaborate the patched copy, and answer
    what the checker said, with the copy's path written as `file`'s. An error is a mistake of the
    input: no such file, or no such lines. -/
def checkSuggestion (file : String) (start stop : Nat) (suggestion : String) :
    IO (Except String TryOutcome) := do
  let path : System.FilePath := file
  unless ← path.pathExists do return .error s!"{file} does not exist"
  let patched ← match applySuggestion (← IO.FS.readFile path) start stop suggestion with
    | .ok p => pure p
    | .error e => return .error s!"{file}: {e}"
  let abs ← IO.FS.realPath path
  let some root ← findLakeRoot (abs.parent.getD ".")
    | return .ok (.cannot s!"{file} is in no Lake project, and no other checker is known")
  let leanPath ← leanPathOf root
  if leanPath.isEmpty then
    return .ok (.cannot s!"{root} has no build (.lake/build/lib/lean, nor a package's): run \
`lake exe cache get` (Mathlib, and a project depending on it) or `lake build` there first, if the \
checkout may be written")
  let dir ← IO.FS.createTempDir
  try .ok <$> runLean dir root leanPath file patched finally IO.FS.removeDirAll dir

/-- `agent try-suggestion`: check the suggestion in `suggestionPath` (`-` for standard input) and
    print what the checker said. Exits 0 when it found no error, 1 when it did (or when the input
    is wrong), and 2 when it cannot check: no Lake project, no build, no `lean`. -/
def trySuggestion (file : String) (start stop : Nat) (suggestionPath : String) : IO UInt32 := do
  let suggestion ← if suggestionPath == "-" then (← IO.getStdin).readToEnd
    else IO.FS.readFile suggestionPath
  -- A suggestion holds no newline after its last line, which an editor's file does.
  let suggestion := (suggestion.dropSuffix "\n").toString
  match ← checkSuggestion file start stop suggestion with
  | .error e => fail e
  | .ok (.cannot why) =>
    IO.eprintln s!"cannot check: {why}; submit the suggestion marked \"Untested.\""
    return 2
  | .ok (.checked ok said) =>
    IO.print said
    (← IO.getStdout).flush
    let shift : Int := (if suggestion.isEmpty then 0 else (suggestion.splitOn "\n").length) -
      ((stop + 1 - start : Nat) : Int)
    if shift != 0 then
      IO.eprintln s!"note: the messages number the patched file: line {stop + 1} of {file} is \
its line {(stop + 1 : Int) + shift}"
    if ok then
      IO.eprintln s!"{file}: no errors with the suggestion for lines {start}-{stop}"
      return 0
    return 1

/-- `agent try-suggestion`'s flags: `--start <n> --end <m> --suggestion <file>`. -/
def trySuggestionFlags : List String → Option (Nat × Nat × String)
  | ["--start", a, "--end", b, "--suggestion", s] => do
    let a ← a.toNat?
    let b ← b.toNat?
    return (a, b, s)
  | _ => none

/-- `["--job", id]`: the trailing flag every subcommand requires, since the platform answers only
    a request that names its job. -/
def jobFlag : List String → Option (Option String)
  | ["--job", id] => some (some id)
  | _ => none

/-- `agent diff`'s flags: `--job <id>`, after `--since <sha>` for an incremental re-review's diff of
    the changes since its previous review. -/
def diffFlags : List String → Option (Option String × Option String)
  | ["--since", sha, "--job", id] => some (some sha, some id)
  | ["--job", id] => some (none, some id)
  | _ => none

end DiffReviewer.Agent