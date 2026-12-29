import DiffReviewer.Types
import DiffReviewer.Edit
import DiffReviewer.Http
import DiffReviewer.Outcome
import Lean.Data.Json

open Lean (Json)

/-!
# The agent's side: `diff-reviewer agent show|diff|reference|submit|proposal|try-…`

What a reviewing agent runs inside its orchestra sandbox. `agent try-suggestion` checks a
suggestion where the agent runs, and `agent try-lean` a scratch file (see their sections); each
other subcommand is one request to the platform's agent API
(`/api/agent/v1/repos/{owner}/{name}/pulls/{pr}…`), made with curl so that it goes through the
proxy and CA bundle the sandbox is set up with. `agent proposal show|submit` are a rubric
proposal's, of the repository and the job (`/api/agent/v1/repos/{owner}/{name}/proposals/{jobId}`):
the job is in the path, so `--job` is required.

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
  -- What the agent says of the operator's earlier comments, when `agent show` printed any: the
  -- platform checks each entry against them.
  match j.getObjVal? "previousComments" with
  | .error _ | .ok .null | .ok (.arr _) => pure ()
  | .ok _ => throw "\"previousComments\" must be an array of {\"id\", \"addressed\", \"note\"}"
  -- Its replies to the operator's notes, when `agent show` gave any: the platform checks each.
  match j.getObjVal? "noteReplies" with
  | .error _ | .ok .null | .ok (.arr _) => pure ()
  | .ok _ => throw "\"noteReplies\" must be an array of {\"note\", \"body\"}"
  -- Its notes for the operator: the platform checks each, anchors against the diff.
  match j.getObjVal? "notes" with
  | .error _ | .ok .null | .ok (.arr _) => pure ()
  | .ok _ => throw "\"notes\" must be an array of {\"body\", \"anchor\"}"
  -- What the review proposes to do after its post, from the presets `agent show` listed.
  match j.getObjVal? "actions" with
  | .error _ | .ok .null | .ok (.arr _) => pure ()
  | .ok _ => throw "\"actions\" must be an array of {\"preset\": id}"
  for k in ["review", "edit"] do
    if let .ok inner := j.getObjVal? k then
      for f in ["noteReplies", "notes", "actions"] do
        if (inner.getObjVal? f).isOk then
          throw s!"\"{f}\" is inside \"{k}\": put `{f}` beside `{k}`"
  -- The editor of a fan-out submits an edit in place of a review; the platform, which has the
  -- merged review, checks it against that.
  let edit := ((j.getObjVal? "edit").toOption).filter (!· matches .null)
  if let some edit := edit then
    let _ ← (Edit.Submission.ofJson edit).mapError (s!"\"edit\": " ++ ·)
    return j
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
    (job : Option String) (summary := false) (onOk : Http.Response → IO Unit := fun _ => pure ()) :
    IO UInt32 := do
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
      onOk r
      return 0
    fail s!"the platform answered {r.status}: {shown}"

/-! ## Reporting what the checks came to

`agent fetch-build`, `agent try-suggestion` and `agent try-lean` report their outcome to the
platform (`DiffReviewer.Outcome`) for the job `agent show` last showed: `agent show` keeps which
job that is, and its head repository, in `~/.cache/diff-reviewer/job.json` (`JobContext`). The
report is sent quietly — nothing of it, nor of the answer, is printed — within `reportTimeout`, and
tried again on a failure of the network or of the platform (`5xx`), `reportAttempts` times in all.
No job shown, or an older platform (`404`), is ignored; a report of the build or of a suggestion's
check that is still not kept is said in a warning, since the review's page then shows the
suggestion as not checked (`reportWarning`). -/

/-- The job `agent show` last showed. -/
structure JobContext where
  slug : String
  pr : String
  job : Option String
  headRepo : Option String := none
  /-- The commit the pull request is based on, as `agent show` named it: what `agent fetch-build`
      takes the pull request's changes from. -/
  baseSha : Option String := none
  deriving Repr, BEq

def JobContext.toJson (c : JobContext) : Json :=
  .mkObj [("slug", c.slug), ("pr", c.pr), ("job", (c.job.map Json.str).getD .null),
          ("headRepo", (c.headRepo.map Json.str).getD .null),
          ("baseSha", (c.baseSha.map Json.str).getD .null)]

def JobContext.ofJson (j : Json) : Except String JobContext := do
  return { slug := ← j.getObjValAs? String "slug", pr := ← j.getObjValAs? String "pr"
           job := (j.getObjValAs? String "job").toOption
           headRepo := (j.getObjValAs? String "headRepo").toOption
           baseSha := (j.getObjValAs? String "baseSha").toOption }

/-- Where `agent show` keeps the job it showed, in `home`. -/
def jobContextPath (home : System.FilePath) : System.FilePath :=
  home / ".cache" / "diff-reviewer" / "job.json"

/-- The job `agent show` last showed, when it is recorded. -/
def readJobContext : IO (Option JobContext) := do
  let some home ← IO.getEnv "HOME" | return none
  let p := jobContextPath home
  try
    unless ← p.pathExists do return none
    return (Json.parse (← IO.FS.readFile p) >>= JobContext.ofJson).toOption
  catch _ => return none

/-- Seconds a report may take before it is given up. -/
def reportTimeout : Nat := 15

/-- The request that reports `r` for the job `ctx` names, with the configuration `cfg`; none
    where `ctx` does not name a pull request. -/
def outcomeRequest (cfg : Config) (ctx : JobContext) (r : Outcome.Report) :
    Option Http.Request := do
  let (owner, name) ← splitSlug ctx.slug
  let _ ← ctx.pr.toNat?
  let headers := [("Authorization", s!"Bearer {cfg.token}"), ("Accept", "application/json"),
    ("Content-Type", "application/json")] ++
    (ctx.job.map (fun j => ("X-Diff-Reviewer-Job", j))).toList
  let url := s!"{cfg.url}/api/agent/v1/repos/{owner}/{name}/pulls/{ctx.pr}/outcomes"
  return { method := "POST", url, headers, body := some r.toJson.compress, timeout := reportTimeout
           maxBytes := some 65536 }

/-- How many times a report is tried, at most. -/
def reportAttempts : Nat := 3

/-- What is said when report `r` could not be kept, and why: nothing for `try-lean`'s, which no
    suggestion's status reads. -/
def reportWarning (r : Outcome.Report) (why : String) : Option String :=
  if r.kind == .tryLean then none
  else some s!"warning: the platform did not record this {r.kind} ({why}); the review's page may \
show the suggestion as not checked: run it again before you submit"

/-- Send report `r` for the job `agent show` last showed with `send`, quietly: tried again on a
    failure of the network or a `5xx`, `reportAttempts` times in all, `pause` ms apart (times the
    attempt); a `2xx` or a `404` (an older platform, no job being run) ends it. Answers why it was
    not kept, if it was not. -/
def sendReport (send : Http.Request → IO (Except Http.Failure Http.Response)) (req : Http.Request)
    (pause : Nat := 1000) : IO (Option String) := do
  let mut why := "not sent"
  for attempt in [0:reportAttempts] do
    if attempt > 0 then IO.sleep (pause * attempt).toUInt32
    match ← (try send req catch e => pure (.error (.noAnswer (toString e) 0))) with
    | .ok resp =>
      if (200 ≤ resp.status && resp.status < 300) || resp.status == 404 then return none
      why := s!"it answered {resp.status}"
      unless resp.status ≥ 500 do return some why
    | .error e => why := e.message
  return some why

/-- Report `r` for the job `agent show` last showed (`sendReport`); a report of the build or of a
    suggestion's check that was not kept is warned of on standard error (`reportWarning`). -/
def reportOutcome (r : Outcome.Report) : IO Unit := do
  try
    let some ctx ← readJobContext | return
    let .ok cfg ← loadConfig | return
    let some req := outcomeRequest cfg ctx r | return
    if let some why ← sendReport Http.send req then
      if let some w := reportWarning r why then IO.eprintln w
  catch _ => pure ()

