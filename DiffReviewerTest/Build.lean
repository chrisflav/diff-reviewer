import DiffReviewerTest.Basic
import DiffReviewerTest.Workers
import DiffReviewer.AgentBuild
import DiffReviewer.Orchestra
import DiffReviewer.Checks

/-!
# Fetching a pull request's build, and deleting it

`agent fetch-build`'s sandbox, environment and command; `agent cleanup`'s guard and what it
deletes; the `/proc` a sandbox has; how bubblewrap is given its options; the node reviews are
queued on.
-/

namespace DiffReviewerTest.Build

open DiffReviewer
open Lean (Json)

/-- The values that follow `flag` in `args`, each `n` long. -/
private def after (args : Array String) (flag : String) (n : Nat := 2) : List (List String) :=
  (List.range args.size).filterMap fun i =>
    if args[i]! == flag then some ((args.toList.drop (i + 1)).take n) else none

private def has (args : Array String) (flag : String) : Bool := args.contains flag

/-- A sandbox gets a `/proc` of its own (`--proc`), or the machine's read-only (`--ro-bind`) and
    the shim preloaded, and either way every namespace of its own, the pid namespace among them;
    `try-suggestion`'s has no network. -/
def procModes : Test := do
  let fresh := Agent.sandboxArgs "/tc" "/root" "/scratch" ["/cache"] [("PATH", "/tc/bin")] .fresh
  let host := Agent.sandboxArgs "/tc" "/root" "/scratch" ["/cache"] [("PATH", "/tc/bin")]
    (.host "/shim.so")
  return check (after fresh "--proc" 1 == [["/proc"]] &&
      !(after fresh "--ro-bind").contains ["/proc", "/proc"] && !has fresh "LD_PRELOAD")
      s!"fresh: {fresh}"
    ++ check (!has host "--proc" && (after host "--ro-bind").contains ["/proc", "/proc"])
      s!"host: {host}"
    ++ check ((after host "--ro-bind").contains ["/shim.so", "/run/procself.so"] &&
        (after host "--setenv").contains ["LD_PRELOAD", "/run/procself.so"])
      s!"host: the shim, bound and preloaded: {host}"
    ++ check (!has fresh "--share-net" && has fresh "--unshare-all" && has fresh "--clearenv")
      "no network, every namespace, no environment"
    ++ check (["--unshare-all", "--unshare-user", "--clearenv"].all (has host) &&
        !has host "--share-net") "with the machine's /proc too: every namespace, pids among them"
    ++ checkEq (Agent.ProcMode.host) (.host Agent.procSelfShim) "the image's shim by default"
    ++ checkEq (after fresh "--bind") [["/scratch", "/scratch"]] "only the scratch is writable"
    ++ checkEq (after fresh "--ro-bind") [["/tc", "/tc"], ["/root", "/root"], ["/cache", "/cache"]]
      "the toolchain, the project and the cache, read-only"
    ++ check (!has fresh "--") "the command is not among the options"

/-- A `lean-toolchain` is a toolchain's name or nothing: no path out of elan's toolchains, and
    no file linked out of the checkout. -/
