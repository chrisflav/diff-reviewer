import Lean.Data.Json

open Lean (Json)

/-!
# The GitHub repositories `agent fetch-build` fetches from

An eval or calibration review runs `agent fetch-build`, which installs the toolchain the pull
request pins and downloads the build CI made of its head (`DiffReviewer.Agent.fetchBuildIn`). The
toolchain is installed by elan in the agent's own environment, through its proxy, kleis:
`releases.lean-lang.org` sends it on to `github.com/leanprover/lean4/releases/download/…`.
`lake exe cache get` clones the project's dependencies, at the revisions its `lake-manifest.json`
pins, from the URLs it names, and may download their release archives (ProofWidgets'
`buildArchive`); a Mathlib before Lean v4.30 downloads `leantar` from `digama0/leangz`'s releases.
It runs in a sandbox with no proxy, which reaches GitHub directly where the runner lets it; where
it does not, these are what kleis would have to let through.

So the task's token may reach those repositories on GitHub (`Workers.narrowingFor`), and no
other: `fetchRepos` lists them, from the URLs of the manifest at the job's commit
(`manifestUrls`, `githubRepoOfUrl?`), never a repository of the name of the one under review or
of its head repository, whatever its owner (a fork of it would serve its commits), and at most
`maxFetchRepos` of them.

The manifest is the pull request's to write. A URL is taken only when it is a GitHub repository's
and its owner and name are of the characters GitHub allows (`slugOk`): nothing in it can add a
second line, or another clause, to the narrowing.
-/

namespace DiffReviewer.LakeManifest

/-- Where elan downloads every toolchain `agent fetch-build` installs of the repository it names
    (`leanprover/lean4:<version>` and a bare version): its releases. -/
def toolchainRepo : String := "leanprover/lean4"

/-- What Mathlib's cache tool downloads from GitHub besides the project's dependencies: `leantar`,
    from `digama0/leangz`'s releases, before Lean v4.30 bundled it. (It downloads a static `curl`
    from `leanprover-community/static-curl` only when the machine's is older than 7.81, which the
    agent image's is not.) -/
def cacheToolRepos : List String := ["digama0/leangz"]

/-- The most repositories a narrowing names. -/
def maxFetchRepos : Nat := 50

/-- Whether `part`, an owner or a repository's name, is one GitHub allows: letters, digits and
    `-_.`, at most 100 characters, not starting with `.` or `-`. -/
def partOk (part : String) : Bool :=
  !part.isEmpty && part.length ≤ 100 && !part.startsWith "." && !part.startsWith "-" &&
    part.all fun c => c.isAlphanum || c == '-' || c == '_' || c == '.'

/-- Whether `slug` is a GitHub `owner/name` (`partOk` both). -/
def slugOk (slug : String) : Bool :=
  match slug.splitOn "/" with
  | [o, n] => partOk o && partOk n
  | _ => false

/-- The `owner/name` of `url` when it is a GitHub repository's: `https://github.com/owner/name`,
    with or without `.git` and a trailing `/`, the host in any case. Any other URL — another host,
    another scheme, a path of more or fewer parts — is none. -/
def githubRepoOfUrl? (url : String) : Option String := do
  let url := url.trimAscii.toString
  let pre := "https://github.com/"
  guard ((String.ofList (url.toList.take pre.length)).toLower == pre)
  let rest := String.ofList (url.toList.drop pre.length)
  let rest := if rest.endsWith "/" then String.ofList rest.toList.dropLast else rest
  let rest := if rest.endsWith ".git" then String.ofList (rest.toList.take (rest.length - 4))
    else rest
  guard (slugOk rest)
  return rest

/-- The URLs of the packages of `manifest`, a `lake-manifest.json`, in order: each package's `url`,
    or, in a manifest of before version 7, its `git.url`. A package with neither — a `path`
    package — has none. -/
def manifestUrls (manifest : String) : Except String (List String) := do
  let j ← Json.parse manifest
  let pkgs ← match j.getObjVal? "packages" with
    | .ok (.arr ps) => pure ps.toList
    | .ok _ => throw "its 'packages' is not a list"
    | .error _ => throw "it has no 'packages'"
  return pkgs.filterMap fun p =>
    match p.getObjValAs? String "url" with
    | .ok u => some u
    | .error _ => (p.getObjVal? "git" >>= (·.getObjValAs? String "url")).toOption

/-- The name of `slug`, `owner/name`, lowercased: what `fetchRepos` compares with the excluded
    repositories' names. -/
def nameOf (slug : String) : String :=
  ((slug.splitOn "/").getLast?.getD slug).toLower

/-- The repositories a calibration job's token may reach on GitHub, each once, compared without
    case: `toolchainRepo`; then, when the manifest was read (`urls`), `cacheToolRepos` and the
    GitHub repositories of its packages (`githubRepoOfUrl?`), in its order — and at most
    `maxFetchRepos` in all. With the manifest not read (`none`), `toolchainRepo` alone.

    None of them is named as one of `excluded` is — the repository under review and its head
    repository — whatever its owner, and whatever the case, even when the manifest names it.
    GitHub serves the objects and archives of a whole fork network from each of its repositories
    (`archive/<sha>`, a git `want` of the commit), so a fork of the repository under review, or the
    repository it was forked from, would serve its later commits as well as itself. A fork keeps
    its name unless renamed, so excluding the name excludes the forks the manifest could
    reasonably name; the platform cannot ask GitHub which repositories are in the network (the
    poster's grant reads only the reviewed repositories, not a dependency's metadata), so a
    renamed fork is not caught. -/
def fetchRepos (excluded : List String) (urls : Option (List String)) : List String := Id.run do
  let names := excluded.map nameOf
  let wanted := toolchainRepo :: match urls with
    | none => []
    | some us => cacheToolRepos ++ us.filterMap githubRepoOfUrl?
  let mut out : Array String := #[]
  let mut seen : List String := []
  for r in wanted do
    if out.size ≥ maxFetchRepos then break
    unless seen.contains r.toLower || names.contains (nameOf r) do
      out := out.push r
      seen := r.toLower :: seen
  return out.toList

end DiffReviewer.LakeManifest