import DiffReviewer

open DiffReviewer

private def usage : String :=
"diff-reviewer — code review tool

USAGE:
  diff-reviewer github   <owner/repo> <pr-number> <review.json> [--submit]
      Post the review to a GitHub pull request. The token is read from
      $DIFF_REVIEWER_GITHUB_TOKEN_FILE, or else from `gh auth token`.
      By default the review is saved as a pending (draft) review.
      Pass --submit to publish it immediately.

  diff-reviewer from-git <git-range>
      Parse commits in <git-range> (e.g. main..HEAD) and print a
      Review JSON to stdout.

  diff-reviewer serve [--db <path>] [--host <ip>] [--port <n>] [--site <dir>]
                      [--secure-cookie] [--interval <seconds>]
                      [--trusted-proxy <ip>] [--max-jobs-per-day <n>]
                      [--max-diff-bytes <n>] [--max-calibration-jobs-per-day <n>]
                      [--github-reserve <n>] [--max-proposals-per-day <n>]
                      [--max-eval-jobs-per-day <n>] [--max-picker-jobs-per-day <n>]
                      [--stats-sync-minutes <n>] [--stats-pages-per-pass <n>]
                      [--orchestra-node <name>] [--editor-queue-minutes <n>]
                      [--run-budget <usd>] [--subagent-run-budget <usd>]
      Run the review platform: the HTTP API, the front-end built into <dir>
      (web/dist), and the workers that find pull requests, queue reviews on
      orchestra and follow them, every --interval seconds. Configured by the
      environment; see the README. Defaults: --db diff-reviewer.db,
      --host 127.0.0.1, --port 8090, --interval 60, --max-jobs-per-day 50,
      --max-diff-bytes 5242880, --max-calibration-jobs-per-day 20,
      --github-reserve 500 (GitHub requests calibration imports leave for
      discovery and posting), --max-proposals-per-day 2 (rubric proposals a
      person may ask for per repository), --max-eval-jobs-per-day 100 (eval
      reviews, judges and curators per repository), --max-picker-jobs-per-day 4
      (discovery rules' picker jobs per repository), --stats-sync-minutes 30
      (minutes between the review statistics' reads of what changed),
      --stats-pages-per-pass 2 (pages of 50 pull requests the statistics read
      a pass; 0 keeps none). --trusted-proxy is the reverse proxy whose
      X-Forwarded-For names the client, for the login rate limit.
      --orchestra-node (or $DIFF_REVIEWER_ORCHESTRA_NODE) is the cluster node
      every review task is queued on; without it, none is named.
      --editor-queue-minutes 30 is how long the editor of a fan-out may wait
      to be queued before the unedited merge becomes the draft.
      --run-budget 3 (or $DIFF_REVIEWER_RUN_BUDGET) is the budget in USD
      every run is queued on orchestra with, and --subagent-run-budget 12
      (or $DIFF_REVIEWER_SUBAGENT_RUN_BUDGET) that of a review by subagents;
      orchestra refuses one over its client's max_budget, and the run is then
      queued with the client's default, which the job says.
      $DIFF_REVIEWER_POST_ALLOWLIST_FILE names a JSON file of what the GitHub
      proxy lets post-review actions do, per repository: presets it would
      refuse are marked, and a review holding one is not posted.

  diff-reviewer agent show   <owner/repo> <pr-number> --job <id>
  diff-reviewer agent diff   <owner/repo> <pr-number> [--since <sha>] --job <id>
  diff-reviewer agent reference <owner/repo> <pr-number> <name> --job <id>
  diff-reviewer agent submit <owner/repo> <pr-number> <submission.json | -> --job <id>
      What a reviewing agent runs: the review it is to write, the diff under
      review, a reference the rubric points to (of an image that has it), and
      submitting the review. The platform's URL and token are in
      ~/.config/diff-reviewer/agent.json ({\"url\": …, \"token\": …}), and
      $DIFF_REVIEWER_URL and $DIFF_REVIEWER_TOKEN override them. --job names
      the job the agent's prompt gave it, and is required. --since prints an
      incremental re-review's diff of the changes since its earlier review.

  diff-reviewer agent try-suggestion <file> --start <n> --end <m>
                                     --suggestion <file | -> [--with <file>]
                                     [--timeout <s>]
      Check a suggestion before submitting it: <file> with lines <n>..<m>
      replaced by the suggestion, written to a scratch directory and
      elaborated with the pinned toolchain's `lean` in a bubblewrap sandbox
      (no network, an empty environment, the checkout read-only), LEAN_PATH
      the build of the Lake project holding <file>, for at most --timeout
      seconds (300). Prints the errors. Exits 0 with none, 1 with some, and 2
      when it cannot check (no Lake project, no build, no toolchain, no
      sandbox, out of time, or errors in <file> without the suggestion too:
      a build that lacks what it imports, above all; then it elaborates
      <file> as it is too, a second run, so at worst about twice --timeout);
      it never runs `lean` outside the sandbox. --with inserts that file's
      contents (a lemma the comment writes out, which the suggestion uses)
      above the declaration the lines are in, in both runs. Its report names
      the suggestion it checked (a hash of the file, the lines and the text),
      and whether it was checked with --with; the review's page shows each
      suggestion what its last check came to.

  diff-reviewer agent try-lean <file | -> [--timeout <s>]
      Check a claim before making it: elaborate the scratch Lean file <file>
      (never one of the checkout's to change; it may import any module the
      checkout's build has, the pull request's among them) in the sandbox of
      try-suggestion, against the build of the Lake project holding the
      working directory, for at most --timeout seconds (300). Prints what
      `lean` says. Exits 0 with no error, 1 with some, and 2 when it cannot
      check (no Lake project, no build, no toolchain, no sandbox, out of time,
      or an import the build has no object file of). Reported as
      try-suggestion is, as a check of its own kind.

  diff-reviewer agent fetch-build [--force] [--repo <owner/name>] [--timeout <s>]
      In the checkout: install the toolchain its lean-toolchain names (with
      elan, outside the sandbox, only a bare version or one of leanprover/lean4,
      leanprover/lean4-pr-releases and leanprover/lean4-nightly), then run
      `lake exe cache get [--repo=<owner/name>]` in a bubblewrap sandbox with
      the network, the checkout read-only but for its .lake, a scratch HOME
      and MATHLIB_CACHE_DIR under ~/.cache/diff-reviewer/fetch-build, and no
      environment but PATH, HOME, ELAN_HOME, MATHLIB_CACHE_DIR and LANG (no
      proxy: it goes direct), the install and the fetch together for at most
      --timeout seconds (1200); what the sandbox started is killed with it. Long:
      an agent runs it in the background. --repo is
      the pull request's head repository (`headRepo` of `agent show`; left
      out, the one the last `agent show` named). Exits
      0 with a build, 1 when the fetch failed, 2 when it cannot be run here.
      Before the fetch it probes the network from the sandbox, and once done
      it reports its outcome (exit code, duration, error class, and last
      lines when it failed) for the job the last `agent show` showed, as
      try-suggestion reports its own; quietly, but for a warning when the
      report could not be kept. A build an earlier fetch of the checkout left
      is not fetched again, nor reported, so that the checks made against it
      still count; --force fetches it again.

  diff-reviewer agent cleanup
      In the checkout: delete what fetch-build made — .lake/build,
      .lake/packages, ~/.cache/diff-reviewer/fetch-build and the toolchain it
      installed — and nothing outside the checkout and $HOME.

  diff-reviewer rubrics check <dir>
      Check a checkout of the rubrics repository: every <owner>/<name>/
      directory read as the platform reads it, and every error printed as
      file:line: message. Exits 1 when there is one. For the rubrics
      repository's CI.

  diff-reviewer rubrics export --db <path> --out <dir> [--mapping <file>]
                               [--branch <name>]
      Write the rubrics and style notes a database kept before rubrics lived
      in git as a new git repository at <dir> (on branch main, unless
      --branch), one commit per version, dated when it was written, and the
      mapping of each version to its commit to <file> (<dir>.mapping.json).

  diff-reviewer rubrics import-mapping --db <path> <file>
      Load an export's mapping into the database, so that the jobs and scores
      of before find their rubric's commit. `serve` loads the file
      $DIFF_REVIEWER_RUBRICS_MAPPING names on start-up too.

  diff-reviewer agent proposal show   <owner/repo> --job <id>
  diff-reviewer agent proposal submit <owner/repo> <proposal.json | -> --job <id>
      What a rubric proposal agent runs: what the proposal is written from (the
      rubric, the style notes, calibration's results, people's edits), and
      submitting the proposed rubric with its rationale.
"

private def cmdGitHub (repo : String) (prStr : String) (jsonPath : String)
    (pending : Bool) : IO Unit := do
  let prNumber := prStr.toNat?.getD 0
  if prNumber == 0 then
    IO.eprintln s!"error: invalid PR number '{prStr}'"
    IO.Process.exit 1
  let contents ← IO.FS.readFile jsonPath
  match Review.ofJsonString contents with
  | .error e =>
    IO.eprintln s!"error: could not parse review from {jsonPath}: {e}"
    IO.Process.exit 1
  | .ok review =>
    let some (owner, name) := Agent.splitSlug repo
      | IO.eprintln s!"error: '{repo}' is not owner/repo"
        IO.Process.exit 1
    let gh ← match ← GitHub.Client.fromEnv with
      | some c => pure c
      | none =>
        -- Without a token file, the token `gh` is signed in with, as before there was a client.
        let out ← try IO.Process.output { cmd := "gh", args := #["auth", "token"] }
          catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
        if out.exitCode != 0 || out.stdout.trimAscii.isEmpty then
          IO.eprintln "error: set DIFF_REVIEWER_GITHUB_TOKEN_FILE, or sign in with `gh auth login`"
          IO.Process.exit 1
        pure (GitHub.Client.curl out.stdout.trimAscii.toString (← GitHub.defaultApi))
    let event := if pending then none else some review.decision
    match ← gh.postReview owner name prNumber review none event with
    | .ok r =>
      IO.println (if pending then "Review saved as pending." else "Review submitted successfully.")
      unless r.url.isEmpty do IO.println r.url
    | .error e =>
      IO.eprintln s!"error: {e.message}"
      IO.Process.exit 1

private def cmdFromGit (range : String) : IO Unit := do
  match ← reviewFromGit range with
  | .error e =>
    IO.eprintln s!"error: {e}"
    IO.Process.exit 1
  | .ok review =>
    IO.println review.toJsonString

private def serveFlags : List String → Except String (Server.Config → Server.Config)
  | [] => .ok id
  | "--db" :: v :: rest => do
    let f ← serveFlags rest
    return fun c => f { c with dbPath := v }
  | "--host" :: v :: rest => do
    let f ← serveFlags rest
    return fun c => f { c with host := v }
  | "--port" :: v :: rest => do
    let some n := v.toNat? | .error s!"--port: '{v}' is not a port"
    unless n < 65536 do .error s!"--port: '{v}' is not a port"
    let f ← serveFlags rest
    return fun c => f { c with port := n.toUInt16 }
  | "--site" :: v :: rest => do
    let f ← serveFlags rest
    return fun c => f { c with siteDir := some v }
  | "--secure-cookie" :: rest => do
    let f ← serveFlags rest
    return fun c => f { c with secureCookie := true }
  | "--interval" :: v :: rest => do
    let some n := v.toNat? | .error s!"--interval: '{v}' is not a number of seconds"
    unless n ≥ 1 do .error "--interval must be at least 1 second"
    let f ← serveFlags rest
    return fun c => f { c with interval := n }
  | "--trusted-proxy" :: v :: rest => do
    let f ← serveFlags rest
    return fun c => f { c with trustedProxy := some v }
  | "--max-jobs-per-day" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-jobs-per-day: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxJobsPerDay := n }
  | "--max-diff-bytes" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-diff-bytes: '{v}' is not a number of bytes"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxDiffBytes := n }
  | "--max-calibration-jobs-per-day" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-calibration-jobs-per-day: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxCalibrationJobsPerDay := n }
  | "--max-eval-jobs-per-day" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-eval-jobs-per-day: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxEvalJobsPerDay := n }
  | "--max-picker-jobs-per-day" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-picker-jobs-per-day: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxPickerJobsPerDay := n }
  | "--max-proposals-per-day" :: v :: rest => do
    let some n := v.toNat? | .error s!"--max-proposals-per-day: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.maxProposalsPerDay := n }
  | "--github-reserve" :: v :: rest => do
    let some n := v.toNat? | .error s!"--github-reserve: '{v}' is not a number of requests"
    let f ← serveFlags rest
    return fun c => f { c with limits.githubReserve := n }
  | "--stats-sync-minutes" :: v :: rest => do
    let some n := v.toNat? | .error s!"--stats-sync-minutes: '{v}' is not a number of minutes"
    unless n ≥ 1 do .error "--stats-sync-minutes must be at least 1 minute"
    let f ← serveFlags rest
    return fun c => f { c with limits.statsSyncMinutes := n }
  | "--stats-pages-per-pass" :: v :: rest => do
    let some n := v.toNat? | .error s!"--stats-pages-per-pass: '{v}' is not a number"
    let f ← serveFlags rest
    return fun c => f { c with limits.statsPagesPerPass := n }
  | "--editor-queue-minutes" :: v :: rest => do
    let some n := v.toNat? | .error s!"--editor-queue-minutes: '{v}' is not a number of minutes"
    let f ← serveFlags rest
    return fun c => f { c with limits.editorQueueMinutes := n }
  | "--run-budget" :: v :: rest => do
    let some c := Orchestra.centsOf? v | .error s!"--run-budget: '{v}' is not a number of USD"
    let f ← serveFlags rest
    return fun c' => f { c' with limits.runBudget := c }
  | "--subagent-run-budget" :: v :: rest => do
    let some c := Orchestra.centsOf? v
      | .error s!"--subagent-run-budget: '{v}' is not a number of USD"
    let f ← serveFlags rest
    return fun c' => f { c' with limits.subagentRunBudget := c }
  | "--orchestra-node" :: v :: rest => do
    if v.isEmpty then .error "--orchestra-node: the node's name is empty"
    let f ← serveFlags rest
    return fun c => f { c with orchestraNode := some v }
  | flag :: _ => .error s!"unknown flag '{flag}'"