def showPull (slug pr : String) (job : Option String := none) : IO UInt32 :=
  call "GET" slug pr "" none true job (onOk := fun r => do
    -- Which job this is, for the reports of `fetch-build` and `try-suggestion`: never in the way.
    try
      let some home ← IO.getEnv "HOME" | return
      let shown := (Json.parse r.body).toOption
      let headRepo := shown.bind (·.getObjValAs? String "headRepo" |>.toOption)
      let baseSha := shown.bind (·.getObjValAs? String "baseSha" |>.toOption)
      let p := jobContextPath home
      if let some d := p.parent then IO.FS.createDirAll d
      IO.FS.writeFile p ({ slug, pr, job, headRepo, baseSha } : JobContext).toJson.compress
    catch _ => pure ())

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

/-- Print reference `name` of the rubric the review is by, as markdown. -/
def printReference (slug pr name : String) (job : Option String := none) : IO UInt32 := do
  -- Never `.` or `..`, which would leave the route, nor anything else a file name of the rubrics
  -- directory cannot start with.
  unless !name.isEmpty && !name.startsWith "." &&
      name.all (fun c => c.isAlphanum || c == '-' || c == '_' || c == '.') do
    return ← fail s!"'{name}' is not a reference's name"
  call "GET" slug pr s!"/references/{name}" none false job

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
scratch directory, never to the checkout, and elaborated as the repository would. Elaborating a
Lean file runs its code — `#eval`, `run_cmd`, any `IO` — and the file is the pull request
author's, so `lean` runs only in a bubblewrap sandbox, never outside one:

- every namespace of its own (`--unshare-all`): no network, and a pid namespace of its own, which
  the kernel empties when the sandbox ends, and whose `/proc` shows the sandbox alone — where
  bubblewrap cannot mount a `/proc` of its own (in a container it often cannot), the machine's is
  bound read-only instead (`ProcMode`): the sandbox then sees the processes and their command
  lines, but never signals them, reads their environments or memory, or traces them;
- started from an empty environment (`env -i`, then `--clearenv`), with only `PATH`, `LEAN_PATH`,
  `HOME` (a tmpfs), `ELAN_HOME` and `LANG` set: none of the agent's tokens. bubblewrap reads its
  options from standard input (`--args 0`), not from its command line, which every process of the
  machine can read: nothing of the environment it sets is ever in an argument list;
- the system's libraries, the toolchain, the checkout and its build bound read-only, and the
  scratch directory the only writable path; nothing else of the machine — no `$HOME`. A build
  entry is a link the pull request may have committed: one leading out of the checkout is bound
  only inside the operator's cache roots (`cacheRoots`), and any other is refused;
- its output kept to 64 KiB, without control characters;
- killed after a bound (`--timeout`, 300 s by default), and with the command
  (`--die-with-parent`).

Where bubblewrap is missing or cannot make its namespaces (an unprivileged container often cannot),
nothing is run: the suggestion cannot be checked here, and says so. With no network inside, the
toolchain is the one the project pins and must be installed already; `lean` is run directly, not
through elan, which would fetch one. For a Lake project `LEAN_PATH` is the checkout's build, as
`lake env` sets it — but not through `lake env`, which elaborates a `lakefile.lean` into `.lake/`
and may fetch missing packages. A checkout with no build is reported, not built.

The patched file's errors are the suggestion's only where the file has none without it. So where
the patched file has errors, the file as it is is elaborated too, in the same sandbox and for the
same time: errors there mean the checkout's build lacks or has stale object files for what the file
imports — a cache of the base branch, without the modules the pull request adds or changes — or
that the file is broken already, and either way nothing is said of the suggestion; for a file
broken already, the patched file's first errors are shown beside its own. A clean suggestion costs
one run, one with errors two: at worst about twice the time limit. -/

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

/-- The words that begin a declaration, after its modifiers. -/
def declarationKeywords : List String :=
  ["theorem", "lemma", "def", "instance", "example", "abbrev", "structure", "class", "inductive",
   "coinductive", "opaque", "axiom", "irreducible_def", "alias", "notation", "infix", "infixl",
   "infixr", "prefix", "postfix", "macro", "macro_rules", "syntax", "elab", "elab_rules",
   "initialize", "builtin_initialize", "simproc", "dsimproc", "register_option", "add_decl_doc"]

/-- The modifiers a declaration may begin with. -/
def declarationModifiers : List String :=
  ["private", "protected", "noncomputable", "nonrec", "partial", "unsafe", "public", "meta",
   "scoped", "local"]

/-- The first words of unindented lines that go on with a declaration rather than begin a command:
    a match arm, `where`, what ends a recursive definition, `deriving`, closing brackets. -/
def continuationWords : List String :=
  ["|", "where", "termination_by", "decreasing_by", "deriving", "with", ")", "]", "}", "⟩", ":=",
   "·"]

/-- The first words of commands that are no declaration: lines under one are in none. -/
def commandWords : List String :=
  ["namespace", "section", "end", "open", "variable", "variables", "universe", "universes",
   "import", "set_option", "attribute", "export", "include", "omit", "module", "prelude",
   "suppress_compilation", "assert_not_exists", "library_note", "mutual"]

/-- The words of `line`, split at whitespace. -/
private def wordsOf (line : String) : List String :=
  (line.split Char.isWhitespace).toList.map (·.toString) |>.filter (!·.isEmpty)

/-- Whether `line` begins a declaration: unindented, its attributes (`@[…]`, on the line) and
    modifiers, then a declaration's keyword. -/
def beginsDeclaration (line : String) : Bool := Id.run do
  if line.isEmpty || (line.front).isWhitespace then return false
  let mut rest := line
  -- Attributes on the same line: `@[simp] theorem …`.
  while rest.startsWith "@[" do
    match rest.splitOn "]" with
    | _ :: after :: more => rest := ("]".intercalate (after :: more)).trimAsciiStart.toString
    | _ => return false
  match (wordsOf rest).dropWhile declarationModifiers.contains with
  | w :: _ => return declarationKeywords.contains w
  | [] => return false

/-- Whether `line` is a command scoped to the declaration after it: `open … in`,
    `set_option … in`, `attribute […] … in`, `variable … in`, `include … in`, `omit … in`. -/
def scopesNext (line : String) : Bool :=
  let t := line.trimAsciiEnd.toString
  !line.isEmpty && !(line.front).isWhitespace && t.endsWith " in" &&
    ["open", "set_option", "attribute", "variable", "include", "omit"].contains
      ((wordsOf t).headD "")

/-- Where `try-suggestion --with` inserts its helper into `contents` for lines from `start` (from
    1), as a line number from 1. Upward from line `start`, over indented and blank lines, comments
    and unindented lines that go on with a declaration (`continuationWords`), to the first
    unindented line of another kind:

    - one that begins a declaration (`beginsDeclaration`): before its head — the attribute lines
      right above it (`@[…]`, over several lines too), then a doc comment (`/-- … -/`) ending right
      above those, and the commands scoped to it (`open … in`, `scopesNext`) above;
    - a command that is no declaration (`commandWords`: `namespace`, `open`, `variable` …): the
      lines are in none, and it goes right above line `start`;
    - any other: above that line, the top-level block the lines are in. -/
def helperLine (contents : String) (start : Nat) : Nat := Id.run do
  let lines := (contents.splitOn "\n").toArray
  let line (k : Nat) : String := lines[k - 1]?.getD ""
  let unindented (l : String) : Bool := !l.isEmpty && !(l.front).isWhitespace
  let mut k := start
  let mut head : Option Nat := none
  while k ≥ 1 do
    let l := line k
    let t := l.trimAscii.toString
    -- A comment above: skip it whole, from its end up to its start.
    if t.endsWith "-/" && !(t.startsWith "/-") then
      let mut j := k
      while j ≥ 1 && !((line j).trimAsciiStart.toString.startsWith "/-") do j := j - 1
      k := if j ≥ 1 then j - 1 else 0
      continue
    if !unindented l || t.startsWith "--" || t.startsWith "/-" ||
        continuationWords.contains ((wordsOf t).headD "") then
      k := k - 1
      continue
    if beginsDeclaration l then head := some k
    else if commandWords.contains ((wordsOf t).headD "") && !scopesNext l then return start
    else return k
    break
  let some h := head | return start
  -- The head: attributes, then one doc comment ending right above them, then `… in` commands.
  let mut top := h
  -- Attribute lines, each on its own or over several (`@[simp,\n  norm_cast]`).
  let mut moved := true
  while moved do
    moved := false
    if top ≥ 2 then
      if (line (top - 1)).startsWith "@[" then
        top := top - 1
        moved := true
      else if !(line (top - 1)).isEmpty && !unindented (line (top - 1)) then
        let mut j := top - 1
        while j ≥ 1 && !(line j).isEmpty && !unindented (line j) do j := j - 1
        if j ≥ 1 && (line j).startsWith "@[" then
          top := j
          moved := true
  -- A doc comment ending right above them; a plain comment is not the declaration's.
  if top ≥ 2 && (line (top - 1)).trimAsciiEnd.toString.endsWith "-/" then
    let mut j := top - 1
    while j ≥ 1 && !((line j).trimAsciiStart.toString.startsWith "/-") do j := j - 1
    if j ≥ 1 && (line j).trimAsciiStart.toString.startsWith "/--" then top := j
  while top ≥ 2 && scopesNext (line (top - 1)) do top := top - 1
  return top

