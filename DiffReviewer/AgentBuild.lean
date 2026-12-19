import DiffReviewer.Agent

open Lean (Json)

/-!
# `diff-reviewer agent fetch-build` and `agent cleanup`

What gives `agent try-suggestion` a build to check against, and takes it away again.

`agent fetch-build`, run in the checkout, installs the toolchain the pull request pins and
downloads the Mathlib cache that CI built for its head (`lake exe cache get`). Both are the pull
request's to steer, so:

- the toolchain is installed by the image's elan, outside the sandbox, and only once its
  `lean-toolchain` is a toolchain's name (`toolchainNameOk`): elan downloads it, and runs nothing
  of the pull request's;
- `lake exe cache get` elaborates the pull request's `lakefile.lean` and runs its `Cache` tool,
  with the network: it runs in the bubblewrap sandbox of `agent try-suggestion`, but with the
  network shared, the checkout read-only, and only the checkout's `.lake`, a scratch `HOME` and
  the Mathlib cache directory (`MATHLIB_CACHE_DIR`) writable — the last two in the task's home,
  under `~/.cache/diff-reviewer/fetch-build/`. Its environment is `PATH`, `HOME`, `ELAN_HOME`,
  `MATHLIB_CACHE_DIR` and `LANG`, and nothing of the agent's: above all no proxy variable, whose
  URL carries the task's kleis token, nor kleis's CA bundle. The sandbox reaches the network
  directly, as a runner pod may, trusting the system's CA bundle (`/etc/ssl`, bound read-only).
  bubblewrap reads all of it on its standard input, never from its command line.

`--repo <owner/name>` is the head repository `agent show` names (`headRepo`): Mathlib's cache
reads the fork container only for a repository other than `leanprover-community/mathlib4`, and
the checkout's origin is not the fork. Without it, the cache tool picks the repository itself.

Left out, it is the head repository the last `agent show` named (`JobContext`).

Before the fetch, a probe in the same sandbox looks at whether the hosts the fetch needs resolve and
answer HTTPS (`probeScript`), and a sandbox that does not start is told from bubblewrap's own exit.
What it finds is not printed: when the fetch fails, it is reported to the platform for the operator
with the class of the outcome (`FetchOutcome`) and the fetch's last lines (`reportOutcome`), never
shown to the agent. A fetch that succeeded reports no line: what the probe found then diagnoses
nothing, and a host's answer to `/` — `404` from `cache.mathlib.org`, `400` from the Azure blob
host, both as they should be — would only read as a failure on the job's page. A host that answers
at all is said to be `reachable`, whatever its status.

What it installed is recorded in `~/.cache/diff-reviewer/fetch-build.json`, outside the
sandbox's reach. `agent cleanup` deletes the build (`.lake/build`, `.lake/packages`), the scratch
directory and the toolchain the fetch installed, never a path outside the checkout and `$HOME`,
and never through a link: each path is taken as its parent really is.
-/

namespace DiffReviewer.Agent

/-- What a fetch was: the checkout, the toolchain, whether the fetch installed it, and whether it
    fetched the build (false while it runs, and in a record of an older CLI). -/
structure FetchState where
  root : String
  toolchain : String
  installedToolchain : Bool
  fetched : Bool := false
  deriving Repr, BEq

def FetchState.toJson (s : FetchState) : Json :=
  .mkObj [("root", s.root), ("toolchain", s.toolchain),
          ("installedToolchain", s.installedToolchain), ("fetched", s.fetched)]

def FetchState.ofJson (j : Json) : Except String FetchState := do
  return { root := ← j.getObjValAs? String "root", toolchain := ← j.getObjValAs? String "toolchain"
           installedToolchain := ← j.getObjValAs? Bool "installedToolchain"
           fetched := (j.getObjValAs? Bool "fetched").toOption.getD false }

/-- The toolchain origins `agent fetch-build` installs from: Lean's releases, its pull requests'
    and its nightlies. A `lean-toolchain` may name any GitHub repository, whose release elan would
    download and run. -/
def allowedOrigins : List String :=
  ["leanprover/lean4", "leanprover/lean4-pr-releases", "leanprover/lean4-nightly"]

/-- Whether `name` (`toolchainNameOk`) is one `agent fetch-build` installs: a bare version, or
    `<origin>:<version>` of an `allowedOrigins`. -/
def toolchainOriginOk (name : String) : Bool :=
  toolchainNameOk name && match name.splitOn ":" with
    | [v] => !v.contains '/' && !v.isEmpty
    | [o, v] => allowedOrigins.contains o && !v.isEmpty && !v.contains '/'
    | _ => false

/-- Where diff-reviewer keeps what it fetched, in `home`. -/
def fetchDirs (home : System.FilePath) : System.FilePath × System.FilePath × System.FilePath :=
  let base := home / ".cache" / "diff-reviewer"
  (base / "fetch-build.json", base / "fetch-build" / "home", base / "fetch-build" / "mathlib-cache")

/-- The scratch directory of `fetchDirs`, the scratch `HOME` and the cache dir both. -/
def fetchWork (home : System.FilePath) : System.FilePath :=
  home / ".cache" / "diff-reviewer" / "fetch-build"

/-- Whether `repo` is a GitHub `owner/name`: letters, digits and `-_.`, neither half starting
    with `.` or `-`. -/
def repoSlugOk (repo : String) : Bool :=
  match repo.splitOn "/" with
  | [o, n] =>
    [o, n].all fun p => !p.isEmpty && p.length ≤ 100 && !p.startsWith "." && !p.startsWith "-" &&
      p.all fun c => c.isAlphanum || c == '-' || c == '_' || c == '.'
  | _ => false