/-- The token in the file `var` names, if it is set. -/
private def tokenFromEnv (var : String) : IO (Option String) := do
  let some path ← IO.getEnv var | return none
  let tok ← try Http.readTokenFile path
    catch e =>
      IO.eprintln s!"error: {var}: {e}"
      IO.Process.exit 1
  if tok.isEmpty then
    IO.eprintln s!"error: {var}: {path} is empty"
    IO.Process.exit 1
  return some tok

private def cmdServe (flags : List String) : IO Unit := do
  let password := (← IO.getEnv "DIFF_REVIEWER_PASSWORD").filter (!·.isEmpty)
  let apiToken ← tokenFromEnv "DIFF_REVIEWER_API_TOKEN_FILE"
  let agentToken ← tokenFromEnv "DIFF_REVIEWER_AGENT_TOKEN_FILE"
  let proposerAgentToken ← tokenFromEnv "DIFF_REVIEWER_PROPOSER_AGENT_TOKEN_FILE"
  let oidcSecret ← tokenFromEnv "DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE"
  let oidcEnv ← Oidc.envVars.mapM fun k => return (k, ← IO.getEnv k)
  let oidc ← match Oidc.Config.ofEnv (fun k => (oidcEnv.lookup k).join) oidcSecret with
    | .ok o => pure o
    | .error e =>
      IO.eprintln s!"error: {e}"
      IO.Process.exit 1
  -- The budgets of the environment, which a flag overrides.
  let budgetEnv (var : String) (dflt : Nat) : IO Nat := do
    match (← IO.getEnv var).filter (!·.trimAscii.isEmpty) with
    | none => return dflt
    | some v => match Orchestra.centsOf? v with
      | some c => return c
      | none =>
        IO.eprintln s!"error: {var}: '{v}' is not a number of USD"
        IO.Process.exit 1
  -- What the GitHub proxy lets a review's post-review actions do, as the deployment lists it.
  let postAllowlist ← match (← IO.getEnv "DIFF_REVIEWER_POST_ALLOWLIST_FILE").filter
      (!·.trimAscii.isEmpty) with
    | none => pure none
    | some path =>
      let parsed := (Lean.Json.parse (← IO.FS.readFile path)).bind PostActions.allowlistOfJson
      match parsed with
      | .ok l => pure (some l)
      | .error e =>
        IO.eprintln s!"error: DIFF_REVIEWER_POST_ALLOWLIST_FILE: {path}: {e}"
        IO.Process.exit 1
  let limits : Workers.Limits :=
    { runBudget := ← budgetEnv "DIFF_REVIEWER_RUN_BUDGET" 300
      subagentRunBudget := ← budgetEnv "DIFF_REVIEWER_SUBAGENT_RUN_BUDGET" 1200
      postAllowlist }
  let cfg ← match serveFlags flags with
    | .ok f => pure (f { password, oidc, apiToken, agentToken, proposerAgentToken, limits })
    | .error e =>
      IO.eprintln s!"error: {e}"
      IO.Process.exit 1
  if let .error e := cfg.check then
    IO.eprintln s!"error: {e}"
    IO.Process.exit 1
  let log (m : String) : IO Unit := IO.eprintln s!"diff-reviewer: {m}"
  if let some o := oidc then
    log s!"signing in with OpenID Connect at {o.issuer}, as client {o.clientId}, back at \
{o.redirectUri}{if password.isNone then "; no password" else ""}"
    if o.redirectUri.startsWith "https://" && !cfg.secureCookie then
      log "the OIDC redirect URI is https, but --secure-cookie is not given"
    -- Asked again at each sign-in until it answers: a provider down now is not a reason to stop.
    if let .error e ← Oidc.discover o then
      log s!"OpenID Connect discovery failed (sign-ins fail until it answers): {e}"
  if apiToken.isNone then
    log "no DIFF_REVIEWER_API_TOKEN_FILE: only a signed-in browser reaches /api/v1"
  if agentToken.isNone then
    log "no DIFF_REVIEWER_AGENT_TOKEN_FILE: the agent API refuses every request"
  if proposerAgentToken.isNone then
    log "no DIFF_REVIEWER_PROPOSER_AGENT_TOKEN_FILE: a rubric proposal's agent routes refuse \
every request"
  let login := (← IO.getEnv "DIFF_REVIEWER_GITHUB_LOGIN").filter (!·.isEmpty)
  let cfg := { cfg with limits.githubLogin := login }
  let github ← GitHub.Client.fromEnv cfg.limits.maxDiffBytes
  if github.isNone then
    log "no DIFF_REVIEWER_GITHUB_TOKEN_FILE: no discovery, no diffs, no posting"
  let orchestraUrl ← IO.getEnv "DIFF_REVIEWER_ORCHESTRA_URL"
  let orchestraToken ← tokenFromEnv "DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE"
  let proposerToken ← tokenFromEnv "DIFF_REVIEWER_ORCHESTRA_PROPOSER_TOKEN_FILE"
  let evalToken ← tokenFromEnv "DIFF_REVIEWER_ORCHESTRA_EVAL_TOKEN_FILE"
  let cfg := { cfg with orchestraToken, proposerToken, evalToken }
  if let .error e := cfg.check then
    IO.eprintln s!"error: {e}"
    IO.Process.exit 1
  let node := cfg.orchestraNode <|>
    (← IO.getEnv "DIFF_REVIEWER_ORCHESTRA_NODE").filter (!·.isEmpty)
  let client (tok? : Option String) (node : Option String) : Option Orchestra.Client := do
    return Orchestra.Client.curl (← orchestraUrl) (← tok?) node
  let orchestra := client orchestraToken node
  let proposer := client proposerToken none
  -- Evals review as reviews do, on the node that has room for a build.
  let evals := client evalToken node
  if let some n := node then
    if orchestra.isSome then log s!"reviews are queued on orchestra's node {n}"
  if orchestra.isSome && proposer.isNone then
    log "no DIFF_REVIEWER_ORCHESTRA_PROPOSER_TOKEN_FILE: rubric proposals stay pending"
  if evals.isSome then log "evals are queued on orchestra by a client of their own"
  let rubrics ← match ← Rubrics.Source.ofEnv with
    | .ok r => pure r
    | .error e =>
      IO.eprintln s!"error: {e}"
      IO.Process.exit 1
  match rubrics with
  | none => log "no DIFF_REVIEWER_RUBRICS_REPO: reviews have no rubric, and there are no rubric \
proposals"
  | some src =>
    if github.isNone then
      log s!"no DIFF_REVIEWER_GITHUB_TOKEN_FILE: the rubrics repository, {src.slug}, is not read"
  let services ← Workers.Services.new github orchestra log cfg.limits proposer rubrics evals
  let referencesOnRequest ← match (← IO.getEnv "DIFF_REVIEWER_AGENT_REFERENCES").map
      (·.trimAscii.toString) with
    | none | some "" | some "inline" => pure false
    | some "on-request" => pure true
    | some v =>
      IO.eprintln s!"error: DIFF_REVIEWER_AGENT_REFERENCES is '{v}', not inline or on-request"
      IO.Process.exit 1
  let services := { services with referencesOnRequest }
  Store.setPath cfg.dbPath
  -- Open (and migrate) the database before listening, so a bad path fails at start-up.
  let _ ← Platform.listRepos
  if let some path ← IO.getEnv "DIFF_REVIEWER_RUBRICS_MAPPING" then
    unless path.isEmpty do
      let j ← match Lean.Json.parse (← IO.FS.readFile path) with
        | .ok j => pure j
        | .error e =>
          IO.eprintln s!"error: DIFF_REVIEWER_RUBRICS_MAPPING: {path} is not JSON: {e}"
          IO.Process.exit 1
      match ← Rubrics.importMapping j with
      | .ok n => log s!"loaded the mapping of {n} old rubric version(s) to their commits"
      | .error e =>
        IO.eprintln s!"error: DIFF_REVIEWER_RUBRICS_MAPPING: {path}: {e}"
        IO.Process.exit 1
  let (port, _) ← Server.serve cfg services
  IO.println s!"diff-reviewer: serving on http://{cfg.host}:{port} (database {cfg.dbPath})"
  (← IO.getStdout).flush
  Workers.start services cfg.interval
  -- The server runs on its own threads; this one only has to stay alive.
  repeat IO.sleep 3600000