/-- `contents` with `helper` (`Outcome.normaliseHelper`d) inserted before line `at_` (from 1), and
    a blank line after it; and how many lines that adds. -/
def insertHelper (contents : String) (at_ : Nat) (helper : String) : String × Nat :=
  let lines := contents.splitOn "\n"
  let added := (Outcome.normaliseHelper helper).splitOn "\n" ++ [""]
  ("\n".intercalate (lines.take (at_ - 1) ++ added ++ lines.drop (at_ - 1)), added.length)

/-- Where a line of a checked copy of a file came from: the file's own line, a line of the
    suggestion, or of the helper (`--with`), each from 1. -/
inductive LineSource where
  | own (line : Nat)
  | suggestion (line : Nat)
  | helper (line : Nat)
  deriving Repr, BEq

/-- How the lines of a checked copy map to the file's: the helper's `added` lines inserted before
    the file's line `at_`, when there is one; and, in the patched copy, lines `start`..`stop`
    replaced by the suggestion's `lines`. -/
structure LineMap where
  helper : Option (Nat × Nat) := none
  replaced : Option (Nat × Nat × Nat) := none

/-- Where line `n` of the copy `m` maps came from. The helper is inserted above the suggestion's
    lines, so its place is the same in either numbering. -/
def LineMap.source (m : LineMap) (n : Nat) : LineSource := Id.run do
  let mut p := n
  if let some (at_, added) := m.helper then
    if n ≥ at_ && n < at_ + added then return .helper (n - at_ + 1)
    if n ≥ at_ + added then p := n - added
  match m.replaced with
  | some (start, stop, k) =>
    if p < start then return .own p
    if p < start + k then return .suggestion (p - start + 1)
    return .own (p - k + (stop + 1 - start))
  | none => return .own p

/-- `said`, `lean`'s output on a copy of `file`, each message's place (`{file}:{line}:{col}:`)
    the file's own line: for a line of the suggestion, the line it begins at and on (`start`, …),
    marked `(suggestion line {i})` after the place; for one of the helper, the line it was inserted
    before, marked `(lemma line {i})`. -/
def mapLines (m : LineMap) (file said : String) : String :=
  if m.helper.isNone && m.replaced.isNone then said else
  "\n".intercalate ((said.splitOn "\n").map fun l => Id.run do
    let pre := s!"{file}:"
    unless l.startsWith pre do return l
    let rest := (l.drop pre.length).toString
    let digits := rest.takeWhile Char.isDigit |>.toString
    let some n := digits.toNat? | return l
    let after := (rest.drop digits.length).toString
    unless after.startsWith ":" do return l
    -- The column, when there is one, stays with the place.
    let afterLine := (after.drop 1).toString
    let col := afterLine.takeWhile Char.isDigit |>.toString
    let (place, tail) := if !col.isEmpty && (afterLine.drop col.length).startsWith ":" then
        (s!":{col}:", (afterLine.drop (col.length + 1)).toString)
      else (":", afterLine)
    let (line, mark) := match m.source n with
      | .own k => (k, "")
      | .suggestion i =>
        let start := match m.replaced with
          | some (start, _, _) => start
          | none => n
        (start + i - 1, s!" (suggestion line {i})")
      | .helper i =>
        let at_ := match m.helper with
          | some (at_, _) => at_
          | none => n
        (at_, s!" (lemma line {i})")
    return pre ++ toString line ++ place ++ mark ++ tail)

/-- Whether `text` has one of `words` as a token, its `--` comments left out: `sorry` in a
    suggestion, `axiom` in a helper. -/
def hasToken (text : String) (words : List String) : Bool :=
  (text.splitOn "\n").any fun l =>
    let code := (l.splitOn "--").headD ""
    let tokens := code.split (fun c => !(c.isAlphanum || c == '_' || c == '\'' || c == '!' ||
      c == '?')) |>.toList.map (·.toString)
    tokens.any words.contains

/-- Why a check of a suggestion with `helper` is no proof, before `lean` runs: the suggestion or the
    helper uses `sorry` or `admit`, or the helper states an `axiom`. -/
def unsound (suggestion : String) (helper : Option String) : Option String :=
  if hasToken suggestion ["sorry", "admit"] then
    some "the suggestion uses `sorry` or `admit`: it proves nothing"
  else match helper with
    | some h =>
      if hasToken h ["sorry", "admit"] then
        some "the lemma (`--with`) uses `sorry` or `admit`: it proves nothing"
      else if hasToken h ["axiom"] then
        some "the lemma (`--with`) states an `axiom`: it proves nothing"
      else none
    | none => none

/-- Whether `lean`'s output `said`, its places mapped (`mapLines`), says a declaration of the
    suggestion or of the helper uses `sorry`. -/
def usesSorry (file said : String) : Bool :=
  (said.splitOn "\n").any fun l =>
    l.startsWith s!"{file}:" &&
      ((l.splitOn ": (suggestion line ").length > 1 || (l.splitOn ": (lemma line ").length > 1) &&
      ((l.splitOn "declaration uses 'sorry'").length > 1 ||
        (l.splitOn "declaration uses `sorry`").length > 1)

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

/-- The directory elan keeps toolchain `name` in (a `lean-toolchain` line): `/` written `--` and
    `:` written `---`, a bare version being `leanprover/lean4`'s. -/
def toolchainDirName (name : String) : String :=
  let full := if name.contains '/' then name else s!"leanprover/lean4:{name}"
  "---".intercalate ((full.splitOn ":").map fun part => "--".intercalate (part.splitOn "/"))

/-- Whether `name`, a `lean-toolchain` line the pull request wrote, names a toolchain and nothing
    else: letters, digits and `.-_+:/`, no part `.` or `..`, so that its directory is one of elan's
    toolchains, never elan's home or a path out of it. -/
def toolchainNameOk (name : String) : Bool :=
  !name.isEmpty && name.length ≤ 200 &&
  name.toList.all (fun c => c.isAlphanum || ".-_+:/".toList.contains c) &&
  !(toolchainDirName name).startsWith "." &&
  (name.splitOn "/" |>.all fun p => (p.splitOn ":").all (fun q => q != "." && q != ".."))

/-- The toolchain the project at `root` pins, by name. Its `lean-toolchain` is the pull request's:
    read only where it lies in the checkout, and named back only when it is a toolchain's name. -/
def pinnedToolchainName (root : System.FilePath) : IO (Except String String) := do
  let file := root / "lean-toolchain"
  unless ← file.pathExists do return .error s!"{root} has no lean-toolchain"
  unless (← IO.FS.realPath file).toString.startsWith (root.toString ++ "/") do
    return .error s!"{file} links out of the checkout"
  let name := (← IO.FS.readFile file).trimAscii.toString
  unless toolchainNameOk name do return .error s!"{file} does not name a toolchain"
  return .ok name

/-- elan's home: `ELAN_HOME`, or else `~/.elan`. -/
def elanHome : IO System.FilePath := do
  match ← IO.getEnv "ELAN_HOME" with
  | some h => pure (System.FilePath.mk h)
  | none => pure (System.FilePath.mk ((← IO.getEnv "HOME").getD "/") / ".elan")