/-- The command the sandbox runs: `lake exe cache get`, with `--repo=<owner/name>` when the head
    repository is known — before `get`, where every version of the cache tool takes it: those
    before Lean v4.30 refuse an option after the command. -/
def fetchCommand (toolchain : System.FilePath) (repo : Option String) : Array String :=
  #[(toolchain / "bin" / "lake").toString, "exe", "cache"] ++
    (repo.map (s!"--repo={·}")).toArray ++ #["get"]

/-- The repository whose CI fills Mathlib's main cache. -/
def mathlibRepo : String := "leanprover-community/mathlib4"

/-- The commands the sandbox runs, in order, for the head repository `repo`, by the cache tool:
    `main` is the `Cache/Main.lean` of a Mathlib checkout, none of any other project. One, but for
    a tool of before `--cache-from`, which reads one repository's cache a run: then Mathlib's main
    cache, named — left to find it, such a tool asks git for the `origin` remote, which a
    calibration checkout does not have — and after it the head repository's, for the pull
    request's own files and what depends on them. The main cache has the rest, also of an old pull
    request whose fork's cache is gone. A tool of before `--repo` (May 2025) reads the main cache
    alone, and takes nothing but the command. -/
def fetchCommands (toolchain : System.FilePath) (repo main : Option String) :
    List (Array String) :=
  let lacks (option : String) : Bool := main.any fun m => (m.splitOn option).length == 1
  if lacks "--repo" then [fetchCommand toolchain none]
  else if lacks "cache-from" then
    fetchCommand toolchain (some mathlibRepo) ::
      (repo.filter (·.toLower != mathlibRepo)).toList.map (fetchCommand toolchain <| some ·)
  else [fetchCommand toolchain repo]

/-- The sandbox's whole environment: `PATH`, `HOME`, `ELAN_HOME`, `MATHLIB_CACHE_DIR` and `LANG`,
    and nothing of the agent's — no proxy (its URL carries the task's kleis token), no token, no
    CA bundle of kleis's. -/
def fetchEnv (toolchain scratchHome cache : System.FilePath) : List (String × String) :=
  [("PATH", s!"{toolchain / "bin"}:/usr/local/bin:/usr/bin:/bin"),
   ("HOME", scratchHome.toString),
   ("ELAN_HOME", ((toolchain.parent.bind (·.parent)).getD toolchain).toString),
   ("MATHLIB_CACHE_DIR", cache.toString), ("LANG", "C.UTF-8")]

/-- The sandbox of the fetch: the toolchain, the checkout, the resolver's files and the system's
    CA bundle read-only; the checkout's `.lake`, the scratch `HOME` and the cache dir writable; the
    network shared. -/
def fetchSandbox (toolchain root scratchHome cache : System.FilePath)
    (env : List (String × String)) (proc : ProcMode) : Sandbox :=
  { readOnly := [toolchain, root]
    readOnlyTry := ["/etc/resolv.conf", "/etc/hosts", "/etc/nsswitch.conf", "/etc/ssl",
      "/etc/ca-certificates"]
    writable := [root / ".lake", scratchHome, cache]
    env, chdir := root, network := true, proc }

/-- The last `n` lines of `text`. -/
private def lastLines (text : String) (n : Nat) : String :=
  let ls := (text.trimAsciiEnd.toString.splitOn "\n")
  "\n".intercalate (ls.drop (ls.length - n))

/-- The number of object files under `dir`, links never followed. -/
def countOleans (dir : System.FilePath) : IO Nat := do
  unless ← dir.isDir do return 0
  let o ← IO.Process.output { cmd := "find", args := #["-P", dir.toString, "-type", "f",
    "-name", "*.olean", "-printf", "x"] }
  return o.stdout.length

/-- What a fetch came to: its exit code — 0 when the build is there, 1 when the fetch failed, 2
    when it cannot be run here — its error class (`Outcome.errorClasses`), and what the operator
    is shown of it (`Outcome.boundLines`): never printed, so the agent reads nothing of it but what
    it was told anyway. -/
structure FetchOutcome where
  code : UInt32
  errorClass : String
  lines : List String := []
  /-- The build an earlier fetch made was there, and nothing was fetched: not reported, so that
      the checks since that fetch keep counting. -/
  reused : Bool := false
  deriving Repr, BEq

/-- Say on standard error that the build cannot be fetched, and why, and answer it as an outcome
    of class `cls`, with `extra` lines for the operator alone. -/
private def cannot (cls msg : String) (extra : List String := []) : IO FetchOutcome := do
  IO.eprintln s!"cannot fetch the build: {msg}; check no suggestion, and mark each \"Untested.\""
  return { code := 2, errorClass := cls, lines := Outcome.boundLines (msg.splitOn "\n" ++ extra) }

/-- The hosts the probe before `lake exe cache get` tries: GitHub, which Lake clones the pull
    request's dependencies from, and the Mathlib caches, the one Mathlib reads now and the one it
    read before. -/
def probeHosts : List String :=
  ["github.com", "cache.mathlib.org", "lakecache.blob.core.windows.net"]

/-- What the probe runs in the fetch's sandbox: for each of `hosts`, whether it resolves (where
    `getent` is there) and whether HTTPS reaches it (where `curl` is), one line each, at most 5 s a
    host. A host that answers is `reachable`, with the status it answered `/` with, which says
    nothing of the fetch: a cache's root may well be `400` or `404`. It exits 0 whatever it finds:
    another exit is bubblewrap's, which did not start. -/