def toolchainsAreChecked : Test := do
  let dir ← IO.FS.createTempDir
  try
    let root ← IO.FS.realPath dir
    IO.FS.writeFile (root / "lean-toolchain") "leanprover/lean4:v4.31.0\n"
    let good ← Agent.pinnedToolchainName root
    IO.FS.writeFile (root / "lean-toolchain") "leanprover/lean4:../../../etc"
    let dots ← Agent.pinnedToolchainName root
    IO.FS.writeFile (root / "lean-toolchain") "v4.31.0 && rm -rf ~"
    let shell ← Agent.pinnedToolchainName root
    IO.FS.removeFile (root / "lean-toolchain")
    let none' ← Agent.pinnedToolchainName root
    return checkEq good.toOption (some "leanprover/lean4:v4.31.0") "a toolchain's name"
      ++ check (dots matches .error _) "a path out of elan's toolchains"
      ++ check (shell matches .error _) "a shell command"
      ++ check (none' matches .error _) "no lean-toolchain"
      ++ check (Agent.toolchainNameOk "leanprover/lean4:v4.31.0-rc1" &&
          Agent.toolchainNameOk "v4.31.0" && !Agent.toolchainNameOk "" &&
          !Agent.toolchainNameOk ".." && !Agent.toolchainNameOk "a/../b" &&
          !Agent.toolchainNameOk "leanprover/lean4:v4\n" &&
          !Agent.toolchainNameOk ("".pushn 'a' 201)) "toolchain names"
      ++ checkEq (Agent.toolchainDir "/h/.elan" "leanprover/lean4:v4.31.0")
        ("/h/.elan/toolchains/leanprover--lean4---v4.31.0" : System.FilePath) "its directory"
  finally IO.FS.removeDirAll dir

/-- The fetch runs `lake exe cache get` with the head repository; its sandbox has the network,
    writes only the checkout's `.lake`, the scratch `HOME` and the cache directory, and is given
    nothing of the agent's environment but the proxy and the CA bundle — whose file it reads. -/
def theFetchIsSandboxed : Test := do
  let tc : System.FilePath := "/h/.elan/toolchains/leanprover--lean4---v4.31.0"
  let env := Agent.fetchEnv tc "/h/scratch" "/h/cache"
  let s := Agent.fetchSandbox tc "/work" "/h/scratch" "/h/cache" env .fresh
  let args := s.args
  let hostArgs := (Agent.fetchSandbox tc "/work" "/h/scratch" "/h/cache" env (.host "/s")).args
  let keys := env.map (·.1)
  return checkEq keys ["PATH", "HOME", "ELAN_HOME", "MATHLIB_CACHE_DIR", "LANG"]
      "the environment's variables, and no other"
    ++ checkEq (env.lookup "HOME") (some "/h/scratch") "a scratch HOME"
    ++ checkEq (env.lookup "MATHLIB_CACHE_DIR") (some "/h/cache") "the cache directory"
    ++ checkEq (env.lookup "ELAN_HOME") (some "/h/.elan") "elan's home"
    ++ checkEq (env.lookup "PATH") (some s!"{tc}/bin:/usr/local/bin:/usr/bin:/bin")
      "the toolchain first on the PATH"
    ++ checkEq (after args "--bind") [["/work/.lake", "/work/.lake"],
        ["/h/scratch", "/h/scratch"], ["/h/cache", "/h/cache"]] "the writable paths"
    ++ check ((after args "--ro-bind").contains ["/work", "/work"] &&
        (after args "--ro-bind").contains [tc.toString, tc.toString]) "the checkout read-only"
    ++ check ((after args "--ro-bind-try").contains ["/etc/ssl", "/etc/ssl"] &&
        (after args "--ro-bind-try").contains ["/etc/resolv.conf", "/etc/resolv.conf"])
      "the system's CA bundle and the resolver read-only"
    ++ check (!(args.any fun a => (a.toLower.splitOn "proxy").length > 1))
      "no proxy among the options"
    ++ check (has args "--share-net" && has args "--unshare-all" && has args "--clearenv")
      "the network, and every other namespace its own"
    ++ check ((after hostArgs "--ro-bind").contains ["/proc", "/proc"] &&
        has hostArgs "--share-net" && has hostArgs "--unshare-all")
      "with the machine's /proc: the network, and pids of its own"
    ++ checkEq (after args "--chdir" 1) [["/work"]] "started in the checkout"
    ++ checkEq (Agent.fetchCommand tc (some "someone/mathlib4"))
      #[s!"{tc}/bin/lake", "exe", "cache", "--repo=someone/mathlib4", "get"] "the command"
    ++ checkEq (Agent.fetchCommand tc none) #[s!"{tc}/bin/lake", "exe", "cache", "get"]
      "without a head repository, no --repo"
    ++ checkEq (Agent.fetchCommands tc (some "someone/mathlib4") none)
      [Agent.fetchCommand tc (some "someone/mathlib4")] "a project that is not Mathlib: once"
    ++ checkEq (Agent.fetchCommands tc none (some "--repo= --cache-from="))
      [Agent.fetchCommand tc none] "a tool that reads several caches, left to itself"
    ++ checkEq (Agent.fetchCommands tc none (some "--repo="))
      [Agent.fetchCommand tc (some Agent.mathlibRepo)]
      "a tool that reads one: Mathlib's main cache, named"
    ++ checkEq (Agent.fetchCommands tc (some "someone/mathlib4") (some "--repo="))
      [Agent.fetchCommand tc (some Agent.mathlibRepo),
        Agent.fetchCommand tc (some "someone/mathlib4")] "then the head repository's"
    ++ checkEq (Agent.fetchCommands tc (some "LeanProver-Community/mathlib4") (some "--repo="))
      [Agent.fetchCommand tc (some Agent.mathlibRepo)] "which is not fetched twice"
    ++ checkEq (Agent.fetchCommands tc (some "someone/mathlib4") (some "get, get!"))
      [Agent.fetchCommand tc none] "a tool without `--repo`: the command alone"
    ++ check (Agent.repoSlugOk "some-one/mathlib4" && Agent.repoSlugOk "a.b/c_d" &&
        !Agent.repoSlugOk "a" && !Agent.repoSlugOk "a/b/c" && !Agent.repoSlugOk "-x/y" &&
        !Agent.repoSlugOk "x/.." && !Agent.repoSlugOk "x/y z" && !Agent.repoSlugOk "x/y;rm")
      "repository names"
    ++ checkEq (Agent.fetchBuildFlags []) (some (none, 1200, false)) "no flags"
    ++ checkEq (Agent.fetchBuildFlags ["--repo", "a/b", "--timeout", "60"])
      (some (some "a/b", 60, false)) "both flags"
    ++ checkEq (Agent.fetchBuildFlags ["--force", "--repo", "a/b"]) (some (some "a/b", 1200, true))
      "forced"
    ++ checkEq (Agent.fetchBuildFlags ["--force", "--force"]) none "forced twice"
    ++ checkEq (Agent.fetchBuildFlags ["--repo", "a/b", "--force"]) none "--force last"
    ++ checkEq (Agent.fetchBuildFlags ["--timeout", "0"]) none "a timeout of 0"
    ++ checkEq (Agent.fetchBuildFlags ["--timeout", "60", "--repo", "a/b"]) none "another order"

/-- bubblewrap's options go on its standard input: its command line is `bwrap --args 0 -- cmd`,
    with nothing of the environment it sets, which a fake `bwrap` records. -/
def optionsGoOnStdin : Test := do
  let dir ← IO.FS.createTempDir
  try
    let fake := dir / "bwrap"
    IO.FS.writeFile fake s!"#!/bin/sh\nprintf '%s\\n' \"$@\" > {dir / "argv"}\n\
cat > {dir / "stdin"}\necho ran\n"
    let _ ← IO.Process.run { cmd := "chmod", args := #["+x", fake.toString] }
    let args := #["--clearenv", "--setenv", "HTTPS_PROXY", "http://u:planted-token@proxy"]
    let out ← Agent.runBounded fake args #["lake", "exe", "cache", "get"] 10000
    let argv ← IO.FS.readFile (dir / "argv")
    let stdin ← IO.FS.readBinFile (dir / "stdin")
    return check (out.any (·.stdout == "ran\n")) s!"the fake ran: {out.map (·.stdout)}"
      ++ checkEq argv "--args\n0\n--\nlake\nexe\ncache\nget\n" "its command line"
      ++ checkEq stdin.toList (Agent.nulSeparated args).toList "its options, on its standard input"
      ++ checkEq (Agent.nulSeparated #["a", "b"]).toList [97, 0, 98, 0] "each ended by a NUL"
  finally IO.FS.removeDirAll dir

/-- What `agent cleanup` may delete: a path strictly inside the checkout or the home, as its
    parent really is; never the checkout or the home itself, `..`, or a path whose parent leads
    out. -/
def cleanupIsGuarded : Test := do
  let allowed : List System.FilePath := ["/task/work", "/task/home"]
  return checkEq (Agent.deletable "/task/work/.lake/build" "/task/work/.lake" allowed)
      (some "/task/work/.lake/build") "the build"
    ++ checkEq (Agent.deletable "/task/home/.elan/toolchains/x" "/task/home/.elan/toolchains"
        allowed) (some "/task/home/.elan/toolchains/x") "a toolchain in the home"
    ++ checkEq (Agent.deletable "/task/work/.lake/packages/x/.lake/build" "/etc" allowed) none
      "a parent that leads out of the checkout"
    ++ checkEq (Agent.deletable "/task/work" "/task" allowed) none "the checkout itself"
    ++ checkEq (Agent.deletable "/task/home" "/task" allowed) none "the home itself"
    ++ checkEq (Agent.deletable "/task/work/.." "/task/work" allowed) none "`..`"
    ++ checkEq (Agent.deletable "/task/workshop/x" "/task/workshop" allowed) none
      "a sibling that starts like the checkout"
    ++ checkEq (Agent.deletable "/opt/elan/toolchains/x" "/opt/elan/toolchains" allowed) none
      "a toolchain outside the home"
    ++ checkEq (Agent.deletable "x" "/task/work" allowed) none "a relative path"
    ++ checkEq (Agent.deletable "/x" "/" ["/"]) none "with `/` allowed, still nothing at the top"

/-- `agent cleanup` deletes the build, the packages, the scratch directory, the state file and the
    toolchain the fetch installed — but a link is deleted as a link: what it leads to, outside,
    is left as it was, and so is the checkout's own source. -/
def cleanupDeletesTheBuild : Test := do
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root := base / "work"
    let home := base / "home"
    let outside := base / "outside"
    IO.FS.createDirAll (root / ".lake" / "build" / "lib" / "lean")
    IO.FS.writeFile (root / ".lake" / "build" / "lib" / "lean" / "A.olean") "x"
    IO.FS.createDirAll (root / ".lake" / "packages" / "batteries" / ".lake" / "build")
    IO.FS.writeFile (root / "A.lean") "def a := 1\n"
    IO.FS.writeFile (root / "lakefile.toml") "name = \"a\"\n"
    IO.FS.createDirAll outside
    IO.FS.writeFile (outside / "keep.txt") "keep"
    let _ ← IO.Process.run { cmd := "ln", args := #["-s", outside.toString,
      (root / ".lake" / "packages" / "evil").toString] }
    let elan := home / ".elan"
    let tc := Agent.toolchainDir elan "leanprover/lean4:v4.31.0"
    IO.FS.createDirAll (tc / "bin")
    let other := Agent.toolchainDir elan "leanprover/lean4:v4.30.0"
    IO.FS.createDirAll (other / "bin")
    let (stateFile, scratch, cache) := Agent.fetchDirs home
    IO.FS.createDirAll scratch
    IO.FS.createDirAll cache
    let state : Agent.FetchState :=
      { root := root.toString, toolchain := "leanprover/lean4:v4.31.0", installedToolchain := true }
    IO.FS.writeFile stateFile state.toJson.compress
    let ok ← Agent.cleanupIn root home elan
    return check ok "everything deleted"
      ++ check (!(← (root / ".lake" / "build").pathExists)) "the build"
      ++ check (!(← (root / ".lake" / "packages").pathExists)) "the packages"
      ++ check (!(← (Agent.fetchWork home).pathExists)) "the scratch directory"
      ++ check (!(← stateFile.pathExists)) "the state file"
      ++ check (!(← tc.pathExists)) "the toolchain the fetch installed"
      ++ check (← other.pathExists) "but no other toolchain"
      ++ checkEq (← IO.FS.readFile (outside / "keep.txt")) "keep" "what a link led to"
      ++ check (← (root / "A.lean").pathExists) "the checkout's source"
  finally IO.FS.removeDirAll base

/-- A toolchain the fetch did not install, the state says, is left. -/
def cleanupKeepsAToolchainItFound : Test := do
  let home : System.FilePath := "/task/home"
  let state : Agent.FetchState := { root := "/task/work", toolchain := "v4.31.0"
                                    installedToolchain := false }
  let targets := Agent.cleanupTargets "/task/work" home "/task/home/.elan" (some state)
  let bad := Agent.cleanupTargets "/task/work" home "/task/home/.elan"
    (some { state with toolchain := "../..", installedToolchain := true })
  return check (!targets.any (isUnder ·.1 "/task/home/.elan")) "not installed by the fetch"
    ++ check (!bad.any (isUnder ·.1 "/task/home/.elan")) "a state naming no toolchain"
    ++ checkEq (targets.filter (·.2) |>.map (·.1.toString)) ["/task/work/.lake/build",
        "/task/work/.lake/packages"] "only the build is the checkout's"
where isUnder (p d : System.FilePath) := Agent.isUnder p d

/-- Every queue request of the reviews' client names the node, unless it names its own; without
    one, the request says nothing of a node. -/
def reviewsArePinnedToANode : Test := do
  let r : Orchestra.QueueRequest :=
    { prompt := "p", goal := "g", upstream := "a/b", issueNumber := some 1, externalId := "x" }
  return checkEq ((r.onNode (some "lana")).toJson.getObjValAs? String "node").toOption
      (some "lana") "the node"
    ++ check (!((r.onNode none).toJson.getObjVal? "node" |>.isOk)) "no node, nothing sent"
    ++ checkEq (({ r with node := some "other" }.onNode (some "lana")).node) (some "other")
      "a request's own node wins"

/-- What the agent's environment may hold that the fetch's sandbox must never see: the proxy, in
    every spelling, whose URL carries the task's kleis token, kleis's CA bundle, and tokens. -/
private def planted : Array (String × Option String) :=
  #[("HTTPS_PROXY", some "http://task:planted-secret@kleis:8080"),
    ("https_proxy", some "http://task:planted-secret@kleis:8080"),
    ("HTTP_PROXY", some "http://task:planted-secret@kleis:8080"),
    ("http_proxy", some "http://task:planted-secret@kleis:8080"),
    ("ALL_PROXY", some "http://task:planted-secret@kleis:8080"),
    ("all_proxy", some "http://task:planted-secret@kleis:8080"),
    ("NO_PROXY", some "planted-secret.local"), ("no_proxy", some "planted-secret.local"),
    ("SSL_CERT_FILE", some "/planted-secret/ca.pem"), ("GIT_SSL_CAINFO", some "/planted-secret"),
    ("CURL_CA_BUNDLE", some "/planted-secret"), ("GH_TOKEN", some "planted-secret"),
    ("DIFF_REVIEWER_TOKEN", some "planted-secret")]

/-- The fetch's sandbox, run for real with `/proc` as `proc` gives it: it writes only where it
    may, sees only its environment, and runs the toolchain. -/
private def fetchSandboxRuns (proc : Agent.ProcMode) : Test := do
  let dir ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root := dir / "work"
    let scratch := dir / "home"
    let cache := dir / "cache"
    for d in [root / ".lake", scratch, cache] do IO.FS.createDirAll d
    IO.FS.writeFile (root / "lakefile.toml") "name = \"a\"\n"
    let tc ← IO.FS.realPath ((← Agent.elanHome) / "toolchains" /
      Agent.toolchainDirName (← IO.FS.readFile "lean-toolchain").trimAscii.toString)
    let env := Agent.fetchEnv tc scratch cache
    let s := Agent.fetchSandbox tc root scratch cache env proc
    let some bwrap ← Agent.findBwrap | return #["no bwrap on the PATH"]
    let script := "env | sort; for p in .lake/ok \"$HOME/ok\" \"$MATHLIB_CACHE_DIR/ok\" ok \
/tmp/ok; do touch \"$p\" 2>/dev/null && echo \"wrote $p\"; done; lean --version; \
lake --version"
    let some out ← Agent.runBounded bwrap s.args #["sh", "-c", script] 60000
      planted
      | return #["the fetch's sandbox ran out of time"]
    let said := out.stdout ++ out.stderr
    return check (out.exitCode == 0) s!"the fetch's sandbox ran: {said}"
      ++ check ((said.splitOn "planted-secret").length == 1) s!"no token: {said}"
      ++ check ((said.toLower.splitOn "proxy").length == 1) s!"no proxy: {said}"
      ++ check ((said.splitOn "Lean (version").length > 1 &&
          (said.splitOn "Lake version").length > 1) s!"lean and lake run: {said}"
      ++ check (← (root / ".lake" / "ok").pathExists) "the checkout's .lake is written"
      ++ check (← (scratch / "ok").pathExists) "the scratch HOME is written"
      ++ check (← (cache / "ok").pathExists) "the cache is written"
      ++ check (!(← (root / "ok").pathExists)) "the checkout is not"
  finally IO.FS.removeDirAll dir

/-- `ProcMode.host` with the shim of the image (`docker/shim/procself.c`) compiled for the test,
    where there are `bwrap` and a C compiler; skipped otherwise. -/
private def withShim (t : Agent.ProcMode → Test) : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let dir ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let so := dir / "libprocself.so"
    let o ← try IO.Process.output { cmd := "cc", args := #["-shared", "-fPIC", "-O2", "-Wall",
        "-Werror", "-o", so.toString, "docker/shim/procself.c", "-ldl"] }
      catch e => pure { exitCode := 1, stdout := "", stderr := toString e }
    unless o.exitCode == 0 do
      IO.println s!"    (skipped: the shim did not compile: {o.stderr.trimAscii})"
      return #[]
    t (.host so)
  finally IO.FS.removeDirAll dir

/-- The sandbox tests of `agent try-suggestion` again, with the machine's `/proc` bound read-only,
    as in a container, in a pid namespace of its own: `lean` finds itself through the shim and
    elaborates, sees no secret, writes nothing. And the fetch's sandbox writes only where it may,
    sees only its environment, and runs `lean` and `lake`. Without the shim, a toolchain before
    v4.37 cannot find itself there. -/