/-- Where elan keeps toolchain `name` (one `toolchainNameOk` accepts). -/
def toolchainDir (elan : System.FilePath) (name : String) : System.FilePath :=
  elan / "toolchains" / toolchainDirName name

/-- The installed toolchain the project at `root` pins, or why there is none to run
    (`pinnedToolchainName`). -/
def pinnedToolchain (root : System.FilePath) : IO (Except String System.FilePath) := do
  let name ← match ← pinnedToolchainName root with
    | .ok n => pure n
    | .error e => return .error e
  let dir := toolchainDir (← elanHome) name
  unless ← (dir / "bin" / "lean").pathExists do
    return .error s!"the toolchain {name} is not installed ({dir}), and there is no network in \
the sandbox to fetch it"
  return .ok (← IO.FS.realPath dir)

/-- Where a build may lie outside the checkout, as the operator says: the directories of
    `DIFF_REVIEWER_LEAN_CACHE_ROOTS` (`:`-separated), or else `/lean-cache`, orchestra's shared
    Lean cache. Never anything the pull request controls. -/
def cacheRoots : IO (List System.FilePath) := do
  let roots := match ← IO.getEnv "DIFF_REVIEWER_LEAN_CACHE_ROOTS" with
    | some v => (v.splitOn ":").filter fun (r : String) => !r.isEmpty
    | none => ["/lean-cache"]
  let mut out := []
  for r in roots do
    let p := System.FilePath.mk r
    -- Absolute only, and as it really is: a relative root would be the checkout's.
    if p.isAbsolute && (← p.pathExists) then out := out ++ [← IO.FS.realPath p]
  return out

/-- Whether `p` is `dir` or lies under it. -/
def isUnder (p dir : System.FilePath) : Bool :=
  p == dir || p.toString.startsWith ((dir.toString.dropEndWhile (· == '/')).toString ++ "/")

/-- The build entries of `leanPath` as they really are, and those of them outside `root` to bind:
    an entry is a link the pull request may have committed, so one that leads out of the checkout
    is taken only into one of `roots`, the operator's caches; any other is refused, naming it. -/
def resolveBuild (root : System.FilePath) (leanPath roots : List System.FilePath) :
    IO (Except String (List System.FilePath × List System.FilePath)) := do
  let mut real := []
  let mut outside := []
  for p in leanPath do
    let r ← IO.FS.realPath p
    real := real ++ [r]
    unless isUnder r root do
      unless roots.any (isUnder r ·) do
        return .error s!"cannot check safely here: {p} leads out of the checkout to {r}, which \
is in no Lean cache root ({", ".intercalate (roots.map (·.toString))}; \
DIFF_REVIEWER_LEAN_CACHE_ROOTS)"
      outside := outside ++ [r]
  return .ok (real, outside)

/-- `text` with every occurrence of `old` replaced by `new`. -/
private def replaceAll (text old new : String) : String :=
  new.intercalate (text.splitOn old)

/-- What checking a suggestion came to. -/
inductive TryOutcome where
  /-- It could not be checked, and why. -/
  | cannot (why : String)
  /-- The checker ran: whether it found no error, and what it said. -/
  | checked (ok : Bool) (said : String)
  /-- The file has errors without the suggestion too — the build lacks what it imports, or it was
      broken already — so the patched file's cannot be told the suggestion's: why, the first of
      the file's own errors, and where it was broken already, the first of the patched file's, for
      the agent to see whether the suggestion added any (empty otherwise). -/
  | unchecked (why : String) (errors : String) (withSuggestion : String := "")
  deriving Repr, BEq

/-- Where the agent image keeps the shim that `ProcMode.host` preloads (`docker/shim/procself.c`):
    it has `lean` and `lake`, which find themselves through `/proc/<getpid()>/exe`, read their own
    `/proc/self/exe` instead. -/
def procSelfShim : System.FilePath := "/usr/local/lib/diff-reviewer/libprocself.so"

/-- How the sandbox gets its `/proc`. Either way the sandbox has a pid namespace of its own, so
    that the kernel kills everything in it when its first process ends. -/
inductive ProcMode where
  /-- A procfs of the sandbox's own pid namespace (`--proc /proc`): its own processes alone. -/
  | fresh
  /-- The machine's, bound read-only (`--ro-bind /proc /proc`), where bubblewrap cannot mount one
      — in a container, as a rule. There `/proc/<pid>` is numbered as the machine numbers
      processes, not as the sandbox does, so `lean` and `lake`, which find themselves through
      `/proc/<getpid()>/exe`, are given `procSelfShim` (`LD_PRELOAD`): it is what makes them run,
      nothing else, and a process that drops it breaks only itself. The sandbox sees the other
      processes and their command lines, but cannot signal them (they have no pid in its
      namespace), nor read their environments or memory, nor trace them (it is of a user
      namespace of its own). `shim` is the shim's path outside; inside it is `/run/procself.so`. -/
  | host (shim : System.FilePath := procSelfShim)
  deriving Repr, BEq

def ProcMode.args : ProcMode → Array String
  | .fresh => #["--proc", "/proc"]
  | .host shim => #["--ro-bind", "/proc", "/proc", "--ro-bind", shim.toString, "/run/procself.so",
      "--setenv", "LD_PRELOAD", "/run/procself.so"]

/-- What a sandbox is given: what it reads and writes, its environment, where it starts, and
    whether it has the network. -/
structure Sandbox where
  /-- Bound read-only where they lie. -/
  readOnly : List System.FilePath := []
  /-- Files of the machine bound read-only where they exist (`--ro-bind-try`). -/
  readOnlyTry : List String := []
  /-- Bound writable where they lie: the only paths the sandbox writes, besides its `/tmp` and
      `/home/sandbox`, which are its own and go with it. -/
  writable : List System.FilePath := []
  /-- The whole environment. -/
  env : List (String × String) := []
  chdir : System.FilePath
  /-- Whether the network namespace is the machine's (`--share-net`); none of its own otherwise,
      and so no network. -/
  network : Bool := false
  proc : ProcMode := .fresh

/-- The `bwrap` options of `s`, the command left out: bubblewrap reads them from its standard
    input (`runBounded`). -/
