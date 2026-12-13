import DiffReviewer.Types
import DiffReviewer.Http
import Lean.Data.Json

open Lean (Json)

/-!
# The agent's side: `diff-reviewer agent show|diff|reference|submit|proposal|try-suggestion`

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
  -- What the agent says of the operator's earlier comments, when `agent show` printed any: the
  -- platform checks each entry against them.
  match j.getObjVal? "previousComments" with
  | .error _ | .ok .null | .ok (.arr _) => pure ()
  | .ok _ => throw "\"previousComments\" must be an array of {\"id\", \"addressed\", \"note\"}"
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

- every namespace of its own (`--unshare-all`): no network, and a pid namespace of its own, whose
  `/proc` shows the sandbox alone, not the agent's processes — where bubblewrap cannot mount a
  `/proc` of its own (in a container it often cannot), the machine's is bound read-only instead,
  and the pid namespace is the machine's (`ProcMode`): the sandbox then sees the processes and
  their command lines, and may signal its user's, but never reads another process's environment
  or memory, nor traces it;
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
    let p : System.FilePath := r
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

/-- How the sandbox gets its `/proc`. -/
inductive ProcMode where
  /-- A procfs of the sandbox's own pid namespace (`--proc /proc`): its own processes alone. -/
  | fresh
  /-- The machine's, bound read-only (`--ro-bind /proc /proc`), where bubblewrap cannot mount one
      — in a container, as a rule. The pid namespace is then the machine's too: `lean` and `lake`
      find themselves through `/proc/<their pid>/exe`, which a pid of a namespace of its own
      would not name. The sandbox sees the other processes and their command lines, and may
      signal those of its user, but cannot read their environments or trace them, being of a
      user namespace of its own. -/
  | host
  deriving Repr, BEq