def probeScript (hosts : List String) : String :=
  "probe() {
  h=$1
  if command -v getent >/dev/null 2>&1 && ! getent hosts \"$h\" >/dev/null 2>&1; then
    echo \"probe: $h does not resolve\"; return
  fi
  if command -v curl >/dev/null 2>&1; then
    c=$(curl -sS -o /dev/null -m 5 -w '%{http_code}' \"https://$h/\" 2>&1); r=$?
    if [ $r -eq 0 ]; then echo \"probe: $h reachable (HTTPS status $c)\"
    else echo \"probe: $h unreachable (curl exit $r): $c\"; fi
  else echo \"probe: $h resolves; no curl to try HTTPS\"; fi
}
" ++ String.join (hosts.map (s!"probe {·}\n")) ++ "exit 0\n"

/-- The error class of a `lake exe cache get` that failed, from what the probe before it found
    (`probe`) and what it said (`said`): `dns` where a host does not resolve, `network` where one
    cannot be reached, `no-sandbox` where bubblewrap did not start it, `cache-get-failed`
    otherwise. -/
def failureClass (probe : List String) (said : String) : String :=
  let has (t s : String) : Bool := (t.splitOn s).length > 1
  if said.startsWith "bwrap:" || has said "\nbwrap:" then "no-sandbox"
  else if probe.any (has · "does not resolve") || has said "Could not resolve host" ||
    has said "Temporary failure in name resolution" then "dns"
  else if probe.any (has · "unreachable") || has said "Failed to connect" ||
    has said "Connection refused" || has said "Network is unreachable" then "network"
  else "cache-get-failed"

/-- The lines the operator is shown of a fetch: the probe's first, then the last of the output. -/
def reportLines (probe : List String) (said : String) : List String :=
  let probe := Outcome.boundLines (probe.take 5)
  let out := Outcome.lastLinesOf said
  let room := Outcome.maxLines - probe.length
  probe ++ out.drop (out.length - room)

/-! ## Whether the build serves the pull request

`lake exe cache get` may succeed with no build of the pull request's head: when its CI failed
before uploading one, the cache tool says so in a hint and leaves only what it built of its own.
So a fetch is a success only when the build serves the pull request.

What a cache holds is the closure of the project's default targets' libraries (`defaultRoots`):
for Mathlib, `Mathlib` — never `Archive`, `Counterexamples` or `MathlibTest`. So the build must
have an object file of every module of those roots that the pull request's changed files of those
roots import — but for the modules the pull request adds or changes, which no cache of another
commit has either (`missingImports`). The changed files are `git diff` from the merge base of the
base `agent show` named (`JobContext.baseSha`) and `HEAD`, to `HEAD` (`changedLeanFiles`). Where
they cannot be told — no base, a history without the merge base, no default library — the build
must at least have an object file for half of the roots' Lean files (`thinBuild`), and the fetch
says why it fell back. Otherwise the fetch failed, of class `no-build`. -/

/-- The modules the header of Lean source `src` imports, each once, in order: the names of its
    `import` lines (`public`, `private` or `meta`, `import all` too), before anything else but
    `module`, `prelude` and comments. -/
def headerImports (src : String) : List String := Id.run do
  -- Comments out: nested block comments, and line comments.
  let cs := src.toList.toArray
  let mut text : Array Char := #[]
  let mut depth := 0
  let mut i := 0
  while i < cs.size do
    let c := cs[i]!
    let n := cs[i + 1]?.getD ' '
    if c == '/' && n == '-' then
      depth := depth + 1
      i := i + 2
    else if depth > 0 && c == '-' && n == '/' then
      depth := depth - 1
      i := i + 2
    else if depth > 0 then
      if c == '\n' then text := text.push c
      i := i + 1
    else if c == '-' && n == '-' then
      while i < cs.size && cs[i]! != '\n' do i := i + 1
    else
      text := text.push c
      i := i + 1
  let mut out : List String := []
  for line in (String.ofList text.toList).splitOn "\n" do
    let words := (line.split Char.isWhitespace).toList.map (·.toString) |>.filter (!·.isEmpty)
    match words with
    | [] => continue
    | ["module"] | ["prelude"] => continue
    | _ =>
      let rest := words.dropWhile (["public", "private", "meta"].contains ·)
      match rest with
      | "import" :: names =>
        for m in names.filter (· != "all") do
          if !out.contains m then out := out ++ [m]
      | _ => break
  return out