def theHostProcSandboxWorks : Test := withShim fun host => do
  let before ← Agent.procModeRef.get
  Agent.procModeRef.set (some host)
  try
    let tried ← Workers.suggestionsAreTriedInASandbox
    let some bwrap ← Agent.findBwrap | return #["no bwrap"]
    let tc ← IO.FS.realPath ((← Agent.elanHome) / "toolchains" /
      Agent.toolchainDirName (← IO.FS.readFile "lean-toolchain").trimAscii.toString)
    let bare (proc : Agent.ProcMode) : IO String := do
      let args := Agent.Sandbox.args { readOnly := [tc], env := [("PATH", s!"{tc}/bin:/bin")]
                                       chdir := "/", proc }
      let some o ← Agent.runBounded bwrap args #["lean", "--version"] 30000 | return "timeout"
      return o.stdout ++ o.stderr
    let withIt ← bare host
    let without ← bare (.host "/dev/null")
    return tried ++ (← fetchSandboxRuns host)
      ++ check ((withIt.splitOn "Lean (version").length > 1) s!"with the shim, lean: {withIt}"
      -- Lean v4.37 no longer needs `/proc` to find itself, so with this repository's toolchain
      -- the run without the shim may succeed; older toolchains, which reviews still pin, cannot.
      ++ check ((without.splitOn "failed to locate application").length > 1 ||
          (without.splitOn "Lean (version").length > 1)
        s!"without it, lean either cannot find itself or does not need it: {without}"
  finally Agent.procModeRef.set before

/-- The fetch's sandbox with a `/proc` of its own. Skipped without `bwrap`. -/
def theFetchSandboxRuns : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  fetchSandboxRuns .fresh

/-- A Lake project in `base/work`, of the repository's toolchain, whose `cache` executable is
    `main`, the contents of `Cache.lean`. -/
private def toyProject (base : System.FilePath) (main : String) : IO System.FilePath := do
  let root := base / "work"
  IO.FS.createDirAll root
  IO.FS.writeFile (root / "lean-toolchain") (← IO.FS.readFile "lean-toolchain")
  IO.FS.writeFile (root / "lakefile.lean")
    "import Lake\nopen Lake DSL\n\npackage smoke\n\nlean_exe cache where\n  root := `Cache\n"
  IO.FS.writeFile (root / "lake-manifest.json") "{\"version\": \"1.1.0\", \"packagesDir\": \
\".lake/packages\", \"packages\": [], \"name\": \"smoke\", \"lakeDir\": \".lake\"}\n"
  IO.FS.writeFile (root / "Cache.lean") main
  return root

/-- `agent fetch-build` end to end, on a project whose `cache` executable writes the environment
    it was run with into its build: started from an environment holding the proxy, its token and
    kleis's CA bundle, the pull request's code sees none of them. Skipped without `bwrap`. -/
