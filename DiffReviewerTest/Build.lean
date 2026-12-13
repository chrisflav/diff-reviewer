import DiffReviewerTest.Basic
import DiffReviewerTest.Workers
import DiffReviewer.AgentBuild
import DiffReviewer.Orchestra

/-!
# Fetching a pull request's build, and deleting it

`agent fetch-build`'s sandbox, environment and command; `agent cleanup`'s guard and what it
deletes; the `/proc` a sandbox has; how bubblewrap is given its options; the node reviews are
queued on.
-/

namespace DiffReviewerTest.Build

open DiffReviewer

/-- The values that follow `flag` in `args`, each `n` long. -/
private def after (args : Array String) (flag : String) (n : Nat := 2) : List (List String) :=
  (List.range args.size).filterMap fun i =>
    if args[i]! == flag then some ((args.toList.drop (i + 1)).take n) else none

private def has (args : Array String) (flag : String) : Bool := args.contains flag

/-- A sandbox gets a `/proc` of its own (`--proc`), or the machine's read-only (`--ro-bind`), and
    nothing else changes between the two; `try-suggestion`'s has no network. -/
def procModes : Test := do
  let fresh := Agent.sandboxArgs "/tc" "/root" "/scratch" ["/cache"] [("PATH", "/tc/bin")] .fresh
  let host := Agent.sandboxArgs "/tc" "/root" "/scratch" ["/cache"] [("PATH", "/tc/bin")] .host
  return check (after fresh "--proc" 1 == [["/proc"]] &&
      !(after fresh "--ro-bind").contains ["/proc", "/proc"]) s!"fresh: {fresh}"
    ++ check (!has host "--proc" && (after host "--ro-bind").contains ["/proc", "/proc"])
      s!"host: {host}"
    ++ check (!has fresh "--share-net" && has fresh "--unshare-all" && has fresh "--clearenv")
      "no network, every namespace, no environment"
    ++ check (!has host "--unshare-all" && !has host "--unshare-pid" &&
        ["--unshare-user", "--unshare-ipc", "--unshare-uts", "--unshare-net", "--clearenv"].all
          (has host)) "with the machine's /proc, its pid namespace, and no other"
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
  let outer := [("DIFF_REVIEWER_TOKEN", "kleis"), ("GH_TOKEN", "ghp_secret"),
    ("ANTHROPIC_API_KEY", "sk-secret"), ("CLAUDE_CODE_OAUTH_TOKEN", "oauth-secret"),
    ("HTTPS_PROXY", "http://task:tok@kleis:8080"), ("https_proxy", "http://task:tok@kleis:8080"),
    ("NO_PROXY", "localhost"), ("SSL_CERT_FILE", "/data/ca.pem"), ("CURL_CA_BUNDLE", ""),
    ("HOME", "/task/home"), ("PATH", "/home/agent/.elan/bin:/usr/bin")]
  let tc : System.FilePath := "/h/.elan/toolchains/leanprover--lean4---v4.31.0"
  let env := Agent.fetchEnv tc "/h/scratch" "/h/cache" outer
  let s := Agent.fetchSandbox tc "/work" "/h/scratch" "/h/cache" env .fresh
  let args := s.args
  let hostArgs := (Agent.fetchSandbox tc "/work" "/h/scratch" "/h/cache" env .host).args
  let keys := env.map (·.1)
  return checkEq keys ["PATH", "HOME", "ELAN_HOME", "MATHLIB_CACHE_DIR", "LANG", "HTTPS_PROXY",
      "https_proxy", "NO_PROXY", "SSL_CERT_FILE"] "the environment's variables"
    ++ checkEq (env.lookup "HOME") (some "/h/scratch") "a scratch HOME"
    ++ checkEq (env.lookup "MATHLIB_CACHE_DIR") (some "/h/cache") "the cache directory"
    ++ checkEq (env.lookup "ELAN_HOME") (some "/h/.elan") "elan's home"
    ++ checkEq (env.lookup "PATH") (some s!"{tc}/bin:/usr/local/bin:/usr/bin:/bin")
      "the toolchain first on the PATH"
    ++ check (!(args.any fun a => ["kleis", "ghp_secret", "sk-secret", "oauth-secret"].any
        fun x => (a.splitOn x).length > 1 && a != "http://task:tok@kleis:8080"))
      "no token of the agent's among the options"
    ++ checkEq (after args "--bind") [["/work/.lake", "/work/.lake"],
        ["/h/scratch", "/h/scratch"], ["/h/cache", "/h/cache"]] "the writable paths"
    ++ check ((after args "--ro-bind").contains ["/work", "/work"] &&
        (after args "--ro-bind").contains [tc.toString, tc.toString]) "the checkout read-only"
    ++ check ((after args "--ro-bind-try").contains ["/data/ca.pem", "/data/ca.pem"] &&
        (after args "--ro-bind-try").contains ["/etc/resolv.conf", "/etc/resolv.conf"])
      "the CA bundle and the resolver read-only"
    ++ check (has args "--share-net" && has args "--unshare-all" && has args "--clearenv")
      "the network, and every other namespace its own"
    ++ check ((after hostArgs "--ro-bind").contains ["/proc", "/proc"] &&
        !has hostArgs "--unshare-net" && !has hostArgs "--unshare-pid" &&
        has hostArgs "--unshare-user") "with the machine's /proc: the network, and its pids"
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
      ++ checkEq stdin.toList (Agent.nulSeparated args).toList
        "its options, on its standard input"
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
  return check (!targets.any (isUnder · "/task/home/.elan")) "not installed by the fetch"
    ++ check (!bad.any (isUnder · "/task/home/.elan")) "a state naming no toolchain"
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
    let env := Agent.fetchEnv tc scratch cache [("HTTPS_PROXY", "http://proxy.invalid:1"),
      ("GH_TOKEN", "planted-secret")]
    let s := Agent.fetchSandbox tc root scratch cache env proc
    let some bwrap ← Agent.findBwrap | return #["no bwrap on the PATH"]
    let script := "env | sort; for p in .lake/ok \"$HOME/ok\" \"$MATHLIB_CACHE_DIR/ok\" ok \
/tmp/ok; do touch \"$p\" 2>/dev/null && echo \"wrote $p\"; done; lean --version"
    let some out ← Agent.runBounded bwrap s.args #["sh", "-c", script] 60000
      #[("GH_TOKEN", some "planted-secret")]
      | return #["the fetch's sandbox ran out of time"]
    let said := out.stdout ++ out.stderr
    return check (out.exitCode == 0) s!"the fetch's sandbox ran: {said}"
      ++ check ((said.splitOn "planted-secret").length == 1) s!"no token: {said}"
      ++ check ((said.splitOn "HTTPS_PROXY=http://proxy.invalid:1").length > 1)
        s!"the proxy: {said}"
      ++ check ((said.splitOn "Lean (version").length > 1) s!"the toolchain runs: {said}"
      ++ check (← (root / ".lake" / "ok").pathExists) "the checkout's .lake is written"
      ++ check (← (scratch / "ok").pathExists) "the scratch HOME is written"
      ++ check (← (cache / "ok").pathExists) "the cache is written"
      ++ check (!(← (root / "ok").pathExists)) "the checkout is not"
  finally IO.FS.removeDirAll dir

/-- The sandbox tests of `agent try-suggestion` again, with the machine's `/proc` bound read-only,
    as in a container: the code still runs, sees no secret, writes nothing. And the fetch's
    sandbox writes only where it may, and sees only its environment. Skipped without `bwrap`. -/
def theHostProcSandboxWorks : Test := do
  let o ← try IO.Process.output { cmd := "sh", args := #["-c", "command -v bwrap"] }
    catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
  unless o.exitCode == 0 do
    IO.println "    (skipped: no bwrap)"
    return #[]
  let before ← Agent.procModeRef.get
  Agent.procModeRef.set (some .host)
  try
    let tried ← Workers.suggestionsAreTriedInASandbox
    return tried ++ (← fetchSandboxRuns .host)
  finally Agent.procModeRef.set before

/-- The fetch's sandbox with a `/proc` of its own. Skipped without `bwrap`. -/
def theFetchSandboxRuns : Test := do
  let some _ ← Agent.findBwrap | do IO.println "    (skipped: no bwrap)"; return #[]
  fetchSandboxRuns .fresh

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
   ("theHostProcSandboxWorks", theHostProcSandboxWorks)]

end DiffReviewerTest.Build