/-- The module a Lean file at `path` (from the project's root) is: `A/B.lean` is `A.B`. -/
def moduleOfPath (path : String) : Option String :=
  if path.endsWith ".lean" then
    some (".".intercalate ((path.dropSuffix ".lean").toString.splitOn "/"))
  else none

/-- Whether module `m` is one of `roots` or below one. -/
def underRoots (roots : List String) (m : String) : Bool :=
  roots.any fun r => m == r || m.startsWith (r ++ ".")

/-- The libraries the Lake project's default targets are, as its configuration `config` names
    them — `lakefile.lean`'s `@[default_target] lean_lib <name>`, or `lakefile.toml`'s
    `defaultTargets` (`toml`) — taken as their root modules: Mathlib's `Mathlib`. Names that are
    no plain module name are left out. -/
def defaultRoots (config : String) (toml : Bool) : List String := Id.run do
  let plain (n : String) := !n.isEmpty && n.all fun c => c.isAlphanum || c == '_' || c == '.'
  let words (l : String) := (l.split fun c => c.isWhitespace || c == ',' || c == '[' ||
    c == ']' || c == '"' || c == '=').toList.map (·.toString) |>.filter (!·.isEmpty)
  let mut out : List String := []
  if toml then
    for line in config.splitOn "\n" do
      match words line with
      | "defaultTargets" :: names => out := out ++ names.filter plain
      | _ => pure ()
  else
    let ws := (config.split Char.isWhitespace).toList.map (·.toString) |>.filter (!·.isEmpty)
    for (w, i) in ws.zipIdx do
      if w == "@[default_target]" && ws[i + 1]? == some "lean_lib" then
        let n := ((ws[i + 2]?.getD "").replace "«" "").replace "»" ""
        if plain n then out := out ++ [n]
  return out.eraseDups

/-- `defaultRoots` of the Lake project `root`. -/
def projectRoots (root : System.FilePath) : IO (List String) := do
  if ← (root / "lakefile.lean").pathExists then
    return defaultRoots ((← IO.FS.readFile (root / "lakefile.lean")).replace "\r" "") false
  if ← (root / "lakefile.toml").pathExists then
    return defaultRoots ((← IO.FS.readFile (root / "lakefile.toml")).replace "\r" "") true
  return []

/-- The Lean files the pull request adds or changes — from the merge base of `base` and `HEAD`,
    to `HEAD` (`git diff base...HEAD`) — by their paths from `root`, the Lake project; or why
    they cannot be told: `base` is no commit id, or `git` fails, as for a history without the merge
    base. Run outside the sandbox, as a directory `git` might deem of another owner's
    (`safe.directory`, for this command only): `git diff --name-only` runs no driver, filter or
    monitor of the checkout's. -/
def changedLeanFiles (root : System.FilePath) (base : String) :
    IO (Except String (List String)) := do
  unless base.length ≥ 7 && base.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')) do
    return .error s!"the base `{base.take 40}` is no commit id"
  try
    let o ← IO.Process.output { cmd := "git", args := #["-C", root.toString, "-c",
      "safe.directory=*", "-c", "core.fsmonitor=false", "diff", "--no-ext-diff", "--no-renames",
      "--relative", "--diff-filter=d", "--name-only", "-z", s!"{base}...HEAD", "--"] }
    unless o.exitCode == 0 do
      let said := (o.stderr.splitOn "\n").filter (!·.trimAscii.isEmpty) |>.headD ""
      return .error s!"`git diff {base.take 12}...HEAD` failed: {Outcome.cleanLine said}"
    return .ok ((o.stdout.splitOn "\x00").filter (·.endsWith ".lean"))
  catch e => return .error s!"`git diff` could not be run: {Outcome.cleanLine (toString e)}"

/-- The contents of the pull request's file `p`, read outside the sandbox: none of a link, of
    anything but a regular file, of one over 4 MiB, or of one that does not read as text. -/
def readRegular (p : System.FilePath) : IO (Option String) := do
  try
    let m ← p.symlinkMetadata
    if m.type == .file && m.byteSize ≤ 4 * 1024 * 1024 then return some (← IO.FS.readFile p)
    return none
  catch _ => return none

/-- `files` but for the root modules' own (`Mathlib.lean`): such a file imports the whole library,
    so that a pull request that adds a module to its list would need every module of it. -/
def withoutRootFiles (roots files : List String) : List String :=
  files.filter fun f => !(moduleOfPath f).any roots.contains

/-- The modules of `roots` that `files` (Lean files of the Lake project `root`, by their paths
    from it) of `roots` import whose object files are in none of `libs` — the build's directories
    and the toolchain's — but for the modules `files` are themselves, unless `withOwn`. A file
    that is a link, or over 4 MiB, is not read. -/
def missingImports (root : System.FilePath) (roots files : List String)
    (libs : List System.FilePath) (withOwn := false) : IO (List String) := do
  let own := if withOwn then [] else files.filterMap moduleOfPath
  let mut missing := []
  for f in files do
    unless (moduleOfPath f).any (underRoots roots) do continue
    let src := (← readRegular (root / f)).getD ""
    for m in headerImports src do
      if !underRoots roots m || own.contains m || missing.contains m then continue
      let rel := ("/".intercalate (m.splitOn ".")) ++ ".olean"
      let mut found := false
      for l in libs do
        if ← (l / rel).pathExists then
          found := true
          break
      unless found do missing := missing ++ [m]
  return missing

/-- The number of files named `*.<ext>` at the paths `paths`, files or directories, links not
    followed. -/
def countFiles (paths : List System.FilePath) (ext : String) : IO Nat := do
  let there ← paths.filterM (·.pathExists)
  if there.isEmpty then return 0
  let o ← IO.Process.output { cmd := "find", args := #["-P"] ++ (there.map (·.toString)).toArray
    ++ #["-type", "f", "-name", s!"*.{ext}", "-printf", "x"] }
  return o.stdout.length

/-- The paths that hold the modules of `roots` below `dir`, with extension `ext`: `R.ext` and
    `R/`. -/
def rootPaths (dir : System.FilePath) (roots : List String) (ext : String) :
    List System.FilePath :=
  roots.flatMap fun r =>
    let p := dir / ("/".intercalate (r.splitOn "."))
    [p.addExtension ext, p]

/-- The number of Lean files of the project `root`, its `.lake` and `.git` left out. -/
def countSources (root : System.FilePath) : IO Nat := do
  let o ← IO.Process.output { cmd := "find", args := #["-P", root.toString, "(", "-path",
    (root / ".lake").toString, "-o", "-path", (root / ".git").toString, ")", "-prune", "-o",
    "-type", "f", "-name", "*.lean", "-printf", "x"] }
  return o.stdout.length

