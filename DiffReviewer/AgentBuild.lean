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

What it installed is recorded in `~/.cache/diff-reviewer/fetch-build.json`, outside the
sandbox's reach. `agent cleanup` deletes the build (`.lake/build`, `.lake/packages`), the scratch
directory and the toolchain the fetch installed, never a path outside the checkout and `$HOME`,
and never through a link: each path is taken as its parent really is.
-/

namespace DiffReviewer.Agent

/-- What a fetch was: the checkout, the toolchain, and whether the fetch installed it. -/
structure FetchState where
  root : String
  toolchain : String
  installedToolchain : Bool
  /-- The user namespaces of the fetch's sandboxes, whose processes `agent cleanup` kills, should
      a fetch have been killed before it could. -/
  namespaces : List String := []
  deriving Repr, BEq

def FetchState.toJson (s : FetchState) : Json :=
  .mkObj [("root", s.root), ("toolchain", s.toolchain),
          ("installedToolchain", s.installedToolchain),
          ("namespaces", .arr (s.namespaces.map Json.str).toArray)]

def FetchState.ofJson (j : Json) : Except String FetchState := do
  return { root := ← j.getObjValAs? String "root", toolchain := ← j.getObjValAs? String "toolchain"
           installedToolchain := ← j.getObjValAs? Bool "installedToolchain"
           namespaces := ((j.getObjValAs? (Array String) "namespaces").toOption.getD #[]).toList }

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
    repository is known. -/
def fetchCommand (toolchain : System.FilePath) (repo : Option String) : Array String :=
  #[(toolchain / "bin" / "lake").toString, "exe", "cache", "get"] ++
    (repo.map (s!"--repo={·}")).toArray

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

private def cannot (msg : String) : IO UInt32 := do
  IO.eprintln s!"cannot fetch the build: {msg}; check no suggestion, and mark each \"Untested.\""
  return 2

/-- Install the toolchain the Lake project `root` (a real path) pins, with elan's home `elan`,
    and run `lake exe cache get` there in the sandbox, for at most `timeoutSecs`, keeping what it
    fetched under `home`. Answers 0 when the build is there, 1 when the fetch failed, 2 when it
    cannot be run here. `outerEnv` adds to the environment the sandbox is started from, which it
    never sees: for the tests. -/
def fetchBuildIn (root home elan : System.FilePath) (repo : Option String)
    (timeoutSecs : Nat := 1200) (outerEnv : Array (String × Option String) := #[]) :
    IO UInt32 := do
  let deadline := (← IO.monoMsNow) + timeoutSecs * 1000
  if let some r := repo then
    unless repoSlugOk r do return ← cannot s!"'{r}' is not a repository's owner/name"
  let some bwrap ← findBwrap | return ← cannot "bubblewrap (bwrap) is not installed"
  let name ← match ← pinnedToolchainName root with
    | .ok n => pure n
    | .error e => return ← cannot e
  unless toolchainOriginOk name do
    return ← cannot s!"the toolchain {name} is not of {", ".intercalate allowedOrigins}"
  let lake := root / ".lake"
  if ← lake.pathExists then
    unless (← IO.FS.realPath lake) == lake do
      return ← cannot s!"{lake} links out of the checkout"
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
  -- Recorded before anything runs: a fetch killed midway is still cleaned up after.
  let state : IO.Ref FetchState ← IO.mkRef
    { root := root.toString, toolchain := name, installedToolchain := installed
      namespaces := (earlier.map (·.namespaces)).getD [] }
  let save : IO Unit := do
    if let some d := stateFile.parent then IO.FS.createDirAll d
    IO.FS.writeFile stateFile (← state.get).toJson.compress
  save
  unless ← (dir / "bin" / "lean").pathExists do
    IO.eprintln s!"installing the toolchain {name}"
    let left := (deadline - (← IO.monoMsNow)) / 1000
    if left == 0 then return ← cannot "no time is left to install the toolchain"
    IO.FS.createDirAll home
    let install : IO.Process.SpawnArgs :=
      { cmd := "timeout", args := #[toString left, "elan", "toolchain", "install", "--", name]
        cwd := some home }
    let o ← try IO.Process.output install
      catch e => return ← cannot s!"elan did not run: {e}"
    unless o.exitCode == 0 && (← (dir / "bin" / "lean").pathExists) do
      return ← cannot s!"elan could not install {name}: {lastLines (o.stderr ++ o.stdout) 10}"
  let toolchain ← IO.FS.realPath dir
  IO.FS.createDirAll scratchHome
  IO.FS.createDirAll cache
  let scratchHome ← IO.FS.realPath scratchHome
  let cache ← IO.FS.realPath cache
  let env := fetchEnv toolchain scratchHome cache
  let sandbox := fetchSandbox toolchain root scratchHome cache env (← procMode bwrap)
  let cmd := fetchCommand toolchain repo
  IO.eprintln s!"running `{" ".intercalate (cmd.toList.drop 1 |>.cons "lake")}` in {root}, \
in a sandbox, for at most {(deadline - (← IO.monoMsNow)) / 1000} s"
  let start ← IO.monoMsNow
  let record (ns : String) : IO Unit := do
    state.modify fun st => { st with namespaces := st.namespaces ++ [ns] }
    save
  let out ← try runBounded bwrap sandbox.args cmd (deadline - start) outerEnv record
    catch e => return ← cannot s!"bwrap did not run: {e}"
  let secs := ((← IO.monoMsNow) - start) / 1000
  let some out := out | do
    IO.eprintln s!"`lake exe cache get` ran out of time ({timeoutSecs} s); check no suggestion, \
and mark each \"Untested.\""
    return 1
  let oleans ← countOleans (root / ".lake" / "build" / "lib" / "lean")
  if out.exitCode == 0 && oleans > 0 then
    IO.eprintln (lastLines (out.stdout ++ "\n" ++ out.stderr) 10)
    IO.println s!"fetched the build of {root} in {secs} s: {oleans} object files, toolchain \
{name}, cache of {repo.getD "the repository the cache tool picked"}"
    return 0
  IO.eprintln s!"`lake exe cache get` failed (exit {out.exitCode}, {oleans} object files of \
the project's own) after {secs} s:\n{lastLines (out.stdout ++ "\n" ++ out.stderr) 30}\n\
check no suggestion, and mark each \"Untested.\""
  return 1

/-- `agent fetch-build`: `fetchBuildIn` the Lake project holding the working directory, with
    `$HOME` and elan's home. -/
def fetchBuild (repo : Option String) (timeoutSecs : Nat := 1200) : IO UInt32 := do
  let some home ← IO.getEnv "HOME" | return ← cannot "HOME is not set"
  let some root ← findLakeRoot (← IO.FS.realPath (← IO.currentDir))
    | return ← cannot "the working directory is in no Lake project"
  fetchBuildIn root home (← elanHome) repo timeoutSecs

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
    the build inside `root`, through a `.lake` that is no link, the rest inside `home` — after
    killing what is left of the fetch's sandboxes (`killNamespace`). Answers whether everything
    allowed is gone. -/
def cleanupIn (root home elan : System.FilePath) : IO Bool := do
  let homeReal ← IO.FS.realPath home
  let (stateFile, _, _) := fetchDirs home
  let state : Option FetchState ← do
    if ← stateFile.pathExists then
      pure ((Json.parse (← IO.FS.readFile stateFile)).toOption.bind
        (FetchState.ofJson · |>.toOption))
    else pure none
  let own ← ownUserNamespace
  for ns in (state.map (·.namespaces)).getD [] do
    let n ← killNamespace ns own
    if n > 0 then IO.println s!"killed {n} processes left by the fetch's sandbox"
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

/-- `agent fetch-build`'s flags: `--repo <owner/name>` and `--timeout <s>` (1200 when left out, at
    least 1), either or both, in this order. -/
def fetchBuildFlags : List String → Option (Option String × Nat)
  | [] => some (none, 1200)
  | ["--repo", r] => some (some r, 1200)
  | ["--timeout", t] => do let t ← t.toNat?; guard (t ≥ 1); return (none, t)
  | ["--repo", r, "--timeout", t] => do let t ← t.toNat?; guard (t ≥ 1); return (some r, t)
  | _ => none

end DiffReviewer.Agent