def theFetchSeesNoProxy : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root ← toyProject base "def main (args : List String) : IO Unit := do
  let env ← IO.Process.output { cmd := \"env\" }
  IO.FS.createDirAll \".lake/build/lib/lean\"
  IO.FS.writeFile \".lake/build/lib/lean/Env.olean\" (toString args ++ \"\\n\" ++ env.stdout)
"
    let fetched ← Agent.fetchBuildIn root (base / "home") (← Agent.elanHome)
      (some "someone/mathlib4") 300 planted
    let code := fetched.code
    let said ← IO.FS.readFile (root / ".lake" / "build" / "lib" / "lean" / "Env.olean")
    return checkEq code 0 "the fetch"
      ++ checkEq fetched.errorClass "ok" "reported ok"
      ++ checkEq fetched.lines [] "a fetch that succeeded reports no line, the probe's neither"
      ++ check ((said.splitOn "[--repo=someone/mathlib4, get]").length > 1)
        s!"`cache get` with the head repository: {said}"
      ++ check ((said.splitOn "planted-secret").length == 1) s!"no token: {said}"
      ++ check ((said.toLower.splitOn "proxy").length == 1) s!"no proxy variable: {said}"
      ++ check (["SSL_CERT_FILE", "GIT_SSL_CAINFO", "CURL_CA_BUNDLE"].all
          fun v => (said.splitOn v).length == 1)
        s!"no CA bundle of kleis's: {said}"
  finally IO.FS.removeDirAll base

/-- `agent fetch-build` with a Mathlib checkout's cache tool of before Lean v4.30: one that takes
    `--repo` before the command only, and without it fails for want of an `origin` remote. It is
    run for the main cache, then for the head repository's, whose failure — its cache is gone —
    does not undo the first. Skipped without `bwrap`. -/
def anOldCacheToolIsFetchedWith : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root ← toyProject base "def main (args : List String) : IO UInt32 := do
  let [repo, \"get\"] := args | do IO.eprintln \"No such remote 'origin'\"; return 1
  unless repo.startsWith \"--repo=\" do return 1
  IO.FS.createDirAll \".lake/build/lib/lean\"
  let h ← IO.FS.Handle.mk \".lake/build/lib/lean/A.olean\" .append
  h.putStrLn repo
  if repo == \"--repo=slow/mathlib4\" then IO.sleep 600000
  return if repo == \"--repo=leanprover-community/mathlib4\" then 0 else 1
"
    IO.FS.createDirAll (root / "Cache")
    IO.FS.writeFile (root / "Cache" / "Main.lean") "-- --repo=OWNER/REPO\n"
    let ran := root / ".lake" / "build" / "lib" / "lean" / "A.olean"
    let hidden ← Agent.fetchBuildIn root (base / "home") (← Agent.elanHome) none 300
    let runs1 ← IO.FS.readFile ran
    IO.FS.removeFile ran
    let known ← Agent.fetchBuildIn root (base / "home") (← Agent.elanHome)
      (some "someone/mathlib4") 300 (force := true)
    let runs2 ← IO.FS.readFile ran
    let slow ← Agent.fetchBuildIn root (base / "home") (← Agent.elanHome)
      (some "slow/mathlib4") 40 (force := true)
    return checkEq (hidden.code, hidden.errorClass) (0, "ok") "with no head repository named"
      ++ checkEq runs1 "--repo=leanprover-community/mathlib4\n" "the main cache alone"
      ++ checkEq (known.code, known.errorClass) (0, "ok") "with a fork whose cache is gone"
      ++ checkEq runs2 "--repo=leanprover-community/mathlib4\n--repo=someone/mathlib4\n"
        "the main cache, then the fork's"
      ++ checkEq (slow.code, slow.errorClass) (0, "ok")
        "a fork's cache that does not answer in time leaves what the main cache gave"
  finally IO.FS.removeDirAll base

/-- A second `agent fetch-build` of a checkout whose build an earlier one fetched fetches nothing,
    and is not reported: the checks made against the build keep counting; `force` fetches it
    again. Skipped without `bwrap`. -/
def aFetchedBuildIsKept : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root ← toyProject base "def main : IO Unit := do
  IO.FS.createDirAll \".lake/build/lib/lean\"
  let n := (← (IO.FS.readFile \".lake/build/lib/lean/A.olean\").toBaseIO).toOption.getD \"\"
  IO.FS.writeFile \".lake/build/lib/lean/A.olean\" (n ++ \"x\")
"
    let home := base / "home"
    let first ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300
    let again ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300
    let runs1 ← IO.FS.readFile (root / ".lake" / "build" / "lib" / "lean" / "A.olean")
    let forced ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300 (force := true)
    let runs2 ← IO.FS.readFile (root / ".lake" / "build" / "lib" / "lean" / "A.olean")
    return checkEq (first.code, first.reused) (0, false) "the first fetch"
      ++ checkEq (again.code, again.reused) (0, true) "the second: the build is there"
      ++ checkEq runs1 "x" "and the cache tool did not run again"
      ++ checkEq (forced.code, forced.reused) (0, false) "forced, fetched again"
      ++ checkEq runs2 "xx" "the cache tool ran again"
  finally IO.FS.removeDirAll base

/-- Run `git` in `dir`, as a test's author. -/
private def git (dir : System.FilePath) (args : Array String) : IO String := do
  let o ← IO.Process.output { cmd := "git", args := #["-C", dir.toString, "-c", "user.name=t",
    "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c",
    "init.defaultBranch=master"] ++ args }
  unless o.exitCode == 0 do throw (IO.userError s!"git {args}: {o.stderr}")
  return o.stdout.trimAscii.toString

/-- A toy project (`toyProject`) under git whose default library is `Smoke` (and `Archive` one
    besides), and a pull request on it, behind master. The base commit holds `Smoke/Dep.lean`,
    `Smoke/Gone.lean`, `Smoke/Moved.lean` and `Archive/Old.lean`. The pull request, checked out,
    adds `Smoke/New.lean` — importing `Smoke.Dep`, `Smoke.Other` (which it adds too), `Init` and
    `Batteries.Foo`, of no default library — and `Archive/Thing.lean`, importing `Archive.Old`,
    of which no cache has a build; it deletes `Smoke/Gone.lean` and renames `Smoke/Moved.lean`.
    Master, since, changed `Smoke/Dep.lean`. Its root, and master's head: the base `agent show`
    names. -/
private def toyPullRequest (base : System.FilePath) (main : String) :
    IO (System.FilePath × String) := do
  let root ← toyProject base main
  IO.FS.writeFile (root / "lakefile.lean") "import Lake\nopen Lake DSL\n\npackage smoke\n\n\
@[default_target]\nlean_lib Smoke\n\nlean_lib Archive\n\nlean_exe cache where\n  root := `Cache\n"
  IO.FS.createDirAll (root / "Smoke")
  IO.FS.createDirAll (root / "Archive")
  IO.FS.writeFile (root / "Smoke" / "Dep.lean") "def dep := 1\n"
  IO.FS.writeFile (root / "Smoke" / "Gone.lean") "import Smoke.Unbuilt\n"
  IO.FS.writeFile (root / "Smoke" / "Moved.lean") "import Init\n\ndef moved := 1\n"
  IO.FS.writeFile (root / "Archive" / "Old.lean") "def old := 1\n"
  discard <| git root #["init", "-q"]
  discard <| git root #["add", "-A"]
  discard <| git root #["commit", "-q", "-m", "base"]
  discard <| git root #["checkout", "-q", "-b", "pr"]
  IO.FS.writeFile (root / "Smoke" / "Other.lean") "def other := 2\n"
  IO.FS.writeFile (root / "Smoke" / "New.lean") "module\n\n/-! A file /- nested -/. -/\n\
-- import Smoke.Commented\npublic import Smoke.Dep\nimport\tSmoke.Other--why\nimport Init\n\
import Batteries.Foo\n\ndef new := 3\n"
  IO.FS.writeFile (root / "Archive" / "Thing.lean") "import Archive.Old\n"
  IO.FS.removeFile (root / "Smoke" / "Gone.lean")
  discard <| git root #["mv", "Smoke/Moved.lean", "Smoke/Renamed.lean"]
  discard <| git root #["add", "-A"]
  discard <| git root #["commit", "-q", "-m", "head"]
  discard <| git root #["checkout", "-q", "master"]
  IO.FS.writeFile (root / "Smoke" / "Dep.lean") "def dep := 2\n"
  discard <| git root #["commit", "-q", "-am", "master moves on"]
  let master ← git root #["rev-parse", "HEAD"]
  discard <| git root #["checkout", "-q", "pr"]
  return (root, master)

/-- A fetch whose build lacks what the pull request's changed files import — as when its CI
    failed before uploading a build of its head, and the cache tool only said so — failed, of
    class `no-build`, with the reason and the cache tool's hint in its report's lines, and is not
    kept as fetched: what the pull request adds, the toolchain's, and what is of no default
    library (`Archive`, another package's) are not missed; what master changed since the pull
    request's merge base is. Without a base, a build too thin for the default library is no
    build either, and says why it fell back. Once the cache has the build, a fetch of the same
    checkout succeeds. Skipped without `bwrap`. -/
def aBuildMustServeThePullRequest : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let cache := "def main : IO Unit := do
  IO.println \"Your branch predates the cache storage-layout migration; merge master\"
  IO.FS.createDirAll \".lake/build/lib/lean/Smoke\"
  IO.FS.writeFile \".lake/build/lib/lean/Smoke/Unrelated.olean\" \"\"
  if ← System.FilePath.pathExists \"ready\" then
    IO.FS.writeFile \".lake/build/lib/lean/Smoke/Dep.olean\" \"\"
"
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let (root, master) ← toyPullRequest base cache
    let home := base / "home"
    let thin ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300
    let none' ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300 (base := some master)
    let again ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300 (base := some master)
    IO.FS.writeFile (root / "ready") ""
    let served ← Agent.fetchBuildIn root home (← Agent.elanHome) none 300 (base := some master)
    let has (o : Agent.FetchOutcome) (t : String) := o.lines.any fun l => (l.splitOn t).length > 1
    let lib := root / ".lake" / "build" / "lib" / "lean" / "Smoke"
    return checkEq (thin.code, thin.errorClass) (1, "no-build") "no base, a thin build: failed"
      ++ check (← (lib / "Other.olean").pathExists)
        "a changed module another changed file imports, which no cache has, is built"
      ++ check (!(← (lib / "New.olean").pathExists)) "and nothing that no changed file imports"
      ++ check (has thin "fell back" && has thin "no base commit" && has thin "1 object files")
        s!"and says why it fell back: {thin.lines}"
      ++ checkEq (none'.code, none'.errorClass) (1, "no-build") "no build of the head: failed"
      ++ check (has none' "no build: " && has none' "Smoke.Dep")
        s!"the reason, though master changed the module since the merge base: {none'.lines}"
      ++ check (!has none' "Smoke.Other" && !has none' "Init" && !has none' "Archive" &&
          !has none' "Batteries" && !has none' "Smoke.Unbuilt")
        s!"what the pull request adds, the toolchain's, what is of no default library and what \
it deletes are not missed: {none'.lines}"
      ++ check (has none' "predates the cache storage-layout migration")
        s!"the cache tool's hint: {none'.lines}"
      ++ checkEq (again.code, again.reused) (1, false) "not kept as fetched"
      ++ checkEq (served.code, served.errorClass, served.lines) (0, "ok", [])
        "the cache has the build now: fetched, on the same checkout"
  finally IO.FS.removeDirAll base

/-- A fork's cache that does not answer in time is not blamed on the pull request's CI: with a
    module missing that the main cache does not have, the fetch says it ran out of time. Skipped
    without `bwrap`. -/
def aSlowForkIsNotNoBuild : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let (root, master) ← toyPullRequest base "def main (args : List String) : IO Unit := do
  if args.head? == some \"--repo=slow/mathlib4\" then IO.sleep 600000
  IO.FS.createDirAll \".lake/build/lib/lean/Smoke\"
  IO.FS.writeFile \".lake/build/lib/lean/Smoke/Unrelated.olean\" \"\"
"
    IO.FS.createDirAll (root / "Cache")
    IO.FS.writeFile (root / "Cache" / "Main.lean") "-- --repo=OWNER/REPO\n"
    let slow ← Agent.fetchBuildIn root (base / "home") (← Agent.elanHome)
      (some "slow/mathlib4") 40 (base := some master)
    return checkEq (slow.code, slow.errorClass) (1, "timeout") s!"out of time: {slow.lines}"
  finally IO.FS.removeDirAll base

/-- Which modules `agent fetch-build` builds itself: those the changed files import and the build
    lacks, not what the library's root file lists, and none when building them would build more
    than `Agent.maxOwnBuilds`, with what they import in turn. -/
def theBuildsGapsAreCounted : Test := do
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let (root, master) ← toyPullRequest base "def main : IO Unit := pure ()\n"
    let lib := root / ".lake" / "build" / "lib" / "lean" / "Smoke"
    IO.FS.createDirAll lib
    -- A library of 60 modules, `M0` to `M59`, each importing the one before; the build has the
    -- first `n`, and what the pull request's own files import but for `Smoke.Other`.
    for i in [0:60] do
      IO.FS.writeFile (root / "Smoke" / s!"M{i}.lean")
        (if i == 0 then "" else s!"import Smoke.M{i - 1}\n")
    let have_ (n : Nat) : IO Unit := do
      IO.FS.removeDirAll lib
      IO.FS.createDirAll lib
      IO.FS.writeFile (lib / "Dep.olean") ""
      for i in [0:n] do IO.FS.writeFile (lib / s!"M{i}.olean") ""
    let commit (msg : String) : IO Unit := do
      -- Not the modules `M0` to `M59`: the pull request changes none of them.
      discard <| git root #["add", "--", "Smoke.lean"]
      if ← (root / "Smoke" / "Top.lean").pathExists then
        discard <| git root #["add", "--", "Smoke/Top.lean"]
      discard <| git root #["commit", "-q", "-m", msg]
    let toBuild := Agent.modulesToBuild root (base / "no-toolchain") (some master)
    IO.FS.writeFile (root / "Smoke.lean")
      ("\n".intercalate ((List.range 60).map (s!"import Smoke.M{·}")) ++ "\n")
    commit "the root file lists every module"
    have_ 35
    let listed ← toBuild
    IO.FS.writeFile (root / "Smoke" / "Top.lean") "import Smoke.M45\n"
    commit "a file over ten modules the build lacks"
    let few ← toBuild
    IO.FS.writeFile (root / "Smoke" / "Top.lean") "import Smoke.M59\n"
    commit "a file over twenty-four"
    let many ← toBuild
    let own := ["Smoke.Other"]
    return checkEq (listed.filter (·.startsWith "Smoke.")) own
        "the root file's list is not what the pull request needs"
      ++ check (few.contains "Smoke.M45" && few.contains "Smoke.Other" && few.length == 2)
        s!"a module, with eleven to build for it: {few}"
      ++ checkEq many [] "twenty-five to build for one import: none is built"
  finally IO.FS.removeDirAll base

/-- What tells a build that serves the pull request: the imports of a file's header, its module,
    the default libraries, the changed files (from the merge base; a deleted file not, a renamed
    one by its new name; none from a base that is no commit id or one the history lacks), a link
    or a file too big not read, a build too thin for the project, the cache tool's hints, and what
    the agent is told. -/
def buildsAreToldFromThePullRequest : Test := do
  let src := "/- a /- nested -/ comment\nimport Not.This -/\nmodule -- the module system\n\n\
prelude\npublic import A.B\nimport all C\nmeta import D  E\nprivate import A.B\n\
/-- doc -/\ndef x := 1\nimport F\n"
  let stale := Agent.noBuildMessage "the build has no object file of `A`"
    ["Your branch predates the cache storage-layout migration; merge master"]
  let failed := Agent.noBuildMessage "x" ["If you have already opened a PR, this may mean the CI \
build has failed part-way through building."]
  let unknown := Agent.noBuildMessage "x" []
  let has (m t : String) := (m.splitOn t).length > 1
  let mathlib := "package mathlib where\n  testDriver := \"MathlibTest\"\n\n@[default_target]\n\
lean_lib Mathlib where\n  leanOptions := x\n\nlean_lib Archive where\n\n@[default_target]\n\
lean_exe cache where\n  root := `Cache.Main\n"
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let (root, master) ← toyPullRequest base "def main : IO Unit := pure ()\n"
    let changed ← Agent.changedLeanFiles root master
    let lacking ← Agent.changedLeanFiles root "0123456789abcdef0123456789abcdef01234567"
    let dir := base / "files"
    IO.FS.createDirAll (dir / "Smoke")
    IO.FS.writeFile (dir / "Target.lean") "import Smoke.Linked\n"
    let ln ← IO.Process.output { cmd := "ln", args := #["-s", (dir / "Target.lean").toString,
      (dir / "Smoke" / "Link.lean").toString] }
    IO.FS.writeFile (dir / "Smoke" / "Big.lean")
      ("import Smoke.Big2\n" ++ "".pushn '-' (4 * 1024 * 1024))
    IO.FS.writeFile (dir / "Smoke" / "N.lean") "import Smoke.Z\nimport Archive.Y\n"
    IO.FS.writeFile (dir / "Archive.lean") "import Archive.W\n"
    let missing ← Agent.missingImports dir ["Smoke"]
      ["Smoke/Link.lean", "Smoke/Big.lean", "Smoke/N.lean", "Archive.lean"] []
    return checkEq (Agent.headerImports src) ["A.B", "C", "D", "E"] "the header's imports"
      ++ checkEq (Agent.headerImports "import A\n\nimport B -- why\nimport\tC--c\r\nimport D\n")
        ["A", "B", "C", "D"] "plain ones, a tab, a comment right after"
      ++ checkEq (Agent.moduleOfPath "Mathlib/A/B.lean") (some "Mathlib.A.B") "a module"
      ++ checkEq (Agent.moduleOfPath "README.md") none "no module"
      ++ checkEq (Agent.defaultRoots mathlib false) ["Mathlib"]
        "Mathlib's default library; not an executable, nor another library"
      ++ checkEq (Agent.defaultRoots "name = \"p\"\ndefaultTargets = [\"A\", \"B.C\"]\n" true)
        ["A", "B.C"] "a `lakefile.toml`'s"
      ++ checkEq (← Agent.projectRoots root) ["Smoke"] "the project's"
      ++ check (Agent.underRoots ["Mathlib"] "Mathlib" && Agent.underRoots ["Mathlib"] "Mathlib.A"
          && !Agent.underRoots ["Mathlib"] "MathlibTest.A") "under a root"
      ++ checkEq ((changed.toOption.getD []).mergeSort (· ≤ ·))
        ["Archive/Thing.lean", "Smoke/New.lean", "Smoke/Other.lean", "Smoke/Renamed.lean"]
        "from the merge base: not what master changed, nor the deleted file; the renamed by \
its name"
      ++ check (match (← Agent.changedLeanFiles root "HEAD; rm") with
          | .error why => has why "no commit id" | .ok _ => false) "a base that is no commit id"
      ++ check (match lacking with | .error why => has why "failed" | .ok _ => false)
        s!"a base the history lacks: {repr (lacking.toOption)}"
      ++ checkEq ln.exitCode 0 "the link made"
      ++ checkEq missing ["Smoke.Z"] "a link and a file too big not read; nor what is of no root"
      ++ check (Agent.thinBuild 6 7000 && !Agent.thinBuild 6900 7000 && !Agent.thinBuild 1 2)
        "a build is thin under half the project's files"
      ++ checkEq (Agent.cacheHints "Fetching\nIf you have already opened a PR, this may mean \
the CI build has failed part-way through building.\nDone")
        ["If you have already opened a PR, this may mean the CI build has failed part-way \
through building."] "the cache tool's hint"
      ++ check (["the pull request's CI produced no usable build of its head",
          "  Your branch predates", "Check nothing", "mark every suggestion \"Untested.\"",
          "one sentence of the review's summary", "merging master (or rebasing)"].all (has stale))
        s!"what the agent is told, of a stale branch: {stale}"
      ++ check (has failed "its CI build failed part-way (merging master may not help)" &&
          !has failed "merging master (or")
        s!"of a CI build that failed: {failed}"
      ++ check (has unknown "no reason is known, so give none" && !has unknown "merging master")
        s!"of none known: {unknown}"
  finally IO.FS.removeDirAll base

/-- With the machine's `/proc` (the container's fallback), the sandbox cannot read, trace or
    signal a process of its own user outside it: its `environ` and `mem` are denied, and so is
    `PTRACE_ATTACH` (with Python, where the machine has it); its pid names nothing in the
    sandbox's pid namespace. It sees its command line: the residual risk, which the README
    states. -/
def theHostProcHidesOtherProcesses : Test := withShim fun host => do
  let some bwrap ← Agent.findBwrap | return #["no bwrap"]
  let victim ← IO.Process.spawn { cmd := "sleep", args := #["60"] }
  try
    let pid := victim.pid
    let script := s!"cat /proc/{pid}/environ >/dev/null 2>&1 && echo environ-read \
|| echo environ-denied; head -c 1 /proc/{pid}/mem >/dev/null 2>/tmp/e; \
grep -q 'Permission denied' /tmp/e && echo mem-denied || echo mem-open; \
if command -v python3 >/dev/null; then python3 -c 'import ctypes; \
l = ctypes.CDLL(None, use_errno=True); r = l.ptrace(16, {pid}, 0, 0); \
print(\"ptrace-denied\" if r != 0 else \"ptrace-attached\", ctypes.get_errno())'; \
else echo ptrace-denied no-python; fi; kill -0 {pid} 2>/dev/null && echo signalled \
|| echo signal-denied; cat /proc/{pid}/cmdline | tr -d '\\0'; echo"
    let args := Agent.Sandbox.args { env := [("PATH", "/usr/bin:/bin")], chdir := "/"
                                     proc := host }
    let some out ← Agent.runBounded bwrap args #["sh", "-c", script] 30000
      | return #["the sandbox ran out of time"]
    let said := out.stdout ++ out.stderr
    return check ((said.splitOn "environ-denied").length > 1) s!"environ: {said}"
      ++ check ((said.splitOn "mem-denied").length > 1) s!"mem: {said}"
      ++ check ((said.splitOn "ptrace-denied").length > 1) s!"ptrace: {said}"
      ++ check ((said.splitOn "signal-denied").length > 1) s!"signals: {said}"
      ++ check ((said.splitOn "sleep60").length > 1) s!"its command line, visible: {said}"
  finally
    victim.kill
    let _ ← victim.wait

/-- Whether a process whose command line holds `marker` is running. -/
private def running (marker : String) : IO Bool := do
  let o ← IO.Process.output { cmd := "pgrep", args := #["-f", "--", marker] }
  return o.exitCode == 0

/-- A unique `sleep` argument, to find a detached child by. -/
private def marker : IO String := do
  return s!"{← IO.rand 100 999}.{← IO.rand 100000 999999}"

/-- Lean code that starts a detached `sleep m`, which holds the output open, another in a user
    namespace of its own, where it can make one, and a runner that forks and exits again and
    again, never the same pid for long (with `perl`, where the machine has it), and returns. -/
private def detached (m : String) : String :=
  s!"show IO Unit from do\n  let _ ← IO.Process.spawn \{ cmd := \"sh\", args := #[\"-c\", \
\"sleep {m} & unshare -U sleep {m} & perl -e 'while (1) \{ exit if fork }' {m} &\"] }"

private def outOfTime : Except String Agent.TryOutcome → Bool
  | .ok (.cannot w) => (w.splitOn "out of time").length > 1
  | _ => false

/-- What a sandbox starts dies with it, detached or not, in either `ProcMode`: a suggestion's
    `#eval` and a fetch's `cache` executable that leave detached processes behind — a `sleep`, one
    in a user namespace of its own, a runner that forks and exits — and then end, or run out of
    time, return in time, and leave no process behind: the kernel empties the sandbox's pid
    namespace. -/
def nothingOutlivesTheSandbox : Test := withShim fun host => do
  let before ← Agent.procModeRef.get
  let mut out := #[]
  try
    for mode in [Agent.ProcMode.fresh, host] do
      Agent.procModeRef.set (some mode)
      let base ← IO.FS.realPath =<< IO.FS.createTempDir
      try
        -- try-suggestion: the suggestion ends, then one that runs out of time.
        let dir := base / "s"
        IO.FS.createDirAll (dir / ".lake" / "build" / "lib" / "lean")
        IO.FS.writeFile (dir / "lakefile.toml") "name = \"a\"\n"
        IO.FS.writeFile (dir / "lean-toolchain") (← IO.FS.readFile "lean-toolchain")
        IO.FS.writeFile (dir / "A.lean") "theorem t : 1 + 1 = 2 := by\n  decide\n"
        let m1 ← marker
        let t0 ← IO.monoMsNow
        let ended ← Agent.checkSuggestion (dir / "A.lean").toString 2 2
          s!"  rfl\n\n#eval {detached m1}" (limitMs := 60000)
        let t1 ← IO.monoMsNow
        let m2 ← marker
        let slow ← Agent.checkSuggestion (dir / "A.lean").toString 2 2
          s!"  rfl\n\n#eval {detached m2}\n#eval IO.sleep 120000" (limitMs := 5000)
        let t2 ← IO.monoMsNow
        out := out
          ++ check (ended matches .ok (.checked true _)) s!"{repr mode}: it ended: {repr ended}"
          ++ check (t1 - t0 < 20000) s!"{repr mode}: and returned in {t1 - t0} ms"
          ++ check (!(← running m1)) s!"{repr mode}: its detached child is gone"
          ++ check (outOfTime slow) s!"{repr mode}: out of time: {repr slow}"
          ++ check (t2 - t1 < 15000) s!"{repr mode}: and returned in {t2 - t1} ms"
          ++ check (!(← running m2)) s!"{repr mode}: its detached child is gone too"
        -- fetch-build: the `cache` executable ends, then one that runs out of time.
        let m3 ← marker
        let root ← toyProject (base / "f1") s!"def main : IO Unit := do
  ({detached m3} : IO Unit)
  IO.FS.createDirAll \".lake/build/lib/lean\"
  IO.FS.writeFile \".lake/build/lib/lean/A.olean\" \"x\"
"
        let t3 ← IO.monoMsNow
        let code :=
          (← Agent.fetchBuildIn root (base / "f1" / "home") (← Agent.elanHome) none 120).code
        let t4 ← IO.monoMsNow
        let m4 ← marker
        let root2 ← toyProject (base / "f2") s!"def main : IO Unit := do
  ({detached m4} : IO Unit)
  IO.sleep 300000
"
        let out2 ← Agent.fetchBuildIn root2 (base / "f2" / "home") (← Agent.elanHome) none 25
        let code2 := out2.code
        let t5 ← IO.monoMsNow
        out := out
          ++ checkEq code 0 s!"{repr mode}: the fetch"
          ++ check (t4 - t3 < 60000) s!"{repr mode}: returned in {t4 - t3} ms"
          ++ check (!(← running m3)) s!"{repr mode}: the fetch's child is gone"
          ++ checkEq code2 1 s!"{repr mode}: a fetch out of time"
          ++ checkEq out2.errorClass "timeout" s!"{repr mode}: reported as a timeout"
          ++ check (t5 - t4 < 40000) s!"{repr mode}: returned in {t5 - t4} ms"
          ++ check (!(← running m4)) s!"{repr mode}: its child is gone too"
      finally IO.FS.removeDirAll base
    return out
  finally Agent.procModeRef.set before

/-- `agent cleanup` deletes nothing of the build through a `.lake` that is a link — not even
    inside the checkout — and says so; what is in the home it still deletes. -/
def cleanupRefusesALinkedLake : Test := do
  let base ← IO.FS.realPath =<< IO.FS.createTempDir
  try
    let root := base / "work"
    let home := base / "home"
    let other := root / "elsewhere"
    IO.FS.createDirAll (other / "build")
    IO.FS.writeFile (other / "build" / "keep.txt") "keep"
    let _ ← IO.Process.run { cmd := "ln", args := #["-s", other.toString,
      (root / ".lake").toString] }
    IO.FS.createDirAll (Agent.fetchWork home)
    let ok ← Agent.cleanupIn root home (home / ".elan")
    return check (!ok) "it says what it did not delete"
      ++ check (← (other / "build" / "keep.txt").pathExists) "nothing through the link"
      ++ check (!(← (Agent.fetchWork home).pathExists)) "the home's scratch directory, deleted"
  finally IO.FS.removeDirAll base

/-- The toolchains `agent fetch-build` installs: bare versions and Lean's own origins only. -/
def toolchainOriginsAreLeans : Test := do
  return check (["v4.31.0", "stable", "leanprover/lean4:v4.31.0",
      "leanprover/lean4-pr-releases:pr-release-1234", "leanprover/lean4-nightly:nightly-2026-01-01"
      ].all Agent.toolchainOriginOk) "Lean's"
    ++ check (!(["attacker/lean4:v4.31.0", "leanprover/lean4-evil:v1", "leanprover/lean4",
      "a:b:c", "leanprover/lean4:v4/x", "", "../x"].any Agent.toolchainOriginOk)) "no other"

/-- A report's lines are kept as text: escape sequences, control characters and bidirectional
    overrides dropped, a progress bar's last state kept, each line cut, the last lines kept. -/
def reportLinesAreText : Test := do
  let long := String.ofList (List.replicate 500 'x')
  let many := (List.range 40).map toString
  return checkEq (Outcome.cleanLine "\x1b[1;31merror:\x1b[0m bad\x07") "error: bad"
      "escapes and a bell dropped"
    ++ checkEq (Outcome.cleanLine "10%\r50%\r100% done") "100% done" "a progress bar's last state"
    ++ checkEq (Outcome.cleanLine "\x1b]0;title\x07text") "text" "an OSC sequence dropped"
    ++ checkEq (Outcome.cleanLine "a‮b") "ab" "a bidirectional override dropped"
    ++ checkEq (Outcome.cleanLine long).length Outcome.maxLineChars "a line cut"
    ++ checkEq (Outcome.boundLines many) ((List.range 40).drop 25 |>.map toString)
      "the last lines kept"
    ++ checkEq (Outcome.boundLines ["", "  ", "a"]) ["a"] "empty ones dropped"

/-- A report goes as JSON and comes back as it went; one the platform would not keep is refused
    before it is kept: a `suggestionHash` only of `try-suggestion`, and of the shape of one,
    `hashesSuggestions` only of `fetch-build`, and `try-lean` carrying neither nor lines. -/
def reportsAreChecked : Test := do
  let r : Outcome.Report := { kind := .fetchBuild, exitCode := 1, durationMs := 5000
                              errorClass := some "network", lines := ["probe: x unreachable"]
                              hashesSuggestions := true }
  let h := Outcome.suggestionHash "A.lean" 4 5 "x"
  let t : Outcome.Report := { kind := .trySuggestion, exitCode := 2, durationMs := 1
                              suggestionHash := some h }
  let old : Outcome.Report := { kind := .trySuggestion, exitCode := 0, durationMs := 1 }
  let l : Outcome.Report := { kind := .tryLean, exitCode := 1, durationMs := 7 }
  let parse (s : String) := (Json.parse s).toOption.bind (Outcome.Report.ofJson · |>.toOption)
  let refused := ["{\"kind\": \"try-suggestion\", \"exitCode\": 0, \"durationMs\": 1, \
\"suggestionHash\": \"ABC\"}", s!"\{\"kind\": \"try-lean\", \"exitCode\": 0, \"durationMs\": 1, \
\"suggestionHash\": \"{h}\"}", s!"\{\"kind\": \"fetch-build\", \"exitCode\": 0, \"durationMs\": 1, \
\"errorClass\": \"ok\", \"suggestionHash\": \"{h}\"}", "{\"kind\": \"try-suggestion\", \
\"exitCode\": 0, \"durationMs\": 1, \"hashesSuggestions\": true}", "{\"kind\": \"try-lean\", \
\"exitCode\": 0, \"durationMs\": 1, \"lines\": [\"x\"]}", "{\"kind\": \"fetch-build\", \
\"exitCode\": 0, \"durationMs\": 1, \"errorClass\": \"ok\", \"hashesSuggestions\": 1}"]
  return checkEq (Outcome.Report.ofJson r.toJson).toOption (some r) "a fetch, round trip"
    ++ checkEq (Outcome.Report.ofJson t.toJson).toOption (some t) "a check, round trip"
    ++ checkEq (Outcome.Report.ofJson old.toJson).toOption (some old)
      "an older CLI's check, without a hash"
    ++ checkEq (Outcome.Report.ofJson l.toJson).toOption (some l) "try-lean's, round trip"
    ++ checkEq ((parse "{\"kind\": \"fetch-build\", \"exitCode\": 0, \"durationMs\": 1, \
\"errorClass\": \"ok\"}").map (·.hashesSuggestions)) (some false)
      "an older CLI's fetch hashes no suggestion"
    ++ checkEq (refused.map parse |>.filter (·.isSome)).length 0
      "a hash or a flag where it does not belong, or a hash that is none, refused"
    ++ check ((["{\"kind\": \"fetch-build\", \"exitCode\": 256, \"durationMs\": 1, \
\"errorClass\": \"ok\"}", "{\"kind\": \"fetch-build\", \"exitCode\": 0, \"durationMs\": \
86400001, \"errorClass\": \"ok\"}", "{\"kind\": \"fetch-build\", \"exitCode\": 0, \
\"durationMs\": 1, \"errorClass\": \"\"}", "{\"kind\": \"fetch-build\", \"exitCode\": 0, \
\"durationMs\": 1, \"errorClass\": \"ok\", \"lines\": [1]}"].map parse).all (·.isNone))
      "out of bounds, refused"
    ++ check (Outcome.errorClasses.all Outcome.classOk) "every class has the shape"

/-- A failed fetch is told by what the probe found and what the cache tool said; the operator's
    lines are the probe's first, then the last of the output. -/
def fetchFailuresAreClassed : Test := do
  let resolves := ["probe: github.com reachable (HTTPS status 200)"]
  return checkEq (Agent.failureClass ["probe: github.com does not resolve"] "error") "dns"
      "a host that does not resolve"
    ++ checkEq (Agent.failureClass resolves "curl: (6) Could not resolve host: x") "dns"
      "or the tool said so"
    ++ checkEq (Agent.failureClass ["probe: x unreachable (curl exit 7): …"] "") "network"
      "a host out of reach"
    ++ checkEq (Agent.failureClass resolves "bwrap: Creating new namespace failed") "no-sandbox"
      "bubblewrap's own failure"
    ++ checkEq (Agent.failureClass resolves "uncaught exception: …") "cache-get-failed"
      "anything else"
    ++ checkEq (Agent.reportLines ["probe: a", "probe: b"]
        ("\n".intercalate ((List.range 30).map toString))).length Outcome.maxLines
      "at most the lines a report carries"
    ++ checkEq ((Agent.reportLines ["probe: a"] "x\ny").take 3) ["probe: a", "x", "y"]
      "the probe's first"
    ++ check ((Agent.probeScript Agent.probeHosts).endsWith "exit 0\n")
      "the probe exits 0 whatever it finds"
    ++ checkEq (Agent.failureClass ["probe: cache.mathlib.org reachable (HTTPS status 404)",
        "probe: lakecache.blob.core.windows.net reachable (HTTPS status 400)"] "error")
      "cache-get-failed" "a host that answers 404 or 400 is reachable, not a network failure"
    ++ check (((Agent.probeScript ["h"]).splitOn "reachable (HTTPS status $c)").length > 1 &&
        ((Agent.probeScript ["h"]).splitOn "answers HTTPS").length == 1)
      "a host that answers is said to be reachable, whatever its status"

/-- `agent show` keeps the job it showed, and a report goes to it: the job's route, the job named
    as every agent request names it, and nothing printed. A report with nowhere to go, or none
    answering, is given up quietly. -/
def reportsGoToTheShownJob : Test := do
  let ctx : Agent.JobContext :=
    { slug := "acme/widgets", pr := "7", job := some "abc.general", headRepo := some "a/b"
      baseSha := some "0123abc" }
  let cfg : Agent.Config := { url := "https://reviews.example", token := "kleis" }
  let r : Outcome.Report := { kind := .trySuggestion, exitCode := 0, durationMs := 10 }
  let req := Agent.outcomeRequest cfg ctx r
  let home ← IO.FS.createTempDir
  try
    -- No job shown: nothing is sent, and nothing thrown.
    Agent.reportOutcome r
    return checkEq (Agent.JobContext.ofJson ctx.toJson).toOption (some ctx) "the job, kept"
      ++ checkEq (req.map (·.url))
        (some "https://reviews.example/api/agent/v1/repos/acme/widgets/pulls/7/outcomes")
        "the job's route"
      ++ checkEq (req.bind (·.headers.lookup "X-Diff-Reviewer-Job")) (some "abc.general")
        "the job named"
      ++ checkEq (req.map (·.method)) (some "POST") "posted"
      ++ checkEq (req.map (·.timeout)) (some Agent.reportTimeout) "within a bound"
      ++ check (Agent.outcomeRequest cfg { ctx with slug := "nowhere" } r).isNone
        "no request without a pull request"
      ++ checkEq (Agent.jobContextPath home) (home / ".cache" / "diff-reviewer" / "job.json")
        "kept beside the fetch's state"
  finally IO.FS.removeDirAll home

/-- A job's checks: its last fetch and each sub-run's, the job's first, and the checks counted. -/
def checksAreSummed : Test := do
  let rec_ (sub : Option String) (kind : Outcome.Kind) (code : Nat) (at_ : String)
      (cls : Option String := none) : Checks.Recorded :=
    { report := { kind, exitCode := code, durationMs := 1, errorClass := cls }, subRun := sub
      createdAt := at_ }
  let s := Checks.summaryJson #[
    rec_ (some "b") .fetchBuild 1 "1" (some "timeout"), rec_ none .fetchBuild 1 "2" (some "dns"),
    rec_ none .fetchBuild 0 "3" (some "ok"), rec_ (some "a") .fetchBuild 0 "4" (some "ok"),
    rec_ none .trySuggestion 0 "5", rec_ (some "a") .trySuggestion 7 "6",
    rec_ none .tryLean 0 "7", rec_ none .tryLean 1 "8", rec_ (some "a") .tryLean 1 "9"]
  let builds := (s.getObjValAs? (Array Json) "builds").toOption.getD #[]
  let of (j : Json) := ((j.getObjValAs? String "subRun").toOption,
    (j.getObjValAs? String "errorClass").toOption)
  return checkEq (builds.map of)
      #[(none, some "ok"), (some "a", some "ok"), (some "b", some "timeout")]
      "the last fetch of each, the job's first"
    ++ checkEq ((s.getObjValAs? Nat "compiled").toOption, (s.getObjValAs? Nat "couldNotCheck"
      ).toOption) (some 1, some 1) "an exit other than 0 or 1 could not check"
    ++ checkEq ((s.getObjVal? "tryLean").toOption.map (·.compress))
      (some "{\"compiled\":1,\"couldNotCheck\":0,\"failed\":2}")
      "try-lean's counted apart"

/-- A suggestion is named by the SHA-256 of its file, lines and text, as JSON: a change of any of
    them is another suggestion. -/
def suggestionsAreHashed : Test := do
  let h := Outcome.suggestionHash "A.lean" 4 5 "x"
  return checkEq h "4e56ae9f2638f85bc3bf4594e1d4708682f4bed4ebafdee528f6ef4c416d4fc4"
      "sha256 of [\"A.lean\",4,5,\"x\"]"
    ++ check ([Outcome.suggestionHash "B.lean" 4 5 "x", Outcome.suggestionHash "A.lean" 4 4 "x",
        Outcome.suggestionHash "A.lean" 3 5 "x", Outcome.suggestionHash "A.lean" 4 5 "x\n",
        Outcome.suggestionHash "A.lean" 4 5 "y"].all (· != h)) "anything else, another hash"
    ++ check (Outcome.hashOk h && !Outcome.hashOk "ABC" && !Outcome.hashOk (h.toUpper))
      "the shape of a hash"

/-- When the `n`th report was kept: instants that sort as they come, as the platform writes
    them. -/
private def instant (n : Nat) : String :=
  let s := toString n
  s!"2026-12-13T10:{"".pushn '0' (2 - s.length)}{s}:00Z"

private def recorded (sub : Option String) (kind : Outcome.Kind) (code : Nat) (n : Nat)
    (hash : Option String := none) (hashes := true) : Checks.Recorded :=
  { report := { kind, exitCode := code, durationMs := 1
                errorClass := if kind == .fetchBuild then some "ok" else none
                suggestionHash := hash, hashesSuggestions := kind == .fetchBuild && hashes }
    subRun := sub, createdAt := instant n }

private def withSuggestion (line : Nat) (text : String) (body := "") : InlineComment :=
  { file := "A.lean", range := { startLine := line, endLine := line }, body
    suggestion := some text }

/-- What a suggestion's status is, from its run's reports: once the run's last fetch succeeded,
    its last check of the same file, lines and text — compiled, failed or could not check — or not
    checked, as one changed after its check is, or checked only before the fetch; once the fetch
    failed, no build, whatever was checked after it; with no fetch reported, or one of an older
    CLI, unknown. A run is the job's or a sub-run's, from its last fetch. `agent submit` refuses
    none of them. -/
def suggestionsAreJudgedByTheirChecks : Test := do
  let h (line : Nat) (text : String) := some (Outcome.suggestionHash "A.lean" line line text)
  let reports := #[
    recorded none .trySuggestion 0 1 (h 3 "early"),
    recorded none .fetchBuild 0 2,
    recorded none .trySuggestion 0 3 (h 3 "x"),
    recorded none .trySuggestion 0 4 (h 4 "y"), recorded none .trySuggestion 1 5 (h 4 "y"),
    recorded none .trySuggestion 2 6 (h 5 "z"),
    recorded none .trySuggestion 1 7 (h 6 "w"), recorded none .trySuggestion 0 8 (h 6 "w"),
    recorded (some "s") .fetchBuild 1 9, recorded (some "s") .trySuggestion 0 10 (h 7 "v")]
  let gate := Checks.gateOf reports none
  let status (g : Checks.Gate) (line : Nat) (text : String) :=
    (Checks.verdictOf g "A.lean" line line text).status
  let oldCli := Checks.gateOf #[recorded none .fetchBuild 0 1 (hashes := false),
    recorded none .trySuggestion 1 2 (h 3 "x")] none
  let refetched := Checks.gateOf (reports.push (recorded none .fetchBuild 0 11)) none
  let failedLast := Checks.verdictOf gate "A.lean" 4 4 "y"
  let noBuild := Checks.verdictOf (Checks.gateOf reports (some "s")) "A.lean" 7 7 "v"
  return checkEq (status gate 3 "x") .compiled "a suggestion that compiled"
    ++ checkEq (status gate 3 "x2") .notChecked "its text changed after the check"
    ++ checkEq (status gate 2 "x") .notChecked "other lines than were checked"
    ++ checkEq (status gate 3 "early") .notChecked "a check before the fetch does not count"
    ++ checkEq (failedLast.status, failedLast.exitCode, failedLast.checkedAt)
      (.failed, some 1, some (instant 5)) "failed last: its exit code and time"
    ++ checkEq (status gate 6 "w") .compiled "compiled last, after a failure"
    ++ checkEq (status gate 5 "z") .couldNotCheck "could not check"
    ++ checkEq (status gate 8 "q") .notChecked "never checked"
    ++ checkEq (noBuild.status, noBuild.exitCode) (.noBuild, some 1)
      "a sub-run whose fetch failed: no build, though its check compiled"
    ++ checkEq (status (Checks.gateOf reports (some "t")) 1 "u") .unknown
      "a sub-run that reported no fetch: unknown"
    ++ checkEq (status oldCli 3 "x") .unknown "and one whose fetch came of an older CLI"
    ++ checkEq (status refetched 3 "x") .notChecked "checks before the last fetch do not count"
    ++ check ((List.range 60).map instant |>.toArray |>.zip ((List.range 60).drop 1 |>.map instant
        |>.toArray) |>.all fun (a, b) => a < b) "the instants of the reports sort as they came"

/-- A fetch that left no build of the pull request's head (`no-build`, exit 1) is a failed fetch:
    every suggestion has no build, whatever was checked after it. A check with a helper (`--with`)
    says so, and counts only while the comment's body writes the helper out as it was checked: else
    the suggestion is edited, or not checked where the body is as the agent drafted it. -/
def aFetchWithNoBuildIsNoBuild : Test := do
  let h (line : Nat) (text : String) := some (Outcome.suggestionHash "A.lean" line line text)
  let noBuild : Checks.Recorded :=
    let r := recorded none .fetchBuild 1 1
    { r with report := { r.report with errorClass := some "no-build" } }
  let gate := Checks.gateOf #[noBuild, recorded none .trySuggestion 0 2 (h 3 "x")] none
  let helped : Checks.Recorded :=
    let r := recorded none .trySuggestion 0 2 (h 3 "x")
    { r with report := { r.report with
        helperHash := some (Outcome.helperHash "lemma h : True :=\n  trivial") } }
  let helpedGate := Checks.gateOf #[recorded none .fetchBuild 0 1, helped] none
  let body := "Use this:\n```lean\nlemma h : True :=\n  trivial   \n```"
  let withHelper := Checks.verdictOf helpedGate "A.lean" 3 3 "x" body
  let otherLemma := Checks.verdictOf helpedGate "A.lean" 3 3 "x" "```lean\nlemma h : True := by\n\
  sorry\n```"
  let edited := Checks.verdictOf helpedGate "A.lean" 3 3 "x" "No lemma." body
  return checkEq (Checks.verdictOf gate "A.lean" 3 3 "x").status .noBuild
      "no build, though checked"
    ++ checkEq (Checks.verdictOf gate "A.lean" 4 4 "y").status .noBuild "no build, unchecked"
    ++ check (Outcome.classOk "no-build" && Outcome.errorClasses.contains "no-build")
      "a class of the shape, and known"
    ++ checkEq (withHelper.status, withHelper.withHelper) (.compiled, true)
      "compiled with the lemma from the comment"
    ++ checkEq otherLemma.status .notChecked "a lemma the body does not write out: not checked"
    ++ checkEq edited.status .edited "the lemma edited out of the body"

/-- A run is judged from its last fetch: one fetched again after a successful fetch counts only
    the checks since; one whose fetch again failed after a successful one has no build. A run at
    the cap of its reports is unknown; `try-lean`'s do not count toward it. -/
def refetchesAndTheCap : Test := do
  let h (line : Nat) (text : String) := some (Outcome.suggestionHash "A.lean" line line text)
  let base := #[recorded none .fetchBuild 0 1, recorded none .trySuggestion 0 2 (h 3 "x")]
  let again := Checks.gateOf (base.push (recorded none .fetchBuild 0 3)) none
  let failedAgain := Checks.gateOf (base.push (recorded none .fetchBuild 1 3)) none
  let full := base ++ (List.range 2).toArray.map fun i =>
    recorded none .trySuggestion 1 (4 + i) (h 3 "x")
  let lean := base ++ (List.range 5).toArray.map fun i => recorded none .tryLean 1 (4 + i)
  let status (g : Checks.Gate) := (Checks.verdictOf g "A.lean" 3 3 "x").status
  return checkEq (status again) .notChecked
      "a check before the build was fetched again does not count"
    ++ checkEq (status failedAgain) .noBuild "a failed fetch after a successful one: no build"
    ++ check (Checks.atCap full none 4 && status (Checks.gateOf full none 4) == .unknown)
      "a run at the cap is unknown"
    ++ check (!Checks.atCap full none 5 && status (Checks.gateOf full none 5) == .failed)
      "below it, its last check"
    ++ check (!Checks.atCap lean none 3 && status (Checks.gateOf lean none 3) == .compiled)
      "try-lean's reports do not count toward it"
    ++ check (Checks.atCap full (some "s") 1 == false) "nor another run's"

/-- `try-suggestion --with`: the helper goes above the declaration the lines are in, with its
    attributes and doc comment, or above the lines where they are in none; its flag is parsed, and
    its report says so. -/
def aHelperGoesAboveTheDeclaration : Test := do
  let file := "import Mathlib\n\nnamespace X\n\n/-- Doc,\n  on two lines. -/\n@[simp]\n\
theorem foo (n : Nat) :\n    n = n := by\n  cases n\n  | zero => rfl\n  | succ n => rfl\n\n\
private noncomputable def bar := 1\n\nopen Y\n\n#check foo\n"
  let (withHelper, added) := Agent.insertHelper file 5 "lemma helper : True := trivial\n"
  let r : Outcome.Report := { kind := .trySuggestion, exitCode := 0, durationMs := 1
                              suggestionHash := some (Outcome.suggestionHash "A.lean" 1 1 "x")
                              helperHash := some (Outcome.helperHash "lemma h : True := trivial") }
  -- Each shape: the file, a line in it, and the line the helper goes before.
  let shapes : List (String × String × Nat × Nat) := [
    ("`open … in` and `set_option … in` above",
      "namespace X\n\nopen Y in\nset_option maxHeartbeats 0 in\n/-- Doc. -/\n\
theorem t :\n    True := by\n  trivial\n", 8, 3),
    ("a plain comment above, an earlier doc comment outside the namespace",
      "/-- A. -/\ndef a := 1\n\nnamespace X\n\n/- Plain. -/\n\
theorem t : True := by\n  trivial\n", 8, 7),
    ("a doc comment above a plain one is not the declaration's",
      "namespace X\n/-- Of the namespace? -/\n/- Plain. -/\n\
theorem t : True := by\n  trivial\n", 5, 4),
    ("an unindented `where`",
      "namespace X\n\ndef f : Nat → Nat := g\nwhere\n  g n := n\n", 5, 3),
    ("`termination_by` and `decreasing_by`",
      "def f : Nat → Nat\n  | 0 => 0\n  | n + 1 => f n\ntermination_by n => n\n\
decreasing_by\n  omega\n", 7, 1),
    ("match arms at column 0",
      "theorem t : ∀ n : Nat, n = n\n| 0 => rfl\n| n + 1 => by\n  rfl\n", 4, 1),
    ("attributes over two lines",
      "section\n\n@[simp,\n  norm_cast]\ntheorem t : True := by\n  trivial\n", 6, 3),
    ("`scoped`", "namespace X\n\nscoped instance : Inhabited Nat :=\n  ⟨0⟩\n", 4, 3),
    ("`local`", "section\n\nlocal notation \"ℕ\" =>\n  Nat\n", 4, 3),
    ("`irreducible_def`", "namespace X\n\nirreducible_def c : Nat :=\n  1\n", 4, 3),
    ("`abbrev`", "namespace X\n\nabbrev N :=\n  Nat\n", 4, 3),
    ("`opaque`", "namespace X\n\nopaque o :\n  Nat\n", 4, 3),
    ("`structure`", "namespace X\n\nstructure S where\n  a : Nat\n  b : Nat\n", 5, 3),
    ("`class`", "namespace X\n\nclass C (α : Type) where\n  op : α\n", 4, 3),
    ("`inductive`", "namespace X\n\ninductive I\n  | a\n  | b\n", 5, 3),
    ("`alias`", "namespace X\n\nalias b :=\n  a\n", 4, 3),
    ("`notation`", "namespace X\n\nnotation \"⊤\" =>\n  True\n", 4, 3),
    ("`macro`", "namespace X\n\nmacro \"t\" : tactic =>\n  `(tactic| trivial)\n", 4, 3),
    ("an unknown command: above the block",
      "namespace X\n\nfoo_command t :\n  True\n", 4, 3),
    ("in no declaration: above the lines",
      "namespace X\n\nvariable (n : Nat)\n\n#check n\nopen Y\n", 6, 6)]
  let shaped := shapes.foldl (fun acc (what, contents, line, want) =>
    acc ++ checkEq (Agent.helperLine contents line) want what) #[]
  return shaped
    ++ checkEq (Agent.helperLine file 10) 5 "in a proof: above the doc comment"
    ++ checkEq (Agent.helperLine file 12) 5 "past a match arm"
    ++ checkEq (Agent.helperLine file 8) 5 "on the declaration's first line"
    ++ checkEq (Agent.helperLine file 14) 14 "a declaration with modifiers"
    ++ checkEq (Agent.helperLine file 18) 18 "in none: above the lines"
    ++ check (Agent.beginsDeclaration "@[simp] lemma x : True := trivial" &&
        !Agent.beginsDeclaration "  theorem x" && !Agent.beginsDeclaration "namespace X")
      "what begins a declaration"
    ++ checkEq added 2 "the helper and a blank line"
    ++ check (withHelper.startsWith "import Mathlib\n\nnamespace X\n\nlemma helper : True := \
trivial\n\n/-- Doc,") s!"inserted: {withHelper}"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s",
        "--with", "h", "--timeout", "9"]) (some (3, 4, "s", 9, some "h")) "--with and --timeout"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s",
        "--timeout", "9", "--with", "h"]) (some (3, 4, "s", 9, some "h")) "in the other order"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s",
        "--timeout", "9"]) (some (3, 4, "s", 9, none)) "--timeout alone"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s",
        "--with", "h", "--with", "g"]) none "--with twice"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s"])
      (some (3, 4, "s", 300, none)) "neither"
    ++ checkEq (Agent.trySuggestionFlags ["--start", "3", "--end", "4", "--suggestion", "s",
        "--with"]) none "--with without a file"
    ++ checkEq (Outcome.Report.ofJson r.toJson).toOption (some r) "the report says so"
    ++ checkEq (Outcome.Report.ofJson ((Json.mkObj [("kind", "try-lean"), ("exitCode", (0 : Nat)),
        ("durationMs", (1 : Nat)), ("helperHash", Outcome.helperHash "x")])) |>.toOption) none
      "only a check of a suggestion's"
    ++ checkEq (Outcome.helperHash "lemma h :\r\n  True := trivial  \n\n")
      (Outcome.helperHash "\nlemma h :\n  True := trivial") "the helper's hash, normalised"
    ++ checkEq (Outcome.codeBlocks "See:\n```lean\nlemma h : True :=\n  trivial\n```\nand\n\
```\nx\n```") ["lemma h : True :=\n  trivial", "x"] "a body's code blocks"
    ++ checkEq (Agent.unsound "  exact foo" none) none "a suggestion without `sorry`"
    ++ check (Agent.unsound "  sorry" none).isSome "one with `sorry`"
    ++ checkEq (Agent.unsound "  exact sorry_free -- no sorry" none) none
      "`sorry` in a name or a comment is no `sorry`"
    ++ check (Agent.unsound "  exact h" (some "lemma h : True := by admit")).isSome
      "a lemma with `admit`"
    ++ check (Agent.unsound "  exact h" (some "axiom h : False")).isSome "a lemma that is an axiom"
    ++ checkEq (Agent.unsound "  exact h" (some "lemma h : True := trivial")) none "a good lemma"