/-- Whether a build of `oleans` object files is too thin to be the build of `sources` Lean files:
    under half of them. -/
def thinBuild (oleans sources : Nat) : Bool := oleans * 2 < sources

/-- Why the build of the Lake project `root` serves nothing of the pull request, if it does not
    (see above): the build's own object files `oleans`, the toolchain's directory `toolchain`, the
    base `base`. Says on standard error why it falls back to the count of files. -/
def noBuildReason (root toolchain : System.FilePath) (oleans : Nat) (base : Option String) :
    IO (Option String) := do
  let roots ← projectRoots root
  let changed ← match base with
    | some b => changedLeanFiles root b
    | none => pure (.error "no base commit was named (`agent show` first)")
  let fallback ← match roots, changed with
    | _ :: _, .ok files => do
      let libs := (← leanPathOf root) ++ [toolchain / "lib" / "lean"]
      let missing ← missingImports root roots (withoutRootFiles roots files) libs
      return if missing.isEmpty then none else some s!"the build has no object file of \
{namedModules missing}, which the pull request's changed files import"
    | [], _ => pure "the project has no default library (`@[default_target] lean_lib`)"
    | _, .error why => pure why
  IO.eprintln s!"the import check fell back to the count of object files: {fallback}"
  let lib := root / ".lake" / "build" / "lib" / "lean"
  let (built, sources, what) ← if roots.isEmpty then
      pure (oleans, ← countSources root, "the project's")
    else
      pure (← countFiles (rootPaths lib roots "olean") "olean",
        ← countFiles (rootPaths root roots "lean") "lean", ", ".intercalate roots)
  return if thinBuild built sources then some s!"the build has {built} object files of \
{what}, for {sources} Lean files; the import check fell back to this count: {fallback}" else none

/-- The most modules `agent fetch-build` builds itself. -/
def maxOwnBuilds : Nat := 20

/-- The modules the changed files of the pull request import that the fetched build of `root`
    lacks, for `agent fetch-build` to build: those the pull request changes itself, which
    Mathlib's main cache never has and a fork's may have no longer, and what lies between them.
    None where the changed files are not known, where the build is too thin to be one of the
    project (`thinBuild`), or where building them would build more than `maxOwnBuilds` modules,
    those they import in turn and the build lacks among them. -/
def modulesToBuild (root toolchain : System.FilePath) (base : Option String) :
    IO (List String) := do
  let roots ← projectRoots root
  let some base := base | return []
  let .ok files ← changedLeanFiles root base | return []
  let lib := root / ".lake" / "build" / "lib" / "lean"
  if roots.isEmpty || thinBuild (← countFiles (rootPaths lib roots "olean") "olean")
      (← countFiles (rootPaths root roots "lean") "lean") then return []
  let libs := (← leanPathOf root) ++ [toolchain / "lib" / "lean"]
  let wanted ← missingImports root roots (withoutRootFiles roots files) libs (withOwn := true)
  -- What building them builds. Each round adds a module or is the last.
  let mut all := wanted
  let mut next := wanted
  for _ in [0:maxOwnBuilds + 1] do
    if next.isEmpty || all.length > maxOwnBuilds then break
    let sources := next.map fun m => "/".intercalate (m.splitOn ".") ++ ".lean"
    next := (← missingImports root roots sources libs (withOwn := true)).filter (!all.contains ·)
    all := all ++ next
  return if all.length > maxOwnBuilds then [] else wanted

/-- The lines of the cache tool's output `said` that say why there is no build of the head: its
    hints, as Mathlib's cache tool words them. -/
def cacheHints (said : String) : List String :=
  let marks := ["predates the cache", "failed part-way", "merge master", "already opened a PR",
    "CI build"]
  Outcome.boundLines ((said.splitOn "\n").filter fun l =>
    marks.any fun m => (l.splitOn m).length > 1)

/-- What the agent is told when the build serves nothing of the pull request (`why`), with the
    cache tool's hints (`hints`), and what its review is to say of it: merging master only when
    the hints say the branch is stale; that CI failed when they say so; no reason otherwise. -/
def noBuildMessage (why : String) (hints : List String) : String :=
  let says (t : String) := hints.any fun l => (l.splitOn t).length > 1
  let said := if hints.isEmpty then "" else
    "\nThe cache tool said:\n" ++ "\n".intercalate (hints.map (s!"  " ++ ·))
  let because :=
    if says "predates the cache" || says "merge master" then
      ": its branch predates a change of the cache, and merging master (or rebasing) and letting \
CI run would give one"
    else if says "failed part-way" then
      ": its CI build failed part-way (merging master may not help)"
    else
      "; no reason is known, so give none"
  s!"the pull request's CI produced no usable build of its head ({why}).{said}\n\
Check nothing (no `agent try-suggestion`, no `agent try-lean`), mark every suggestion \
\"Untested.\", and say in one sentence of the review's summary that its CI has no build of its \
head{because}."

/-- Install the toolchain the Lake project `root` (a real path) pins, with elan's home `elan`,
    and run `lake exe cache get` there in the sandbox, for at most `timeoutSecs`, keeping what it
    fetched under `home`. Before the fetch, the probe (`probeScript`) looks in the same sandbox
    at whether the network reaches the hosts the fetch needs, for the operator. Answers the
    outcome: its code 0 when the build is there, 1 when the fetch failed, 2 when it cannot be run
    here. `outerEnv` adds to the environment the sandbox is started from, which it never sees: for
    the tests. -/