/-- `rubrics export`'s flags: the database, the directory, the mapping's file and the branch. -/
private def exportFlags : List String →
    (Option String × Option String × Option String × String) →
    Option (Option String × Option String × Option String × String)
  | [], acc => some acc
  | "--db" :: v :: rest, (_, o, m, b) => exportFlags rest (some v, o, m, b)
  | "--out" :: v :: rest, (d, _, m, b) => exportFlags rest (d, some v, m, b)
  | "--mapping" :: v :: rest, (d, o, _, b) => exportFlags rest (d, o, some v, b)
  | "--branch" :: v :: rest, (d, o, m, _) => exportFlags rest (d, o, m, v)
  | _, _ => none

def main (args : List String) : IO Unit := do
  match args with
  | ["github", repo, prNumber, jsonPath]             => cmdGitHub repo prNumber jsonPath true
  | ["github", repo, prNumber, jsonPath, "--submit"] => cmdGitHub repo prNumber jsonPath false
  | ["from-git", range]                  => cmdFromGit range
  | "serve" :: flags                     => cmdServe flags
  | ["rubrics", "check", dir] => IO.Process.exit (← RubricCli.check dir).toUInt8
  | "rubrics" :: "export" :: flags =>
    match exportFlags flags (none, none, none, "main") with
    | some (some db, some out, mapping, branch) =>
      IO.Process.exit (← RubricCli.exportDb db out (mapping.map System.FilePath.mk) branch).toUInt8
    | _ => IO.print usage; IO.Process.exit 1
  | ["rubrics", "import-mapping", "--db", db, file] =>
    IO.Process.exit (← RubricCli.importMapping db file).toUInt8
  | "agent" :: "show" :: repo :: pr :: rest =>
    let some job := Agent.jobFlag rest | IO.print usage; IO.Process.exit 1
    IO.Process.exit (← Agent.showPull repo pr job).toUInt8
  | "agent" :: "diff" :: repo :: pr :: rest =>
    let some (since, job) := Agent.diffFlags rest | IO.print usage; IO.Process.exit 1
    IO.Process.exit (← Agent.printDiff repo pr job since).toUInt8
  | "agent" :: "reference" :: repo :: pr :: name :: rest =>
    let some job := Agent.jobFlag rest | IO.print usage; IO.Process.exit 1
    IO.Process.exit (← Agent.printReference repo pr name job).toUInt8
  | ["agent", "proposal", "show", repo, "--job", job] =>
    IO.Process.exit (← Agent.showProposal repo job).toUInt8
  | ["agent", "proposal", "submit", repo, path, "--job", job] =>
    IO.Process.exit (← Agent.submitProposal repo path job).toUInt8
  | "agent" :: "try-suggestion" :: file :: rest =>
    let some (start, stop, sg, t, helper) := Agent.trySuggestionFlags rest
      | IO.eprintln Agent.trySuggestionUsage; IO.Process.exit 1
    IO.Process.exit (← Agent.trySuggestion file start stop sg t helper).toUInt8
  | ["agent", "try-suggestion"] => IO.eprintln Agent.trySuggestionUsage; IO.Process.exit 1
  | "agent" :: "try-lean" :: rest =>
    let some (file, t) := Agent.tryLeanArgs rest
      | IO.eprintln Agent.tryLeanUsage; IO.Process.exit 1
    IO.Process.exit (← Agent.tryLean file t).toUInt8
  | "agent" :: "fetch-build" :: rest =>
    let some (repo, t, force) := Agent.fetchBuildFlags rest
      | IO.eprintln "usage: diff-reviewer agent fetch-build [--force] [--repo <owner/name>] \
[--timeout <s>]"
        IO.Process.exit 1
    IO.Process.exit (← Agent.fetchBuild repo t force).toUInt8
  | ["agent", "cleanup"] => IO.Process.exit (← Agent.cleanup).toUInt8
  | "agent" :: "submit" :: repo :: pr :: path :: rest =>
    let some job := Agent.jobFlag rest | IO.print usage; IO.Process.exit 1
    let code ← Agent.submit repo pr path job
    if code == 0 then
      if let some line ← Agent.cleanupReminder then IO.eprintln line
    IO.Process.exit code.toUInt8
  | _ =>
    IO.print usage
    IO.Process.exit 1