def Sandbox.args (s : Sandbox) : Array String :=
  let ro (p : System.FilePath) : Array String := #["--ro-bind", p.toString, p.toString]
  #["--unshare-all", "--unshare-user"] ++ (if s.network then #["--share-net"] else #[]) ++
  -- `--disable-userns` writes `/proc/sys`, which the machine's `/proc`, read-only, refuses. A
  -- namespace made inside is still inside the sandbox's pid namespace, and goes with it.
  (if s.proc matches .fresh then #["--disable-userns"] else #[]) ++
  #["--die-with-parent", "--new-session", "--clearenv"] ++
  ((#["/usr", "/bin", "/lib", "/lib64", "/etc/ld.so.cache"] ++ s.readOnlyTry.toArray).flatMap
    fun p => #["--ro-bind-try", p, p]) ++
  #["--dev", "/dev"] ++ s.proc.args ++ #["--tmpfs", "/tmp", "--tmpfs", "/home/sandbox"] ++
  s.readOnly.toArray.flatMap ro ++
  s.writable.toArray.flatMap (fun p => #["--bind", p.toString, p.toString]) ++
  s.env.toArray.flatMap (fun (k, v) => #["--setenv", k, v]) ++
  #["--chdir", s.chdir.toString]

/-- The `bwrap` options that run `lean` in the sandbox: `root` (the project) and `readable` (its
    build, where it lies outside `root`) bound read-only, `scratch` writable, no network, and the
    environment `env` alone. -/
def sandboxArgs (toolchain root scratch : System.FilePath) (readable : List System.FilePath)
    (env : List (String × String)) (proc : ProcMode := .fresh) : Array String :=
  Sandbox.args { readOnly := [toolchain, root] ++ readable, writable := [scratch], env
                 chdir := root, proc }

/-- `bwrap` on the `PATH`, if it is there. -/
def findBwrap : IO (Option System.FilePath) := do
  for dir in ((← IO.getEnv "PATH").getD "").splitOn ":" do
    unless dir.isEmpty do
      let p := System.FilePath.mk dir / "bwrap"
      if ← p.pathExists then return some p
  return none

/-- The most of `lean`'s output kept and printed, in bytes. -/
def maxOutput : Nat := 65536

/-- Read `h` to its end, keeping its first `cap` bytes and discarding the rest as it comes; with
    whether anything was discarded. -/
partial def readCapped (h : IO.FS.Handle) (cap : Nat) (acc : ByteArray := .empty)
    (over : Bool := false) : IO (ByteArray × Bool) := do
  let chunk ← h.read 65536
  if chunk.isEmpty then return (acc, over)
  let room := cap - acc.size
  if room == 0 then return ← readCapped h cap acc true
  readCapped h cap (acc ++ chunk.extract 0 (min room chunk.size)) (over || chunk.size > room)

/-- `bytes` as text, for a person or an agent to read: invalid UTF-8 (a character cut by the cap
    above all) as `?`, and no control character but newline and tab. -/
def printable (bytes : ByteArray) : String :=
  let text := match String.fromUTF8? bytes with
    | some t => t
    | none =>
      -- Cut at the cap: drop the bytes of the last character, and failing that, keep ASCII.
      let tries := (List.range 4).filterMap fun k =>
        String.fromUTF8? (bytes.extract 0 (bytes.size - (k + 1)))
      tries.head?.getD (String.ofList (bytes.toList.map fun (b : UInt8) =>
        if b.toNat < 128 then Char.ofNat b.toNat else '?'))
  String.ofList (text.toList.filter fun c =>
    c == '\n' || c == '\t' || !(c.toNat < 32 || (127 ≤ c.toNat && c.toNat < 160)))

/-- `args` as `bwrap --args` reads them: each ended by a NUL. -/
def nulSeparated (args : Array String) : ByteArray :=
  args.foldl (fun acc a => acc ++ a.toUTF8 ++ ByteArray.mk #[0]) .empty

/-- Write `bytes` to `child`'s standard input and close it: the handle goes when this returns. -/
private def feed (child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .piped })
    (bytes : ByteArray) :
    IO (IO.Process.Child { stdin := .null, stdout := .piped, stderr := .piped }) := do
  let (stdin, child) ← child.takeStdin
  stdin.write bytes
  stdin.flush
  return child

/-- Wait for `t` for at most `ms`. -/
private def waitFor (t : Task (Except IO.Error α)) (ms : Nat) : IO (Option α) := do
  let deadline := (← IO.monoMsNow) + ms
  repeat
    if ← IO.hasFinished t then return t.get.toOption
    if (← IO.monoMsNow) ≥ deadline then return none
    IO.sleep 20
  return none

/-- How long the output is read after the sandbox is gone, in milliseconds. -/
def outputGraceMs : Nat := 2000

/-- Run `cmd` in a sandbox of `bwrap` with options `args`, from an empty environment (`env -i`) —
    the outer one only adds `outerEnv`, which the sandbox never sees — for at most `limitMs`: its
    output, or `none` once killed for the time. The options go to bubblewrap on its standard input
    (`--args 0`), so that what they set — the environment above all — is in no process's command
    line; the command line is `env -i bwrap --args 0 -- cmd…`.

    The sandbox has a pid namespace of its own (`Sandbox.args`), whose first process is
    bubblewrap's: when the command ends, it ends, and when it ends — or bubblewrap is killed for
    the time, which `--die-with-parent` passes on — the kernel kills every process left in the
    namespace, detached or not. The output is then read for `outputGraceMs` at most. Each stream
    is kept to `maxOutput` bytes (`readCapped`), and the output says `… (truncated)` where it was
    cut. -/
def runBounded (bwrap : System.FilePath) (args : Array String) (cmd : Array String)
    (limitMs : Nat) (outerEnv : Array (String × Option String) := #[]) :
    IO (Option IO.Process.Output) := do
  let deadline := (← IO.monoMsNow) + limitMs
  let child ← IO.Process.spawn { cmd := "env"
                                 args := #["-i", bwrap.toString, "--args", "0", "--"] ++ cmd
                                 env := outerEnv, cwd := some "/"
                                 stdin := .piped, stdout := .piped, stderr := .piped }
  let child ← feed child (nulSeparated args)
  let out ← IO.asTask (readCapped child.stdout maxOutput) .dedicated
  let err ← IO.asTask (readCapped child.stderr maxOutput) .dedicated
  let mut code : Option UInt32 := none
  repeat
    if let some c ← child.tryWait then
      code := some c
      break
    if (← IO.monoMsNow) ≥ deadline then break
    IO.sleep 50
  if code.isNone then
    child.kill
    let _ ← child.wait
  let some exitCode := code | return none
  let text (r : Option (ByteArray × Bool)) : String := match r with
    | some r => printable r.1 ++ (if r.2 then "\n… (truncated)\n" else "")
    | none => "\n… (the output was not closed in time)\n"
  let o ← waitFor out outputGraceMs
  let e ← waitFor err outputGraceMs
  return some { exitCode, stdout := text o, stderr := text e }

/-- The `ProcMode` this process's sandboxes use, once `procMode` has probed for it. -/
initialize procModeRef : IO.Ref (Option ProcMode) ← IO.mkRef none

/-- Which `/proc` a sandbox can have here: a fresh one where bubblewrap can mount it, and else the
    machine's, read-only, where that runs and `procSelfShim` is installed (`ProcMode`). Probed
    once a process, with `true` in a sandbox holding nothing of anybody's; where neither runs,
    `fresh`, whose failure the caller's own run then reports. -/
def procMode (bwrap : System.FilePath) : IO ProcMode := do
  if let some m ← procModeRef.get then return m
  let runs (m : ProcMode) : IO Bool := do
    let args := Sandbox.args { env := [("PATH", "/usr/bin:/bin")], chdir := "/", proc := m }
    try
      let some o ← runBounded bwrap args #["true"] 30000 | return false
      return o.exitCode == 0
    catch _ => return false
  let m ← if ← runs .fresh then pure ProcMode.fresh
    else if (← procSelfShim.pathExists) && (← runs (.host procSelfShim)) then
      pure (ProcMode.host procSelfShim)
    else pure ProcMode.fresh
  procModeRef.set (some m)
  return m

/-- The modules `lean`'s output `said` names as missing from the build, each once: the `M` of an
    `object file '…' of module M does not exist`, and of an `unknown module prefix 'M'`. -/
def missingModules (said : String) : List String :=
  let between (opening closing : String) : List String :=
    (said.splitOn opening).drop 1 |>.filterMap fun rest =>
      let name := (rest.splitOn closing).head!
      -- A module's name, not the rest of the output: the marker closed it on the same line.
      if (rest.splitOn closing).length > 1 && !name.isEmpty &&
          name.toList.all (fun c => !c.isWhitespace && c != '\'') then some name else none
  (between " of module " " does not exist" ++ between "unknown module prefix '" "'").foldl
    (fun acc m => if acc.contains m then acc else acc ++ [m]) []

/-- `modules` as `why` names them: the first 5, each cut to 80 characters, then how many more.
    `lean`'s output is the pull request's to write, so a list of any length may be claimed. -/
def namedModules (modules : List String) : String :=
  let cut (m : String) : String :=
    if m.length ≤ 80 then m else String.ofList (m.toList.take 80) ++ "…"
  let shown := ", ".intercalate ((modules.take 5).map cut)
  if modules.length > 5 then s!"{shown} and {modules.length - 5} more" else shown

/-- Whether `lean`'s output `said` is of a build that cannot serve the file's imports: an object
    file missing, unreadable or of another build. -/
def buildIsStale (said : String) : Bool :=
  !(missingModules said).isEmpty ||
  ["failed to read file", "invalid header", "incompatible header", ".olean"].any
    fun m => (said.splitOn m).length > 1

/-- The first `n` errors of `lean`'s output `said` on `file`, each with the lines that continue it,
    kept to 2000 characters: what the file says of itself, without the warnings. -/
def firstErrors (said file : String) (n : Nat := 3) : String := Id.run do
  let mut messages : Array (List String) := #[]
  for line in said.splitOn "\n" do
    if line.startsWith s!"{file}:" then messages := messages.push [line]
    else if let some last := messages.back? then
      messages := messages.pop.push (last ++ [line])
  -- `error:`, or a coded one: `error(lean.unknownIdentifier):`.
  let errors := messages.filter fun m =>
    (m.head!.splitOn ": error:").length > 1 || (m.head!.splitOn ": error(").length > 1
  let text := if errors.isEmpty then said.trimAscii.toString
    else "\n".intercalate ((errors.toList.take n).map fun m =>
      ("\n".intercalate m).trimAsciiEnd.toString)
  let more := if errors.size > n then s!"\n… ({errors.size - n} more errors)" else ""
  return if text.length ≤ 2000 then text ++ more
    else String.ofList (text.toList.take 2000) ++ "\n… (truncated)"

/-- Delete the scratch directory `dir`. What ran in it may have left something that cannot be
    deleted (a directory closed to its owner): that costs the answer nothing. -/
private def removeScratch (dir : System.FilePath) : IO Unit := do
  try IO.FS.removeDirAll dir catch _ => pure ()

/-- `k`, given what elaborates a Lean file's contents in the sandbox: written into the scratch
    directory `dir` as `copyName`, a path below it, which `lean` takes the module's name from (an
    instance left unnamed is named after its project too), elaborated at the project `root` with
    `leanPath` (real paths) and `readable` (those of them in a cache root) bound, for at most
    `limitMs`, and answered with whether `lean` found no error and what it said, the copy's path
    written `shown` — `none` once out of time. The sandbox is tried first with nothing of the pull
    request's in it, and a sandbox that does not start is said (`TryOutcome.cannot`). What `agent
    try-suggestion` and `agent try-lean` share.

    Each elaboration has a directory of its own below `dir`, made new, and its sandbox sees and
    writes that one alone. What ran in an earlier one can have left nothing in the place of a file
    written here, outside the sandbox: a link there, or at a directory above it, would have this
    process write wherever it points. -/
private def withLean (dir root toolchain : System.FilePath)
    (leanPath readable : List System.FilePath) (copyName shown : String) (limitMs : Nat)
    (outerEnv : Array (String × Option String))
    (k : (String → IO (Option (Bool × String))) → IO TryOutcome) : IO TryOutcome := do
  let lean := (toolchain / "bin" / "lean").toString
  let env := [("PATH", s!"{toolchain / "bin"}:/usr/bin:/bin"),
    ("LEAN_PATH", System.SearchPath.toString leanPath), ("HOME", "/home/sandbox"),
    ("ELAN_HOME", (toolchain.parent.bind (·.parent)).getD toolchain |>.toString),
    ("LANG", "C.UTF-8")]
  let some bwrap ← findBwrap
    | return .cannot "cannot check safely here: bubblewrap (bwrap) is not installed"
  let mode ← procMode bwrap
  let made ← IO.mkRef 0
  let fresh : IO System.FilePath := do
    let d := dir / s!"run{← made.modifyGet fun n => (n, n + 1)}"
    -- Fails when it is there already.
    IO.FS.createDir d
    return d
  -- The sandbox, tried first with nothing of the pull request's in it.
  let args := sandboxArgs toolchain root (← fresh) readable env mode
  let probe ← try runBounded bwrap args #[lean, "--version"] 60000 outerEnv
    catch e => return .cannot s!"cannot check safely here: bwrap did not run: {e}"
  match probe with
  | some o => unless o.exitCode == 0 do
      return .cannot s!"cannot check safely here: the sandbox did not start: \
{(o.stderr ++ o.stdout).trimAscii}"
  | none => return .cannot "cannot check safely here: the sandbox did not start in time"
  k fun contents => do
    let scratch ← fresh
    let copy := scratch / copyName
    if let some parent := copy.parent then IO.FS.createDirAll parent
    IO.FS.writeFile copy contents
    let args := sandboxArgs toolchain root scratch readable env mode
    let some out ← runBounded bwrap args #[lean, s!"--root={scratch}", copy.toString] limitMs
        outerEnv
      | return none
    let said := replaceAll (out.stdout ++ out.stderr) copy.toString shown
    let said := if said.utf8ByteSize ≤ maxOutput then said
      else (String.ofList (said.toList.take maxOutput)) ++ "\n… (truncated)\n"
    return some (out.exitCode == 0, said)

/-- `lean` on `file`'s contents with the suggestion applied (`patched`) and, when that has errors,
    as they are (`original`), each written into the scratch directory `dir` at `copyName`, in
    the sandbox (`withLean`), for at most `limitMs` each; what it said names the copy as `file`. The
    patched file's errors are the suggestion's only where the original has none: where it has some,
    the build lacks what the file imports, or the file was broken already, and that is said
    instead. -/
private def runLean (dir root toolchain : System.FilePath)
    (leanPath readable : List System.FilePath) (copyName file original patched : String)
    (limitMs : Nat) (outerEnv : Array (String × Option String)) : IO TryOutcome :=
  withLean dir root toolchain leanPath readable copyName file limitMs outerEnv
    fun elaborate => do
    let some (ok, said) ← elaborate patched
      | return .cannot s!"`lean` ran out of time ({limitMs / 1000} s)"
    if ok then return .checked true said
    -- Errors: the suggestion's, if the file has none without it. A second run, only here.
    let some (originalOk, originalSaid) ← elaborate original
      | return .cannot s!"`lean` ran out of time ({limitMs / 1000} s) on {file} without the \
suggestion, so its errors cannot be told the suggestion's"
    if originalOk then return .checked false said
    let missing := missingModules originalSaid
    let why := if !missing.isEmpty then
        s!"the checkout's build lacks {namedModules missing}, which {file} imports: it has no \
object file of them (a cache of the base branch has none of the modules the pull request adds or \
changes)"
      else if buildIsStale originalSaid then
        s!"the checkout's build is missing or out of date for what {file} imports"
      else s!"{file} has errors without the suggestion too, which would be blamed on it"
    let withSuggestion := if buildIsStale originalSaid then "" else firstErrors said file
    return .unchecked why (firstErrors originalSaid file) withSuggestion

/-- The path from the Lake project `root` to its file `abs`, both real paths: what the module's
    name is read from. The file's name alone where it is not below `root`. -/
def pathInProject (root abs : System.FilePath) : String :=
  if abs.components.take root.components.length == root.components &&
      abs.components.length > root.components.length then
    "/".intercalate (abs.components.drop root.components.length)
  else abs.fileName.getD "Suggestion.lean"

/-- What `lean` runs with for the Lake project `root` (a real path): its pinned toolchain, its build
    as `LEAN_PATH` (real paths) and those of the build's entries that lie in a cache root, to bind
    (`resolveBuild`, with `roots` for the operator's cache roots, `cacheRoots` when none); or why
    there is nothing to run. -/
def projectBuild (root : System.FilePath) (roots : Option (List System.FilePath) := none) :
    IO (Except String (System.FilePath × List System.FilePath × List System.FilePath)) := do
  let leanPath ← leanPathOf root
  if leanPath.isEmpty then
    return .error s!"{root} has no build (.lake/build/lib/lean, nor a package's)"
  let (leanPath, readable) ← match ← resolveBuild root leanPath (← roots.getDM cacheRoots) with
    | .ok r => pure r
    | .error why => return .error why
  let toolchain ← match ← pinnedToolchain root with
    | .ok t => pure t
    | .error why => return .error why
  return .ok (toolchain, leanPath, readable)

/-- Check `suggestion` for lines `start`..`stop` of `file`: elaborate the patched copy in the
    sandbox, and where it has errors the file as it is too, for at most `limitMs` each, and answer
    what the checker said, with the copy's path written as `file`'s. An error is a mistake of the
    input: no such file, or no such lines. `outerEnv` is added to the environment the sandbox is
    started from, which it never sees, and `roots` stands for the operator's cache roots
    (`cacheRoots`): for the tests. -/
def checkSuggestion (file : String) (start stop : Nat) (suggestion : String)
    (limitMs : Nat := 300000) (outerEnv : Array (String × Option String) := #[])
    (roots : Option (List System.FilePath) := none) (helper : Option String := none) :
    IO (Except String TryOutcome) := do
  let path : System.FilePath := file
  unless ← path.pathExists do return .error s!"{file} does not exist"
  let original ← IO.FS.readFile path
  let patched ← match applySuggestion original start stop suggestion with
    | .ok p => pure p
    | .error e => return .error s!"{file}: {e}"
  -- `sorry`, `admit` or an `axiom` proves nothing: a failure, without running `lean`.
  if let some why := unsound suggestion helper then return .ok (.checked false s!"{why}\n")
  -- The helper above the declaration, in both: what the file says without the suggestion is said
  -- with the helper too. The insertion is above `start`, so the lines it moves are the same.
  let (original, patched, helperAt) := match helper with
    | some h =>
      let at_ := helperLine original start
      let (o, added) := insertHelper original at_ h
      (o, (insertHelper patched at_ h).1, some (at_, added))
    | none => (original, patched, none)
  -- What `lean` says is told by the file's own lines (`mapLines`).
  let k := if suggestion.isEmpty then 0 else (suggestion.splitOn "\n").length
  let ofPatched : LineMap := { helper := helperAt, replaced := some (start, stop, k) }
  let ofOriginal : LineMap := { helper := helperAt }
  let abs ← IO.FS.realPath path
  let some root ← findLakeRoot (abs.parent.getD ".")
    | return .ok (.cannot s!"{file} is in no Lake project, and no other checker is known")
  let (toolchain, leanPath, readable) ← match ← projectBuild root roots with
    | .ok b => pure b
    | .error why => return .ok (.cannot why)
  -- Removed on every path, a timeout's too; only the command killed itself leaves it behind.
  let dir ← IO.FS.createTempDir
  try
    match ← runLean dir root toolchain leanPath readable (pathInProject root abs) file original
        patched limitMs outerEnv with
    | .checked ok said =>
      let said := mapLines ofPatched file said
      -- A declaration of the suggestion's or the helper's that uses `sorry` (a tactic that left
      -- one) proves nothing either.
      if ok && usesSorry file said then
        return .ok (.checked false s!"{said}a declaration of the suggestion or of the lemma uses \
`sorry`: it proves nothing\n")
      return .ok (.checked ok said)
    | .unchecked why errors withSuggestion =>
      return .ok (.unchecked why (mapLines ofOriginal file errors)
        (mapLines ofPatched file withSuggestion))
    | other => return .ok other
  finally removeScratch dir

/-- The innermost directory holding `dir` (itself included) with a `.git` — a directory, or a
    worktree's file: the root of the repository a file of `dir` is in. -/
partial def findRepoRoot (dir : System.FilePath) : IO (Option System.FilePath) := do
  if ← (dir / ".git").pathExists then return some dir
  match dir.parent with
  | some p => if p == dir then return none else findRepoRoot p
  | none => return none

/-- `file` as a review's comment names it: its path from the root of its repository
    (`findRepoRoot`), or else of its Lake project, both as they really are, a relative `file` taken
    from `cwd` (the working directory when none); as it was given, but for a leading `./`, where it
    lies in neither. -/
def reviewPath (file : String) (cwd : Option System.FilePath := none) : IO String := do
  let given' := ((file.dropPrefix "./").toString)
  try
    let path : System.FilePath := file
    let base ← cwd.getDM IO.currentDir
    let abs ← IO.FS.realPath (if path.isAbsolute then path else base / path)
    let some dir := abs.parent | return given'
    let some root ← (do
        if let some r ← findRepoRoot dir then return some r
        findLakeRoot dir) | return given'
    let pre := (root.toString.dropEndWhile (· == '/')).toString ++ "/"
    return if abs.toString.startsWith pre then (abs.toString.drop pre.length).toString else given'
  catch _ => return given'

/-- What `try-suggestion` reports a check of lines `start`..`stop` of `file` with `suggestion` (as
    read from its file) as: `Outcome.suggestionHash` of the file's path from its repository's root
    (`reviewPath`, from `cwd`) and the suggestion `normaliseSuggestion`d — as `agent submit` keeps
    and hashes a comment's. -/
def suggestionReportHash (file : String) (start stop : Nat) (suggestion : String)
    (cwd : Option System.FilePath := none) : IO String := do
  return Outcome.suggestionHash (← reviewPath file cwd) start stop (normaliseSuggestion suggestion)

/-- `agent try-suggestion`: check the suggestion in `suggestionPath` (`-` for standard input) and
    print what the checker said; with `helperPath`, with that file's contents inserted above the
    declaration the lines are in (`helperLine`): a lemma the comment writes out, which the
    suggestion uses. The report's hash is of the suggestion alone, and says it was checked with a
    helper (`withHelper`). Exits 0 when it found no error, 1 when it did (or when the input
    is wrong), and 2 when it cannot check: no Lake project, no build, no toolchain, no sandbox, out
    of time, or a file with errors without the suggestion too (a build that lacks what it imports,
    above all). Its report names the suggestion it checked (`Outcome.suggestionHash`), by the
    file's path from the repository's root (`reviewPath`), as `agent submit` looks for it. -/
def trySuggestion (file : String) (start stop : Nat) (suggestionPath : String)
    (timeoutSecs : Nat := 300) (helperPath : Option String := none) : IO UInt32 := do
  let suggestion ← if suggestionPath == "-" then (← IO.getStdin).readToEnd
    else IO.FS.readFile suggestionPath
  let helper ← match helperPath with
    | some p =>
      try pure (some (← IO.FS.readFile p))
      catch e => return ← fail s!"cannot read {p}: {e}"
    | none => pure none
  -- As `agent submit` keeps it: `\n` line ends, no newline after its last line, which an
  -- editor's file has.
  let suggestion := normaliseSuggestion suggestion
  let start₀ ← IO.monoMsNow
  let outcome ← checkSuggestion file start stop suggestion (timeoutSecs * 1000) (helper := helper)
  let hash ← suggestionReportHash file start stop suggestion
  -- What the check came to, for the operator and `agent submit`; a mistake of the input is no
  -- check.
  let report (code : UInt32) : IO Unit := do
    reportOutcome { kind := .trySuggestion, exitCode := code.toNat
                    durationMs := (← IO.monoMsNow) - start₀, suggestionHash := some hash
                    helperHash := helper.map Outcome.helperHash }
  -- One note, wherever `lean` spoke: how its places are told.
  let shift := (if suggestion.isEmpty then 0 else (suggestion.splitOn "\n").length) !=
    stop + 1 - start
  let note : IO Unit := do
    if helper.isSome || shift then
      let at_ := helperLine (← IO.FS.readFile file) start
      let lemma := match helper with
        | some _ => s!"; the lemma (`--with`) was inserted before line {at_}, and its lines are \
told as that line, marked `(lemma line <i>)`"
        | none => ""
      IO.eprintln s!"note: the messages name {file}'s own lines; the suggestion's line <i> is \
told as line {start} + <i> - 1, marked `(suggestion line <i>)`{lemma}"
  match outcome with
  | .error e => fail e
  | .ok (.cannot why) =>
    let why := if why.startsWith "cannot check" then why else s!"cannot check: {why}"
    IO.eprintln s!"{why}; submit the suggestion marked \"Untested.\""
    report 2
    return 2
  | .ok (.unchecked why errors withSuggestion) =>
    let patched := if withSuggestion.isEmpty then ""
      else s!"With the suggestion, `lean` says:\n{withSuggestion}\n"
    IO.eprintln s!"cannot check: {why}. Without the suggestion, `lean` says:\n{errors}\n\
{patched}submit the suggestion marked \"Untested.\""
    note
    report 2
    return 2
  | .ok (.checked ok said) =>
    IO.print said
    (← IO.getStdout).flush
    note
    if ok then
      IO.eprintln s!"{file}: no errors with the suggestion for lines {start}-{stop}"
      report 0
      return 0
    report 1
    return 1

/-- What `agent try-suggestion` prints when its arguments are wrong: its own usage, not the whole
    CLI's. -/
def trySuggestionUsage : String :=
  "usage: diff-reviewer agent try-suggestion <file> --start <n> --end <m> \
--suggestion <file | -> [--with <file>] [--timeout <s>]"

/-- The optional flags of `agent try-suggestion`, in either order, each once: `--with <file>`
    and `--timeout <seconds>` (at least 1). -/
def trySuggestionOptions : List String → Option String → Option Nat →
    Option (Option String × Option Nat)
  | [], h, t => some (h, t)
  | "--with" :: f :: more, none, t => trySuggestionOptions more (some f) t
  | "--timeout" :: n :: more, h, none => do
    let n ← n.toNat?
    guard (n ≥ 1)
    trySuggestionOptions more h (some n)
  | _, _, _ => none

/-- `agent try-suggestion`'s flags: `--start <n> --end <m> --suggestion <file>`, then perhaps
    `--with <file>` (a helper inserted above the declaration) and `--timeout <seconds>` (300 when
    left out), in either order (`trySuggestionOptions`). -/
def trySuggestionFlags : List String → Option (Nat × Nat × String × Nat × Option String)
  | "--start" :: a :: "--end" :: b :: "--suggestion" :: s :: rest => do
    let (helper, t) ← trySuggestionOptions rest none none
    return (← a.toNat?, ← b.toNat?, s, t.getD 300, helper)
  | _ => none

/-! ## `agent try-lean`

A claim checked before it is made: a scratch Lean file the agent writes — importing the modules
the claim is about, the pull request's among them, and stating what the claim says Lean decides —
elaborated as `agent try-suggestion` elaborates a patched file (`withLean`): in the same sandbox,
against the same build, for at most the same time. Its contents are copied into a scratch
directory, the only path the sandbox writes; the checkout and its build are bound read-only, and
the file is never written into the checkout. What it imports is resolved by the checkout's build
alone: any module of the checkout the build has — the pull request's own too, when the build is the
one CI made of its head (`agent fetch-build`).

An import the build has no object file of is no answer: either no module of the checkout has that
name, or the build lacks it, and then the rest of the file says nothing. -/

/-- What the scratch file is written as in the scratch directory: the name of `file`, a `.lean`
    file's, or else `TryLean.lean`. -/
def scratchName (file : String) : String :=
  match (file : System.FilePath).fileName with
  | some n => if n.endsWith ".lean" && n != ".lean" then n else "TryLean.lean"
  | none => "TryLean.lean"

/-- Elaborate `contents`, a scratch file the agent wrote and calls `file`, in the sandbox, against
    the build of the Lake project `root` (a real path), for at most `limitMs`: what `lean` said, the
    copy's path written `file` (`checked`); `unchecked` where the build lacks a module it imports,
    or has a stale object file of one; `cannot` where there is no build, toolchain or sandbox, or
    no time left. `outerEnv` and `roots` are `checkSuggestion`'s, for the tests. -/
def checkLean (root : System.FilePath) (file contents : String) (limitMs : Nat := 300000)
    (outerEnv : Array (String × Option String) := #[])
    (roots : Option (List System.FilePath) := none) : IO TryOutcome := do
  let (toolchain, leanPath, readable) ← match ← projectBuild root roots with
    | .ok b => pure b
    | .error why => return .cannot why
  -- Removed on every path, a timeout's too; only the command killed itself leaves it behind.
  let dir ← IO.FS.createTempDir
  try
    withLean dir root toolchain leanPath readable (scratchName file) file limitMs outerEnv
      fun elaborate => do
      let some (ok, said) ← elaborate contents
        | return .cannot s!"`lean` ran out of time ({limitMs / 1000} s)"
      if ok then return .checked true said
      let missing := missingModules said
      if !missing.isEmpty then
        return .unchecked s!"the checkout's build has no object file of {namedModules missing}, \
which {file} imports: no module of the checkout has that name, or the build lacks it (a cache of \
the base branch has none of the modules the pull request adds or changes)" (firstErrors said file)
      if buildIsStale said then
        return .unchecked s!"the checkout's build is missing or out of date for what {file} \
imports" (firstErrors said file)
      return .checked false said
  finally removeScratch dir

/-- The most of a scratch file `agent try-lean` reads, in bytes: 1 MiB. -/
def maxScratchBytes : Nat := 1048576

/-- Read `s` to its end, keeping at most `cap` bytes and one more, to tell that there were more. -/
partial def readStreamCapped (s : IO.FS.Stream) (cap : Nat) (acc : ByteArray := .empty) :
    IO ByteArray := do
  if acc.size > cap then return acc
  let chunk ← s.read 65536
  if chunk.isEmpty then return acc
  readStreamCapped s cap (acc ++ chunk)

/-- The scratch file `path` (`stdin` for `-`), as text, or why it cannot be read: missing, not
    UTF-8, or larger than `maxScratchBytes`. -/
def readScratch (path : String) (stdin : IO.FS.Stream) : IO (Except String String) := do
  try
    let stream ← if path == "-" then pure stdin
      else pure (IO.FS.Stream.ofHandle (← IO.FS.Handle.mk path .read))
    let bytes ← readStreamCapped stream maxScratchBytes
    if bytes.size > maxScratchBytes then
      return .error s!"{path} is larger than {maxScratchBytes / 1048576} MiB"
    let some text := String.fromUTF8? bytes | return .error s!"{path} is not UTF-8"
    return .ok text
  catch e => return .error s!"cannot read {path}: {e}"

/-- `agent try-lean` run from the directory `cwd`: elaborate the scratch file `path` (`stdin` for
    `-`) against the build of the Lake project holding `cwd` (`checkLean`), print what `lean` said,
    and report the outcome with `report`. Exits 0 when it found no error, 1 when it did (or when
    the file cannot be read, which is not reported), and 2 when it cannot check: no Lake project,
    no build, no toolchain, no sandbox, out of time, or an import the build has no object file
    of. `outerEnv` and `roots` are `checkLean`'s, for the tests. -/
def tryLeanIn (cwd : System.FilePath) (path : String) (timeoutSecs : Nat)
    (stdin : IO.FS.Stream) (report : Outcome.Report → IO Unit)
    (outerEnv : Array (String × Option String) := #[])
    (roots : Option (List System.FilePath) := none) : IO UInt32 := do
  let contents ← match ← readScratch path stdin with
    | .ok c => pure c
    | .error e => return ← fail e
  let file := if path == "-" then "TryLean.lean" else path
  let start₀ ← IO.monoMsNow
  let done (code : UInt32) : IO UInt32 := do
    report { kind := .tryLean, exitCode := code.toNat, durationMs := (← IO.monoMsNow) - start₀ }
    return code
  let root ← findLakeRoot (← IO.FS.realPath cwd)
  let outcome ← match root with
    | some root => checkLean root file contents (timeoutSecs * 1000) outerEnv roots
    | none => pure (.cannot "the working directory is in no Lake project: run it in the checkout")
  let untold := "make no claim that rests on it, or ask it as a question"
  match outcome with
  | .cannot why =>
    let why := if why.startsWith "cannot check" then why else s!"cannot check: {why}"
    IO.eprintln s!"{why}; {untold}"
    done 2
  | .unchecked why errors _ =>
    IO.eprintln s!"cannot check: {why}. `lean` says:\n{errors}\n{untold}"
    done 2
  | .checked ok said =>
    IO.print said
    (← IO.getStdout).flush
    if ok then
      IO.eprintln s!"{file}: no errors"
      done 0
    else done 1

/-- `agent try-lean`: `tryLeanIn` the working directory, reading standard input for `-`, and
    reporting for the job `agent show` showed, as `try-suggestion` is. -/
def tryLean (path : String) (timeoutSecs : Nat := 300) : IO UInt32 := do
  tryLeanIn (← IO.currentDir) path timeoutSecs (← IO.getStdin) reportOutcome

/-- What `agent try-lean` prints when its arguments are wrong. -/
def tryLeanUsage : String :=
  "usage: diff-reviewer agent try-lean <file | -> [--timeout <s>]"

/-- `agent try-lean`'s arguments: the scratch file, then `--timeout <seconds>` (300 when left out,
    at least 1). -/
def tryLeanArgs : List String → Option (String × Nat)
  | [f] => if f.startsWith "--" then none else some (f, 300)
  | [f, "--timeout", t] => do
    guard !(f.startsWith "--")
    let t ← t.toNat?
    guard (t ≥ 1)
    return (f, t)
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