def ProcMode.args : ProcMode → Array String
  | .fresh => #["--proc", "/proc"]
  | .host => #["--ro-bind", "/proc", "/proc"]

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
  (match s.proc with
    | .fresh =>
      #["--unshare-all", "--unshare-user"] ++ (if s.network then #["--share-net"] else #[])
    | .host => #["--unshare-user", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try"] ++
      (if s.network then #[] else #["--unshare-net"])) ++
  -- `--disable-userns` writes `/proc/sys`, which the machine's `/proc`, read-only, refuses: there,
  -- `killNamespace` follows the namespaces made under the sandbox's.
  (if s.proc == .fresh then #["--disable-userns"] else #[]) ++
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

/-- Run `cmd` (from `/`) with `args`, and answer its standard output; empty where it cannot
    run. -/
private def outputOf (cmd : String) (args : Array String) : IO String := do
  try return (← IO.Process.output { cmd, args, cwd := some "/" }).stdout
  catch _ => return ""

/-- The user namespace of this process, as `/proc/<pid>/ns/user` names it (`user:[…]`). -/
def ownUserNamespace : IO String :=
  return (← outputOf "readlink" #["/proc/self/ns/user"]).trimAscii.toString

/-- The command line of `runBounded`'s gate, up to its token. -/
def gatePrefix : String := "/bin/sh\x00-c\x00read _ < /.dr-gate; exec \"$@\"\x00"

/-- The user namespace of the gate of `token` (`runBounded`), once it runs, in a namespace other
    than ours. Only the gate's own command line counts: bubblewrap's carries the token too. -/
private def gateNamespace (token own : String) : IO (Option String) := do
  let files ← outputOf "sh" #["-c", "grep -laF -- \"$1\" /proc/[0-9]*/cmdline 2>/dev/null", "_",
    token]
  for f in files.splitOn "\n" do
    let some dir := (f : System.FilePath).parent | continue
    if f.isEmpty then continue
    let cmdline ← try pure (String.fromUTF8? (← IO.FS.readBinFile f)) catch _ => pure none
    unless cmdline.any (·.startsWith (gatePrefix ++ token ++ "\x00")) do continue
    let ns := (← outputOf "readlink" #[(dir / "ns" / "user").toString]).trimAscii.toString
    if ns.startsWith "user:[" && ns != own then return some ns
  return none

/-- `ns` and the user namespaces under it, as `user:[…]`, by `lsns`'s parents (`PNS`); `ns`
    alone where `lsns` does not answer. -/
private def namespacesUnder (ns : String) : IO (List String) := do
  let listed ← outputOf "lsns" #["-t", "user", "-n", "-r", "-o", "NS,PNS"]
  let edges := (listed.splitOn "\n").filterMap fun line =>
    match line.splitOn " " with
    | [n, p] => some (s!"user:[{n}]", s!"user:[{p}]")
    | _ => none
  let mut found := [ns]
  let mut grew := true
  while grew do
    grew := false
    for (n, p) in edges do
      if found.contains p && !found.contains n then
        found := found ++ [n]
        grew := true
  return found

/-- SIGKILL every process of user namespace `ns` (never our own, `own`) or of one under it, again
    and again until none is left (at most 200 rounds): what a sandbox started, detached or not,
    goes with it, even without a pid namespace of its own to take it. A process cannot leave its
    user namespace but for one under it, which `lsns` names with its parent. Answers how many
    were killed. -/
def killNamespace (ns own : String) : IO Nat := do
  unless ns.startsWith "user:[" && ns != own do return 0
  let mut total := 0
  for _ in [0:200] do
    let listed ← outputOf "find" #["/proc", "-mindepth", "3", "-maxdepth", "3", "-path",
      "/proc/[0-9]*/ns/user", "-printf", "%h %l\n"]
    let under ← namespacesUnder ns
    let pids := (listed.splitOn "\n").filterMap fun line =>
      match line.splitOn " " with
      | [dir, target] =>
        if under.contains target && target != own then
          ((dir.dropSuffix "/ns").toString.dropPrefix "/proc/").toString.toNat?
        else none
      | _ => none
    if pids.isEmpty then break
    let _ ← outputOf "kill" (#["-9", "--"] ++ (pids.map toString).toArray)
    total := total + pids.length
    IO.sleep 10
  return total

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
    line; the command line is `env -i bwrap --args 0 -- /bin/sh -c <gate> <token> cmd…`.

    The command starts only past a gate: a shell reading a FIFO, bound read-only at `/.dr-gate`,
    which this side writes once it has found the gate's process (by `token`, in its command line)
    and its user namespace, handed to `onNamespace`. When the sandbox ends — exited, or killed
    for the time — every process left in that namespace is killed (`killNamespace`): without a pid
    namespace (`ProcMode.host`), nothing else would take a detached child. The output is read
    for `outputGraceMs` at most after that. Each stream is kept to
    `maxOutput` bytes (`readCapped`), and the output says `… (truncated)` where it was cut. -/
def runBounded (bwrap : System.FilePath) (args : Array String) (cmd : Array String)
    (limitMs : Nat) (outerEnv : Array (String × Option String) := #[])
    (onNamespace : String → IO Unit := fun _ => pure ()) : IO (Option IO.Process.Output) := do
  let start ← IO.monoMsNow
  let deadline := start + limitMs
  let gateDir ← IO.FS.createTempDir
  try
    let fifo := gateDir / "gate"
    let _ ← IO.Process.run { cmd := "mkfifo", args := #["-m", "600", fifo.toString] }
    let token := s!"dr-sandbox-gate-{← IO.monoNanosNow}-{← IO.rand 0 1000000000}"
    let gated := #["/bin/sh", "-c", "read _ < /.dr-gate; exec \"$@\"", token] ++ cmd
    let child ← IO.Process.spawn { cmd := "env"
                                   args := #["-i", bwrap.toString, "--args", "0", "--"] ++ gated
                                   env := outerEnv, cwd := some "/"
                                   stdin := .piped, stdout := .piped, stderr := .piped }
    let child ← feed child (nulSeparated (args ++ #["--ro-bind", fifo.toString, "/.dr-gate"]))
    let out ← IO.asTask (readCapped child.stdout maxOutput) .dedicated
    let err ← IO.asTask (readCapped child.stderr maxOutput) .dedicated
    let own ← ownUserNamespace
    let mut ns : Option String := none
    let mut code : Option UInt32 := none
    repeat
      if let some c ← child.tryWait then
        code := some c
        break
      if (← IO.monoMsNow) ≥ deadline then break
      if ns.isNone then
        if let some n ← gateNamespace token own then
          ns := some n
          onNamespace n
          -- Open the gate: bounded, should the gate be gone.
          let _ ← outputOf "timeout" #["5", "sh", "-c", "echo go > \"$1\"", "_", fifo.toString]
      IO.sleep 50
    if code.isNone then
      -- bwrap goes, and `--die-with-parent` takes the command with it.
      child.kill
      let _ ← child.wait
    if let some n := ns then discard <| killNamespace n own
    let some exitCode := code | return none
    let text (r : Option (ByteArray × Bool)) : String := match r with
      | some r => printable r.1 ++ (if r.2 then "\n… (truncated)\n" else "")
      | none => "\n… (the output was not closed in time)\n"
    let o ← waitFor out outputGraceMs
    let e ← waitFor err outputGraceMs
    return some { exitCode, stdout := text o, stderr := text e }
  finally
    IO.FS.removeDirAll gateDir

/-- The `ProcMode` this process's sandboxes use, once `procMode` has probed for it. -/
initialize procModeRef : IO.Ref (Option ProcMode) ← IO.mkRef none

/-- Which `/proc` a sandbox can have here: a fresh one where bubblewrap can mount it, and else the
    machine's, read-only, where that runs (`ProcMode`). Probed once a process, with `true` in a
    sandbox holding nothing of anybody's; where neither runs, `fresh`, whose failure the caller's
    own run then reports. -/
def procMode (bwrap : System.FilePath) : IO ProcMode := do
  if let some m ← procModeRef.get then return m
  let runs (m : ProcMode) : IO Bool := do
    let args := Sandbox.args { env := [("PATH", "/usr/bin:/bin")], chdir := "/", proc := m }
    try
      let some o ← runBounded bwrap args #["true"] 30000 | return false
      return o.exitCode == 0
    catch _ => return false
  let m ← if ← runs .fresh then pure ProcMode.fresh
    else if ← runs .host then pure ProcMode.host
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

/-- `lean` on `file`'s contents with the suggestion applied (`patched`) and, when that has errors,
    as they are (`original`), each written into the scratch directory `dir` under `file`'s name, in
    the sandbox, at the project `root` with `leanPath` (real paths) and `readable` (those of them in
    a cache root) bound, for at most `limitMs` each; what it said names the copy as `file`. The
    patched file's errors are the suggestion's only where the original has none: where it has some,
    the build lacks what the file imports, or the file was broken already, and that is said
    instead. -/
private def runLean (dir root toolchain : System.FilePath)
    (leanPath readable : List System.FilePath) (file original patched : String) (limitMs : Nat)
    (outerEnv : Array (String × Option String)) : IO TryOutcome := do
  let copy := dir / ((file : System.FilePath).fileName.getD "Suggestion.lean")
  let lean := (toolchain / "bin" / "lean").toString
  let env := [("PATH", s!"{toolchain / "bin"}:/usr/bin:/bin"),
    ("LEAN_PATH", System.SearchPath.toString leanPath), ("HOME", "/home/sandbox"),
    ("ELAN_HOME", (toolchain.parent.bind (·.parent)).getD toolchain |>.toString),
    ("LANG", "C.UTF-8")]
  let some bwrap ← findBwrap
    | return .cannot "cannot check safely here: bubblewrap (bwrap) is not installed"
  let args := sandboxArgs toolchain root dir readable env (← procMode bwrap)
  -- The sandbox, tried first with nothing of the pull request's in it.
  let probe ← try runBounded bwrap args #[lean, "--version"] 60000 outerEnv
    catch e => return .cannot s!"cannot check safely here: bwrap did not run: {e}"
  match probe with
  | some o => unless o.exitCode == 0 do
      return .cannot s!"cannot check safely here: the sandbox did not start: \
{(o.stderr ++ o.stdout).trimAscii}"
  | none => return .cannot "cannot check safely here: the sandbox did not start in time"
  let elaborate (contents : String) : IO (Option (Bool × String)) := do
    IO.FS.writeFile copy contents
    let some out ← runBounded bwrap args #[lean, copy.toString] limitMs outerEnv
      | return none
    let said := replaceAll (out.stdout ++ out.stderr) copy.toString file
    let said := if said.utf8ByteSize ≤ maxOutput then said
      else (String.ofList (said.toList.take maxOutput)) ++ "\n… (truncated)\n"
    return some (out.exitCode == 0, said)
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

/-- Check `suggestion` for lines `start`..`stop` of `file`: elaborate the patched copy in the
    sandbox, and where it has errors the file as it is too, for at most `limitMs` each, and answer
    what the checker said, with the copy's path written as `file`'s. An error is a mistake of the
    input: no such file, or no such lines. `outerEnv` is added to the environment the sandbox is
    started from, which it never sees, and `roots` stands for the operator's cache roots
    (`cacheRoots`): for the tests. -/
def checkSuggestion (file : String) (start stop : Nat) (suggestion : String)
    (limitMs : Nat := 300000) (outerEnv : Array (String × Option String) := #[])
    (roots : Option (List System.FilePath) := none) : IO (Except String TryOutcome) := do
  let path : System.FilePath := file
  unless ← path.pathExists do return .error s!"{file} does not exist"
  let original ← IO.FS.readFile path
  let patched ← match applySuggestion original start stop suggestion with
    | .ok p => pure p
    | .error e => return .error s!"{file}: {e}"
  let abs ← IO.FS.realPath path
  let some root ← findLakeRoot (abs.parent.getD ".")
    | return .ok (.cannot s!"{file} is in no Lake project, and no other checker is known")
  let leanPath ← leanPathOf root
  if leanPath.isEmpty then
    return .ok (.cannot s!"{root} has no build (.lake/build/lib/lean, nor a package's)")
  let (leanPath, readable) ← match ← resolveBuild root leanPath (← roots.getDM cacheRoots) with
    | .ok r => pure r
    | .error why => return .ok (.cannot why)
  let toolchain ← match ← pinnedToolchain root with
    | .ok t => pure t
    | .error why => return .ok (.cannot why)
  -- Removed on every path, a timeout's too; only the command killed itself leaves it behind.
  let dir ← IO.FS.createTempDir
  try .ok <$> runLean dir root toolchain leanPath readable file original patched limitMs outerEnv
  finally IO.FS.removeDirAll dir

/-- `agent try-suggestion`: check the suggestion in `suggestionPath` (`-` for standard input) and
    print what the checker said. Exits 0 when it found no error, 1 when it did (or when the input
    is wrong), and 2 when it cannot check: no Lake project, no build, no toolchain, no sandbox, out
    of time, or a file with errors without the suggestion too (a build that lacks what it imports,
    above all). -/
def trySuggestion (file : String) (start stop : Nat) (suggestionPath : String)
    (timeoutSecs : Nat := 300) : IO UInt32 := do
  let suggestion ← if suggestionPath == "-" then (← IO.getStdin).readToEnd
    else IO.FS.readFile suggestionPath
  -- A suggestion holds no newline after its last line, which an editor's file does.
  let suggestion := (suggestion.dropSuffix "\n").toString
  match ← checkSuggestion file start stop suggestion (timeoutSecs * 1000) with
  | .error e => fail e
  | .ok (.cannot why) =>
    let why := if why.startsWith "cannot check" then why else s!"cannot check: {why}"
    IO.eprintln s!"{why}; submit the suggestion marked \"Untested.\""
    return 2
  | .ok (.unchecked why errors withSuggestion) =>
    let patched := if withSuggestion.isEmpty then ""
      else s!"With the suggestion, `lean` says:\n{withSuggestion}\n"
    IO.eprintln s!"cannot check: {why}. Without the suggestion, `lean` says:\n{errors}\n\
{patched}submit the suggestion marked \"Untested.\""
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

/-- What `agent try-suggestion` prints when its arguments are wrong: its own usage, not the whole
    CLI's. -/
def trySuggestionUsage : String :=
  "usage: diff-reviewer agent try-suggestion <file> --start <n> --end <m> \
--suggestion <file | -> [--timeout <s>]"

/-- `agent try-suggestion`'s flags: `--start <n> --end <m> --suggestion <file>`, then
    `--timeout <seconds>` (300 when left out, at least 1). -/
def trySuggestionFlags : List String → Option (Nat × Nat × String × Nat)
  | ["--start", a, "--end", b, "--suggestion", s] => do
    return (← a.toNat?, ← b.toNat?, s, 300)
  | ["--start", a, "--end", b, "--suggestion", s, "--timeout", t] => do
    let t ← t.toNat?
    guard (t ≥ 1)
    return (← a.toNat?, ← b.toNat?, s, t)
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