/-- `try-suggestion`'s messages name the file's own lines: a line of the patched copy below the
    suggestion by the line it was, one of the suggestion or of the helper as such; and a
    declaration of theirs that uses `sorry` is told. -/
def messagesNameTheFilesLines : Test := do
  -- The helper's 3 lines (with the blank) before line 4; lines 6-7 replaced by 1.
  let m : Agent.LineMap := { helper := some (4, 3), replaced := some (6, 7, 1) }
  let said := "A.lean:2:0: error: a\nA.lean:5:2: error: b\nA.lean:8:0: error: c\n\
A.lean:9:4: error: d\nA.lean:10:0: warning: e\nother"
  let mapped := Agent.mapLines m "A.lean" said
  let original : Agent.LineMap := { helper := some (4, 3) }
  return checkEq mapped "A.lean:2:0: error: a\nA.lean:4:2: (lemma line 2) error: b\n\
A.lean:5:0: error: c\nA.lean:6:4: (suggestion line 1) error: d\nA.lean:8:0: warning: e\nother"
      "the patched copy's lines"
    ++ checkEq (Agent.mapLines original "A.lean" "A.lean:9:0: error: x")
      "A.lean:6:0: error: x" "the file's own copy, with the helper"
    ++ checkEq (Agent.mapLines {} "A.lean" said) said "nothing inserted, nothing moved"
    ++ check (Agent.usesSorry "A.lean"
        "A.lean:6:0: (suggestion line 1) warning: declaration uses 'sorry'")
      "a suggestion's declaration with `sorry`"
    ++ check (!Agent.usesSorry "A.lean" "A.lean:12:0: warning: declaration uses 'sorry'")
      "the file's own `sorry` is not the suggestion's"
    ++ checkEq (Agent.mapLines m "A.lean" "A.lean:3: error: no column")
      "A.lean:3: error: no column" "a place without a column"

