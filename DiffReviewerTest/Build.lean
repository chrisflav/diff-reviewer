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
      #[s!"{tc}/bin/lake", "exe", "cache", "get", "--repo=someone/mathlib4"] "the command"
    ++ checkEq (Agent.fetchCommand tc none) #[s!"{tc}/bin/lake", "exe", "cache", "get"]
      "without a head repository, no --repo"
    ++ check (Agent.repoSlugOk "some-one/mathlib4" && Agent.repoSlugOk "a.b/c_d" &&
        !Agent.repoSlugOk "a" && !Agent.repoSlugOk "a/b/c" && !Agent.repoSlugOk "-x/y" &&
        !Agent.repoSlugOk "x/.." && !Agent.repoSlugOk "x/y z" && !Agent.repoSlugOk "x/y;rm")
      "repository names"
    ++ checkEq (Agent.fetchBuildFlags []) (some (none, 1200)) "no flags"
    ++ checkEq (Agent.fetchBuildFlags ["--repo", "a/b", "--timeout", "60"]) (some (some "a/b", 60))
      "both flags"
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
    sees only its environment, and runs `lean` and `lake`. Without the shim, `lean` cannot find
    itself there. -/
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
      ++ check ((without.splitOn "failed to locate application").length > 1)
        s!"without it, lean cannot find itself: {without}"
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
      ++ check (fetched.lines.all (·.startsWith "probe: ")) s!"with the probe's lines: \
{fetched.lines}"
      ++ check ((said.splitOn "[get, --repo=someone/mathlib4]").length > 1)
        s!"`cache get` with the head repository: {said}"
      ++ check ((said.splitOn "planted-secret").length == 1) s!"no token: {said}"
      ++ check ((said.toLower.splitOn "proxy").length == 1) s!"no proxy variable: {said}"
      ++ check (["SSL_CERT_FILE", "GIT_SSL_CAINFO", "CURL_CA_BUNDLE"].all
          fun v => (said.splitOn v).length == 1)
        s!"no CA bundle of kleis's: {said}"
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
    before it is kept. -/
def reportsAreChecked : Test := do
  let r : Outcome.Report := { kind := .fetchBuild, exitCode := 1, durationMs := 5000
                              errorClass := some "network", lines := ["probe: x unreachable"] }
  let t : Outcome.Report := { kind := .trySuggestion, exitCode := 2, durationMs := 1 }
  let parse (s : String) := (Json.parse s).toOption.bind (Outcome.Report.ofJson · |>.toOption)
  return checkEq (Outcome.Report.ofJson r.toJson).toOption (some r) "a fetch, round trip"
    ++ checkEq (Outcome.Report.ofJson t.toJson).toOption (some t) "a check, round trip"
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
  let resolves := ["probe: github.com answers HTTPS (200)"]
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

/-- `agent show` keeps the job it showed, and a report goes to it: the job's route, the job named
    as every agent request names it, and nothing printed. A report with nowhere to go, or none
    answering, is given up quietly. -/
def reportsGoToTheShownJob : Test := do
  let ctx : Agent.JobContext :=
    { slug := "acme/widgets", pr := "7", job := some "abc.general", headRepo := some "a/b" }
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
    rec_ none .trySuggestion 0 "5", rec_ (some "a") .trySuggestion 7 "6"]
  let builds := (s.getObjValAs? (Array Json) "builds").toOption.getD #[]
  let of (j : Json) := ((j.getObjValAs? String "subRun").toOption,
    (j.getObjValAs? String "errorClass").toOption)
  return checkEq (builds.map of)
      #[(none, some "ok"), (some "a", some "ok"), (some "b", some "timeout")]
      "the last fetch of each, the job's first"
    ++ checkEq ((s.getObjValAs? Nat "compiled").toOption, (s.getObjValAs? Nat "couldNotCheck"
      ).toOption) (some 1, some 1) "an exit other than 0 or 1 could not check"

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
   ("theHostProcHidesOtherProcesses", theHostProcHidesOtherProcesses),
   ("nothingOutlivesTheSandbox", nothingOutlivesTheSandbox),
   ("cleanupRefusesALinkedLake", cleanupRefusesALinkedLake),
   ("toolchainOriginsAreLeans", toolchainOriginsAreLeans),
   ("reportLinesAreText", reportLinesAreText),
   ("reportsAreChecked", reportsAreChecked),
   ("fetchFailuresAreClassed", fetchFailuresAreClassed),
   ("reportsGoToTheShownJob", reportsGoToTheShownJob),
   ("checksAreSummed", checksAreSummed)]

end DiffReviewerTest.Build