def fetchBuildIn (root home elan : System.FilePath) (repo : Option String)
    (timeoutSecs : Nat := 1200) (outerEnv : Array (String × Option String) := #[])
    (force : Bool := false) (base : Option String := none) : IO FetchOutcome := do
  let deadline := (← IO.monoMsNow) + timeoutSecs * 1000
  if let some r := repo then
    unless repoSlugOk r do return ← cannot "setup" s!"'{r}' is not a repository's owner/name"
  let some bwrap ← findBwrap | return ← cannot "no-sandbox" "bubblewrap (bwrap) is not installed"
  let name ← match ← pinnedToolchainName root with
    | .ok n => pure n
    | .error e => return ← cannot "toolchain" e
  unless toolchainOriginOk name do
    return ← cannot "toolchain" s!"the toolchain {name} is not of \
{", ".intercalate allowedOrigins}"
  let lake := root / ".lake"
  if ← lake.pathExists then
    unless (← IO.FS.realPath lake) == lake do
      return ← cannot "setup" s!"{lake} links out of the checkout"
  else IO.FS.createDirAll lake
  let (stateFile, scratchHome, cache) := fetchDirs home
  -- What an earlier fetch of this task installed stays recorded as installed.
  let earlier : Option FetchState ← do
    if ← stateFile.pathExists then
      pure ((Json.parse (← IO.FS.readFile stateFile)).toOption.bind
        (FetchState.ofJson · |>.toOption))
    else pure none
  let dir := toolchainDir elan name
  let installed := earlier.any (fun e => e.toolchain == name && e.installedToolchain) ||
    !(← (dir / "bin" / "lean").pathExists)
  -- A build an earlier fetch of this checkout made, of this toolchain, is kept, unless `force`:
  -- fetching it again would void the checks made against it.
  let oleansThere ← countOleans (root / ".lake" / "build" / "lib" / "lean")
  if !force && earlier.any (fun e => e.fetched && e.root == root.toString && e.toolchain == name)
      && (← (dir / "bin" / "lean").pathExists) && oleansThere > 0 then
    IO.println s!"the build of {root} is there already ({oleansThere} object files, toolchain \
{name}), fetched earlier: not fetched again, and the checks made against it still count \
(`--force` fetches it again)"
    return { code := 0, errorClass := "ok", reused := true }
  -- Recorded before anything runs: a fetch killed midway is still cleaned up after.
  let state : FetchState :=
    { root := root.toString, toolchain := name, installedToolchain := installed }
  if let some d := stateFile.parent then IO.FS.createDirAll d
  IO.FS.writeFile stateFile state.toJson.compress
  unless ← (dir / "bin" / "lean").pathExists do
    IO.eprintln s!"installing the toolchain {name}"
    let left := (deadline - (← IO.monoMsNow)) / 1000
    if left == 0 then return ← cannot "timeout" "no time is left to install the toolchain"
    IO.FS.createDirAll home
    let install : IO.Process.SpawnArgs :=
      { cmd := "timeout", args := #[toString left, "elan", "toolchain", "install", "--", name]
        cwd := some home }
    let o ← try IO.Process.output install
      catch e => return ← cannot "toolchain" s!"elan did not run: {e}"
    unless o.exitCode == 0 && (← (dir / "bin" / "lean").pathExists) do
      let cls := if o.exitCode == 124 then "timeout"
        else failureClass [] (o.stderr ++ o.stdout) |>.replace "cache-get-failed" "toolchain"
      return ← cannot cls s!"elan could not install {name}: {lastLines (o.stderr ++ o.stdout) 10}"
  let toolchain ← IO.FS.realPath dir
  IO.FS.createDirAll scratchHome
  IO.FS.createDirAll cache
  let scratchHome ← IO.FS.realPath scratchHome
  let cache ← IO.FS.realPath cache
  let env := fetchEnv toolchain scratchHome cache
  let sandbox := fetchSandbox toolchain root scratchHome cache env (← procMode bwrap)
  -- The probe, in the fetch's own sandbox, for a quarter of the time left at most. Nothing of it
  -- is printed.
  let probeMs := min 30000 ((deadline - (← IO.monoMsNow)) / 4)
  let probeCmd := #["/bin/sh", "-c", probeScript probeHosts]
  let probed ← try runBounded bwrap sandbox.args probeCmd probeMs outerEnv
    catch e => return ← cannot "no-sandbox" s!"bwrap did not run: {e}"
  let probe ← match probed with
    | none => pure ["probe: out of time"]
    | some o =>
      if o.exitCode != 0 then
        -- bubblewrap's own failure, the sandbox never started: the fetch would not either.
        IO.eprintln s!"cannot fetch the build: the sandbox did not start: \
{lastLines (o.stderr ++ o.stdout) 10}; check no suggestion, and mark each \"Untested.\""
        return { code := 2, errorClass := "no-sandbox"
                 lines := reportLines [] (o.stderr ++ "\n" ++ o.stdout) }
      pure (Outcome.lastLinesOf o.stdout)
  let commands := fetchCommands toolchain repo (← readRegular (root / "Cache" / "Main.lean"))
  let start ← IO.monoMsNow
  -- One command that succeeded is enough: what the build serves is looked at below.
  let mut exitCode : UInt32 := 1
  -- The class of a pass that failed, if one did.
  let mut failed : Option String := none
  let mut said := ""
  for cmd in commands do
    let left := deadline - (← IO.monoMsNow)
    -- Once there is a build, what is left is also for the modules to build below.
    let limit := if exitCode == 0 then left / 2 else left
    IO.eprintln s!"running `{" ".intercalate (cmd.toList.drop 1 |>.cons "lake")}` in {root}, \
in a sandbox, for at most {limit / 1000} s"
    let out ← try runBounded bwrap sandbox.args cmd limit outerEnv
      catch e =>
        if exitCode == 0 then
          IO.eprintln s!"it did not run ({e}): going on with what was fetched before it"
          failed := some "no-sandbox"
          break
        return ← cannot "no-sandbox" s!"bwrap did not run: {e}" probe
    let some out := out | do
      if exitCode == 0 then
        IO.eprintln "it ran out of time: going on with what was fetched before it"
        failed := some "timeout"
        break
      IO.eprintln s!"`lake exe cache get` ran out of time ({timeoutSecs} s); check no suggestion, \
and mark each \"Untested.\""
      return { code := 1, errorClass := "timeout", lines := probe }
    if exitCode != 0 then exitCode := out.exitCode
    if out.exitCode != 0 then failed := some (failureClass probe (out.stdout ++ out.stderr))
    said := said ++ out.stdout ++ "\n" ++ out.stderr
  let secs := ((← IO.monoMsNow) - start) / 1000
  -- What the changed files import of each other is built here, for half the time left at most. A
  -- build that fails or is cut short undoes nothing: `try-suggestion` says what it lacks.
  if exitCode == 0 then
    let own ← try modulesToBuild root toolchain base catch _ => pure []
    unless own.isEmpty do
      let ms := (deadline - (← IO.monoMsNow)) / 2
      IO.eprintln s!"building {namedModules own}, which the pull request's changed files import \
and the cache does not have, for at most {ms / 1000} s"
      let cmd := #[(toolchain / "bin" / "lake").toString, "build"] ++ own.toArray
      match ← (runBounded bwrap sandbox.args cmd ms outerEnv).toBaseIO with
      | .ok (some o) => unless o.exitCode == 0 do
        IO.eprintln s!"`lake build` failed (exit {o.exitCode}):\n\
{lastLines (o.stdout ++ "\n" ++ o.stderr) 10}"
      | .ok none => IO.eprintln "`lake build` ran out of time"
      | .error e => IO.eprintln s!"`lake build` did not run: {e}"
  let oleans ← countOleans (root / ".lake" / "build" / "lib" / "lean")
  if exitCode == 0 && oleans > 0 then
    -- Whether the build serves the pull request: its changed files' imports, or its size.
    let why ← noBuildReason root toolchain oleans base
    if let some why := why then
      -- A fetch that failed beside one that did not says nothing of the pull request's CI.
      if let some cls := failed then
        IO.eprintln s!"a fetch failed, and {why}:\n{lastLines said 30}\n\
check no suggestion, and mark each \"Untested.\""
        return { code := 1, errorClass := cls, lines := reportLines probe said }
      let hints := cacheHints said
      IO.eprintln s!"{lastLines said 10}\n\ncannot use the build: {noBuildMessage why hints}"
      return { code := 1, errorClass := "no-build"
               lines := Outcome.boundLines
                 ((s!"no build: {why}" :: hints) ++ Outcome.lastLinesOf said
                   |>.take Outcome.maxLines) }
    IO.eprintln (lastLines said 10)
    let named := ([repo, some mathlibRepo].filterMap id).find? fun r =>
      commands.contains (fetchCommand toolchain (some r))
    IO.println s!"fetched the build of {root} in {secs} s: {oleans} object files, toolchain \
{name}, cache of {named.getD "the repository the cache tool picked"}"
    IO.FS.writeFile stateFile { state with fetched := true }.toJson.compress
    -- What the probe found diagnoses nothing here, and is not reported.
    return { code := 0, errorClass := "ok" }
  IO.eprintln s!"`lake exe cache get` failed (exit {exitCode}, {oleans} object files of \
the project's own) after {secs} s:\n{lastLines said 30}\n\
check no suggestion, and mark each \"Untested.\""
  let cls := if exitCode == 0 then "no-oleans" else failureClass probe said
  return { code := 1, errorClass := cls, lines := reportLines probe said }

/-- `agent fetch-build`: `fetchBuildIn` the Lake project holding the working directory, with
    `$HOME` and elan's home, of the head repository `repo` — or, left out, the one `agent show`
    named (`JobContext`). Its outcome is reported for the job `agent show` showed
    (`reportOutcome`), quietly — but for a build that was there already, which is not fetched
    again unless `force`, nor reported. -/
def fetchBuild (repo : Option String) (timeoutSecs : Nat := 1200) (force : Bool := false) :
    IO UInt32 := do
  let start ← IO.monoMsNow
  let repo ← match repo with
    | some r => pure (some r)
    | none => pure ((← readJobContext).bind (·.headRepo))
  let outcome ← do
    let some home ← IO.getEnv "HOME" | cannot "setup" "HOME is not set"
    let some root ← findLakeRoot (← IO.FS.realPath (← IO.currentDir))
      | cannot "setup" "the working directory is in no Lake project"
    let base := (← readJobContext).bind (·.baseSha)
    fetchBuildIn root home (← elanHome) repo timeoutSecs (force := force) (base := base)
  if outcome.reused then return 0
  -- `hashesSuggestions`: this CLI's `try-suggestion` names what it checked, so that `agent
  -- submit` holds the run's suggestions to their checks.
  reportOutcome { kind := .fetchBuild, exitCode := outcome.code.toNat
                  durationMs := (← IO.monoMsNow) - start, errorClass := some outcome.errorClass
                  lines := outcome.lines, hashesSuggestions := true }
  return outcome.code

/-- What may be deleted of `target`, whose parent really is `parentReal`: the path itself, as it
    lies in that real parent, when it is strictly inside one of `allowed` (real paths) and names a
    file, not `.` or `..`. A link is deleted as a link, never followed. -/
def deletable (target parentReal : System.FilePath) (allowed : List System.FilePath) :
    Option System.FilePath := do
  let some n := target.fileName | none
  guard (!n.isEmpty && n != "." && n != ".." && target.isAbsolute && parentReal.isAbsolute)
  let real := parentReal / n
  guard (allowed.any fun a => isUnder real a && real != a &&
    !(a.toString.dropEndWhile (· == '/')).isEmpty)
  return real

/-- The parent of `p` as it really is, when it exists. -/
private def realParent (p : System.FilePath) : IO (Option System.FilePath) := do
  let some d := p.parent | return none
  unless ← d.pathExists do return none
  return some (← IO.FS.realPath d)

/-- What `agent cleanup` deletes, in the Lake project `root`, with `home` the task's home: the
    build and the packages, each with `true` — only in the checkout — then the scratch directory,
    the toolchain `state` says the fetch installed and the state file, each with `false` — only in
    the home. -/
def cleanupTargets (root home elan : System.FilePath) (state : Option FetchState) :
    List (System.FilePath × Bool) :=
  let (stateFile, _, _) := fetchDirs home
  [(root / ".lake" / "build", true), (root / ".lake" / "packages", true),
   (fetchWork home, false)] ++
  ((state.filter (·.installedToolchain) |>.filter (toolchainNameOk ·.toolchain)
    |>.map (toolchainDir elan ·.toolchain)).toList.map (·, false)) ++ [(stateFile, false)]

/-- Delete what `agent fetch-build` made in the Lake project `root` (a real path), with `home`
    the task's home and `elan` elan's (`cleanupTargets`), each only where `deletable` allows it —
    the build inside `root`, through a `.lake` that is no link, the rest inside `home`. Nothing of
    the fetch's is left running to kill: its sandbox's pid namespace went with it. Answers whether
    everything allowed is gone. -/
def cleanupIn (root home elan : System.FilePath) : IO Bool := do
  let homeReal ← IO.FS.realPath home
  let (stateFile, _, _) := fetchDirs home
  let state : Option FetchState ← do
    if ← stateFile.pathExists then
      pure ((Json.parse (← IO.FS.readFile stateFile)).toOption.bind
        (FetchState.ofJson · |>.toOption))
    else pure none
  let lake := root / ".lake"
  let lakeLinked := (← lake.pathExists) && (← IO.FS.realPath lake) != lake
  let mut failed := false
  for (t, inCheckout) in cleanupTargets root home elan state do
    if inCheckout && lakeLinked then
      IO.eprintln s!"not deleting {t}: {lake} is a link"
      failed := true
      continue
    let some parent ← realParent t | continue
    let some real := deletable t parent (if inCheckout then [root] else [homeReal])
      | IO.eprintln s!"not deleting {t}: it is outside {if inCheckout then root else homeReal}"
        failed := true
        continue
    -- `rm` deletes a link as a link, and never follows one inside.
    let o ← IO.Process.output { cmd := "rm", args := #["-rf", "--one-file-system", "--",
      real.toString] }
    if o.exitCode == 0 then IO.println s!"deleted {real}"
    else
      IO.eprintln s!"could not delete {real}: {o.stderr.trimAscii}"
      failed := true
  return !failed

/-- `agent cleanup`: `cleanupIn` the Lake project holding the working directory, with `$HOME`.
    Exits 0 when everything is gone, 1 otherwise. -/
def cleanup : IO UInt32 := do
  let some home ← IO.getEnv "HOME" | do IO.eprintln "error: HOME is not set"; return 1
  let some root ← findLakeRoot (← IO.FS.realPath (← IO.currentDir))
    | do IO.eprintln "error: the working directory is in no Lake project"; return 1
  return if ← cleanupIn root home (← elanHome) then 0 else 1

/-- What `agent submit` says after an accepted review when a fetch left a build behind. -/
def cleanupReminder : IO (Option String) := do
  let some home ← IO.getEnv "HOME" | return none
  let (stateFile, _, _) := fetchDirs home
  if ← stateFile.pathExists then
    return some "Now run `diff-reviewer agent cleanup` in the checkout, as the last step: it \
deletes the build, the cache and the toolchain `agent fetch-build` downloaded."
  return none

/-- `agent fetch-build`'s flags: `--force` (fetch the build again though an earlier fetch left
    it there), then `--repo <owner/name>` and `--timeout <s>` (1200 when left out, at least 1),
    any of them, in this order. -/
def fetchBuildFlags : List String → Option (Option String × Nat × Bool)
  | "--force" :: rest => (fetchBuildFlags rest).bind fun (r, t, f) =>
    if f then none else some (r, t, true)
  | [] => some (none, 1200, false)
  | ["--repo", r] => some (some r, 1200, false)
  | ["--timeout", t] => do let t ← t.toNat?; guard (t ≥ 1); return (none, t, false)
  | ["--repo", r, "--timeout", t] => do let t ← t.toNat?; guard (t ≥ 1); return (some r, t, false)
  | _ => none

end DiffReviewer.Agent