/-- The cap is per run and per class: a run's `try-lean` reports never take the room of its
    suggestion checks, and one sub-run's never another's; past it, a report is refused. -/
def reportsAreCappedPerRun : Test := withTempDb do
  let r (k : Outcome.Kind) : Outcome.Report :=
    { kind := k, exitCode := 0, durationMs := 1
      errorClass := if k == .fetchBuild then some "ok" else none }
  let rec_ (sub : Option String) (k : Outcome.Kind) := Checks.record "job1" sub (r k) (cap := 2)
  let lean ← [rec_ none .tryLean, rec_ none .tryLean, rec_ none .tryLean].mapM id
  let checks ← [rec_ none .fetchBuild, rec_ none .trySuggestion, rec_ none .trySuggestion].mapM id
  let other ← [rec_ (some "a") .trySuggestion, rec_ (some "a") .trySuggestion].mapM id
  let ok (e : Except String Unit) : Bool := e matches .ok ()
  let kept ← Checks.ofJob "job1"
  return checkEq (lean.map ok) [true, true, false] "try-lean's own cap"
    ++ checkEq (checks.map ok) [true, true, false] "the checks' own, not taken by try-lean's"
    ++ checkEq (other.map ok) [true, true] "a sub-run's own"
    ++ checkEq (kept.map (·.report.kind.toString)).toList ["try-lean", "try-lean", "fetch-build",
        "try-suggestion", "try-suggestion", "try-suggestion"] "kept in the order they came"

/-- A suggestion is taken as it is posted: `\r\n` made `\n`, and no newline after its last
    line. -/
def suggestionsAreNormalised : Test := do
  return checkEq (normaliseSuggestion "a\r\nb\r\n") "a\nb" "CRLF, and the last newline"
    ++ checkEq (normaliseSuggestion "a\n\n") "a\n" "one newline only"
    ++ checkEq (normaliseSuggestion "a") "a" "nothing to do"
    ++ checkEq (normaliseSuggestion "") "" "an empty suggestion"

/-- A report is tried again on a network failure or a `5xx`, at most `reportAttempts` times; a
    `2xx` or a `404` ends it, and another answer is given up at once. What is not kept is warned
    of, but for `try-lean`'s. -/
def reportsAreRetried : Test := do
  let req : Http.Request := { method := "POST", url := "https://x/outcomes" }
  let fake (answers : List (Except Http.Failure Nat)) : IO (IO.Ref Nat ×
      (Http.Request → IO (Except Http.Failure Http.Response))) := do
    let n ← IO.mkRef 0
    return (n, fun _ => do
      let i ← n.modifyGet fun i => (i, i + 1)
      return (answers[i]?.getD (.ok 500)).map fun s => { status := s, body := "" })
  let (n1, flaky) ← fake [.error (.noAnswer "timeout" 28), .ok 502, .ok 201]
  let w1 ← Agent.sendReport flaky req (pause := 1)
  let (n2, down) ← fake []
  let w2 ← Agent.sendReport down req (pause := 1)
  let (n3, refused) ← fake [.ok 400]
  let w3 ← Agent.sendReport refused req (pause := 1)
  let (n4, old) ← fake [.ok 404]
  let w4 ← Agent.sendReport old req (pause := 1)
  let check_ : Outcome.Report := { kind := .trySuggestion, exitCode := 0, durationMs := 1 }
  let lean : Outcome.Report := { kind := .tryLean, exitCode := 0, durationMs := 1 }
  return checkEq (w1, ← n1.get) (none, 3) "kept on the third try"
    ++ checkEq (w2, ← n2.get) (some "it answered 500", Agent.reportAttempts)
      "given up after the last"
    ++ checkEq (w3, ← n3.get) (some "it answered 400", 1) "a 400 is not tried again"
    ++ checkEq (w4, ← n4.get) (none, 1) "a 404, an older platform, is let be"
    ++ check ((Agent.reportWarning check_ "x").any fun w =>
        (w.splitOn "may show the suggestion as not checked").length > 1) "a check's, warned of"
    ++ checkEq (Agent.reportWarning lean "x") none "try-lean's not"

def all : List (String × Test) :=
  [("procModes", procModes),
   ("toolchainsAreChecked", toolchainsAreChecked),
   ("theFetchIsSandboxed", theFetchIsSandboxed),
   ("optionsGoOnStdin", optionsGoOnStdin),
   ("cleanupIsGuarded", cleanupIsGuarded),
   ("cleanupDeletesTheBuild", cleanupDeletesTheBuild),
   ("cleanupKeepsAToolchainItFound", cleanupKeepsAToolchainItFound),
   ("reviewsArePinnedToANode", reviewsArePinnedToANode),
   ("theFetchSandboxRuns", theFetchSandboxRuns),
   ("theHostProcSandboxWorks", theHostProcSandboxWorks),
   ("theFetchSeesNoProxy", theFetchSeesNoProxy),
   ("anOldCacheToolIsFetchedWith", anOldCacheToolIsFetchedWith),
   ("theBuildsGapsAreCounted", theBuildsGapsAreCounted),
   ("theHostProcHidesOtherProcesses", theHostProcHidesOtherProcesses),
   ("nothingOutlivesTheSandbox", nothingOutlivesTheSandbox),
   ("cleanupRefusesALinkedLake", cleanupRefusesALinkedLake),
   ("toolchainOriginsAreLeans", toolchainOriginsAreLeans),
   ("reportLinesAreText", reportLinesAreText),
   ("reportsAreChecked", reportsAreChecked),
   ("fetchFailuresAreClassed", fetchFailuresAreClassed),
   ("reportsGoToTheShownJob", reportsGoToTheShownJob),
   ("checksAreSummed", checksAreSummed),
   ("suggestionsAreHashed", suggestionsAreHashed),
   ("suggestionsAreJudgedByTheirChecks", suggestionsAreJudgedByTheirChecks),
   ("aHelperGoesAboveTheDeclaration", aHelperGoesAboveTheDeclaration),
   ("messagesNameTheFilesLines", messagesNameTheFilesLines),
   ("refetchesAndTheCap", refetchesAndTheCap),
   ("reportsAreCappedPerRun", reportsAreCappedPerRun),
   ("suggestionsAreNormalised", suggestionsAreNormalised),
   ("reportsAreRetried", reportsAreRetried),
   ("aFetchedBuildIsKept", aFetchedBuildIsKept),
   ("aBuildMustServeThePullRequest", aBuildMustServeThePullRequest),
   ("aSlowForkIsNotNoBuild", aSlowForkIsNotNoBuild),
   ("buildsAreToldFromThePullRequest", buildsAreToldFromThePullRequest),
   ("aFetchWithNoBuildIsNoBuild", aFetchWithNoBuildIsNoBuild)]

end DiffReviewerTest.Build