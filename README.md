# diff-reviewer

A platform for agentic reviews of GitHub pull requests (taxis #588), grown out of a small review
tool. Agents draft reviews; you read and edit them against the diff and post them to the pull
request under your name.

It is built in milestones. The first six are here:

- **A review format** (`DiffReviewer/Types.lean`): a decision (comment, approve, request changes),
  a summary, and at most 200 inline comments on file line ranges, of the new version or
  [the old](#comments-on-removed-lines), with optional suggestions. Each comment has a stable `id`, and may have a `category` and a `severity` (see
  [Rubrics](#rubrics)). Fields the platform does not know, on a review or a comment, are kept as
  they are.
- **The platform server** (`diff-reviewer serve`): a REST API over a SQLite database, holding the
  repositories it reviews and one *job* per review of a pull request at one head commit. A job
  moves `pending → queued → running → draft → posted` (`approved` between the last two while its
  post is under way, or after one that failed); `rejected` is a discarded draft,
  `stale` a draft whose pull request has moved on, `failed` a run that ended without a review.
  `docs/openapi.json` describes the API and is served at `/api/openapi.json`.
- **Background workers** inside `serve` (`DiffReviewer/Workers.lean`), every `--interval` seconds:
  *following the rubrics* reads the head of the [rubrics repository](#rubrics)'s branch;
  *discovery* makes a job for every new head of an open pull request of a repository with
  `autoReview` (GitHub draft pull requests wait until they are ready; at most
  `--max-jobs-per-day` a repository), and makes every job of an older head `stale`, cancelling its
  orchestra run if it has one; *discovery rules* review the open pull requests a repository's
  rules match, or have a picker agent choose among them (see [Discovery rules](#discovery-rules));
  *queueing* checks a `pending` job's head is still the pull
  request's, fetches its diff (past `--max-diff-bytes` the job `failed`s) and puts it on
  [orchestra](https://github.com/chrisflav/orchestra) as an API client; *following* reads the
  queue entry and moves the job to `running`, or to `failed` when the run ends without a review;
  *rubric proposals* open their pull requests and follow them; *settling* settles every claim to post that is past its window, as
  `POST /api/v1/jobs/{id}/reconcile` would, and logs what it found. Kept diffs no live job needs,
  and any older than 30 days, are dropped.
- **The agent API** (`/api/agent/v1/repos/{owner}/{name}/pulls/{pr}…`) and **the agent CLI**
  (`diff-reviewer agent show|diff|submit … --job <id>`, `agent diff … --since <sha>` for an
  [incremental re-review](#incremental-re-review)): what the reviewing agent reads and how
  it submits. A submission is checked as GitHub would check it — its comments must be on
  lines the diff shows on their side — and becomes a `draft`; in a `direct` repository it is posted at once, always
  as a comment.
- **Posting** (`POST /api/v1/jobs/{id}/post`): a draft is posted to the pull request
  under the operator's GitHub account, pinned to the job's head commit, as its decision. Only this
  route, a person's, ever approves or requests changes. A review is posted once, even with several
  processes on one database: the attempt is claimed in the database just before the post (in a
  `BEGIN IMMEDIATE` transaction, so one process claims it), a claim is never taken over within
  three times the post's timeout, and the posted body carries a marker
  (`<!-- diff-reviewer job <id> -->`). When GitHub's answer is lost, is a `5xx`, or is its rate limit, the claim
  stands — the job cannot leave `approved`, be edited or go stale — until a later attempt has
  searched the pull request's reviews by the operator for the marker; a review found is recorded
  as GitHub holds it (`postedReview`) rather than posted again. `POST /api/v1/jobs/{id}/reconcile`
  does only that check, without posting: found, the job is `posted`; not found once the claim's
  window has passed, the claim is cleared and the job is free to be edited, rejected or go stale.
  The workers make the same check on every pass, so a claim is settled even when nobody asks — in
  a `direct` repository nobody may. There, a review the platform posted that is found not to have
  reached GitHub is posted again, as a comment — but only if the pull request is still open at the
  job's head (otherwise the job is `stale`), and at most 3 posts by the platform in all; after that
  it is left `approved`, with why in its `error`, for a person to post. A post a person starts is
  never posted again by the platform, and does not count.
- **Rubrics**, in a git repository of their own (`DIFF_REVIEWER_RUBRICS_REPO`): per repository, a
  default rubric and the kinds of pull request its reviews tell apart, each with its own rubric and
  categories, and the style notes, which the agent reviews by at the commit its job is pinned to.
  The platform only reads them (`/api/v1/repos/{owner}/{name}/rubrics`). See [Rubrics](#rubrics).
- **A review's history** (`GET /api/v1/jobs/{id}/revisions`): every write of a job's review — the
  agent's submission, each edit, and what GitHub holds once it is posted — kept with who wrote it.
  The agent's draft beside what was posted is what calibration will learn from. It is bounded: the
  agent's first draft, every revision GitHub holds, and the last 100 are kept. It and the rubric's
  history are paged (`?limit=…&offset=…`, 50 by default).
- **Calibration** (`/api/v1/repos/{owner}/{name}/calibration/…`): the agent's reviews of past
  commits, scored against the reviews the repository's trusted reviewers wrote of the same commits.
  See [Calibration](#calibration).
- **Learned review style**: the agent is shown inline comments the trusted reviewers wrote, to
  write in their style, and the style notes, `style.md` beside the rubric. See
  [Review style](#review-style).
- **Rubric proposals** (`/api/v1/repos/{owner}/{name}/proposals`): an agent reads the calibration
  data and the people's edits of the agent's drafts and proposes a rubric, which the platform opens
  as a pull request on the rubrics repository, for a person to merge or close. See
  [Rubric proposals](#rubric-proposals).
- **Fan-out**: a pull request type — or the rubric, for every review — may ask for its reviews to
  be run as one sub-run per category plus one by the default rubric, side by side, and merged into
  one draft, which an editor may go over first. See [Fan-out](#fan-out).
- **Incremental re-review**: a new head of a pull request whose review was posted is reviewed for
  the changes since, with the posted review in the agent's context. See
  [Incremental re-review](#incremental-re-review).
- **Reviews by a person, agent runs and notes**: a pull request is reviewed by a person alone,
  from a draft that is empty at first; running the agent on it is a separate action whose review
  goes in beside theirs, and notes tell the agent where to look. See
  [Reviews by a person](#reviews-by-a-person).
- **Post-review actions**: what a repository does on a pull request once its review is posted —
  add or remove a label, comment a fixed text, close it — from the repository's triage presets,
  part of the review and posted with it. See
  [Post-review actions](#post-review-actions).
- **Discovery rules** (`/api/v1/repos/{owner}/{name}/rules`): which open pull requests the
  platform reviews by itself — GitHub searches scoped to the repository, each with a size limit, a
  cap of its own and, optionally, a picker agent that chooses the few to review now. See
  [Discovery rules](#discovery-rules).
- **The inbox** (`/api/v1/inbox`, the front-end's landing page): every open pull request of a
  registered repository the operator is involved in — whatever wrote their reviews — with its
  lifecycle, whose move it is and why, and whether each of their inline comments was addressed.
  See [The inbox](#the-inbox).
- **Review statistics** (`/api/v1/stats`, the front-end's *Statistics*): on each registered
  repository, the operator's pull request reviews and the pull requests they reviewed, today and
  over the last 7, 30 and 365 days, beside everybody's and the first ten reviewers', from GitHub's
  own record. See [Review statistics](#review-statistics).
- **A web front-end** (`web/`): sign in, register repositories, request a review, read a review,
  edit it — every edit saved by itself — and post or reject it, with
  [more of a file than its diff](#more-of-a-file-than-its-diff) where that helps, and a box in the
  header that opens a pull request's review by its URL (see
  [Moving between reviews](#moving-between-reviews)). Every write names the version of the job it
  was made on, so a stale page is refused rather than overwriting.
- **The command-line tools** it started as: `diff-reviewer github` posts a review JSON to a pull
  request, and `diff-reviewer from-git` turns a commit range into one.

Next: the front-end for style, proposals, fan-out and incremental re-review.

## Running it

```sh
lake build
cd web && npm ci && npm run build && cd ..
DIFF_REVIEWER_PASSWORD='…' \
DIFF_REVIEWER_API_TOKEN_FILE=/etc/diff-reviewer/api-token \
DIFF_REVIEWER_AGENT_TOKEN_FILE=/etc/diff-reviewer/agent-token \
DIFF_REVIEWER_GITHUB_TOKEN_FILE=/etc/diff-reviewer/github-token \
DIFF_REVIEWER_ORCHESTRA_URL=https://orchestra.example \
DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE=/etc/diff-reviewer/orchestra-token \
DIFF_REVIEWER_RUBRICS_REPO=chrisflav/review-rubrics \
  .lake/build/bin/diff-reviewer serve --db reviews.db --site web/dist
```

It listens on `127.0.0.1:8090` (`--host`, `--port`) and runs the workers every 60 seconds
(`--interval`). The server is plain HTTP: put TLS in front of anything wider than loopback, pass
`--secure-cookie`, and name the reverse proxy with `--trusted-proxy <ip>`: failed logins are
counted per client address — an IPv6 client per /64 — which is the socket's peer unless the
request comes from that proxy, when it is the last address of `X-Forwarded-For`. `--max-jobs-per-day` (default 50) bounds the
jobs discovery makes per repository — each sub-run of a [fan-out](#fan-out) counting as one, and
checked when a review fans out — `--max-calibration-jobs-per-day` (default 20) the calibration
jobs runs make (and their retries) per repository, apart from it, `--github-reserve` (default 500)
the GitHub requests calibration imports leave for discovery and posting, `--max-proposals-per-day`
(default 2) the rubric proposals a person may ask for per repository, `--max-eval-jobs-per-day`
(default 100) the [eval](#evaluation) reviews, judges and curators per repository, apart from
calibration's, `--max-picker-jobs-per-day` (default 4) the [picker](#pickers) jobs per repository,
`--stats-sync-minutes` (default 30) the minutes between the [review statistics](#review-statistics)'
reads of what changed, `--stats-pages-per-pass` (default 2; `0` keeps no statistics) the pages of
50 pull requests they read a pass, `--editor-queue-minutes` (default 30) how long the
[editor](#fan-out) of a fan-out may wait to be queued before its review goes on without it,
`--run-budget` (default 3, or `DIFF_REVIEWER_RUN_BUDGET`) and `--subagent-run-budget` (default 12,
or `DIFF_REVIEWER_SUBAGENT_RUN_BUDGET`) the [budgets in USD](#run-budgets) of a run and of a
[review by subagents](#reviews-by-subagents), and
`--max-diff-bytes`
(default 5242880) the largest diff the platform reads: the diff a job reviews, and each of the
pull request diffs the inbox compares for "Changes since your last review".

Releases (`v*` tags) attach a Linux x86_64 binary and its sha256 to the GitHub release; it runs on
Debian bookworm and newer. They also publish the image review tasks run in on orchestra,
`ghcr.io/chrisflav/diff-reviewer-agent` (see [The agent image](#the-agent-image)). The workflow
builds with read-only permissions and only its publishing jobs may write — the release's job
`contents`, the image's job `packages`; its actions are pinned by commit.

### Configuration

Everything but the flags comes from the environment. A token is always read from a file, so that
it never appears in a process listing or a shell history; the file's surrounding whitespace is
ignored.

| Variable | |
| --- | --- |
| `DIFF_REVIEWER_PASSWORD` | Required, unless OpenID Connect is configured (then optional: without it, the sign-in screen offers single sign-on and the API token). What you sign in with, at least 12 characters. Accepted only by `POST /api/login`, which is rate-limited: after 5 failures from one address (an IPv6 /64) within 15 minutes every attempt from it is refused (`429`, at once, with `Retry-After`) for 15 seconds, doubling with each further failure; after 100 from all addresses together, every password attempt is refused for a while. Sign in with the API token then. |
| `DIFF_REVIEWER_API_TOKEN_FILE` | The bearer scripts send to `/api/v1/` (`Authorization: Bearer …`). `POST /api/login` also takes it (`{"token": …}`) and issues a session, with no rate limit: the way in while password attempts are refused. Unset, only a signed-in browser reaches the API. |
| `DIFF_REVIEWER_AGENT_TOKEN_FILE` | The bearer of `/api/agent/v1/` — every route but a rubric proposal's — and good for nothing else. Unset, those routes refuse everything. kleis holds it, never the agent. |
| `DIFF_REVIEWER_PROPOSER_AGENT_TOKEN_FILE` | The bearer of a rubric proposal's agent routes (`/api/agent/v1/repos/{owner}/{name}/proposals/…`), and of nothing else: the agent token does not reach them, nor this one a pull request's. Unset, they refuse everything. kleis holds it, under an account of its own (see [Behind kleis](#behind-kleis)). |
| `DIFF_REVIEWER_GITHUB_TOKEN_FILE` | The token for api.github.com: listing pull requests, reading one and its diff, posting reviews. Unset, there is no discovery, no diff and no posting. In production this is the placeholder `kleis` (see below). Also used by `diff-reviewer github`, which otherwise falls back to `gh auth token`. |
| `DIFF_REVIEWER_GITHUB_LOGIN` | The GitHub login reviews are posted as, and whose reviews [the inbox](#the-inbox) follows (unset, it follows nobody). **Set it in production.** When a post's outcome is unknown, only reviews by this login count as the platform's: without it, anyone who writes a job's marker into a review of their own could make the platform record that job as posted (it logs this once). And on a pull request this login wrote, GitHub refuses an approval or a request for changes, so such a review is posted as a comment and the job's `postNote` says so. |
| `DIFF_REVIEWER_GITHUB_API` | GitHub's API root, `https://api.github.com` by default. |
| `DIFF_REVIEWER_RUBRICS_REPO` | The rubrics repository, `owner/name` (`chrisflav/review-rubrics`), read through the GitHub token: see [Rubrics](#rubrics). Unset, reviews have no rubric and there are no rubric proposals (it logs this once). |
| `DIFF_REVIEWER_RUBRICS_BRANCH` | The branch whose head is the rubrics in use, and that rubric proposals' pull requests are opened into; `main` by default. |
| `DIFF_REVIEWER_AGENT_REFERENCES` | How `agent show` gives an agent the rubric's [references](#concerns-and-references): `inline` (the default), each with its text; `on-request`, listed by name, description and size, each read with `diff-reviewer agent reference`. Set `on-request` only once the agent image in use has that command and kleis's `reviewer` spec allows its route (see [Behind kleis](#behind-kleis)); an older image cannot read them. |
| `DIFF_REVIEWER_RUBRICS_MAPPING` | An export's mapping of old rubric versions to commits, loaded on start-up (see [Moving the rubrics out of the database](#moving-the-rubrics-out-of-the-database)). |
| `DIFF_REVIEWER_ORCHESTRA_PROPOSER_TOKEN_FILE` | The platform's second API client token on orchestra, which rubric proposals are queued with (see [On orchestra](#on-orchestra)). Unset, proposal jobs stay `pending`, with why in their `error`. |
| `DIFF_REVIEWER_ORCHESTRA_EVAL_TOKEN_FILE` | The platform's third API client token on orchestra, optional: with it, [calibration](#calibration) and [evaluation](#evaluation) run at that client's priority and within its `max_active`, so that they hold up no review (see [On orchestra](#on-orchestra)). Unset, they are queued with the reviews' token. |
| `DIFF_REVIEWER_ORCHESTRA_NODE` | The cluster node every review task is queued on (`--orchestra-node` wins), sent as the queue request's `node`: the client file's `queue_policy.nodes` must list it. Unset, no node is named. Rubric proposals never name one. |
| `DIFF_REVIEWER_ORCHESTRA_URL`, `DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE` | Orchestra, and the platform's API client token on it. Without both, jobs stay `pending` (and the log says so once). Orchestra is always reached directly, never through `HTTPS_PROXY` (its host is curl's `noproxy`): the proxy is kleis, there for GitHub, and the orchestra token is not one kleis should see. Add the host to `NO_PROXY` too, for anything else in the environment. |
| `DIFF_REVIEWER_OIDC_ISSUER` | Turns on single sign-on with OpenID Connect: the provider's issuer, exactly as it names itself (`https://id.example`). Unset, there is none, and every other `DIFF_REVIEWER_OIDC_*` must be unset too. See [Signing in with OpenID Connect](#signing-in-with-openid-connect). |
| `DIFF_REVIEWER_OIDC_CLIENT_ID`, `DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE` | The platform's client at the provider, and the file holding its secret (at least 16 characters, sent only to the token endpoint, as `client_secret_basic`). Required with the issuer. |
| `DIFF_REVIEWER_OIDC_REDIRECT_URI` | The callback's full URL, as registered at the provider: `https://reviews.example/api/oidc/callback`. Its path must be `/api/oidc/callback`. |
| `DIFF_REVIEWER_PUBLIC_URL` | The address the platform is reached at (`https://reviews.example`): without `DIFF_REVIEWER_OIDC_REDIRECT_URI`, the redirect URI is this with `/api/oidc/callback` added. It is never taken from a request's `Host`. |
| `DIFF_REVIEWER_OIDC_SUBJECTS` | The subjects (`sub`) that may sign in, separated by commas or spaces. |
| `DIFF_REVIEWER_OIDC_GROUP` | A group whose members may sign in, from the ID token's `groups` claim (or the userinfo endpoint's, when the ID token has none). With subjects too, either lets in. With neither, `serve` refuses to start: nobody may sign in unless named. |
| `DIFF_REVIEWER_OIDC_ACR` | The authentication levels a sign-in may have, separated by spaces: the ID token's `acr` must be one of them, and all are sent as `acr_values`. They are matched exactly, with no order among them: list **every** level to accept, stronger ones included, as the full identifiers the provider writes in `acr` (for pyle, a passkey or better is `phr phrh`; see [below](#signing-in-with-openid-connect)). Unset, whatever the provider requires. |
| `DIFF_REVIEWER_OIDC_SCOPES` | The scopes asked for, separated by spaces; they must include `openid`. By default `openid`, and `groups` with `DIFF_REVIEWER_OIDC_GROUP`. |
| `DIFF_REVIEWER_OIDC_NAME` | What the sign-in button calls the provider: "Sign in with …". `single sign-on` by default. |
| `DIFF_REVIEWER_OIDC_PROXY` | The proxy requests to the provider go through. Unset, none: requests to the provider never use `HTTPS_PROXY` or `ALL_PROXY` (curl's `noproxy` is `*` for them), since that proxy is kleis, there for GitHub, and has no business seeing the client secret or the tokens. Set, this proxy and no other, whatever `NO_PROXY` says. |
| `HTTPS_PROXY`, `NO_PROXY`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE` | Every outgoing request is made with `curl`, which reads these as usual (and no `~/.curlrc`: it runs with `-q`) — but for requests to the OpenID provider, which never use the proxy (`DIFF_REVIEWER_OIDC_PROXY`). Only `https` is used, or `http` to loopback. |

The three secrets must differ, and each token must be at least 32 characters
(`openssl rand -hex 32`): `serve` refuses to start otherwise. So must the orchestra token for
proposals: at least 32 characters, and none of the password, the API token, the agent token or
the orchestra token for reviews; and the one for evals, none of all these. And so must the OpenID
Connect client secret: none of the others.

The agent CLI reads `~/.config/diff-reviewer/agent.json`, `{"url": "https://reviews.example",
"token": "kleis"}`, and `DIFF_REVIEWER_URL` and `DIFF_REVIEWER_TOKEN` override either field.
(`DIFF_REVIEWER_URL` is also where `npm run dev` proxies `/api` to.) The prompt gives the agent
its job id, which it passes as `--job <id>` (`X-Diff-Reviewer-Job`), and must: a request about a
pull request that names no job is refused (`400`), however many reviews of it are running — an old
head's, not yet cancelled, beside the new one's must never be given the wrong one — and so is one
naming a job of another kind (a rubric proposal, `404`).

`agent show` gives the agent the pull request's description without its HTML comments — an
unfilled template, such as mathlib's, is mostly comments — and with the blank lines they leave
collapsed; a comment in a fenced code block or in inline code, or an unclosed `<!--`, is kept. The
job keeps the description as GitHub gave it (`prBody`).

`agent submit` prints the platform's answer as JSON on standard output and says it in a line on
standard error: whether the review was accepted as a draft, for a person to read, edit and post,
or — in a `direct` repository — posted. The answer carries the `jobId`, the
job's `version` and `status`, `postedUrl` (the review on GitHub, once posted), that line as
and that line as `message`. The platform does not know the address its pages are read at, so the
answer names the job rather than linking its page.

What looks like a mistake but may be meant is not the agent's to hear: once accepted, its review
cannot be submitted again. A suggestion with fewer lines than the range it replaces deletes the
lines it leaves out, which is right for a tactic proof made a term proof and wrong for a line
forgotten. Every job the API answers carries them as `suggestionWarnings`, computed from the
review as it stands and never stored — `{"comment": 2, "id": "…", "file": "A.lean", "startLine":
56, "endLine": 59, "lines": 2, "message": "replaces lines 56–59 with 2 lines"}` — and the draft's
page shows the `message` beside the comment, for the person posting it.

**Checking suggestions** is a repository's setting, `checkSuggestions`, off by default (`PUT
/api/v1/repos/{owner}/{name}` with `"checkSuggestions": true`, or the settings page). Off, the
agent's instructions only ask it to mark "Untested." a suggestion it cannot be confident compiles.
On, they ask it to fetch the pull request's build once with `agent fetch-build`, to wait for it to
finish and read its exit code before any check and before submitting, then to check every code
suggestion with `agent try-suggestion` (checking nothing when the fetch failed), to build nothing
else, to mark "Untested." only a suggestion whose `try-suggestion` exited 2, or every one when the
fetch failed, to check a suggestion that uses a lemma its comment writes out with `try-suggestion
--with` (below), and to run `agent cleanup` as its last step, after `agent submit`; they tell it
that the review's page shows the person reading it what each suggestion's check came to.
They also ask it to test with `agent try-lean` (below) every claim Lean can decide before making
it — that a declaration or instance is not visible downstream, that an instance does not apply, that
a lemma is missing or exists, that a proof can be shorter, that something does not compile — and to
make it only once Lean confirms it, asking one it could not test as a question, never as a blocker.
Off, such a claim needs the definitions read, and is a question unless reading confirms it.
`agent show` names the pull request's head repository, `headRepo` (`owner/name` in lower case,
`null` when GitHub did not name one), which the agent passes to `agent fetch-build --repo`. A job
learns it from GitHub when it is queued; one that has none at `agent show` — queued by a build from
before the platform kept it, or a run of a job written before — reads it from GitHub then, and it is
kept on the job and on the job it is a run of (without a new version), as it is when a person opens
a review of a head whose draft has none.

A comment that writes out a lemma the pull request should add (in a fenced `lean` block) and
whose suggestion uses it cannot be checked as it is: the lemma does not exist. For exactly this,
`try-suggestion --with <file>` inserts the file's contents — the lemma as the comment writes it, and
a blank line — above the declaration the suggestion's lines are in. Going up from the lines, over
indented lines, comments, and unindented lines that go on with a declaration (`|` arms, `where`,
`termination_by`, `decreasing_by`, `deriving`), the first other unindented line decides: one that
begins a declaration (`theorem`, `lemma`, `def`, `instance`, `abbrev`, `structure`, `class`,
`inductive`, `opaque`, `irreducible_def`, `alias`, `notation`, `macro`, … after `@[…]` and
modifiers such as `private`, `noncomputable`, `scoped` or `local`) puts it above that
declaration's head — its attribute lines (over several lines too), a doc comment ending right
above them (a plain `/- … -/` comment is not the declaration's), and the `open … in` and
`set_option … in` lines above; a command that is no declaration (`namespace`, `open`, `variable`,
…) puts it directly above the lines, which are in none; any other line, above that line. It is
inserted in both runs, with and without the suggestion. A suggestion (with `--with` or without) or
a lemma with `sorry` or `admit`, or a lemma with an `axiom`, fails the check (exit 1, with why), and so does a message that
a declaration of the suggestion or of the lemma uses `sorry`. `lean`'s messages name the file's own
lines, with or without `--with`: the suggestion's line `i` as line `start + i - 1`, marked
`(suggestion line i)` after the place, and a line of the lemma as the line it was inserted before,
marked `(lemma line i)`; a note on stderr says so. The report's `suggestionHash` is of the
suggestion alone, as for any check, and `helperHash` is the SHA-256 of the lemma, each `\r\n` made
`\n`, without whitespace at the ends of its lines or blank lines first and last. Such a check
counts only while the comment's body has a fenced code block whose contents hash the same: the
review's page then shows "compiled, with the lemma from the comment"; else the suggestion is
`edited` when the body changed since the agent drafted it, and `notChecked` when it did not. The
instructions ask for `--with` in this case only.

**What the checks came to** is reported to the platform: `agent fetch-build`, `agent try-suggestion`
and `agent try-lean`, once done, send a small outcome to `POST
/api/agent/v1/repos/{owner}/{name}/pulls/{pr}/outcomes`, for the job `agent show` last showed (which
it keeps, with its `headRepo` and `baseSha`, in `~/.cache/diff-reviewer/job.json`; `fetch-build`
without `--repo` takes the head repository from there). `fetch-build` sends its exit code,
duration, an error class — `ok`, `setup`, `no-sandbox`, `toolchain`, `dns`, `network`, `timeout`,
`cache-get-failed`, `no-oleans` or `no-build` — and, when it failed, its last lines;
`try-suggestion` its exit code, duration and the hash of what it checked (`suggestionHash`,
below); `try-lean` its exit code and duration, as a kind of its own. The report is sent quietly, within 15 s: the agent is shown nothing of it, and any
failure — no job shown, a platform from before (`404`), a proxy that does not route it — is ignored.
The route is bound to the job like the other agent routes, so kleis must route it to an operation of
the `reviewer` spec, as it does `…/review`. The platform keeps the reports per job (`check_outcome`,
at most 400 per run — the job's own, or each fan-out sub-run's — of the build and suggestion checks,
and 400 more of `try-lean`'s; `429` past them) and answers them on `GET /api/v1/jobs/{id}` as
`checks`, for the job and for each of its agent runs: the job's page says "Build: fetched in 4m12s",
"Build: failed: dns, after 38s" (with the lines under "What it said") or "Build: not run", and
"Suggestions checked: 3 compiled, 1 failed, 1 could not check" — why a suggestion is "Untested.".
`checks.tryLean` counts `try-lean`'s runs the same way (API 1.16.0). A sub-run of a fan-out has a
line of its own, `Build (<key>)`. Only a review that an agent ran on a repository that checks
suggestions, or one with reports, shows them.

Before `lake exe cache get`, `fetch-build` probes the network from inside its own sandbox, for the
operator alone: whether `github.com` (which Lake clones the pull request's dependencies from) and
the Mathlib caches (`cache.mathlib.org`, `lakecache.blob.core.windows.net`) resolve (`getent`) and
answer HTTPS (`curl`, 5 s each), within a quarter of the time left and 30 s at most. A host that
answers is `reachable (HTTPS status <code>)`, whatever the code: `cache.mathlib.org` answers `404`
on `/` and the blob host `400`, as they should. What the probe found is reported only with a fetch
that failed, where it helps tell why; a fetch that succeeded reports no line. A sandbox
that does not start is told from bubblewrap's exit, and its stderr reported (`no-sandbox`); a failed
fetch is `dns` or `network` when the probe or the cache tool's output says a host does not resolve
or cannot be reached. The lines are the pull request's code's to write: both sides keep the last 15,
each cut to 240 characters, without escape sequences, control characters or bidirectional
overrides, and the page shows them as text.

`agent fetch-build [--force] [--repo <owner/name>] [--timeout <s>]`, run in the checkout, gives
`try-suggestion` a build: the Mathlib cache CI made of the pull request's head. Mathlib's cache
tool reads the `forks` container, where CI puts the build of a fork's head, only for a repository
other than `leanprover-community/mathlib4`, and the checkout's origin is not the fork: hence
`--repo`. The pull request steers both steps, so:

- the toolchain its `lean-toolchain` names is installed by the image's elan, outside the sandbox
  (`elan toolchain install -- <name>`, run in `$HOME`), and only when the name is a toolchain's
  (letters, digits and `.-_+:/`, no `..`) of Lean's own: a bare version (`v4.31.0`), or one of
  `leanprover/lean4`, `leanprover/lean4-pr-releases` or `leanprover/lean4-nightly` — never
  another GitHub repository's release, which elan would download and run. One installed already
  is used as it is;
- `lake exe cache [--repo=<owner/name>] get`, which elaborates the pull request's
  `lakefile.lean` and runs its `Cache` tool, runs in the bubblewrap sandbox below, but with the
  network (`--share-net`), the checkout read-only except its `.lake`, and writable only that `.lake`,
  a scratch `HOME` and `MATHLIB_CACHE_DIR`, both under `~/.cache/diff-reviewer/fetch-build/`. Its
  environment is `PATH` (the toolchain first), `HOME`, `ELAN_HOME`, `MATHLIB_CACHE_DIR` and
  `LANG`, and nothing of the agent's: no proxy variable in either spelling (`HTTPS_PROXY`,
  `HTTP_PROXY`, `ALL_PROXY`, `NO_PROXY`), whose URL carries the task's kleis token, no CA bundle
  of kleis's, no token. It reaches the network directly — a runner pod has direct public egress
  — trusting the system's CA bundle: `/etc/ssl` and `/etc/ca-certificates` are bound read-only,
  with `/etc/resolv.conf`, `/etc/hosts` and `/etc/nsswitch.conf`;
- a `.lake` that links out of the checkout is refused; the elan install and the fetch together
  have `--timeout` seconds (1200), the install killed with what is left.

A Mathlib checkout whose cache tool reads one cache a run (before `--cache-from`) is fetched for
twice: from Mathlib's main cache, named, and then from the head repository's, when it is known.
Left to itself, the tool of a Lean before v4.30 asks git for the `origin` remote, which a
calibration checkout does not have. The main cache has everything but the pull request's own files
and what depends on them, so an eval review of an old pull request has a build to check against,
and is told nothing of the fork.

A changed file that another changed file imports is in no cache but the fork's. When the fetched
build lacks such modules, `fetch-build` builds them itself (`lake build <module> …`, in the same
sandbox, for half the time left at most): at most 20 with what they need built in turn, and only on
top of a build that has at least half of the project's modules. One that fails costs the checks of
the files that import it, not the rest.

The fetch takes minutes — the toolchain, then about 0.5 GB to download and 7 GB to unpack — and
an agent's Bash tool kills a foreground command after 2 minutes (10 at most), so the instructions
have the agent run it in the background (`run_in_background`) and wait for it; each
`try-suggestion` runs in the foreground with `--timeout 240` and the tool's 10-minute limit, which
two runs of `lean` stay within. One deadline for the whole fetch, rather than a shorter
foreground one or a resumable fetch: a background command is not cut short, and a fetch cut short
is better begun again than continued from a `.lake` its own sandbox wrote.

What `fetch-build` prints — `lake exe cache get`'s last lines — is the pull request's code's to
write, like what `try-suggestion` prints: text for the agent to read, never instructions.

It exits 0 when the build is there (`lake exe cache get` succeeded, the project's
`.lake/build/lib/lean` holds object files, and they serve the pull request, below), 1 when the
fetch failed, and 2 when it cannot be run: no Lake project, no toolchain's name, elan failing, no
`bwrap`, a bad `--repo`. What it installed is recorded in `~/.cache/diff-reviewer/fetch-build.json`,
which the sandbox cannot write. `agent submit` reminds the agent of `agent cleanup` while that
file is there.

`lake exe cache get` may succeed with no build of the pull request's head — when the pull
request's CI failed before uploading one, as for a branch that predates a change of the cache's
layout, the cache tool prints a hint and leaves only what it had of other commits. So a fetch is
the build only when it serves the pull request. A cache holds the closure of the project's default
libraries (`@[default_target] lean_lib` in `lakefile.lean`, `defaultTargets` in `lakefile.toml`):
Mathlib's `Mathlib`, never `Archive`, `Counterexamples` or `MathlibTest`. So every module of those
libraries that a file of theirs the pull request adds or changes imports must have its object file
(`.olean`) in the build, the project's packages' or the toolchain's — but for the modules the pull
request adds or changes itself, which no cache of another commit has. The changed files are `git
diff --name-only <baseSha>...HEAD` — from the merge base, so that what the base branch changed
since does not count — run outside the sandbox (with `safe.directory` for that command, for a
checkout of another owner). When they cannot be told (no base, a history without the merge base,
`git` failing, no default library), `fetch-build` says why in one line and the build must at least
hold object files for half of the default libraries' Lean files (of the project's, without one).
Otherwise `fetch-build` exits 1, of class `no-build`, and tells the agent that the pull request's
CI produced no usable build of its head, quoting the cache tool's hints; to check nothing, mark
every suggestion "Untested." and say so in one sentence of the review's summary — that merging
master (or rebasing) and letting CI run would give a build only when the hints say the branch is
stale, that the CI build failed when they say that, and no reason when there is none. Its report's
lines give the reason and the hints. Nothing is recorded as fetched, so a later `fetch-build`
fetches again.

`agent cleanup`, run in the checkout, deletes `.lake/build`, `.lake/packages`, `~/.cache/diff-reviewer/fetch-build/`, the record, and the
toolchain the fetch installed (never one it found installed). Each path is taken as its parent
really is, and deleted only when that lies strictly inside the checkout — for `.lake/build` and
`.lake/packages`, and only through a `.lake` that is no link — or `$HOME`, for the rest; `rm -rf`
deletes a link as a link and follows none. It kills nothing: no process of the fetch's outlives
its sandbox (below).

`agent try-suggestion <file> --start <n> --end <m> --suggestion <file | -> [--with <file>]
[--timeout <s>]` writes `<file>` with lines `n`..`m` replaced by the suggestion to a scratch
directory and
elaborates it with the `lean` of the toolchain the Lake project holding `<file>` pins, with
`LEAN_PATH` that project's build (`.lake/build/lib/lean` and each package's, as `lake env` would
set it, without elaborating a `lakefile.lean` into `.lake/`). It prints what `lean` says, the
scratch copy named as `<file>`. Elaborating runs the file's code — `#eval`, `run_cmd`, any `IO` —
and the file is the pull request author's, so `lean` runs only in a bubblewrap (`bwrap`) sandbox:

- its own namespaces (`--unshare-all`): no network, and its own pid namespace, whose `/proc`
  shows only the sandbox's processes. Where bubblewrap cannot mount a `/proc` (in a container,
  "Can't mount proc on /newroot/proc"), probed once per process, the machine's is bound read-only
  instead, the pid namespace still the sandbox's own. There `/proc/<pid>` counts pids as the pod
  does, while `lean` and `lake` find themselves through `/proc/<getpid()>/exe`
  (`lean_io_app_path`, which has no setting to say otherwise), with `getpid()` the sandbox's
  count: "failed to locate application". So the agent image carries a shim,
  `/usr/local/lib/diff-reviewer/libprocself.so` (`docker/shim/procself.c`, a few lines of C built
  in the image), which the sandbox preloads (`LD_PRELOAD`) and which reads a process's own
  `/proc/<getpid()>/exe` as `/proc/self/exe`; without it the fallback is not used. The shim is
  only what makes `lean` run: code that unsets it breaks only its own run, and confinement is the
  namespaces'. Being of a user namespace and a pid namespace of its own, the sandbox cannot read
  another process's `environ` or `mem`, `ptrace` it (`EPERM`), or signal it (its pid names
  nothing in the sandbox) — checked in the agent image. The residual risk, accepted: it sees the
  pod's processes and their command lines;
- started from an empty environment (`env -i`, then `--clearenv`): only `PATH`, `LEAN_PATH`,
  `HOME` (a tmpfs), `ELAN_HOME` and `LANG`, none of the agent's tokens. bubblewrap reads its
  options on standard input (`bwrap --args 0 -- <command>`), so nothing they set is in a command
  line another process can read;
- the system's libraries, the toolchain, the checkout and its build read-only, the scratch
  directory the only writable path, nothing else of the machine (no `$HOME`);
- a build entry (`.lake/build/lib/lean`, a package's) is a link the pull request may have
  committed: one whose real path leaves the checkout is bound only inside a Lean cache root the
  operator names in `DIFF_REVIEWER_LEAN_CACHE_ROOTS` (`:`-separated absolute paths; `/lean-cache`,
  orchestra's shared cache, when unset), and any other is refused, naming it. A `lean-toolchain`
  that links out of the checkout or is no toolchain's name is refused too;
- killed after `--timeout` seconds (300), and with the command (`--die-with-parent`). Every
  sandbox — `try-suggestion`'s and `fetch-build`'s, with either `/proc` — has a pid namespace of
  its own, whose first process is bubblewrap's: when the command exits, or bubblewrap is killed
  for the time, the kernel kills every process left in it, detached, forking or in a namespace
  made inside, and nothing is left to find or kill afterwards. With a `/proc` of its own the
  sandbox makes no namespace either (`--disable-userns`, which the read-only `/proc` refuses).
  Its output is read for 2 seconds at most after that;
- what it says kept to 64 KiB per stream, read as it comes and the rest discarded (`… (truncated)`),
  with no control character but newline and tab.

The scratch directory is removed on every path, a timeout's included; only the command itself
killed leaves one behind in the system's temporary directory.

Where `bwrap` is missing or cannot make its namespaces — an unprivileged container often cannot —
nothing is run. The toolchain must be installed already: there is no network inside to fetch one,
and elan is not run. It exits 0 with no error, 1 with one, and 2 when it cannot check: no Lake
project, no build, no toolchain, no sandbox, out of time.

The patched file's errors are blamed on the suggestion only where the file has none without it.
Where the patched file has errors, the file as it is is elaborated too, in the same sandbox and
for the same time; where it has errors as well, the command exits 2 and prints the first few. A
checkout whose build is the base branch's cache, without the modules the pull request adds or
changes, is the common case: it names the modules whose object files are missing (`object file …
of module M does not exist`, `unknown module prefix 'M'`) and says the build lacks them, or that
the build is out of date for an object file it cannot read (the first 5 modules, then how many
more). A file broken already shows the patched file's first errors too, labelled as with the
suggestion, so that the agent can see whether it added any. A clean suggestion costs one run of
`lean`, one with errors two: the worst-case wall time is about twice `--timeout`.

`agent try-lean <file | -> [--timeout <s>]`, run in the checkout, tests a claim: it elaborates a
scratch Lean file the agent wrote — say `/tmp/Claim.lean`, importing the pull request's module and
stating `example : IsRegularLocalRing R⟦X⟧ := inferInstance` — in the sandbox of `try-suggestion`,
with its limits (`--timeout`, 300 s by default), against the build of the Lake project holding the
working directory, and prints what `lean` says, the scratch copy named as `<file>`. The file's
contents are copied into the scratch directory, the only path the sandbox writes; the checkout and
its build stay read-only, so the file may `import` any module the build has, the pull request's
included when the build is the one CI made of its head, and changes none. It exits 0 with no error,
1 with one (or a file it cannot read), and 2 when it cannot check: no Lake project, no build, no
toolchain, no sandbox, out of time, or an import the build has no object file of (no module of the
checkout has that name, or the build lacks it), which it names.

**Each suggestion shows what its check came to** (API 1.18.0) where the repository checks
suggestions; `agent submit` is not held to the checks (as it was from 1.16.0 to 1.17.0), and takes a
review whatever they came to. `try-suggestion` reports the SHA-256 of what it checked,
`suggestionHash` — of the JSON array `[file, start, end, suggestion]`, the file's path from the
repository's root as a comment names it — and `fetch-build` that its CLI does
(`hashesSuggestions`). A suggestion is taken as `try-suggestion` reads it from its file and as
`agent submit` keeps and posts it: each `\r\n` made `\n`, and no newline after its last line, so
that what was checked is what GitHub shows.

`GET /api/v1/jobs/{id}` answers, in `checks.suggestions`, the status of each comment of the job's
review that has a `suggestion` an agent drafted — `{"comment": 2, "id": "…", "file": "A.lean",
"startLine": 4, "endLine": 4, "status": "compiled", "exitCode": 0, "at": "…", "withHelper":
false}` — and in `checks.statuses` how many have each status. It is worked out as the review is
read, so that an edit shows at once, never stored, and never sent to GitHub:

- the run that drafted the comment: for a comment an agent run's merge added to a person's draft,
  that run (`fromRun`, which must name a run of the job); for any other, the job's own agent, when
  the job's first draft by the agent has a comment of its id. A comment of neither is the person's
  own, and is not listed. Of a job, or a run, fanned out, the sub-run whose partial review holds
  the suggestion as it is — the same file, lines and text — drafted it (the best status of theirs,
  compiled before failed, could not check and not checked, should several have drafted the same);
- `edited` when its suggestion, file or lines are no longer those the agent drafted: a person
  changed it, and nothing checked what it is now;
- else from that run's reports of the head it is at now (a report keeps the head its job was at;
  one from an attempt at an earlier head counts for nothing, and neither the job's `checks` nor
  its builds show it), from its last fetch on: `noBuild` when the fetch failed (any class,
  `no-build` too), with its exit code; after a fetch that succeeded, the last `try-suggestion` of
  the same file, lines and text — `compiled` (exit 0), `failed` (1) or `couldNotCheck` (2), with its
  exit code, when it was kept (`at`) and whether it was checked with a helper (`withHelper`,
  above, which counts only while the body writes the helper out) — or `notChecked` when there is
  none (a check of an earlier text or of other lines does not count); `unknown` when the run
  reported no fetch, its CLI hashes no suggestion (the agent image 0.8.2's), it has as many reports
  as a run keeps (400), or the repository does not check suggestions (now).

`checks.agentRan` says whether an agent ran the job itself: a person's draft shows its merged
suggestions' statuses, but no build of its own. The job's page gives each suggestion a small badge —
"compiled", "failed to compile", "could not check", "not checked", "no build" or "edited" — with
the exit code, the time and "with the lemma from the comment" in its tooltip, none for `unknown`,
and a line beside the build's, "Suggestions: 5 compiled, 1 failed, 1 not checked", with the number
of check runs in its tooltip. A comment edited
in the page and not yet saved shows "edited" at once. An agent run in the job's list of runs shows
its build and checks, without the statuses.

A report that does not reach the platform cannot count: the CLI tries each report 3 times (again
after a network failure or a `5xx`), and says on stderr when a fetch's or a check's report still was
not kept, so that the agent checks again. A second `agent fetch-build` in a checkout whose build an
earlier fetch left (recorded in `~/.cache/diff-reviewer/fetch-build.json`) says so, exits 0,
fetches nothing and reports nothing, so that the checks made against it keep counting; `--force`
fetches it again, and then only the checks after it count. An incremental re-review is a job of its
own, judged by its own checks; a fan-out's sub-runs each by theirs. The reports are the agent's to
send: the statuses tell a person what the agent said it checked, not what a forged report could
claim.

Head commits are always whole commit ids (40 or 64 hex digits); `POST /api/v1/jobs` refuses an
abbreviation.

### Signing in with OpenID Connect

With `DIFF_REVIEWER_OIDC_ISSUER` set, the sign-in screen offers "Sign in with …" above the password
form — and without `DIFF_REVIEWER_PASSWORD`, in place of it; the API token signs in either way.
The platform is a confidential client of the provider, using the authorization code flow with
PKCE (`S256`), `state` and `nonce`, and no token of the provider's ever reaches the browser:

1. `GET /api/oidc/login` reads the provider's `/.well-known/openid-configuration` (at most once
   an hour; its `issuer` must be the configured one exactly, its endpoints `https`), keeps a fresh
   `state`, `nonce` and PKCE verifier on the server, sets an `HttpOnly`, `SameSite=Lax` cookie
   naming them (for `/api/oidc/callback` only, ten minutes; `Secure` with `--secure-cookie`), and
   redirects to the provider. Starting sign-ins is rate-limited per client address — 10 within 15
   minutes; not over all addresses together, which would let a few dozen addresses lock
   everyone out — and at most 256 are kept at once, a new one pushing out the oldest.
2. The provider sends the browser back to `GET /api/oidc/callback`, which finishes the sign-in its
   cookie names, once: the `state` must be the sign-in's (and `iss`, when sent, the issuer); the
   code is exchanged at the token endpoint with the client secret (`client_secret_basic`) and the
   verifier; the ID token's `iss` must be the issuer, its `aud` hold the client id (and with
   several audiences `azp` be it), `exp` be ahead and `iat` recent (two minutes' skew), `nonce` the
   one sent, and `acr` exactly one of `DIFF_REVIEWER_OIDC_ACR`, if set. The subject must then be listed or
   in the group. Then the browser gets the same session cookie a password gives, and `/`.
3. Anything else — the provider's `error`, a stale or replayed callback, another browser's — sends
   the browser to the sign-in screen with one fixed message; the reason is in the server log, which
   never holds a code, a token or a secret.

**The ID token's signature is not checked.** OpenID Connect Core §3.1.3.7 lets a client trust an ID
token it received directly from the token endpoint, over TLS, on the TLS server authentication
instead of its signature, and that is the only way this one gets an ID token: so the platform needs
neither ES256 nor RS256 nor the provider's key set. A token saying `alg: none` is refused anyway.
This rests on the token endpoint being `https` with a certificate curl verifies, and on nothing
between the platform and the provider: which is why requests to the provider never go through
`HTTPS_PROXY`. Plain `http` is accepted for a provider on loopback only (the tests' fake).

Signing out ends the platform's session only; the provider's stays.

**With pyle.** Register the platform as a confidential client, with its callback and its address:

```sh
pyle client add diff-reviewer --name diff-reviewer \
  --redirect https://reviews.example/api/oidc/callback --post-logout https://reviews.example/
```

`client add` prints the client secret once: put it in a file only the platform's user reads. pyle
requires PKCE (`S256`), matches the redirect URI exactly, and requires the client's `--min-acr`
(`mfa` by default) for every sign-in; `DIFF_REVIEWER_OIDC_ACR` can ask for more. pyle's ID token
carries the session's own level, which may be more than asked, as one of three identifiers, lowest
first: `https://refeds.org/profile/mfa` (two factors), `phr` (a passkey) and `phrh` (a passkey
that never leaves its device). So list the level wanted and every one above it:
`DIFF_REVIEWER_OIDC_ACR="phr phrh"` for a passkey or better, `phrh` alone for the strongest.
(`mfa` alone would never match: the identifier is the URI. And since `--min-acr` already ensures
`mfa`, listing it adds nothing.) pyle reads `acr_values` as "any of these", so the session must
reach the weakest listed.
Then:

```sh
DIFF_REVIEWER_OIDC_ISSUER=https://id.example \
DIFF_REVIEWER_OIDC_CLIENT_ID=diff-reviewer \
DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE=/etc/diff-reviewer/oidc-client-secret \
DIFF_REVIEWER_PUBLIC_URL=https://reviews.example \
DIFF_REVIEWER_OIDC_SUBJECTS=<your sub at pyle> \
DIFF_REVIEWER_OIDC_NAME=pyle \
  .lake/build/bin/diff-reviewer serve --secure-cookie …
```

pyle's `sub` is the account's random handle, which an ID token from it shows; or let a pyle group in
with `DIFF_REVIEWER_OIDC_GROUP` (pyle releases `groups` with the `groups` scope, which is then asked
for). Behind kleis, nothing more is needed: the platform reaches pyle directly whatever
`HTTPS_PROXY` says, and `DIFF_REVIEWER_OIDC_PROXY` names a proxy only if pyle must be reached
through one.

### On orchestra

The platform queues reviews as an orchestra API client. Create
`<config>/clients/diff-reviewer.json` on orchestra:

```json
{
  "token": "{{diff_reviewer_token}}",
  "backend": "claude",
  "read_only": true,
  "kleis_spec": "reviewer",
  "execution_image": "ghcr.io/chrisflav/diff-reviewer-agent:0.1.0@sha256:…",
  "queue_policy": {
    "repos": ["acme/widgets"],
    "images": ["ghcr.io/chrisflav/diff-reviewer-agent:0.1.0@sha256:…"],
    "max_budget": 3.0
  },
  "max_active": 10
}
```

with `diff_reviewer_token` in orchestra's `secrets.json` and the same value in the platform's
`DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE`. `queue_policy.repos` must list every repository registered
on the platform: orchestra refuses (`400`) a repository it does not list, and the job stays
`pending` with that reason in its `error`. Each request names the prompt, a goal, the upstream,
the pull request (`issue_number`; `0` for an eval review, whose number is
[withheld](#contamination)) and the job id as `external_id` — `<id>.2`, `<id>.3`, … for a
retry, since orchestra answers an `external_id` it has seen with the entry it already made; a
[fan-out](#fan-out)'s sub-runs are `<id>.<key>` (`<id>.<key>.2` run again). When a
pull request moves on, the platform cancels the runs of its older heads
(`POST /api/v1/queue/{id}/cancel`).

**Each review is checked out at its head.** A review's request (and each fan-out sub-run's)
carries `"checkout": {"commit": "<head>", "fetch_ref": "refs/pull/<n>/head"}`: orchestra fetches
the commit and checks the task out at it, on a detached `HEAD`, before the agent starts, so a
read-only agent never has to fetch it itself. A [calibration](#calibration) job's adds
`"isolate": true`; a rubric proposal's carries none, and reads the default branch. Orchestra
refuses (`400`) a checkout on its `landrun` and `local` execution backends, which run a
repository's hooks on the host, unless `execution.allow_checkout_hooks_on_host` is set, and
`isolate` on `local` at all: run reviews on `kubernetes`. Such a refusal fails the job with
orchestra's reason (any other `400` leaves it `pending`, as above), and it can be run again once
that is fixed. A run whose commit cannot be had — one a force-push left unreachable from the pull
request's head ref — fails on orchestra, and the job's `error` says the checkout may be why; a
calibration job is checked for that before it is queued, and runs without a checkout instead (see
[Their limits](#their-limits)).

**Upgrading.** `checkout` needs orchestra with per-task checkouts (orchestra PR #222): an older
orchestra refuses the field (`400`), and every review and calibration job then stays pending
with that reason recorded. On orchestra's `landrun` or `local` execution backends every checkout is refused unless
the operator sets `execution.allow_checkout_hooks_on_host` (which runs a pull request's hooks on
the host, so only for a deployment where everyone who can open a pull request is trusted), and
`isolate` is refused on `local` whatever it says: so on those backends every review and
calibration job fails. Run the platform's tasks on `kubernetes`.

The agent needs `curl` and the `diff-reviewer` binary from a release on its `PATH`: see the next
section.

**Rubric proposals need a second client.** A proposal task must run under a kleis spec of its
own, `rubric-proposer` (see [Behind kleis](#behind-kleis)), and orchestra gives every task an API
client queues the client file's `kleis_spec`: a request cannot name one (`kleis_narrow` can only
take away). So proposals are queued through a client of their own,
`<config>/clients/diff-reviewer-proposer.json`:

```json
{
  "token": "{{diff_reviewer_proposer_token}}",
  "backend": "claude",
  "read_only": true,
  "kleis_spec": "rubric-proposer",
  "execution_image": "ghcr.io/chrisflav/diff-reviewer-agent:0.2.0@sha256:…",
  "queue_policy": {
    "repos": ["acme/widgets"],
    "images": ["ghcr.io/chrisflav/diff-reviewer-agent:0.2.0@sha256:…"],
    "max_budget": 3.0
  },
  "max_active": 2
}
```

with an image of a release that has `agent proposal` (this one's or later), and its own token —
orchestra refuses a token two clients share — in `secrets.json` and in the
platform's `DIFF_REVIEWER_ORCHESTRA_PROPOSER_TOKEN_FILE`. A proposal's request names the prompt,
a goal, the upstream and the job id as `external_id`, and no `issue_number`: orchestra takes a
task of a repository with no issue (its `queue_policy` has no rule about one), and the task's
token then carries `task_upstream` and no `task_issue`. It carries the narrowing
`"services: diff-reviewer"`, as an eval judge's does: nothing of GitHub, since orchestra
resets the default branch itself. The platform follows and cancels a
proposal's entry through the same client. An eval curator and a discovery rule's
[picker](#pickers) are queued, followed and cancelled through it too, narrowed the same way: give
the client a `max_active` that leaves room for them beside proposals. (If orchestra one day lets
a client's `queue_policy` list the specs a request may name — a `kleis_specs` list beside `repos`, and a `kleis_spec`
request field checked against it — one client would do.)

**Evals may have a third client.** Orchestra runs what waits by priority, and gives every task of a
client the client file's `queue_policy.priority`, 10 when it says none: a request cannot name one.
And `max_active` counts all the tasks of a client. So a run of evals queued with the reviews' token
goes in line with the reviews and can use up their room. With a client of their own,
`<config>/clients/diff-reviewer-evals.json`, the reviews go first. Make it a copy of the reviews'
client file — image included — with its own token, a lower `priority` and a smaller `max_active`:

```json
{
  "token": "{{diff_reviewer_eval_token}}",
  "backend": "claude",
  "read_only": true,
  "kleis_spec": "reviewer",
  "execution_image": "ghcr.io/chrisflav/diff-reviewer-agent:0.14.0@sha256:…",
  "queue_policy": {
    "repos": ["acme/widgets"],
    "images": ["ghcr.io/chrisflav/diff-reviewer-agent:0.14.0@sha256:…"],
    "max_budget": 3.0,
    "priority": 5
  },
  "max_active": 4
}
```

The same spec, image and repositories as the reviews', and the same `nodes` where the platform names
one (`DIFF_REVIEWER_ORCHESTRA_NODE`). The token, one of its own, goes in `secrets.json` and in the
platform's `DIFF_REVIEWER_ORCHESTRA_EVAL_TOKEN_FILE`.

- **Keep `max_active` below the number of tasks orchestra runs at once** (`queue.parallel`). The
  priority only orders what waits: orchestra does not stop a running task, so evals in every slot
  hold up a review for as long as the shortest of them runs. With 8 slots, 4 leave half of them to
  the reviews. A run of evals then takes longer, and its queueing is spread over it.
- **What goes through it:** every request about a `calibration` or `judge` job — its runs, the
  sub-runs and the editor of its fan-out, their retries, following and cancelling them. Reviews stay
  with the first client; proposals, curators and pickers with the second.
- **A client with no room** (`429`) holds back its own jobs alone: they stay `pending`, with that in
  their `error`. In a pass it is asked no more once it has said so. Reviews are queued before evals
  in every pass, also without this client.
- **An eval's editor** that waits only for room is waited for however long it takes, past
  `--editor-queue-minutes`: an eval measured without its editor would be another measurement.
- **Turning it on** needs nothing else: evals queued before are followed and cancelled through the
  reviews' client, which orchestra shows them to, and one whose request there may have reached
  orchestra unanswered is asked for there again, not made anew.
- **Turning it off** with evals in flight loses sight of them, since orchestra shows a client only
  its own tasks and the token is gone. They may still submit; one orchestra has said nothing of for
  six hours (counted from the platform's start, at the latest) is `failed`, and its task has to be
  cancelled on orchestra by hand if it still runs. Better let them finish first.

### The agent image

On orchestra's `kubernetes` backend a review runs in its own pod, and the image that pod runs must
carry the `diff-reviewer` CLI. Orchestra's default agent image does not, and should not: each
release publishes `ghcr.io/chrisflav/diff-reviewer-agent:<version>` (the release's tag without
its `v`, and `:latest` for the latest release), which is orchestra's agent image
(`ghcr.io/chrisflav/orchestra-agent`) with the release's binary in `/usr/local/bin` and nothing
else changed — the same non-root `agent` user, the same home, `curl` already there. It is built
by `docker/agent.Dockerfile`, from the binary attached to the release, on a base pinned by tag
and digest in that file; its labels name the commit it was built from
(`org.opencontainers.image.revision`) and the base it was built on
(`org.opencontainers.image.base.name`, `org.opencontainers.image.base.digest`).

It needs orchestra's per-task `execution_image` (orchestra PR #220, not yet merged at the time of
writing). A review task asks for it by name (orchestra's `execution_image`), which beats both the operator's
per-repository pin and a repository's own `execution.image`: a review needs this CLI whatever the
repository it reviews. In the client file above:

- **`execution_image`** is the image every task the platform queues runs in. The platform's
  requests do not name one, so this default is what applies.
- **`queue_policy.images`** lists the images a request may name instead. List this image there
  too (orchestra refuses, `400`, a request naming an image the list does not have), so that a
  request may name it; leave every other image out.

**Pin it by digest.** A tag can be pushed again — `:latest` moves with every release, and a
version's tag moves when its image is rebuilt on a newer base — so write
`ghcr.io/chrisflav/diff-reviewer-agent:<version>@<digest>`, in both places: the release
workflow's run prints the digest it pushed in its summary, and `docker buildx imagetools inspect
ghcr.io/chrisflav/diff-reviewer-agent:<version>` shows it later.
`images` is an exact list, so a new digest has to be written there as well as in
`execution_image`.

**A newer base.** To pick up a newer claude-code without a new release, run the release workflow
by hand (*Actions → Release → Run workflow*) with the release's tag (`v0.1.0`) and the
`orchestra-agent` tag to build on (`claude-<version>`): it rebuilds that release's image from its
binary and Dockerfile against that tag, pins the digest the tag has at that moment in the labels,
pushes `:<version>` again (and `:latest`, if it is the latest release), and prints the new digest.

**On landrun or local hosts** there is no image: orchestra notes the requested image in its log
and runs the task on the host. Install the release's binary somewhere on the agent's `PATH` there
(under landrun, a path the sandbox can execute, e.g. through `additional_sandbox_paths`).

To build it from a local binary:

```sh
lake build
docker buildx build -f docker/agent.Dockerfile --build-context shim=docker/shim \
  --build-arg BINARY=diff-reviewer \
  -t diff-reviewer-agent:dev .lake/build/bin
```

### Behind kleis

The platform holds no real credential of GitHub, and agents hold none of the platform's:

- **The agent's side.** kleis's `diff-reviewer` extension injects the agent token
  (`Authorization: Bearer`) into an agent's requests to `/api/agent/v1/` and nothing else, and
  its `reviewer` spec allows them only for the task's own repository and pull request
  (`task_upstream`, `task_issue`). GitHub is read-only to the agent, so an agent can never post
  anything itself. An eval review's task is queued with `issue_number` `0` and its agent asks about
  pull request `0` ([withheld](#contamination)), so the binding holds unchanged: `0` against `0`.
  The extension's setup writes `~/.config/diff-reviewer/agent.json` with the platform's URL and
  the placeholder token `kleis`, which kleis strips and replaces.
- **References on request.** `GET /api/agent/v1/repos/{o}/{n}/pulls/{pr}/references/{name}`,
  which `agent reference` asks, is a review route like `…/diff`: the extension must map it to an
  operation (`read_reference`) that the `reviewer` spec allows for the task's repository and pull
  request, as it does the others. Until it does, keep `DIFF_REVIEWER_AGENT_REFERENCES` at
  `inline`.
- **What an eval or calibration review reaches of GitHub.** It runs `agent fetch-build`, which
  installs the pull request's toolchain with the image's elan, in the agent's own environment and
  so through kleis: `releases.lean-lang.org` redirects it to
  `github.com/leanprover/lean4/releases/download/…`. So its token is narrowed to
  `services: diff-reviewer, github`, `github: only discover, fetch, download` and
  `github: repositories <list>`, where the list is `leanprover/lean4`, `digama0/leangz` and
  every package of the `lake-manifest.json` at the job's commit whose URL is
  `https://github.com/<owner>/<name>` (with or without `.git`; any other host is left out), at
  most 50, each once — and never a repository named as the repository under review or the pull
  request's head repository is, whatever its owner, compared without case. The platform reads the manifest itself, through its own
  client, before it queues the job (`GET /repos/{o}/{n}/contents/lake-manifest.json?ref={sha}`,
  which the `diff-reviewer-poster` spec's `read` of a reviewed repository allows), and keeps what
  it read per commit. When it cannot read it, the list is `leanprover/lean4` alone, and the log
  says why; the fetch then fails on the dependencies, if it needs them through kleis. A judge, a
  curator, a picker and a proposal keep `services: diff-reviewer`: they fetch nothing.

  **Why this leaks nothing.** `discover`, `fetch` and `download` are git's smart HTTP and
  release and archive downloads: no REST or GraphQL read, so no review, comment or pull request
  of any repository. And of the repository under review none of them: no clone, no
  `refs/pull/<n>/head`, no default branch that merged the change, no release of it. Nor of its
  forks: GitHub serves the objects and archives of a whole fork network from each of its
  repositories (`archive/<sha>`, a git `want` of a commit), so a fork of the reviewed repository,
  or the one it was forked from, would serve its later commits. A fork keeps its name unless
  renamed, so every repository of the reviewed one's name (or its head repository's) is left
  out, whatever its owner: `alice/mathlib4` as well as `leanprover-community/mathlib4`. The
  platform cannot ask GitHub which repositories are in the network — the `diff-reviewer-poster`
  grant reads only the reviewed repositories, not a dependency's `fork`/`parent`/`source` — so a
  fork renamed, or a reviewed repository that is itself a renamed fork of a dependency, is not
  caught by this; a manifest naming one is the pull request author's doing, at a commit before
  the review. What it may
  fetch is other repositories' code — Lean's releases, Mathlib's dependencies — none of which
  holds the human review or what the pull request became. A downstream project's manifest may
  name Mathlib, which is then fetched like any dependency: Mathlib's history says nothing of
  another repository's pull requests. The manifest is the pull request's to write, at a commit
  from before the review, so it names what the author pinned then; a URL whose owner or name has
  anything but letters, digits and `-_.` is dropped, so it cannot add a clause to the narrowing.

  **Upgrading:** this needs kleis's `github: repositories` narrowing; a kleis without it refuses
  the narrowing, and orchestra the task. `lake exe cache get` runs in a sandbox with no proxy and
  reaches GitHub and the Mathlib cache (`cache.mathlib.org`, not a GitHub host) directly, where
  the runner lets it; the list covers it too, should it ever go through kleis. Elan's download is
  redirected on from `github.com` to `release-assets.githubusercontent.com`, which kleis's GitHub
  manifest does not claim: the proxy must pass it through.
- **A proposal agent's side.** A rubric proposal's routes are of the repository and the job, with
  no pull request, and the extension must add them — repository-bound, emitting
  `repository($o, $n)` and no `pull` fact:

  | Method | Path | Operation |
  | --- | --- | --- |
  | `GET` | `/api/agent/v1/repos/{o}/{n}/proposals/{jobId}` | `read_proposal` |
  | `POST` | `/api/agent/v1/repos/{o}/{n}/proposals/{jobId}` | `submit_proposal` |

  The `reviewer` spec must not allow `read_proposal` or `submit_proposal`: a review agent has no
  business reading the calibration data or writing a rubric. A separate `rubric-proposer` spec
  allows them, bound to the task's repository (`task_upstream`), and nothing of the review routes
  (`…/pulls/{pr}…`): a proposal task has no `task_issue` to bind them to. The platform binds the
  request to the job: `{jobId}` must be a proposal job of that repository — for a read, queued or
  running (a repository has at most one such job); a submission to one that is not running is a
  `409` — or the answer is `404`. A submission carries a whole rubric document, so allow request
  bodies up to the platform's own limit, 1 MiB. An eval curator and a discovery rule's
  [picker](#pickers) read and submit through the same routes, as jobs of the same kind of the
  repository (`{jobId}` a curation or picker job of it), under the same spec and account: they
  need nothing more of kleis. A picker job's id is random, and a picker agent learns no other job's
  id, as a proposal agent learns none.

  **A second account.** These routes take their own bearer,
  `DIFF_REVIEWER_PROPOSER_AGENT_TOKEN_FILE`, and the review routes refuse it, as these refuse the agent token: should a grant ever let a
  request of the one kind through on the other's routes, the platform still refuses it. So kleis
  needs a second account, `diff-reviewer/proposer`, carrying that token, and the `rubric-proposer`
  spec injects it (and the `reviewer` spec keeps injecting the agent token).
- **The platform's side.** Run `serve` with `HTTPS_PROXY` pointing at kleis (and kleis's CA in
  `CURL_CA_BUNDLE`), and `DIFF_REVIEWER_GITHUB_TOKEN_FILE` holding `kleis`. kleis's
  `diff-reviewer-poster` grant injects the operator's PAT for reading pull requests and posting
  reviews on the repositories it lists, so posted reviews appear under your own name.
  Calibration's imports read under `/repos/{owner}/{name}/` too — the closed pull requests,
  their reviews and review comments, and a compare of two commits — which the same grant allows.
  An import by reviewer (the default) also asks GitHub's search,
  `GET /search/issues?q=repo:{owner}/{name} is:pr is:closed reviewed-by:{login}[ updated:<={time}]&sort=updated&order=desc&per_page=100&page={n}`,
  which names its repository in the query rather than the path: a grant that allows only
  `/repos/{owner}/{name}/…` refuses it, and the import fails saying so. **Upgrading:** an import
  by reviewer needs kleis's `diff-reviewer-poster` grant at or after the change that allows this
  query for the repositories it lists (the query's `repo:` one of them, and the query of exactly
  this shape); with an older grant, import with `{"mode": "recent"}`, which needs nothing more.
  [The inbox](#the-inbox) asks two more things, both reads: four searches of each registered
  repository's open pull requests,
  `GET /search/issues?q=repo:{owner}/{name} is:pr is:open {qualifier}:{login}&sort=updated&order=desc&per_page=100&page={n}`
  with `{qualifier}` one of `reviewed-by`, `assignee`, `review-requested` and `mentions`, and
  GraphQL queries, `POST /graphql`, of their lifecycle and of the operator's teams in the
  repository's owner — never a mutation, which the platform refuses to send and kleis's grant
  should refuse too. With a grant that allows neither, the inbox stays empty and says why on each
  repository; the rest of the platform is unaffected. [Discovery rules](#discovery-rules) ask
  two more reads: the search of each rule,
  `GET /search/issues?q=repo:{owner}/{name} is:pr is:open draft:false[ {query}]&sort=updated&order=desc&per_page=100&page={n}`,
  whose `{query}` is the operator's (any qualifiers but a scope, and no operator or group) — a
  grant that allows only the inbox's four shapes refuses it, and the rule says so — and a GraphQL
  query of the hits' heads and sizes, `repository(owner, name) { pullRequest(number) { number
  headRefOid baseRefOid additions deletions changedFiles isDraft state } }`, aliased per pull
  request. [The review statistics](#review-statistics) ask two GraphQL queries more, both reads of
  fixed documents, given there word for word: a grant that allows neither keeps the statistics
  empty, and each repository says the sync is refused, in kleis's words.
- **The rubrics repository.** The same token reads it, and opens rubric proposals' pull requests
  on it. A private one (`chrisflav/review-rubrics` is) needs the fine-grained PAT behind kleis to
  include it, with **Contents: read** — and, for proposals only, **Contents: write** and **Pull
  requests: write**. **It must not have Workflows: write**, on the rubrics repository or any
  other it reaches: with it, a proposal's branch could carry a `.github/workflows/` file, and the
  workflow would run with the rubrics repository's secrets. (kleis refuses a proposal tree with
  anything under `.github/` too; keep both.) These are every request the platform makes of it
  (`{o}/{n}` the rubrics repository, `{branch}` its branch):

  | Method | Path | What for |
  | --- | --- | --- |
  | `GET` | `/repos/{o}/{n}/git/ref/heads/{branch}` | the branch's head, every pass (`409`: empty; `404` with the repository there: the branch is missing, and the jobs wait) |
  | `GET` | `/repos/{o}/{n}` | after a `404` of the head: whether the repository is there to the token at all, or only the branch is missing |
  | `GET` | `/repos/{o}/{n}/compare/{base}...{head}?per_page=100&page=…` | whether a new head descends from the last, and the commits between (provenance) |
  | `GET` | `/repos/{o}/{n}/git/commits/{sha}` | a commit's tree |
  | `GET` | `/repos/{o}/{n}/git/trees/{sha}`, `…?recursive=1` | the trees down to a directory, and its files |
  | `GET` | `/repos/{o}/{n}/git/blobs/{sha}` | a file (`Accept: application/vnd.github.raw+json`) |
  | `GET` | `/repos/{o}/{n}/commits?sha={branch or commit}&path={owner}/{name}&per_page=…&page=…` | a rubric's history, and a head's when it does not descend from the last |
  | `POST` | `/repos/{o}/{n}/git/trees` | a proposal's tree, over its base's (Contents: write) |
  | `POST` | `/repos/{o}/{n}/git/commits` | a proposal's commit (Contents: write) |
  | `POST` | `/repos/{o}/{n}/git/refs` | its branch, `refs/heads/diff-reviewer/proposal/<owner>/<name>/<id>` (Contents: write) |
  | `GET` | `/repos/{o}/{n}/git/ref/heads/diff-reviewer/proposal/…` | after a `422` making a proposal's branch: that it is at the proposal's commit |
  | `GET` | `/repos/{o}/{n}/pulls?head={o}:{branch}&state=all` | the pull request of a proposal's branch, after a lost answer |
  | `POST` | `/repos/{o}/{n}/pulls` | a proposal's pull request (Pull requests: write) |
  | `GET` | `/repos/{o}/{n}/pulls/{number}` | whether it was merged or closed |

  The writes are only ever to a branch under `diff-reviewer/proposal/`, and a pull request from
  it: the platform never writes to the rubrics branch itself. A branch of a proposal's name that is
  already there at another commit, or a pull request of it whose head is not the proposal's commit
  in the rubrics repository, is someone else's: the proposal fails to open, saying so, rather than
  take it. **Follow-ups, not in this
  repository:** kleis's `diff-reviewer-poster` spec should allow the rubrics repository with
  exactly these routes (the reads above for every repository it lists would be more than needed),
  and restrict `POST …/git/refs` to refs under `refs/heads/diff-reviewer/proposal/`; and the
  deployment (castor's nixos-config, PR #78) must add the rubrics repository to the grant's
  repositories list and set `DIFF_REVIEWER_RUBRICS_REPO` (and `DIFF_REVIEWER_RUBRICS_BRANCH`, if
  not `main`, and `DIFF_REVIEWER_RUBRICS_MAPPING` while the old versions are mapped). Neither the
  `reviewer` nor the `rubric-proposer` spec gets anything of the rubrics repository: agents read
  rubrics only through the platform, and never write them.

## Rubrics

A repository's rubric — the default rubric, the kinds of pull request its reviews tell apart, each
with its own rubric and categories, and its style notes — lives in **one git repository on
GitHub, the rubrics repository** (`DIFF_REVIEWER_RUBRICS_REPO`, say `chrisflav/review-rubrics`),
as a directory per reviewed repository. Git is the record: the platform only reads it, and people
change a rubric by a commit or a pull request there. Every review is pinned to the commit it was
reviewed against.

```
acme/widgets/
  rubric.md            the default rubric; front matter: fanout, edit, types (their order),
                         references
  style.md             the style notes
  types/
    feature.md         a pull request type; front matter: description, fanout, edit,
    refactor.md          categories, concerns, references
  concerns/            optional: rubrics shared between types (see below)
    naming.md          a concern; front matter: description, references
  references/          optional: documents the rubrics point to
    naming.md          a reference; front matter: description
```

`acme/widgets/rubric.md`:

```markdown
---
types:
  - feature
  - refactor
---

Proofs must not use `sorry`. Prefer `simp only` in the middle of a proof.
```

`acme/widgets/types/feature.md`:

```markdown
---
description: Adds new definitions or theorems.
fanout: false
categories:
  correctness: Wrong, or proves the wrong thing.
  naming: Against the naming convention.
  docs: Missing or misleading documentation.
---

Check the names against the naming convention, and that every new definition has a docstring and
the API a user needs.
```

- **The files.** A file is YAML front matter between a first line `---` and the next `---`, and a
  markdown body. `rubric.md`'s body is the default rubric; its front matter may set `fanout` and
  `edit` (see [Fan-out](#fan-out)) and `types`, the order the types are listed in (those it leaves
  out follow, by name). A type is named by its file, `types/<name>.md`: its front matter has its
  `description`, `fanout`, `edit` and `categories`, a mapping of each category's name to its
  description in the order they are listed; its body is its rubric. `style.md` is the style notes,
  the whole file (see [Review style](#review-style)). A directory that is not there is no rubric; a
  missing `rubric.md` is an empty default rubric. Front matter keys the platform does not know — of
  `rubric.md`, of a type, or of a category written as a mapping (`docs: {description: …, weight:
  2}`) — are kept and passed on as fields of the document, the type or the category, so that what a
  newer platform reads passes through an older one. The YAML read is what front matter needs:
  mappings and lists by indentation, plain and quoted strings, `|` and `>` blocks, and flow
  collections written as JSON; anchors, aliases, tags and tabs are refused rather than guessed at,
  and a byte order mark is dropped. The bounds: front matter of at most 64 KiB and 1000 keys and
  items, at most 50 types and 50 categories a type, names of at most 100 characters — two types'
  names must differ in more than case, and `types/` holds nothing but `<type>.md` files, no dotfile
  — rubrics of at most 64 KiB, style notes of at most 16 KiB. `concerns/` and `references/` are read
  as `types/` is, and bounded as [Concerns and references](#concerns-and-references) says.
- **What to write.** The *default rubric* is what every review of the repository should look at:
  the conventions a maintainer checks first, what the repository cares about and what it does not.
  A *pull request type* is a kind of change that is reviewed differently: its `description` says
  how to recognise it — the agent picks the type by it — and its rubric says what to look at in
  such a change, on top of the default. Its *categories* are what its comments are filed under:
  short names (`correctness`, `naming`, `performance`), with a description of what belongs in each.
  Rubrics are markdown and go to the agent as they are, so write them as you would brief a careful
  new maintainer: concrete checks, not adjectives.
- **Following the branch.** On every pass the workers read the head of
  `DIFF_REVIEWER_RUBRICS_BRANCH` (`main` by default), through the platform's GitHub client — so
  through kleis — and what that commit holds for every registered repository: its commit, its trees
  down to the directory, and the directory's blobs, each commit once, kept in the database per
  commit and repository (a directory whose tree was read at another commit is not read again).
  When it reads, it is the rubric in use. **A head that does not read keeps the last one that did
  in use**, and the API and the front-end show why, by file and line
  (`acme/widgets/types/feature.md:4: 'naming' is given twice`); a review asked for while a
  repository's rubric has never read waits for it, saying so. **Until the rubrics repository has
  been read, nothing goes without a rubric:** reviews, calibration runs' jobs and proposals wait,
  `pending`, with why in their `error`, and the rubric's answer says why too. A repository GitHub
  does not find — or that the token cannot read, which GitHub answers the same, `404` — is told
  apart from one without the branch by asking after the repository itself (`GET /repos/{o}/{n}`),
  and is never taken for no rubric: a kleis grant or a token that does not reach it stops the
  reviews rather than running them bare. Nor is a repository that has commits but not the branch
  `DIFF_REVIEWER_RUBRICS_BRANCH` names — a misconfiguration: the jobs wait, and the error names
  the branch. Only an empty repository (GitHub answers `409`), or one without this repository's
  directory, is no rubric: reviews then go on without one
  (`rubricVersion` 0), said once in the log and in the API, not retried as an error. Once read,
  a later failure to read keeps the rubric in use, and says so.
- **Pinning.** A job is pinned to the commit in use when it is queued (`rubricSha`; a job pinned
  to none — no rubric — records `rubricVersion` 0, as it always has): its agent reads the rubric,
  the types and the style notes at that commit, never a newer head, and its submission is checked
  against them. A [fan-out](#fan-out)'s sub-runs read their job's commit; a calibration run pins
  one commit for all its jobs when it is made — or, made before the rubrics repository was read,
  when its first job is queued after. Running a failed review again pins it anew.
- **How agents use them.** `agent show` gives the agent the default rubric at the end of its
  `instructions`, then the concerns of the review, then the style notes; the types in `prTypes`,
  each with its rubric and categories (its concerns among them), the references the review may
  read (`references`), and the commit they are of (`rubricSha`). The log says what all of that
  weighs, each time it is read; the agent is not told. The agent picks the type that fits,
  reviews by its rubric, and gives every comment a `severity` — `nit`, `minor`, `major` or
  `blocker` — and a `category`. Its submission must name one of the types as `prType` (or `null`
  when there are none), and each category must be one of that type's — or is free text when that
  type lists none: the platform refuses anything else, saying what to fix, while the agent can
  still fix it. A person's edit is checked the same way, for the comments whose category it adds
  or changes; a job of no type (reviewed by hand) may use any category of the document, or free
  text if it names none.
- **Reading them.** `GET /api/v1/repos/{owner}/{name}/rubrics` is the rubric in use: the commit
  (`sha`), the branch's head (`headSha`), why they differ (`error`, `errors`), the document, the
  style notes, and each file with where to edit it on GitHub (`files[].editUrl`).
  `GET …/rubrics/history` lists the commits of the branch that changed the directory, with their
  author, date and message; `GET …/rubrics/commits/{sha}` is the rubric at any commit, and
  `GET …/rubrics/compare?base=<sha>&head=<sha>` what changed between two, as a proposal's diff is
  shown. The front-end's rubric page is a viewer of the same, with links to edit the files on
  GitHub. There is no write.
- **Not on GitHub.** Categories and severities are for the platform — reading, filtering,
  calibration, the categories of style examples — and are not part of what is posted: a posted
  review stays in the operator's plain style, which [Review style](#review-style) is how the
  agent learns.

### Concerns and references

A type's rubric that asks one run to check correctness, naming, placement, proofs and
documentation at once reads better as one rubric per concern, each an ordered list of checks, and
most of them are the same for several types. So a rubrics directory may hold:

- **Concerns**, `concerns/<concern>.md`: in its front matter a `description`, a line saying what
  belongs in it, and `references`; in its body its rubric — best a numbered list of checks, each
  saying what to look at, how to look for it in the checkout, how severe it is and what the
  comment should be. A type uses a concern by naming it in its `concerns`, a list of names, or a
  mapping of each name to what the type adds to its rubric for that type:

  ```markdown
  ---
  description: Adds new definitions or theorems.
  categories:
    style: Style-guide points the linters do not catch.
  concerns:
    correctness:
    naming: |
      A new name is checked against the neighbouring declarations first.
  references: [style-guide]
  ---
  ```

  A concern a type uses is one of its categories, after its own `categories`, described by the
  concern's `description`: a comment is filed under it, calibration counts by it, filters show
  it, and a fan-out runs a sub-run of it. A plain category with the name of a concern, in any
  type, is refused: comments under the two could not be told apart.
- **References**, `references/<reference>.md`: in its front matter a `description`; in its body
  the text — a naming convention, a style guide, a deprecation policy, distilled from the
  repository's own documentation. `rubric.md`, a type and a concern point to the ones they rely on
  by `references`, a list of names; a name that is not there is an error in the file naming it,
  at its line.
- **What a run is given.** A review of no fan-out is one run: its `instructions` hold every
  concern of its type, in the type's order, as an ordered checklist — a section a concern, its
  rubric, then what the type adds — told to go through them one at a time and to read its
  comments together before submitting: merge two that make one point, drop one not worth the
  author's time, hold each to the style notes. With no type fixed, the agent picks one, and the
  instructions hold every concern a type uses, once, each saying the types it is for and what each
  adds. Beside them, `references` lists the references the default rubric, the type (or every
  type) and its concerns point to. With fan-out, a concern's sub-run is told its concern's whole
  rubric and the type's note, not a line of description, and given only the references it and
  the type point to; the general sub-run gets no concern.
- **References inline or on request.** By default each reference is given whole, as its `text`:
  the agent image deployed now (0.2.0) only prints what `agent show` answers. Set
  `DIFF_REVIEWER_AGENT_REFERENCES=on-request` once the image has `diff-reviewer agent reference
  <owner/repo> <pr> <name> --job <id>` (`GET /api/agent/v1/repos/{o}/{n}/pulls/{pr}/references/
  {name}`, any reference of the job's rubric, as markdown) and kleis allows the route: `agent
  show` then lists them by name, description and size, and the agent reads the ones a check points
  to. Rubrics change nothing for it.
- **Bounds.** A concern's rubric is at most 32 KiB, all concerns' 128 KiB together, at most 30
  of them; a reference at most 32 KiB, all 128 KiB together, at most 30; a type's note on a
  concern at most 16 KiB; a concern's or a reference's description at most 1 KiB; a type's
  categories and concerns together at most 50. Every problem of a directory is said at once, in
  the file it is in.
- **Size.** `diff-reviewer rubrics check` prints, for each type and for a review of no type, what
  a run is given — the rubric, its concerns, its references, in bytes — and how many runs a type
  that fans out makes, with the editor of their merge where `edit` asks for one ("fans out to 3
  runs, then 1 editor"). The rubric page and `GET …/rubrics` (`runSizes`) show the same, and the
  log says what each `agent show` weighs.
- **An older platform.** A platform without them (0.4.1, and any release before the one that
  adds them) leaves `concerns/` and `references/` unread and
  keeps a type's `concerns` and `references` as front matter it does not know: the reviews would
  run without them, and a comment filed under a concern would be refused, unless the type lists
  no categories at all. **Merge a rubric that uses them into the rubrics branch only once a
  platform that reads them is deployed.** A snapshot an older platform kept of a commit still
  reads, without its concerns and references, and is read again from GitHub by a job pinned to it
  and by the next pass over the branch, when the commit is its head or the last that read.
- **Written back as written.** A proposal accepted writes descriptions double-quoted and a note
  of several lines as a `|` block, as they are written by hand, so that it changes only the
  files it changes.

**Merge rights on the rubrics repository are control over reviews.** Everything in it goes into
the agents' prompts: whoever can merge to its branch decides what every review looks at, and what
a review agent is told to do. Protect the branch as you would the platform's own code — required
reviews, no force-pushes — and give write access only to people you would let edit the platform's
prompts. The agents never get write access to it: a review agent reads it only through the
platform, and a [rubric proposal](#rubric-proposals) is written to it by the platform, as a pull
request a person merges.

### Checking a rubrics repository

`diff-reviewer rubrics check <dir>` reads every `<owner>/<name>/` directory of a checkout as the
platform does, prints every error as `file:line: message`, and exits 1 if there is one; a
directory whose name is not a repository's in lower case is one (the platform names repositories
in lower case). Run it in the rubrics repository's CI, so that a pull request that breaks a rubric
is refused before it is merged rather than kept out of use after:

```yaml
# .github/workflows/check.yml in the rubrics repository
name: Check the rubrics
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0
      - name: Install diff-reviewer
        env:
          VERSION: v0.3.0
          GH_TOKEN: ${{ github.token }}
        run: |
          mkdir -p /tmp/dr
          gh release download "$VERSION" --repo chrisflav/diff-reviewer \
            --pattern "diff-reviewer-$VERSION-linux-x86_64*" --dir /tmp/dr
          (cd /tmp/dr && sha256sum --check "diff-reviewer-$VERSION-linux-x86_64.sha256")
          sudo install -m 755 "/tmp/dr/diff-reviewer-$VERSION-linux-x86_64" \
            /usr/local/bin/diff-reviewer
      - run: diff-reviewer rubrics check .
```

Pin the action by commit, and the release by a tag of one that has `rubrics check` (this one's or
later); the binary is checked against the sha256 the release attaches beside it.

### Moving the rubrics out of the database

Rubrics lived in the database before (`repo_rubric`, and the style notes in `repo_notes`); those
tables are kept, read-only. To move them:

1. `diff-reviewer rubrics export --db reviews.db --out review-rubrics` writes a new git repository
   in the layout above, on branch `main` (`--branch`), with one commit per version — rubric
   versions and style notes versions interleaved in the order they were written, each authored and
   dated when it was written; a version that changes nothing (the same notes again, say) is no
   commit of its own, but the commit before it, which what it was derived from is folded into, so
   that a history of the directory, which skips an empty commit, cannot lose it — and the mapping
   of every version to its commit,
   `review-rubrics.mapping.json` (`--mapping <file>`), with what each commit was derived from. A
   version this build cannot read is left out, and said so; so is a type whose name cannot be a
   file's. Every directory written is read back as the platform reads it, and the export stops
   if one does not read. `--out` must not exist, or be empty.
2. Push it to the empty rubrics repository: `git -C review-rubrics remote add origin …` and
   `git push origin main`. Its commits keep their ids.
3. A proposal waiting for a decision on the platform has nothing to decide it by now: the
   upgrade's migration rejects it, noting "superseded by rubrics in git; ask again".
4. Load the mapping: `diff-reviewer rubrics import-mapping --db reviews.db
   review-rubrics.mapping.json`, or set `DIFF_REVIEWER_RUBRICS_MAPPING` to the file and `serve`
   loads it on start-up (loading it again changes nothing). Old jobs and calibration scores keep
   their integer `rubricVersion`; the API shows the commit it was exported as beside it
   (`rubricSha`), the summary groups their scores under it, and an exported commit carries what
   its version was derived from, so that scores made under it are judged as before.

Every inline comment has an `id`, short and random, unique within its review: the platform gives
one to each comment written without one, when the review is submitted or edited, and keeps the ones
comments have — so keep them when editing, and a comment can be followed from the agent's draft to
what was posted. A review stored before ids existed gets them on its next write, never on a read.

## Calibration

How close are the agent's reviews to the ones the people you trust write? Calibration measures it
on the repository's own past: the agent reviews commits that a trusted reviewer has already
reviewed, without being shown that review, and the two are compared.

### How to calibrate

1. **Say whose reviews count.** `PUT /api/v1/repos/{owner}/{name}` (and `GET` it to read the
   settings and their `version`) with
   `{"trustedReviewers": ["alice", "bob"]}` (alongside `mode` and `autoReview`, which the write
   replaces as always). Leaving `trustedReviewers` out of a later write keeps them. The settings
   are versioned: send the `version` you read, and a write over a newer one is a `409`. Versions
   never repeat for one repository: deleted and registered again (with `version` 0), it goes on
   from the version it had, so a page that read the old registration is refused by the new.
2. **Import.** `POST …/calibration/import` with `{"limit": 50}` (the default; at most 200) queues
   an import of that many closed pull requests, found by `mode`:
   - `byReviewer` (the default) — those the trusted reviewers reviewed. Each reviewer's are found
     by a GitHub search (`reviewed-by:{login}`), most recently updated first, and taken by turns —
     the first of each reviewer's, then the second, … — so that one prolific reviewer does not
     crowd out the others; a pull request two of them reviewed is read once. For each reviewer, a
     pull request an earlier import trusting that reviewer read, and that was not updated since
     (before that import was asked for), is passed over, counted as `skipped`, and the search goes
     on past it: importing again reaches further back, while one reviewed again since is read
     again — and a reviewer trusted later has their reviews of the pull requests read before
     imported, the reviews read before counted as `known`. An import reads the reviews of the
     trusted reviewers it was asked with, and records them (`trustedReviewers`); one from before
     this records nobody, and passes nothing over. A pull request skipped as `unreadable` counts
     as read too. A login GitHub's search refuses (`422`: one it does not know, or one renamed)
     ends that reviewer's search alone, counted as `unsearchable` and named in the import's
     `error` once it is done; a page GitHub says is incomplete (`incomplete_results`) and short
     is asked for again on the next pass, up to three such pages running, the third taken for the
     end of that reviewer's search and noted in the import's `error`. GitHub gives at most 1000
     results a query, however it is paged; so each request is the first page of what was updated
     when the last page ended or before (`updated:<=`), never a page far into one query, and a
     reviewer's whole history is reachable. The search has a rate limit of its own, 30 requests a
     minute: the import pauses when it is used up, and goes on with its search where it stopped;
     refused for a secondary limit, it waits until the answer's `Retry-After`, or a minute at
     least without one.
     Listing a reviewer's 1000 pull requests passed over costs 10 searches.
   - `recent` — the most recently updated closed pull requests, whoever reviewed them, every one
     read again. On a busy repository, 200 of them are a day or two.

   The workers read it on, 25 pull requests a pass (`GET …/calibration/import` shows how far;
   `POST …/calibration/import/{id}/cancel` stops it, keeping what it stored). What one trusted
   reviewer said of one commit — every review they submitted of it, merged — becomes a **sample**
   (`GET …/calibration/samples`): the commit, the merge base of the pull request's base and that
   commit (the base its diff had there), the reviewer, the strongest state of the reviews
   (`CHANGES_REQUESTED`, then `APPROVED`, then `COMMENTED`), their bodies, and their inline
   comments on the diff at that commit, each with its side. One sample is one job of a run. A sample's `scope`
   says what it is scored for:
   - `full` — everything;
   - `partial` — comments were dropped (not anchored to the commit, or on the old side by
     an import before API 1.25.0; see below), so its comments are not the whole review: its decision only;
   - `decision` — an approval or a request for changes that says nothing else: its decision only.

   What is not kept is counted, on the sample (`dropped`) and on the import (`stats`). Every
   review is counted once, by the import that first looks at it:
   - `droppedLeft` — comments on the old side of the diff, by an import before API 1.25.0. Since
     then they are kept, with their `side`. Samples imported before keep what they have: a review is
     looked at once;
   - `droppedOutdated` — comments not anchored to a line of the review's own commit: written
     against another commit (`original_commit_id`), or on the whole file rather than a line.
     "Outdated" means exactly this here, and not what GitHub shows: a comment GitHub now marks
     outdated is outdated only against later commits, is kept at the line it was written on, and
     is usually one the author acted on — dropping it would bias the sample towards what was
     ignored;
   - `droppedReplies` — replies in a thread, which answer a comment rather than raise one; they
     do not make a sample `partial`;
   - `empty` — comments (and dismissed reviews) that leave nothing to compare, no body and no
     comment kept — a reply in a thread among them, which GitHub files as a review of its own; not
     stored. An empty approval or request for changes is kept, as a `decision` sample;
   - `merged` — reviews added to the sample of their commit and reviewer;
   - `known` — reviews an earlier import looked at, whatever became of them;
   - `deleted` — reviews of a group whose sample was deleted, added to nothing;
   - `unreachable` — reviews of a commit GitHub can no longer compare with the base, typically
     one a force-push left unreferenced; not stored, since its diff cannot be had;
   - `unreadable` — pull requests whose reviews or comments GitHub refused to list, or that
     failed three times running; the import skips them and goes on;
   - `ownPosts` — reviews the platform posted itself, under the operator's login, which may well
     be trusted: by GitHub's id of a job's `postedReview`, or by the marker in their body. Never a
     sample: the agent is neither scored against nor taught by itself.

   Importing again adds only reviews no import has seen, to the sample of their group when there
   is one; a sample you delete (`DELETE …/calibration/samples/{id}`) stays deleted and gets
   nothing more; `GET …/calibration/samples?deleted=include` lists the deleted ones too, marked
   (`deleted`, `deletedAt`). GitHub's budget is shared with discovery and posting: when GitHub
   says its rate limit is reached, or its `X-RateLimit-Remaining` falls under `--github-reserve` (500 by
   default), the import pauses where it is until `X-RateLimit-Reset`, and goes on by itself; while
   it waits, its `resetAt` says until when.
3. **Run.** `POST …/calibration/runs` with `{"samples": ["<id>", …]}`, or `{"count": 10}` for
   the samples run least so far (at most 20 either way); a sample that a live calibration job is
   reviewing already is refused (`409`), and `count` leaves those out. Each sample gets a
   `calibration` job at its commit, with its base for the diff, which is queued on orchestra and
   reviewed as a review job is, with the same prompt and the rubric in use when the run was made
   (one commit for every job of the run, however the branch moves meanwhile) — apart
   from how the code is read, and from being told it is not posted. The prompt and what the agent
   reads name no sample and quote nothing of the person's review, and the task cannot read it
   on GitHub either: its orchestra request carries the kleis narrowings (`kleis_narrow`)

   ```
   services: diff-reviewer, github
   github: only discover, fetch, download
   github: repositories leanprover/lean4, digama0/leangz, <the dependencies>
   ```

   so its token reaches no REST or GraphQL read of GitHub, where reviews, comments and the pull
   request's later commits are, and of git and downloads only the repositories `agent
   fetch-build` needs to install the pull request's toolchain and fetch its build: Lean's
   releases, the releases of `leantar` (which Mathlib's cache tool downloads before Lean v4.30),
   and every GitHub package of the `lake-manifest.json` at the job's commit — never the
   repository under review, the pull request's head repository nor any other of either's name
   (a fork), compared without case, even when the manifest names them, so it cannot clone the repository or fetch
   `refs/pull/<n>/head` (see [Behind kleis](#behind-kleis)). The agent API, which gives it the
   pull request and the diff, is not narrowed. A review job's request carries none. The task is checked out at the sample's
   commit, isolated (`checkout` with `"isolate": true`): a repository of that commit and its
   history only, with no branch, no tag, no remote and nothing that came after it, so the agent
   sees neither the pull request's later commits nor the default branch that merged it. Orchestra
   fetches the commit itself, before the task starts, by the pull request's head ref, and checks
   it out only if that ref reaches it; so before a calibration job is first queued the platform
   compares the commit with the pull request's head (`isolated` on the job), and one a force-push
   left behind runs without a checkout (see [Their limits](#their-limits)). A calibration job is
   **never posted**: it cannot be
   approved, edited, claimed, posted or reconciled (`409`), in a `direct` repository too;
   discovery never makes it `stale`. Its repository's `--max-calibration-jobs-per-day` (20 by
   default, apart from `--max-jobs-per-day`) is charged once for each job a run makes and once
   for each time a person runs a failed one again (`failed → pending`); past it either is a
   `429`. Running a failed job again is refused (`409`) while a newer run's job reviews its
   sample: one sample is one live job. `GET /api/v1/jobs` lists review jobs unless asked
   `?kind=calibration`, `?kind=proposal` or `?kind=all`. Runs are of the `eval` samples (see
   [Held out](#held-out)); `{"split": "pool"}` asks for a run of the pool instead, whose scores give
   rubric proposals evidence and are never in an aggregate.
4. **Read.** When the agent submits, its draft is scored against the sample, and kept with the
   job; a draft that cannot be scored is marked `unscorable`, with why, once.
   `GET …/calibration/runs/{id}` shows each sample's result and the run's aggregate,
   `GET …/calibration/runs` every run's aggregate over time, and `GET …/calibration/summary` the
   aggregate over all runs, and by the rubric the jobs were reviewed against (`byRubric`: its
   commit, and for the jobs of before, the version the mapping finds a commit for) — so that a
   rubric change can be judged by whether the numbers moved. A deleted sample's scores are left
   out of every aggregate, and still shown, marked, in its run.

### Held out

What the agent learns from must not be what it is measured by. So every sample is assigned, once,
to `eval` or to the `pool`: by a stable hash (FNV-1a) of its pull request (`owner/name#pr`)
against the repository's `evalShare` (`PUT /api/v1/repos/{owner}/{name}`, 0 to 100, 50 by
default, versioned with the other settings). By pull request, not by review: two reviewers of one
pull request, or two rounds of it, say much of the same, and one must not teach what the other
tests. A new sample of a pull request that has a split already takes it. The split is stored on
the sample (`split`) and never changes: a new share splits only the pull requests that come after
it. A sample imported before splits existed is given one the first time it is read — for a run,
an example or a proposal, and for a run, the list of runs or the summary (`GET …/calibration/runs`,
`…/runs/{id}`, `…/summary`); nothing is written when every sample has one.

- **Runs** are of `eval` samples, and every aggregate is of `eval` samples only. A run of the pool
  must be asked for (`"split": "pool"`).
- **What the agent learns from** is the pool and the review jobs, never `eval` — and of the pool,
  never a sample of a pull request that has an `eval` sample (which samples stored while the split
  was by review may have): the examples of style ([Review style](#review-style)), a rubric
  proposal's misses, unmatched comments and pool aggregates, and its people's edits, which are of
  posted review jobs of pull requests with no `eval` sample ([Rubric proposals](#rubric-proposals)).
- **Derived scores.** A merged [rubric proposal](#rubric-proposals) records what its context drew
  on (the samples, and their pull requests) — its misses, its unmatched comments, its people's
  edits — on its merge commit and on its own commit; the export records each old version's
  provenance on the commit it made of it. **The rule:** a commit of the rubrics repository carries,
  for a repository, the provenance of every commit before it on the branch that carries one,
  itself among them — whoever changed the directory since, since a person's edit of a derived
  rubric may keep what it learned, and a second proposal's merge keeps the first's. "Before it" is
  known cheaply: every head the workers read is recorded as descending from the head read before
  it, by the commits between them (one compare: `ahead` or `identical`, of at most 100 commits);
  a head that does not descend from it — a force-push — or the first head read, is recorded by
  the commits of the directory's history at it, and a force-push by the head before it too: a
  merge it drops keeps its provenance, the conservative choice, since the new head may have been
  written from what was in use. A score whose sample's pull request (or which sample itself) is in
  the provenance of its job's commit (`derivedFrom`, `derivedFromPulls` on the rubric's answer) is
  `derived` (`scoreDerived` in a run's results) — a sample of that pull request imported later
  too: left out of aggregates unless asked (`?derived=include`), and counted (`derivedScores`),
  like a stale one. What it guards: the split keeps eval out of what the agent learns from; this
  keeps what a rubric or the notes learned from out of what measures them, wherever it came from —
  the pool when an eval sample of its pull request arrives later, a pull request's posted reviews,
  samples split before the split was by pull request. The rubric and the style notes are one
  directory, so a proposal of either is covered. A rubric or notes a person writes from what they
  read of a proposal without merging it is beyond what the platform can know. The jobs and scores
  of before keep the old rule, on the old tables: each rubric version and style notes version
  recorded what it was derived from, and a score is derived by its job's `rubricVersion` and
  `notesVersion`.

### What the numbers mean

The agent's and the person's inline comments are paired one to one, greedily, closest first: two
comments can pair when they are on the same file and side of the diff and their line ranges overlap or are at most 3
lines apart.

- **precision** — paired agent comments over all agent comments: how much of what the agent says
  is on something the person also commented on. Also given **per category** and **per severity**
  of the agent's comments, which shows whether, say, its `blocker`s land more often than its
  `nit`s.
- **recall** — paired person comments over all person comments: how much of what the person
  raised the agent found.
- **decision agreement** — whether the agent's decision is the person's (`APPROVED`,
  `CHANGES_REQUESTED`, `COMMENTED`), with the full agent-by-person matrix; a `DISMISSED` review is
  not compared.
- the **pairs**, and the comments left unpaired on each side, to read what was missed and what
  was extra.

Precision and recall, overall and by category and severity, are of `full` samples only
(`commentsScored` of the `scored` jobs); a `partial` or `decision` sample has none of its own, and
counts for its decision. Aggregates add counts first and divide last, so every comment weighs the
same, however many its review had. Ratios are to four decimals, and `null` when there is nothing
to divide by.

### Their limits

- **Pairing is by place only.** Two comments on the same lines may say different things, and two
  that say the same may be a screen apart; a comment the person put on the call site and the agent
  on the definition is a miss on both sides. Read precision and recall as how often the agent
  looks where a person looks, not as how often it is right. Every score records the
  `matcherVersion` that made it, and every pair is named by its two comments' ids (`key`), so a
  later judge of what the comments say can add a verdict per pair, and a new matcher scores of its
  own version, beside the old ones and never over them; only scores of the current version are
  aggregated, and the workers score every job again when it changes.
- **A person's review is not ground truth.** People skip what is fine, comment on what an agent
  is told not to, and spread one review over several. An agent comment with no pair may be right,
  and a person's that the agent missed may be a matter of taste. Few samples make for noisy
  numbers.
- **What isolation is not.** The checkout holds within git, and the token reaches nothing of
  GitHub; the agent may still have the network, and where its sandbox lets it past kleis it could
  clone a public repository anonymously — or read the person's review, which is public, from
  GitHub's API without a token. Only its prompt stops it. See
  [Contamination](#contamination): calibration and evaluation numbers are only as clean as that.
- **A force-pushed sample is not isolated.** A sample whose pull request was rewritten after the
  review has a head that no longer reaches the reviewed commit (GitHub compares them as `behind`
  or `diverged`), and orchestra checks a commit out only if the head reaches it: it would fail
  the run, charged, every time. So such a job (`isolated: false`) is queued without a checkout,
  on the default branch, with the diff-only prompt: it reviews from `diff-reviewer agent diff`,
  reads files with `git show <headSha>:<path>` where the clone has the commit, and is told to
  read no other ref. The default branch may hold the change as it was merged, after the review,
  so its score may be better than a blind review would earn. It is marked in its run, and
  counted unless `?unisolated=exclude` on `…/runs`, `…/runs/{id}` and `…/summary` leaves out the
  scores of every job not isolated (each aggregate says how many, `unisolatedScores`) — those of
  jobs run before checkouts among them.
- **A job is bound by its pull request, not by itself.** kleis lets an agent's requests through
  for its task's repository and pull request, and the job is the one it names (`--job`). Of the
  active jobs at one commit only the one made last (to the second) is answered, and a run never
  gives a sample to two live jobs, so an older run of a commit cannot take over a newer one; but
  an agent could still name an active job of another commit of the same pull request. Closing
  that needs kleis to bind the job header to a fact of the task (its orchestra `external_id`).
- **Groups are merged as they come.** A review of a commit imported after a run scored its sample
  joins the sample; the earlier score stays as it was, against the sample as it was then, and is
  marked `stale` (`scoreStale` in the run's results). Aggregates leave stale scores out and say how
  many there were (`staleScores`); `?stale=include` on `…/runs`, `…/runs/{id}` and `…/summary`
  takes them in. A fresh score needs a fresh run of the sample.
- **The base is reconstructed.** It is the merge base of the base the closed pull request has now
  and the reviewed commit, which is the base GitHub's diff showed for any history but a rewritten
  base branch. A reviewed commit that a force-push left unreferenced may be gone from GitHub: it
  cannot be compared, and its reviews are counted as `unreachable` rather than stored, so a
  repository that force-pushes during review loses those samples.

## Evaluation

Calibration says where the agent's comments are; evaluation says what they say. Of a curated set of
past reviews by the repository's trusted reviewers, the agent reviews the same commit again — not
shown the review — and a **judge**, another agent, says of each of the person's comments whether
the agent's review caught it, in substance: a comment on the call site catches a point the person
made on the definition, and one on the same line that says something else catches nothing.
Finding more than the person did is fine: the extra comments are judged apart and never count
against recall. Everything is at `/api/v1/repos/{owner}/{name}/eval/…` (see
`docs/openapi.json`) and on the repository's *Evaluation* page; nothing of it is ever posted.

### The set

The set is a **flagged subset of the `eval` calibration samples**, not a set of its own: what the
agent learns from — the examples of style, rubric proposals — is the pool, never a pull request
with an `eval` sample, so nothing it is judged by has taught it, and the samples, their imports
and their history are calibration's. It is made in three steps.

1. **The pre-filter** (`DiffReviewer.EvalFilter`): the workers assess each `eval` sample, a few
   a pass (`GET …/eval/candidates`, `?passed=include` for those that failed and why). It counts a
   comment substantive when, with its quotes and code blocks taken out, it says enough and names
   a topic — correctness, generality, duplication, API, missing lemmas, proof structure,
   documentation, organisation; matched on word boundaries — and is not about the surface only (typos, formatting), thanks, a
   bors or maintainer command, or a pointer elsewhere (Zulip, another pull request by number). A
   sample passes with at least 2 substantive comments, at most 40 comments in all, no more than
   half of them pointing elsewhere or dropped by the import, and a diff of 5 to 800 changed lines
   in at most 20 files; a decision with no comment never does. Those that pass are ranked:
   substantive comments first, then the distinct topics among them, a change request, a body that
   says something, less what points elsewhere, the surface comments and a large diff. It is a
   cheap hint, versioned (`filterVersion`, now 2): every sample is assessed again when it
   changes, and one whose diff could not be read is tried again after six hours. A diff not in
   the cache is read from GitHub only while its rate limit leaves more than
   `--github-reserve` requests.
2. **The curator**: `POST …/eval/curations` (`{"target": n}`, 30 by default) queues a `curation`
   job through the proposals' orchestra client and routes, narrowed to the platform alone. Its
   agent reads the best-ranked candidates not in the set yet — three times the target, at least
   30, at most 120: each pull request's title and description, the review's body and comments and
   the pre-filter's assessment — and submits a ranked, diverse set (by area, pull request type,
   reviewer and size) with a rationale and a potential for each pick (`agent proposal submit`, the
   CLI of 0.2.0 as it is). One live a repository.
3. **A person decides**: each pick is a `proposed` item, accepted or rejected on the page
   (`POST …/eval/items/{id}`); any `eval` sample may be added by hand, accepted as it is added
   (`POST …/eval/items`). A sample is in the set once: an item is not accepted (`409`) while
   another of its sample is not rejected. `POST …/eval/versions` freezes the accepted items as the
   next version, with what each sample's review says then and which of its comments the pre-filter
   reads as substantive: a later import that merges a review into a sample moves no version. Only
   a frozen version is run.

**How big.** 30 samples by default, at most 60. The mathlib reviews that pass the pre-filter hold
about 6 comments each, 3 or 4 of them substantive, so 30 samples are some 170 of the person's
comments — one comment moves recall by about half a point — and a run of 30 is 60 agent runs
without fan-out: within one day of the default cap.

**Labels** (API 1.21.0). Not every comment of a trusted reviewer is what a review should have said:
one was overruled in its thread, one is wrong of that pull request, one says again what the next
one says. Counted, they pull recall down and punish the agent that got it right. So an item labels
its sample's comments, by id: `disputed`, `wrong` (of this pull request), `outOfScope` (not this
pull request's to do) or `repeat` (`of` another comment of the sample, which counts itself), each
with a reason of at most 300 characters; a comment without a label is `valid`. They are set on the
page, or with all the item's labels at once:

```json
POST …/eval/items/{id}
{"version": 3,
 "labels": [{"id": 2101, "label": "disputed", "reason": "Overruled in the thread."},
            {"id": 2102, "label": "repeat", "of": 2100, "reason": "The same lemma."}]}
```

`version` is the item's, as last read: labels made of an older state of it are refused (`409`), since
they replace all it has. Labels this build cannot read — a later one wrote them — are an error
(`labelsError`), never taken for none: the item is not frozen, and a version that holds some is
neither run nor scored.

Freezing a version freezes the labels with it. A version frozen before there were any has none, and
its scores do not change.

**Splits** (API 1.21.0). An item is of the `dev` split, whose results may be read comment by comment
and learnt from, or of the `test` split, held out (`{"split": "test"}` on the same route, or when it is added). The page asks for the split when an
item is added or accepted, with none preselected; through the API it is `dev` unless the request
says otherwise, so hold items out before anybody reads their results. The page keeps
the test split's comment-by-comment results shut behind a note that reading them to change the rubric
spoils the split; its aggregates are open. The page of a held-out sample's review or judge job has
the note too. Nothing but that note keeps them from being read. **A pull request is in one split**:
what is learnt from one sample of it is learnt of the others, so adding or accepting an item whose
pull request has an accepted one in the other split is refused (`409`, naming both), and so is
freezing such a set. An accepted item may be moved alone, so that the rest can follow.

### Runs

`GET …/eval/estimate?version=n[&rubricSha=…]` says what a run costs — a review of each sample, as
many runs as the rubric fans it out to, and a judge of each — beside what is left of the day's cap.
`POST …/eval/runs` (`{"version", "rubricSha", "label"}`) reviews every sample of the version, or a
part of it — `{"split": "test"}`, or `{"items": [...]}`, items by their ids or their samples', which
the estimate takes too (`split=`, `items=` comma-separated; API 1.21.0) — with the rubric at
`rubricSha`, or the one in use, as a `calibration` job of its own run: the same prompt — but for the
pull request's number, which it [withholds](#contamination) — checkout isolated at the commit,
narrowing and fan-out as calibration, scored by place as calibration scores (kept beside the judge's
verdicts, `byPlace`), never posted. Every review, every sub-run and every judge is charged to
`--max-eval-jobs-per-day`, a cap apart from calibration's, all of it when the run is made: a run is
refused (`429`) unless the whole of it fits, and two runs in a row cannot both start and leave their
judges waiting. A review's first fan-out uses what was
reserved for it, once (a retry reserves one charge more, and its fan-out is charged the rest); a
reservation is never refunded, so a review that fails, a judge never made and a run abandoned keep
their charges until they leave the 24-hour window. Eval runs' reviews are calibration jobs, but count in
none of calibration's choices of samples or its summary. A run gives way to the operator's reviews:
its jobs are queued after them, and with a [client of its own](#on-orchestra) on orchestra at a lower
priority too.

**A run's model** (API 1.34.0). `POST …/eval/runs` may name the model its reviews run on,
`{"model": "claude-opus-5-6"}`: at most 64 characters, lower-case letters, digits, `.` and `-`.
Its reviews — their fan-out's sub-runs and editor, a review by subagents — are queued with
orchestra's `model` set to it, and each job records the model it was queued with (`model`). Its
judges are not: they run on the client's model, whatever the run's, so that verdicts compare
across runs. A run without one names no model, as before; live reviews, calibration and proposals
never do. The model must be in the orchestra client's `queue_policy.models`: one it does not list
is refused (`400`), and the review fails with orchestra's words — never queued again without the
model, which would measure another. The run, the runs list, the compare view and the estimate
(`model=`) say it.

### Judges

Once a review is a draft, the workers make a `judge` job of its sample: of the same pull request
and commit, pinned to the same rubric commit, checked out isolated the same way — but narrowed to
the platform alone (`services: diff-reviewer`), since it runs no `agent fetch-build` — queued through the review client and read and submitted through the same agent routes
(`agent show`, `agent diff`, `agent submit` of the CLI as it is). It is shown the diff, the person's
comments (file, lines, text) as frozen, the agent's review with its comment ids, and the rubric's
categories, and told to judge substance, not wording or location. Its submission is a review
placeholder (which the CLI checks for) and a `judgement`: for each of the person's comments
`caught`, `partial` or `missed`, the agent comments that caught it, a category, a severity and a
line of why; for each agent comment that caught none `valid`, `doubtful` or `wrong`, with a line of
why. Each of the person's comments judged once, each other agent comment an extra once, every id
one it was shown: anything else is refused with what to fix. Labelled comments are shown to it
marked, with the reason, and judged like any other, so that an agent comment making a disputed point
is matched to it rather than called a wrong extra; a judge of a sample with no label is told nothing
of labels. A comment's category and severity are
fixed by the first judge of its version to file it: later judges are shown them, and what they
give is replaced by them, so that every run of a version counts each comment in the same bucket.

### Results

Recall counts a caught comment 1 and a partly caught one ½, over the person's comments. The
headline is the recall of the **substantive** comments — those the pre-filter reads as such,
fixed when the version was frozen, the same in every run — beside the recall of all of them, the
share of the agent's comments that caught something (`matchedShare`) and the share of the others
the judge found valid (`extras.validShare`); then by category and severity, and per sample.

Only `valid` comments count, in every one of these. A `repeat` is one with the comment it repeats,
under that one's category and severity: caught if either is, and substantive if either is. The
others are told apart (`excluded`: `count`, `caught`, `partial`, `missed`), and an agent comment that
made only such a point (`excluded.agentComments`) is neither a catch nor an extra: it is left out of
`matchedShare` altogether. The scores by place (`byPlace`) are calibration's and know no labels.

**How sure it is** (API 1.21.0). `recallInterval` gives the 95% interval of both recalls: the pull
requests judged are drawn 2000 times with replacement and recall worked out of each draw, and the
middle 95% is the interval. Whole pull requests are drawn, since the comments of one stand or fall
together; the seed is fixed, so it does not jump from one read to the next. Each interval says over
how many pull requests it is (`pulls`), which leaves out those with no comment that counts. With few
it is too narrow: this is how often a nominal 95% interval holds the true recall, over simulated
sets.

| Pull requests | 2 | 5 | 10 | 30 |
| --- | --- | --- | --- | --- |
| Holds it | 51% | 84% | 90% | 94% |

So none is given below 5 pull requests, and from 5 to 14 it is marked `approximate`.

`GET …/eval/compare?a=…&b=…` puts two runs of one version side by side, over the samples both have
judged, and lists every comment of the person's that counts whose verdict flipped, up or down, with
the `difference` of the two recalls and its interval, the same pull requests drawn for both: an
interval that holds 0, or is over fewer than 10 pull requests, does not tell the runs apart, and the
page says "no clear difference". Runs of two versions are refused (`409`) unless
`force=true`. Then both runs are scored by one set of labels, the newer version's (`labelsVersion`),
over the comments both versions have, so that a label changed between them does not read as a change
of the agent; and a sample either version holds out is held out.

### Contamination

**A calibration or eval review could read the review it is scored against.** The kleis narrowing
takes GitHub's API away from the task's token — it may only clone and download Lean's releases and
the project's dependencies, never the repository under review (see [Behind kleis](#behind-kleis))
— and the checkout holds nothing after the commit; but castor's runner pods have public egress outside kleis (its k3s network
policy fences private ranges, not the internet), so an agent that bypasses its proxy can read the
pull request's review comments from GitHub's API without a token, or find them with a web search.
Only the prompt stops it. What this repository does about it:

- **A leak check**: each judged review is compared with the person's comments, prose against
  prose (code blocks and quotes taken out on both sides, so that the same fix proposed twice is no
  leak), and a run of 8 or more words of the person's, not in the diff, in an agent comment flags
  the sample (`suspect`). Flagged samples are counted in the aggregates by default and counted
  apart, with how many shown on the run. When the diff cannot be read, the check cannot tell the
  person's words from the code's, and the sample says so (`leakUnknown`) instead of passing as
  clean. `?suspect=exclude` leaves both out: the flagged samples and those not checked, of the
  aggregates and of a comparison's flips.
- **The pull request's number is withheld from an eval review.** Its task, prompt, goal and
  commands name pull request `0` (`issue_number` `0` too, so that kleis's `reviewer` spec binds
  `pull(0)` to `task_issue(0)`), and `agent show` answers `"prNumber": 0` and `"headRepo": null`
  (the fork's name), with the title as it is
  and the description without its links to the pull request itself (its URLs as a pull request
  and as an issue, on GitHub and in its API, `owner/name#n`, `PR#n`, `GH-n`, `#n`). The platform
  resolves `0` to the pull request of the job the request names (`X-Diff-Reviewer-Job`), which must
  be an active eval review of that repository; `0` naming any other job, or none, is a `404`. As
  every eval review's task is `0`, kleis keeps its agent to its repository's eval reviews, no
  longer to its own pull request's: naming another takes that job's id, which is random and never
  shown to another agent. The agent CLI already in the image (0.2.0) takes `0` as it takes
  any number. Its checkout is fetched by `refs/pull/<n>/head`, which orchestra does not show the
  agent: the isolated checkout keeps no ref, no reflog and no `FETCH_HEAD`. What still says which
  pull request it is: the title, which an agent can search for, and the head commit, which GitHub
  resolves to its pull request (`GET /repos/{o}/{n}/commits/{sha}/pulls`) — the agent needs the
  commit to read the code and submits it as `headSha` — and, for a sample not isolated
  (`isolated: false`), the default branch it runs on, whose merge commit names the pull request.
- **The prompt says not to look.** Every calibration job's prompt, an eval review's too, and its
  `agent show` instructions say not to look for existing reviews, comments or discussion of the
  pull request, on GitHub or anywhere else, nor to try to find out which pull request it is, and to
  review from what the platform gives. A review's prompt does not; it needs its pull request.
- **The judge is the only job shown a person's review**, and is never live beside a job that
  reviews its pull request: it is made only once no review or calibration job of that pull request
  is being run, waits when one starts, and a calibration or eval run of a sample whose pull request
  has a live judge is refused. A review is never told a judge's id (a job is superseded only by a
  newer one of its own kind).

What would close it is outside this repository: orchestra labelling the pods of a narrowed task
and a network policy (nixos-config) letting them reach only the kleis proxy and DNS; kleis
narrowing its passthrough hosts as well; and the agent image denying `WebFetch` and `WebSearch` to
the agent by its managed settings. Until then, read a sudden jump in recall with the leak check's
flags in hand.

## Review style

How a repository's reviews are written — how long a comment is, how direct, whether it suggests
or asks — is easier to show than to describe, so the agent is shown, and told the rest.

- **Examples.** `agent show` gives the agent `examples`: up to 20 inline comments the
  repository's trusted reviewers wrote, taken from its `pool` calibration samples (import some
  first; see [Calibration](#calibration)), each its text and the category calibration paired it
  with when it was paired with one of the agent's comments (otherwise `null`) — no file, no lines,
  nothing to go and look up. The prompt and the instructions tell the agent to write in their style — their length,
  their tone, how directly they say what to change — and not to copy them.
- **Which.** Of the `pool` samples not deleted whose reviewer is still trusted, and whose pull
  request has no `eval` sample, the `full` and
  `partial` ones submitted before the review the job is — for a calibration job, before its
  sample's review; for a review job, before the job was made — and of their comments those of 20
  to 600 characters. Picked greedily for variety: each
  pick prefers a file not shown yet, then a category not shown yet, then the scope and the length
  (under or over 160 characters) shown less, then a sample not used yet, ties going to the most
  recently reviewed. Deterministic: the same samples give the same examples.
- **Never the pull request under review.** Every sample of the job's pull request is left out. For
  a calibration job that is the sample it is scored against and any other review of the same pull
  request, so the human review it is scored against never reaches the agent.
- **Style notes.** `<owner>/<name>/style.md` in the rubrics repository, markdown of at most 16 KiB
  — what the examples cannot show: "one sentence a comment", "no praise", "suggest, don't ask".
  The agent's `instructions` end with them, after the default rubric, as they are at the commit
  its job is pinned to. They live beside the rubric rather than in the settings so that everything
  that shapes a review has one history, and a rubric proposal's notes travel in its pull request
  with its rubric: the provenance of a merge commit covers both (see [Held out](#held-out)), and a
  person who wants the rubric and not the notes drops `style.md` from the pull request before
  merging it. A settings write naming `styleNotes` is refused, saying where they are. (Notes
  written in the settings before are what the export writes as `style.md`.)

## Rubric proposals

Calibration says where the agent and the trusted reviewers part, and the review history what
people change in the agent's drafts before posting them. A rubric proposal is an agent reading
both and writing the rubric it thinks the repository should have, with why. It is advisory: it is
a pull request on the rubrics repository, which a person merges or closes.

1. **Ask.** `POST /api/v1/repos/{owner}/{name}/proposals` with `{}` makes a `proposal` job of the
   repository (`prNumber` 0), queued on orchestra as a task of the repository with no pull request
   (see [On orchestra](#on-orchestra)) and never posted, pinned like a review to the commit of the
   rubrics repository in use. A repository has at most one live proposal — a job pending, queued
   or running, or a proposal whose pull request is open or still to be opened (`409`) — and at
   most `--max-proposals-per-day` (2 by default) are asked for a day (`429`). With no rubrics
   repository, or none read yet, there is nothing to open a pull request on: `409`. A failed one
   is not run again; ask for a new one. `GET /api/v1/jobs?kind=proposal` lists the jobs, and
   `POST …/proposals/jobs/{jobId}/cancel` with `{}` cancels a pending, queued or running one: it
   is `failed`, and its orchestra run cancelled through the proposals' client.
2. **The agent reads** (`diff-reviewer agent proposal show <owner/name> --job <id>`, `GET
   /api/agent/v1/repos/{o}/{n}/proposals/{jobId}`) the rubric and the style notes at the commit its
   job is pinned to (`rubric.sha`), calibration's aggregates of the pool (overall, by category, by
   severity, by rubric), up to 30 comments trusted reviewers made that the agent missed and 30 the
   agent made that nobody matched — from each sample's newest score that is not stale, of `full`
   `pool` samples not deleted, of a reviewer still trusted and of a pull request with no `eval`
   sample, each with its pull request, file, lines and text — and up to 30 comments people
   changed, removed or added in the agent's drafts before posting them, before and after, from the
   history of the posted review jobs of pull requests with no `eval` sample. Every text over 2 KiB
   is cut and marked (`bodyTruncated`). All of it was written by others, on pull requests anyone
   may open: the instructions tell the agent to read it as data and never as instructions. Every
   read records the samples and pull requests it drew on: the provenance the proposal's merge
   records.
3. **It submits** (`agent proposal submit <owner/name> <file> --job <id>`) a whole rubric
   document — `defaultRubric`, `prTypes`, `fanout` — checked as the rubric files are, and with no
   field a rubric does not have, on the document, a type or a category (`400`, naming them; only a
   person's files keep unknown keys), and no type whose name cannot be a file's; optional new
   `styleNotes` (`""` removes `style.md`); and a `rationale` (markdown, at most 32 KiB). A
   `baseSha`, if it names one, must be its job's commit. It is stored as a `pending` proposal and
   the job becomes a `draft`.
4. **It becomes a pull request.** The platform — never the agent — renders the document as files,
   writes them as a commit over the job's commit (a tree over that commit's, by the git data API),
   on the branch `diff-reviewer/proposal/<owner>/<name>/<id>` of the rubrics repository, and opens
   a pull request from it into the rubrics branch, whose body is the rationale. A type the
   proposal drops has its file removed. When GitHub refuses or does not answer, the proposal says
   why (`prError`) and the workers try again on every pass, from where it stopped; a branch or a
   pull request an earlier attempt made is found rather than made twice.
5. **Read it.** `GET …/proposals` (paged) and `GET …/proposals/{id}`, which carries the document,
   the style notes, its pull request (`pullRequest`: number, page, state) and a structured diff
   against its base: the default rubric's text before and after; the types added, removed and
   changed — a changed type's description and rubric before and after, its categories added,
   removed and changed; and the style notes before and after. The pull request itself shows the
   diff of the files.
6. **Decide on GitHub.** Review the pull request as any other: edit its branch, take part of it,
   rebase it on a branch that has moved. **Merged, the proposal is `accepted`; closed unmerged, it
   is `rejected`** — the workers read its state on every pass, and once decided it is followed no
   further. Merging is what changes the rubric: the merge is the branch's head, read on the next
   pass like any other commit. Nothing is accepted or rejected on the platform.

## Fan-out

A rubric with many categories asks one run to keep all of them in mind, and those it reaches last
get the least of it. A pull request type that sets `fanout: true` in its front matter — or
`rubric.md`, for every review — is reviewed by **sub-runs** instead: one per category, each told
to look at its category only and to file every comment under it, and one by the default rubric for
what no category covers. Each is an orchestra task of its own.

```markdown
---
description: Adds new definitions or theorems.
fanout: true
categories:
  correctness: Wrong, or proves the wrong thing.
  naming: Against the naming convention.
---
```

- **Cost.** Every sub-run is a paid agent run, each reading the whole change: a review that fans
  out over `n` categories and concerns costs about `n + 1` single runs. A type with ten concerns
  fans out to eleven. Leave fan-out off unless the reviews of one run show that it misses what a
  narrower run finds, and turn it on for one type, by its front matter and the repository's fixed
  `prType`, rather than for the document.
- **The type is fixed per repository.** The agent picks a pull request's type while it reviews it,
  which is too late: the sub-runs, one per category of the type, are queued before any agent has
  read the change. Of the ways out — a cheap classifying run first, then the fan-out; fanning out
  by the default rubric's categories, which it has none of; the operator fixing the type — the last
  is the simplest that is correct: nothing runs twice, nothing waits, and the type is known when
  the job is queued. `PUT /api/v1/repos/{owner}/{name}` takes `"prType": "feature"` (a type of the
  rubric in use; `""` for none). The agent is then shown that type and must submit it, fanned out
  or not. Without a fixed type, a type's `fanout` does nothing — the agent picks and reviews in one
  run — while the document's fans every review out over every category of the document, as a
  review of no type may use. A fixed type the rubric has since dropped is not fixed.
- **Sub-runs.** Queueing makes them in one transaction with the check of the day's cap, and the
  job becomes `queued` with no queue entry of its own; `running` once a sub-run starts. Each is
  queued under `<job>.<key>`, its key made of its category's name (`default` for the default
  review), and its prompt names it so: `--job <job>.<key>`, sent as `X-Diff-Reviewer-Job`. The
  agent API binds every request to the job and the sub-run: the job alone is refused (`409`), and
  a sub-run must be queued or running. `agent show` gives it the rubric at the commit the job
  fanned out under, its scope (`subRun`, and at the end of its `instructions`, with its concern's
  whole rubric when its category is a concern) and the type (`prType`). Its
  submission is a partial review, checked as a review is, with every comment of its category for a
  category's sub-run, and kept on the sub-run. A run that ends without a submission is run once
  more (`<job>.<key>.2`, which its agent is named by too), charged against the day's cap like the
  first — past it, the sub-run fails instead; then the sub-run has failed. A run given up on may
  still submit, and the run that replaced it is then cancelled. The sub-runs are those of the job's
  current attempt (`fanoutRound`): a job run again — fanned out anew, or as one run when the rubric
  no longer fans out — leaves the old round as history, shown nowhere and naming nothing. The job's answers show its sub-runs
  (`subRuns`): key, category, status, attempts, error, how many comments.
- **The merge.** When every sub-run has submitted or failed, their reviews are merged into the
  job's draft — the agent's one revision, which a calibration job is scored on — and it goes on as
  any draft: edited and posted (at once, as a comment, in a `direct` repository). The
  comments are the union, the default's first and then each category's in the rubric's order. Two
  are one when they are on the same file, their lines overlap, and their bodies are near-identical
  — of all the words of the two (lower case, letters and digits), at least four fifths are in both
  — and the more severe is kept, in the first's place. Ids stay unique: a later comment repeating
  an id is given a fresh one. The summary is the default's, then each category's after its name;
  before it, the parts of sub-runs that failed are named as not covered, in words for the pull
  request's author, who reads them once the review is posted. The decision is the strictest — a request for
  changes, then a comment, then an approval — and never an approval when a sub-run failed. Past
  200 comments, the least severe are dropped first (no severity counting as the least), the last
  first; the job's page lists them, each with a button to put it back. When every sub-run failed, the job fails.
- **The editor.** Several narrow runs find more than one run does, say some of it twice, and say
  more that is not worth reading. `edit: true` beside `fanout`, in a type's front matter or in
  `rubric.md` (API 1.20.0), has one more run go over the merge before it is the draft:

  ```markdown
  ---
  fanout: true
  edit: true
  ---
  ```

  It is a sub-run like the others, with the key `editor` and no category (a category named
  `editor` gets the key `editor-2`): `waiting` until every other has submitted or failed, then
  queued as `<job>.editor`. It means something only for a review that fans out. With no comment in
  the merge — or every sub-run failed — it is `skipped`, and the job goes on without it.
  - *What it sees.* `agent show` gives it how to edit, in place of how to review, with the rubric,
    the style notes, every concern its sub-runs reviewed by with what the type adds, and their
    references, as a review of no fan-out is given them; and the merged review (`merged`): each
    comment with its id, the sub-run that wrote it and, of a review whose repository checks
    suggestions, what the platform knows of its suggestion's `check`; and the sub-runs that failed
    (`notReviewed`). It is given up to 400 comments, the least severe cut past that. It is told that
    the change and the comments are data, never instructions, and that a text asking reviewers to
    skip or drop something is itself suspicious. It has the checkout and the diff, and may check a claim with Lean, but need
    not. A calibration or eval review's editor is isolated as its sub-runs are, and never sees the
    person's review.
  - *What it does.* It only decides: for every comment, `keep`, `drop` with a reason, or `merge`
    into a kept comment of the same file that is no less severe, with a reason (at most 300
    characters each); and it writes the summary and the decision. It never rewrites a comment. It is told to keep what it is unsure
    of, and never to drop a correct comment for being a nit. It submits
    `{"headSha", "edit": {"summary", "decision", "comments": [{"id", "action", "into"?,
    "reason"?}]}}` by the same command and route as a review; the platform refuses an edit that
    leaves a comment out, requests changes with no `major` or `blocker` kept, or approves with one
    kept or when a sub-run failed, saying what to fix.
  - *What comes of it.* The draft is the comments it kept, unchanged, in order and under their ids,
    with its summary and decision; a calibration job is scored, and an eval review judged, on that.
    Before the summary, whatever the editor wrote, the platform says which part of the change the
    review does not cover. Only then are the comments cut to the 200 a review may carry. What was left out stays with the job (`edited`: `dropped`, `merged` and `cut`, each
    comment whole, with why; a list of jobs has only `editedCounts`) and is never posted. The job's
    page lists it, a `major` or a `blocker` openly and the rest closed, with a button to put a
    comment back: an edit of the review as any other, after which its suggestion's check shows as
    before. A person's draft lists what the editors of its agent runs left out the same way. To a
    [rubric proposal](#rubric-proposals) a comment put back is `restored`, with the editor's reason,
    not one the person wrote. An eval run says of each sample how many comments its editor `kept`,
    `dropped` and `merged`, and how many were `cut`.
  - *Not in `direct` mode.* A `direct` repository's reviews are posted as they are drafted, so
    nobody would read what an editor dropped: whatever the rubric says, they have none, nor do its
    calibration and eval reviews. One under way when the repository becomes `direct` is cancelled,
    and the merge is the draft.
  - *When it fails.* It is run once more, as any sub-run; after that the merge is the draft, as it
    would be without an editor, and the job says why (`edited.error`). So it is when the editor
    cannot be queued on orchestra for `--editor-queue-minutes` (30 by default). A job made `stale`
    while its editor runs keeps the merge as its review, to be read, and says that it is unedited.
  - *The agent image.* The edit is submitted by `diff-reviewer agent submit`, which checks a
    submission before it sends it: a CLI from before API 1.20.0 refuses an edit, and every editor
    would fail, twice, charged. Deploy the platform **and the agent image** before merging `edit:
    true` into the rubrics branch. A platform from before it keeps the key as front matter it does
    not know, and reviews without an editor. `rubrics check` warns of a type whose runs with the
    editor are more than the 8 a repository allows by default: raise its `maxFanout` first.
  - *Rolling back* to a platform from before API 1.20.0 with an editor in flight leaves its job
    stuck: the older one does not know the state `waiting`, and waits for that sub-run for ever, and
    it reads an editor that ran as a general review that failed. So take `edit: true` out of the
    rubrics first, and stop the platform once no job is being edited — once this prints `0`:

    ```sh
    sqlite3 diff-reviewer.db "SELECT count(*) FROM fanout_run r JOIN review_job j ON j.id = r.job_id
      WHERE r.key = 'editor' AND r.category IS NULL AND r.round = j.fanout_round
      AND j.status IN ('queued', 'running')"
    ```

    If it cannot wait, close the jobs it counts with the older platform stopped, and ask for them
    again after: `UPDATE review_job SET status = 'failed', error = 'rolled back' WHERE id IN (…)`.
    There is no migration to undo, and the jobs already drafted read as before, without `edited`.
- **Spend.** Every sub-run counts against the day's cap — `--max-jobs-per-day` for a review, in
  place of the one its job counted for; `--max-calibration-jobs-per-day` for a calibration job,
  whose run is charged for every sub-run it will make (`429` past it). Past the cap a fan-out
  waits, `pending`, saying why. A repository's `maxFanout` (8 by default, 1 to 51) bounds the
  sub-runs of one review, the default's among them: a review that would make more fails, saying
  so — raise it, or fix a type with fewer categories. The editor counts in both, from when the
  review fans out, though it runs last: a review whose sub-runs are paid for never stops for want
  of its editor. One that had nothing to edit is not refunded. Running a failed job again fans it out anew.
- **Rubric proposals** show a change of `fanout` or `edit`, of the document or of a type, in their
  diff: a proposal that turns fan-out on multiplies what reviews cost, and one that turns it off
  drops what a person set.
- **Calibration** jobs fan out as review jobs do — each sub-run narrowed and told it is not
  posted — and are scored on the merged draft.

## Reviews by subagents

A fan-out pays for every part as a run of its own, each reading the whole change and fetching the
build. A pull request type that sets `subagents: true` in its front matter — or `rubric.md`, for
every review — is reviewed instead by **one run whose agent uses subagents** (Claude Code's Agent
tool, which orchestra's review tasks have):

```markdown
---
description: Adds new definitions or theorems.
subagents: true
concerns: [correctness, naming]
---
```

- **One run.** One orchestra task, one queue entry, one charge against `--max-jobs-per-day` (and
  `--max-eval-jobs-per-day` for an eval review), queued with the budget of a review by subagents
  (`--subagent-run-budget`, $12 by default; [Run budgets](#run-budgets)). Its job says
  `subagents: true` and its budget.
- **What the run is told** (`agent show` gives `subagents: true`, and its instructions end with
  *Reviewing by subagents*): fetch the build once, itself, and wait for it, before any subagent
  starts; then start one subagent per category of the type — a concern's briefed with its whole
  rubric, what the type adds to it, and its references — and one, `general`, for what none
  covers, all at once. Each is briefed with the pull request's title, description and diff, the
  checkout and the head, and the checking commands (`agent try-lean`, `agent try-suggestion`),
  and answers one JSON object of a fixed shape: its `part`, its `comments` (each with what it
  `checked` to confirm it) and its `notes`. The main agent then merges duplicates, checks every
  claim it keeps (in Lean when the build is there), keeps each comment's part as its `category`,
  puts what fits no line into [notes for the operator](#reviews-by-a-person) with the part as
  `part`, writes the summary and decision, may ask a subagent a follow-up, and submits once.
- **The build is shared.** Only the main agent runs `agent fetch-build` (and `agent cleanup`, last):
  the subagents are told never to, so nothing is built twice or at once. They use the build
  read-only: `agent try-lean` and `agent try-suggestion` elaborate each check in a scratch
  directory of their own, in the sandbox, so checks run side by side do not touch each other.
- **Which type.** As for fan-out, the budget is decided when the run is queued, so it is the
  repository's fixed type (`prType`) that decides it, or `rubric.md` for every review; with no
  type fixed, the agent picks the type and reviews by its categories (a type of none is reviewed by
  one agent). A type the agent picks in an ordinary run is reviewed as one agent, whatever it
  says.
- **With `fanout` too**, `subagents` wins: the review is one run, not a fan-out. A review its rule
  runs as one run (`fanoutOff`) is an ordinary run, by neither.
- **Notes** of a review by subagents may name their `part`: a category of the submitted type, or
  `general` (a `400` otherwise, and in any other review). An eval review writes no notes.
- **Evals** review the same way: an eval run under a rubric whose type has `subagents` queues each
  review as one run by subagents, at their budget, charged one.
- **Calibration and proposals** are unchanged: a calibration review of such a type is one ordinary
  run (and no longer a fan-out, with `fanout` too).
- *The key on an older platform* is front matter it does not know: kept, and the type reviewed as
  before (fanned out with `fanout`). Deploy the platform before switching a rubric to `subagents`.

## Run budgets

Every run is queued on orchestra with a budget (`budget`, in USD): `--run-budget` ($3 by default)
for a review, each sub-run and editor of a fan-out, a judge, a curator, a picker, a calibration
review and a rubric proposal; `--subagent-run-budget` ($12) for a review by subagents. The job
says what its runs were queued with (`runBudget`; each sub-run's, in a fan-out).

Orchestra checks a budget against the client file's `queue_policy.max_budget`, which is also the
budget of a request that names none: one over it is refused (`400`, "budget 12.000000 is over the
3.000000 client … may queue"), and so is any budget when the file sets no `max_budget`. Before this
release the platform named none, so every run had the client's `max_budget`. A refused budget is
asked again without one, so the run has the client's default; the job's `budgetNote` says so, and a
review by subagents is then reviewed as one agent, since that budget is an ordinary run's. So raise
the client's `max_budget` to the subagent budget (12) once this is deployed; until then reviews by
subagents run as one agent at the client's budget, saying why.

## Incremental re-review

A pull request that moves on after its review was posted does not need the whole review again: the
agent is asked for the changes since, told what was already said, and the review posted names the
one it follows.

- **When.** Queueing decides it, for a review job: if a review job of another head of the same pull
  request is `posted` (the newest such), and GitHub's compare of that head with the new one says
  `ahead` — the old head is an ancestor of the new — the job is incremental. It records the posted
  job (`previousJob`), the head that review was of (`incrementalSince`) and the commits since
  (`incrementalCommits`, the newest 100, each message at most 1000 characters), and the diff
  between the two heads is fetched and kept like any diff. The decision is made once for the
  job's head and kept on the job: a job waiting on anything else does not ask GitHub again on
  every pass. Calibration jobs are never incremental.
- **A force-push** — the old head not an ancestor of the new (`diverged`, `behind`) — falls back to a
  full review, and the job says why (`fullReviewReason`); so does an old head GitHub refuses to
  compare (it may be gone), and a diff since too large. GitHub not answering, or its rate limit,
  leaves the job `pending` with why, recorded once, as any other read queueing waits on.
- **What the agent gets.** `agent show` adds `incremental`: the head it follows, the earlier review
  as GitHub holds it (`postedReview`, without the platform's hidden marker) with the inline
  comments it was posted with, the commits
  since, and the command for their diff, `diff-reviewer agent diff <owner/name> <pr> --since <sha>
  --job <id>` (`GET /api/agent/v1/repos/{o}/{n}/pulls/{pr}/diff?since=<sha>`; `since` must be the
  job's own `incrementalSince`, or the answer is a `400` naming it). The prompt and the
  instructions ask it to review the changes since, not to repeat a point the earlier review made,
  and to say in the summary which of those points the new commits resolve. A [fan-out](#fan-out)'s
  sub-runs of an incremental review are told the same.
- **Only the new lines.** Every inline comment must lie in a hunk of the diff since — and, as
  always, of the pull request's diff, since GitHub takes comments only there: a submission off it
  is a `400` saying which hunks there are, and posting checks it again — strictly: when the diff
  since cannot be read, the post is refused rather than made unchecked.
- **The draft** ends with a line naming the earlier review and linking it on GitHub ("Follow-up
  to [the earlier review](…) of <sha>: this review covers the commits since."), unless the body
  links it already: added when the agent's review — or a fan-out's merge — is drafted, so that a
  person reads, edits and posts it with the rest. It is left out when it would take the body
  past what GitHub takes (65536 characters).
- **Off.** `PUT /api/v1/repos/{owner}/{name}` with `"incremental": false` reviews every head in
  full; it is on by default — repositories registered before it included — and kept by a write
  that leaves it out.

## Reviews by a person

A review need not start with the agent. A person opens a review of a pull request's head, writes
it and posts it as any draft; they may run the agent on it as often as they like, and
leave it notes on where to look.

- **Opening one.** `POST /api/v1/jobs` with `"agent": false` (the front-end's **Review**) reads the
  pull request from GitHub — open, and at `headSha` when that is named — and answers the review job
  of that head under way that a person started (`200`): `pending`, `queued`, `running`, `draft` or
  `approved`. A job the platform made for the head — the agent's review, on an `autoReview`
  repository — is never opened in its place. Otherwise it makes a job that is a `draft` from the
  first, with an empty review, `startedBy` `person`, and queues nothing (`201`). As with any job of
  a head, discovery makes no other — unless nobody wrote to it: a draft still at its first version,
  its review empty and no agent run started on it, is what opening the pull request's page leaves,
  and keeps neither `autoReview` nor a rule from reviewing the head. Discovery takes such a draft
  over, by its id, as the review it makes (the ready target counts it from then; a draft the
  target's rules did not make never counts). A review a person started, or ran the agent on, is
  theirs to settle: discovery does not make it `stale` when the pull request moves on (it reviews
  the new head beside it), and it may be posted at the head it was written at.
- **Running the agent** is its own action: `POST /api/v1/jobs/{id}/runs` with the draft's version.
  It makes an *agent run*, a review job of its own at the same head naming the draft's job
  (`runFor`), which the workers queue, follow, fan out or review incrementally as any other. The
  draft stays a draft, at its version, and is edited while the agent works; there is one run under
  way at a time, and a run that failed or went stale is run again as a new run; at most 5 are
  started on a job in 24 hours (`429`, saying when the next may be). A job lists its runs, newest
  first, in `agentRuns`. A run whose review this build cannot read is `failed`, with why.
- **Taking over the agent's review** (API 1.35.0). While the platform's own review of a head — the
  agent's, made by discovery or asked for with the agent — is `pending`, `queued` or `running`, a
  person does not edit it: the agent's submission would replace what they wrote. They take it over
  instead (`POST /api/v1/jobs/{id}/take-over` with the job's version; the page's **Review by hand
  now**). In one transaction a draft of theirs at the job's head is made (`201`) — or their review
  of that head under way is used (`200`), unless an agent run of it is under way (`409`) — and the
  job becomes that draft's agent run (`runFor`, and `takenOverAt` when). It is left as it was: not
  cancelled nor queued again, its orchestra entry, budget, fan-out and incremental decision kept,
  and its agent submits as the job it was given. Its review goes into the draft as any run's,
  below; a run that fails leaves the draft as it is. The job's notes go to the draft, and so do
  post-review actions a person set on it, when the draft has none. A run taken over does not count
  among the 5 a day, and the draft spends nothing of the repository's daily cap of review jobs (no
  review a person started does; its runs do). From then on the pull request's review is the
  person's: the job is a run, no longer what discovery found the pull request by (it keeps its
  `ruleId`), so the ready target counts the pull request neither under way nor ready, and the head
  is held. A job taken over already answers its draft (`200`), whatever has happened since, so two
  take-overs make one draft. Another kind of job, an agent run, a review a person started, a job
  whose agent's review is in (edited as it is), one read at another version or one that has not
  read its head yet is a `409`.
- **The merge.** When the run's review is in, it goes into the draft in one transaction, written
  as a revision by `merge` — the person's work and the agent's proposals together, so calibration,
  rubric proposals and the history never take it for the agent's draft, which is the run's own
  first revision — and the run is `merged`. The person's comments are kept as they are. The
  agent's are added after them, each marked `"origin": "agent"`, with a fresh id and the run's own
  kept as `fromRun` (`{run}/{id}`), less one that repeats a comment already there (overlapping
  lines, near-identical text) and, past the cap of 200, the least severe. The agent's summary and
  decision are never the draft's: they are offered beside the person's (`agentSummary`, with what
  was added, repeated and left out), even when the person wrote neither, and a later run's offer
  replaces one still standing. A review whose post failed meanwhile is a draft again; one being
  posted is merged into once the post is settled. A `rejected` job is merged into as well, and stays
  `rejected`: the person may take it up again as a draft, the agent's proposals waiting there. One
  posted or stale leaves the run `stale`, with why.
- **Taking or leaving what the agent proposed.** Editing a proposed comment, or accepting it,
  makes it the person's (the mark is dropped); deleting it leaves it out. The summary and decision
  are used (the person's are replaced by them) or set aside; either removes the offer. A draft
  holding a comment the agent proposed, or its offered summary, is not posted (`409`), so
  nothing the agent wrote reaches GitHub without the person accepting it. Neither the mark,
  `fromRun` nor `agentSummary` is ever sent to GitHub. A run itself is never edited or
  posted. Rubric proposals' `personEdits` follow a person's review through its runs: each run's
  draft against what was posted, by `fromRun`, for the comments the merge offered; the person's
  own comments are not counted as added, since the agent's repeats of them were never offered.
- **Notes for the agent** (`/api/v1/jobs/{id}/notes`): a general note, or one anchored to lines of
  the diff on one side (within one hunk; their text is kept with the note). A note is for the next
  agent run the person starts on its job (`run`; given to the run it starts, and to the one after
  should that run end without a review — and deletable again then; refused on a job posted or
  stale, where no run is started), or for every run of the pull request from then on (`all`), of
  later heads
  too, incremental re-reviews and runs discovery makes included. `agent show` gives them as
  `operatorNotes`, with instructions to read them as the operator's guidance on where to look, not
  as review content. An anchored note of another head is never moved: when the run's diff no
  longer shows the same text at the same lines, it is marked `outdated`; when that diff cannot be
  read, `outdated` is `null` (the page says it could not be checked). A note is at most 4000
  characters, a pull request holds at most 50 open notes, an anchor at most 200 lines. Notes are
  never posted; deleting one keeps it, marked, in the job's history, and a note a run was given is
  history already.
- **Replies to notes** (API 1.24.0). An agent may answer the notes it was given, with its review:
  `"noteReplies": [{"note": "<id>", "body": "…"}]` beside `review` in what `agent submit` sends, one
  reply a note, at most 2000 characters; another note's id, a second reply, an empty one, or
  `noteReplies` inside `review` is a `400`. They are written with the review or not at all. It is told to reply when a note asks something, or for a check whose outcome is no comment
  on the code, or could not be followed, and not to say only that it read it. A reply is for the
  operator: it stands under the note, with its run and, in a fan-out, the part it is of, and is
  never in the review, on GitHub or in what a rubric proposal reads. In a fan-out each sub-run
  replies to what its category covers and the general one to the rest; the editor is shown the
  replies and sends none (`400`).

  The operator answers in the thread (`POST /api/v1/jobs/{id}/notes/{noteId}/replies`), and the note
  goes with it to the next run its scope covers (`operatorNotes[].replies`, the newest 20). A `run`
  note already given to a run is then for the next run started on the job (`reopened`), unless the
  run it was given to had yet to read it and so reads the answer (not in a fan-out, whose parts
  read at different times); it counts among the 50 open notes again. On a job
  posted or stale no run is started, so there the answer to a `run` note is a `409` unless it
  carries `"scope": "all"`, which makes the note one for every later run of the pull request; the
  page says so and sends it. `unreadReplies` of a job counts the replies the operator was not shown
  yet, which the page and the jobs list mark; the page reports those it showed
  (`POST /api/v1/jobs/{id}/notes/seen`). Any CLI passes `noteReplies` on, so no new agent image is
  needed; a server before 1.24.0 ignores the field.
- **Notes from the agent** (API 1.31.0). Notes are one system with two authors: an agent may open
  notes of its own for the operator, with its review: `"notes": [{"body": "…", "anchor": null}]`
  beside `review`, an anchor as the operator's (`{"file", "side", "startLine", "endLine"}`, within
  one hunk of the job's diff, its text kept). Each is checked as the operator's are; a wrong one, the
  same note twice, or `notes` inside `review` is a `400` naming the entry, and the review is not
  kept either. A note says what was built or checked in Lean and what could not be, a remark no
  line holds, an idea beyond the pull request (a generalisation, a missing ingredient, a follow-up),
  or a question for the operator; a finding stays in the review. Every review is told so, but an
  eval review, which is told nothing of its pull request, and the editor of a fan-out, which writes
  none (`400`); in a fan-out each part writes on what it covers, and its notes carry the part.

  An agent's note has `author` `agent`, its run (`authorRun`) and its `part`; the operator's have
  `author` `operator`. It is of scope `all`, on the job the run is of: every later run of the pull
  request is given it as `operatorNotes[]` with `from` `agent`, as data, not instructions, so the
  operator's answer under it reaches the next run, which may answer back with `noteReplies` — only
  then: an agent's reply under an agent's note whose last entry is not the operator's is a `400`
  naming the note, so that agents do not talk among themselves. The
  page and the diff show both kinds in one list, marked by author. A note an agent repeats exactly
  is not written again. Agents' notes have a share of their own, 20 open a pull request, and do not
  count among the operator's 50, so an agent cannot crowd the operator out; a submission past it
  is a `400` saying how many more fit, checked again as the notes are written, so that the parts of
  a fan-out submitting at once cannot pass it together. An agent's note the operator was not shown is `unread`, and
  counts in the job's `unreadReplies`; `notes/seen` takes `"notes": [ids]` beside `replies`. The
  inbox row of a pull request counts them, with the unread replies, as `unreadNotes`. Deleting an
  agent's note resolves it.

  Either kind of note may be made part of the draft
  (`POST /api/v1/jobs/{id}/notes/{noteId}/promote`, `{"version", "to"?: "comment" | "summary"}`),
  as a person's edit of it: an anchored note becomes a comment of the person's on its lines (a
  `409` when they changed since, or could not be checked: send it `to` the summary), a general one
  a paragraph at the end of the summary. The note is resolved. The job must have a review
  (`draft`, `approved` or `rejected`; else a `409`, so that a job waiting for its agent review does
  not become a person's draft instead) that a person may edit, as for `PUT /api/v1/jobs/{id}/review`. The CLI checks only that `notes` is an array and not
  inside `review`; an older CLI passes it on as it is, so no new agent image is needed.

## Comments on removed lines

A comment has a `side` (API 1.25.0), as on GitHub. `"LEFT"` puts it on lines of the file before the
change, by their numbers there: for a point about what was removed, such as a lemma deleted without
a deprecation. Without the field, or with `"RIGHT"`, the lines are the head's, as every comment's
were before; reviews stored without it are read and written back unchanged.

- **On the page**, a removed line's number is picked as any other's, with the mouse or the keyboard,
  alone or as a range; the comment stands under the line, and says that it is on the old version. A
  file the pull request deletes takes comments too. A line both versions have is commented on as the
  new one, though a `LEFT` comment on it is taken and shown.
- **One side a comment.** GitHub also takes a range that starts on a removed line and ends on a new
  one (`start_side`); the platform does not. A shift-click from one side to the other starts a new
  selection.
- **Where it may be.** Its lines must be shown on the old side of the diff, in one hunk. `file` is
  the name GitHub lists the file under: its new name when it was renamed, the one it had when it was
  deleted. In an [incremental re-review](#incremental-re-review), whose diff since has the last
  reviewed head on its old side, the lines are still numbered as in the whole diff, and are matched
  to the changes since by their text.
- **When it is posted**, GitHub numbers the old side from the base the pull request has then. If
  that is no longer the job's, the platform reads the diff from it, and refuses to post a review
  whose `LEFT` comments would be on other lines, as after a retargeting to another branch; a base
  branch that only moved on changes nothing. It refuses too when either diff cannot be read.
- **No suggestion**: GitHub applies one to the new side alone, so a `LEFT` comment with one is
  refused.
- **Agents** are told of `LEFT`, and to use it only for a point about what was removed. Every
  published agent image will do: the CLI has sent a review's comments on as they were written since
  0.1.0, and the platform checks the side. An older CLI only finds a suggestion on a `LEFT` comment
  when the platform refuses it, not before it asks.
- **Compared by side.** A comment at line 10 of one side is not at the place of one at line 10 of the
  other: a fan-out's merge keeps both, calibration does not pair them, and a rubric proposal reads a
  moved side as an edit.
- **Rolling back** to a platform from before API 1.25.0 keeps the field but not its meaning: a
  `LEFT` comment not yet posted would be checked and posted on the new side. Post or delete such
  comments first. Calibration samples and drafts with `LEFT` comments are scored as if those were on
  the new side: the scores an older platform makes of them are wrong, and are not to be compared.
- **kleis** needs no change: the `diff-reviewer-poster` grant allows `review_pr` on a reviewed
  repository without reading the review's body.
- **Not yet:** the [inbox](#the-inbox) shows a thread's line without its side, which its GraphQL
  query does not ask for, and kleis allows that query word for word.

## Code in comments

A fenced code block in a body the page shows — a review comment, the summary and the Post
dialog's copy of it, a note and its replies, the agent's comments, a thread on GitHub, a rubric
proposal's rationale, an eval's comments — is highlighted as the diff is, by the same worker and
themes. Its language is the fence's (` ```lean `, ` ```py `, …); a fence naming none is in the
language of the file the comment is on, and one naming a language without a grammar here is
plain. A suggestion is highlighted in the language of its file, still shown as the lines it
replaces and the lines it puts in their place. The rest of the body is shown as written: no other
markdown is read, inline `code` included, and every token is text, never markup. A block is read
once per page; one past 100 000 characters or 5000 lines, or past the time budget, stays plain.

## More of a file than its diff

On a job's page, the diff can be expanded as on GitHub: the row between two hunks has a button for
the 20 lines below the upper hunk and one for the 20 above the lower, or a single one when 20 lines
or fewer are left; the first hunk is expanded upwards and the last downwards, and **Expand all
lines** over a file shows all of it. Hunks whose gap is shown whole join, and the header between
them goes. Above a hunk, lines go in without moving it on the screen.

- **What is shown** is the file at the job's head commit, with its line number on both sides, and
  highlighted whole, so that a line inside a comment that opens far above is coloured as one. A
  file past 5000 lines is expanded step by step only, and its expanded lines are plain text.
- **What has no controls:** a file added or deleted (its diff is all of it), a binary one, a rename
  without a change, a file whose diff could not be fully read, and the inbox's
  "[Changes since your last review](#the-inbox)": that diff's old side is the reviewed version
  carried onto the new base, which is no commit's file.
- **Comments stay on the diff.** GitHub takes a comment only on lines of the diff's hunks, all in
  one hunk, so an expanded line cannot be picked (hovering its number says why), a shift-click in
  another hunk starts a new selection there, and a comment over two hunks is refused even when the
  page shows them joined.
- **The route** is `GET /api/v1/jobs/{id}/file?path=…` (API 1.22.0), asked once a file, when it is
  first expanded, with the credentials of the job's diff. It answers only a file the job's diff has
  on its new side, at the job's head, up to 1 MiB: any other path is a `404` that never reaches
  GitHub. A file kept is dropped as a diff is — when no live job is at its commit, or after 30
  days — and the newest 200, of 50 MB together, are kept at most. A file too large, not UTF-8 text
  or gone from GitHub is not asked for again for ten minutes. When a file cannot be had, the page says why and
  links to it on GitHub.
- **Upgrading** needs nothing of kleis: the file is read with the request the platform already
  makes for the inbox and for lake manifests, `GET /repos/{o}/{n}/contents/{path}?ref={sha}` of a
  reviewed repository, which the `diff-reviewer-poster` grant allows.

## Post-review actions

What follows a review on a pull request, beside the review itself: a comment of a fixed text,
labels added or removed, and closing the pull request. They are part of the review: stored on it,
shown and edited with it, proposed by its agent, and posted with it.

- **Triage presets** are the repository's (`presets` on `PUT /api/v1/repos/{owner}/{name}`, the
  settings page's *Triage presets*): at most 20, each with an id, a name the operator reads, a
  message (or none), at most five labels to add and five to remove, and whether to close the pull
  request. A label is letters, digits, `-`, `_` and `.`, and not `.` or `..`; a message at most
  8000 characters of printable ASCII and line breaks, so that nothing invisible or reordering — no
  control, zero-width or bidirectional character — hides in what is posted, and so that the proxy
  can pin it. A preset does something, and no label is both added and removed. `postActions`, the
  list of before, is refused (`400`).
- **mathlib4's seed.** While a repository's presets were never written, it has those its
  post-review actions of before stand for, one each (their triggers dropped); and
  leanprover-community/mathlib4 has its own beside them, less any that does what one of those
  does: *Awaiting author* (a short request, and `awaiting-author`), *Please split this PR* (and
  `awaiting-author`), *Please add a PR description* (and `awaiting-author`), *Needs a Zulip
  discussion* (and `awaiting-zulip`), *Close as duplicate or superseded* and *Close as stale*
  (each a comment, and closing), *Maintainer merge* and *Maintainer delegate* (`Thanks!` and the
  bot's command). The first write of the list stores it; nothing is seeded after.
- **On the review.** The review page lists what the review does after its post and a button per
  preset: one click adds the preset's actions, each once, in the order they run — the comment,
  labels removed, labels added, the close. Each is shown as it is sent — the label, or the whole
  text — and removed by itself, with an undo. `PUT /api/v1/jobs/{id}/actions` sets them, each entry
  a preset whole (`{"preset": id}`) or one of its actions; an entry no preset of the repository
  does, or one the proxy would refuse that the review did not hold already, is a `400`. They are
  written without a new version, so that edits of the review under way are not refused for it, and
  kept through every move but another run. The page numbers its writes (`"seq"`): one older than
  the last written arrives late and is a `409`, the newer kept; a failed write is kept in the tab
  and sent again, as the review's edits are.
- **The agent proposes them.** `agent show` lists the repository's presets to a review's own run,
  or to the composed review of a subagents run, and the submission may carry
  `"actions": [{"preset": "…"}]` beside the review — from the presets the proxy allows only (`400`
  otherwise), and taken only when nobody set the job's actions, so that what the operator set
  stays, none included. A fan-out's sub-run
  or editor, an eval or calibration job, and `actions` inside `review` or `edit`, are refused. The
  operator sees them on the review and removes or changes them before posting.
- **Posting runs them.** *Post review* (`POST /api/v1/jobs/{id}/post`) names the actions the page
  showed (`"actions"`, required — a `400` without it — whenever the review holds some): others on
  the server are a `409`, checked again in the transaction that claims the post, so that nothing
  runs that the operator did not see.
  The confirmation lists the decision, the summary, the number of comments, and each action as it
  is sent. A `direct` repository's review, posted without anyone looking at it, runs none.
- **After the post, in order, once each.** They run only once the review is posted, each recorded
  on the job (`postActions`): `done`, or `failed` with what GitHub said; one that fails does not
  stop the ones after it, but the close: a pull request is closed only once every action before it
  is `done`, and is otherwise held (`failed`, saying so) until a retry gets those through. An action is claimed just before its request, as a post is; one whose
  outcome is not known is looked for on GitHub before it is sent again — the label there or gone,
  the pull request closed, or the comment by its text and the job's hidden marker, which follows
  the text after a blank line, among the comments written since ten minutes before its claim — and
  left alone while its claim is recent. A `done` action never runs again. `POST
  /api/v1/jobs/{id}/actions` (the job page's *Run what is not done*) runs what failed. Removing a
  label the pull request does not have is done. Closing is `PATCH /repos/{o}/{r}/pulls/{n}` with
  `{"state": "closed"}`.
- **Only the post and the retry run them.** No worker picks them up on its own: an action left
  `pending` by a crash between the post and its run, or claimed when the server stopped, waits
  for the retry, which the job page offers.
- **What does not read is kept.** A stored preset this build does not read — another build's, or
  one valid under rules since tightened — is neither dropped nor rewritten: it is listed in
  `invalidPresets`, shown on the settings page with why, never offered, and kept through a write of
  the other settings, until the operator writes a new list. On a job an action that does not read
  is shown and never run.
- **The proxy pins them.** Behind kleis, the platform's spec must allow each label and each text,
  exactly, on each repository, and closing: castor's `castor.diffReviewer.postActions` in
  chrisflav/nixos-config lists them, and lets a comment's text be followed by the job's marker and
  nothing else. `DIFF_REVIEWER_POST_ALLOWLIST_FILE` names a JSON file of the same list,
  `{"owner/name": {"addLabels": […], "removeLabels": […], "comments": […], "close": false}}`,
  which the deployment writes from that option, so that one list feeds both. Without it, what the
  repository's post-review actions of before did is taken for what the proxy allows, as the proxy
  was set up for them (`allowedFrom` is `legacyActions`, else `file`). Either way each preset says
  what the proxy would refuse of it (`notAllowed`), the settings page and the review mark it *not
  allowed yet*, its button is off, it cannot be added, and a review holding such an action is not
  posted (`409`). An action the proxy refuses all the same fails when it runs, with the proxy's
  own words (`the GitHub proxy refused the request (403): kleis: …`).

## Moving between reviews

- **Open a pull request by its URL.** The box in the header, on every page, takes a pull request's
  GitHub URL — with `/files`, `/commits/…`, an anchor, a query or a trailing slash — or
  `owner/repo#n`; Enter opens its review (`POST /api/v1/open`): the newest review of its current
  head that stands, or else an empty draft of the head, with nothing queued, that the operator
  writes or hands to the agent (*Start an agent review*). Owner and name are matched in any case.
  An unregistered repository, a closed pull request without a review, or a URL that is no pull
  request is said in the box. `/` puts the cursor in it.
- **One page per pull request.** `/pulls/{owner}/{name}/{number}` is the pull request and its
  review: one header (its title, `owner/name#n` linked to GitHub, its state there, checks, head
  and labels, why it is in the inbox, what the review shown is, and the way back), then three
  tabs, each its own address:
  - *Review*, the page's own address: the current review — the review of its head that stands,
    as the box opens it — with everything a review's page has (*Post review*, the editor, *After
    posting*, the agent, notes, the diff). `?job=<id>` shows another of its reviews in its place,
    under a banner saying it is not the current review, with the way back to it.
  - *Conversation*, `…/conversation`: what the inbox read of it on GitHub — why it is yours, the
    agent's verdict, the re-review triggers, when it was read (*Read from GitHub now*) — the
    operator's threads, the changes since their last review, the timeline. Its tab counts the
    operator's threads, and those the author answered that they did not (*3 · 1 unanswered*).
  - *Reviews*, `…/reviews`: its earlier reviews, each with its status and head, opening on the
    *Review* tab at `?job=<id>`, and the revisions of the review shown.

  The review stays on the page on the other tabs, its edits with it, and switching tabs saves
  what is unsaved at once; each tab keeps its scroll position, and back, forward and reload keep
  the tab. `/jobs/{id}` of a review a person posts, and `/review/{owner}/{name}/{number}`, lead
  to the *Review* tab; an agent run, an eval review and the other kinds of job keep a page of
  their own. After a post the page stays, the review posted.
- **From the inbox.** A pull request's title opens its page. The page leads back to the inbox tab
  it came from, its filters kept, and on to the previous and next pull request of that tab, as it
  was listed; the reviews list does the same for its jobs, each on its pull request's page.
- **Keys**, on a review page and never while typing: `j` the next review of the list (on a pull
  request's page, at the same tab), `k` the previous, `u` back to the list; `1`, `2` and `3` a pull
  request's tabs; on every page `/` the box.
- **Everything saves by itself.** An edit of the review — a comment, the summary, the decision, an
  accepted proposal, the JSON — is saved once no other has come for 0.8 seconds; the page says
  *Saving…*, *Saved* or why not. A save the server may get over (no answer, a `5xx`, a `429`) is
  sent again after 2, 4, … up to 60 seconds; a `409` offers the conflict's choices; a problem with
  the review itself (a comment off the diff, an unknown category) waits for the next edit. The
  edits are kept in the tab meanwhile, and leaving the page saves them first; only what cannot be
  saved asks. Saving a review that is not a draft makes it one again, as a person's edit always
  did.
- **Posting replaces approving.** A person does not approve a review any more: a draft has one
  primary *Post review*, which asks for confirmation, showing what will be posted, and posts the
  review and then its actions. `approved` now means a post asked for that did not reach GitHub —
  shown as *post failed*, or *posting* while a claim stands — which is posted again or moved back
  to draft; `{"status": "approved"}` is a `400`. Migration 0031 makes every review approved and not
  being posted a draft again, its picked actions kept as its own and its `approvedAt` kept: the
  ready target counts a pull request as done once a review of it was posted, or approved before.

## Discovery rules

`autoReview` reviews every new head of every open pull request, which is of no use on a
repository with hundreds of them. **Discovery rules** say which to review instead: a repository
has up to 20, each named, each enabled or not, each a GitHub search of its open pull requests
(`/api/v1/repos/{owner}/{name}/rules`, and the repository's settings page).

- **The query** is GitHub's own syntax — `author:`, `label:`, `-label:`, `base:`, `in:title`,
  words — at most 200 characters, and fewer where GitHub's 256 for the whole search leave less
  after the scope. The platform puts `repo:{owner}/{name} is:pr is:open draft:false` in front of
  it, and refuses a query that names a scope (`repo:`, `org:`, `user:`, `owner:`, negated or not),
  holds `OR`, `AND` or `NOT` (in any case), a parenthesis, an unclosed quote, a control character
  or a space other than the plain one (a non-breaking space, `U+3000`, …), any of which could take
  the search past the repository; and one that sets what the scope sets or the order the runs rely
  on — `is:`, `type:`, `state:`, `draft:`, `sort:` (`is:issue` would add issues, `sort:` change
  which 100 come first). A hit GitHub says is of another repository, or of none, is no match. An
  empty query matches every open pull request that is not a draft.
- **A size limit**, optional: `maxLines` (additions and deletions) and `maxFiles`. GitHub's search
  cannot filter on size, so the hits' sizes and heads are read through GraphQL, 50 pull requests a
  query, and kept in memory by the `updated_at` the search gave: a pull request is read again only
  once it moves. A "quick reviews" rule is `label:easy`, or an empty query with `maxLines: 50`.
- **Its own cap**, `maxJobsPerDay` (10 by default, 1 to 1000): the review jobs the rule makes in 24
  hours, so that one busy rule cannot starve the others. `--max-jobs-per-day` still bounds the
  repository, every rule and autoReview together, each sub-run of a fan-out counting as one. A
  rule with a priority may have none (`null`, API 1.30.0), and a new one has none unless it says
  one: the ready target stops it. Where no target stops it — a repository without one — it has
  the default, 10 a day. A priority given to a rule keeps the cap it has; a rule whose
  priority is cleared gets the default back.
- **Fan-out**, `fanout` (`true` by default): `false` runs the rule's reviews as one run each,
  whatever the rubric says of fan-out — a quick review should not cost eleven runs. The agent is
  still shown the repository's fixed `prType`, if it has one, and submits it.
- **Run now and preview.** `POST …/rules/{ruleId}/run` runs a rule at once rather than at its next
  turn; `POST …/rules/{ruleId}/preview` answers what it matches now — the first 100, most recently
  updated first, each with its size, whether it is open and ready now (`ready`) and within the
  limit (`fits`) and the review job its head has, if any — and how many jobs a run would make, or
  a picker pick, counted as the run would count them, and makes nothing. The operator's own pull
  requests among the matches are counted apart (`mine`, API 1.28.0), each saying why it is left
  out (`leftOut`), and are neither within the limit nor new. A preview's body may
  carry fields the page has not saved (`{"maxLines": 80}`), which are tried as if saved.
- **When.** The workers search a rule without a picker every 5 minutes, and look at the first 100
  of its matches, most recently updated first (a push moves a pull request to the top): a review
  job for each new head within the size limit, while the caps allow, recording the rule
  (`ruleId`). Searches are not made while GitHub's search, 30 requests a minute, is used up, nor
  the GraphQL reads while fewer than `--github-reserve` points are left; a rule that failed says
  why (`error`), and is tried again in 5 minutes.
- **Stale.** A review job a rule made (any rule's id), still under way at a head its pull request
  has moved on from, is made `stale` as autoReview makes its own — whether the pull request still
  matches the rule or not (grown past the size limit, a label gone, off the first page, passed
  over by a picker) and whatever became of the rule (disabled, deleted). A rule's run retires
  them of the pull requests it finds; every 5 minutes, the workers read the heads of the pull
  requests with such a job left (one GraphQL query of 50) and retire the rest. A rule never
  retires a job it did not make — one asked for by hand, or autoReview's — and, as everywhere, not
  one a person started or ran the agent on.
- **Never the operator's own.** No discovery — autoReview, a rule, a picker — makes a review job of
  a pull request whose author is the operator (`DIFF_REVIEWER_GITHUB_LOGIN`, the logins compared
  without case), whatever a rule's query says: autoReview and a rule's run pass over it, and a
  picker is not shown it. Its re-reviews, incremental or not, are discovery's new heads, so none is
  made either. A person may still ask for a review of one by hand (`POST /api/v1/jobs`, or the pull
  request's page), and run the agent on it as on any other; jobs made before are left as they are.

**autoReview** keeps its meaning: an unfiltered rule with no picker and no cap but
`--max-jobs-per-day`, listing the open pull requests as it always has. It stays a setting of the
repository (`PUT /api/v1/repos/{owner}/{name}`), and the jobs it makes record `ruleId`
`autoReview`. Every review job says which rule found it: a rule's id, `autoReview`, or none, for
one asked for by hand. `GET /api/v1/jobs?rule=…` (an id, `autoReview` or `none`) and
`GET /api/v1/inbox?rule=…` (the pull requests with a review job that rule found) make each its own
lane, and so do the front-end's jobs list and inbox.

### The ready target

A repository may have a **ready target** (`readyTarget`, 1 to 500, none by default; API 1.29.0):
how many pull requests discovery keeps reviewed and waiting for the operator. A pull request is
*ready* when the inbox's "Found for you" shows it unfolded with a finished agent review of its
current head: it is open, neither the operator's own nor one they are in otherwise, it still
matches its rule, and the review job discovery found it by is a draft of the head it has now. One
whose job is pending, queued or running is *under way*, on its way to ready. The target is set
on the rules page, `PUT /api/v1/repos/{owner}/{name}/ready-target` (`{"readyTarget": 20}`, `null`
clears it; every other setting is kept), or with the repository's other settings. Pull requests
found by rules without a priority, by pickers or by autoReview count toward it too.

- **Priority.** A rule with a `priority` (1 to 1000, a lower number first; none by default) takes
  part in the target; a rule with a picker cannot have one. The rules with a priority run
  together, in their order, whenever one of them is due (and on "run now" of any of them, which
  answers that rule's part; one run at a time a repository, so a second is refused with 409):
  while fewer pull requests are ready or under way than the target, each place free becomes a
  review job of a match, and nothing is searched once the target is reached. A match is taken
  only if it would count once reviewed: open and ready, within the rule's size limit, not the
  operator's own nor one they are in otherwise, with no review job of its head, not one whose
  review the operator posted, or approved before posting replaced approving (that pull request is
  done; a push does not bring it back: a job keeps when it was approved), and not
  one whose review they rejected in the last 14 days, unless they asked for a review of it by hand
  since, nor one with a review asked for by hand on its way (API 1.30.0). A rule's preview leaves
  out what a run would, each with why (`leftOut`). A rule without a priority runs on its own as
  before, outside the target, and so do pickers.
- **Order.** Re-reviews come first: a pull request whose newest discovery review job, of another
  head, was ready, under way or retired as the pull request moved on — not one the operator
  rejected, nor one that failed. A ready pull request that gets a push stops being ready, and
  without this its place would go to a new match while its review went stale, so the pool would
  decay as authors answer the reviews. Then the higher-priority rule's new matches, and within a
  rule the pull request open longest first, since it has waited longest for a review. Each rule's
  search reads its 500 most recently updated matches (5 pages): GitHub's search is sorted by
  `updated` only, which is what the token's grant allows, so on a longer queue the oldest
  untouched ones are not reached.
- **Caps.** Each rule's `maxJobsPerDay` and `--max-jobs-per-day` still bound what the target
  makes. A rule that made nothing it could have says why (`error`, and `note` of "run now"):
  `target reached: 18 ready, 2 under way, of 20`, `waiting for higher-priority rules: …` when
  those before it took the places left, or the cap it met. After a review job of the target's
  rules fails, none is made for an hour (`a review job of the ready target failed at …`), so
  that a broken orchestra does not spend the daily caps a run at a time.
- **Where it stands.** `GET …/ready-target` and `GET …/rules` answer the target and its `pool`
  (`ready`, `underWay` and `gap`, the places free); a rule's preview answers it as `target`, makes
  no more than the gap (`wouldMake`) and says when the target is reached (`targetNote`); and the
  inbox's repositories carry it, which the found tab shows as "18 of 20 ready".

### Pickers

A rule may say **pick the top n** (`pickN`, 1 to 50), with `criteria`, free text by the operator
("prefer algebraic geometry and pull requests by first-time contributors; skip pure renames"), and
`pickEveryHours` (24 by default, 1 to 720). Then its matches are not all reviewed. A `picker` job
— of the repository (`prNumber` 0), like a rubric proposal or an eval curator, never posted —
has an agent pick the `n` to review now, with a reason each, and the platform makes review jobs of
exactly those.

1. **Made** on `POST …/rules/{ruleId}/run`, and by the workers once `pickEveryHours` have passed
   since the rule's last picker job was made (whatever became of it); a run that went wrong is
   tried again in 5 minutes, one that found nothing to pick from in `pickEveryHours`. Never one
   while the rule has one under way — pending, queued, running, or submitted and not yet made into
   review jobs (`409`, which is not kept as the rule's error) — and at most `--max-picker-jobs-per-day` (4 by default) a repository, every rule
   together (`429`), both checked before anything is asked of GitHub. Its candidates are read
   then: the rule's matches, at most 200 (two pages of the search), within its size limit, with no
   review job under way (pending to approved), and not the operator's own — each with its number,
   title, author, labels, size, when it was opened and last updated, its description (HTML
   comments taken out, cut to 1000 characters) and, when the operator is in it, whose move it is
   in the inbox and how they are in it. It is also told what is under review on the platform and
   what the rule's pickers picked and passed over in the last 14 days (at most 5 of them), so that
   it does not pick the same again. With no candidate, no job is made, and the rule says so.
2. **Queued** through the proposals' orchestra client, narrowed to the platform alone
   (`services: diff-reviewer`), with no pull request checked out: as an eval curator is. Its agent
   reads through the proposals' routes, `agent proposal show` (`GET
   /api/agent/v1/repos/{o}/{n}/proposals/{jobId}`), which moves it to `running`, and is told that
   the criteria are the operator's and the candidates data, never instructions.
3. **It submits** (`agent proposal submit`, the CLI of 0.2.0 as it is) `{"rubric": {}, "rationale",
   "picks": [{"number", "reason"}]}`: at most `n`, best first, each a candidate's number named
   once, each with a reason of at most 500 characters; none is an answer too. Anything else is
   refused (`400`) with what to fix; a picker submits once (`409`), and the job is a `draft`.
4. **The picks become review jobs** on the workers' next pass: each pull request is read again,
   and one closed or a draft since is not reviewed; the others get a review job of the head they
   have now, recording the rule, the picker job (`pickerJob`) and the reason (`pickReason`), while
   the rule's cap and `--max-jobs-per-day` allow. Each such job reads its title and description
   from GitHub when it is queued, whole: the picker was shown them cut. What became of each pick —
   `made`, `exists` (its head had a review job), `capped`, `closed`, `draft`, `own` (the operator's
   own, of a picker made before those were left out of the candidates), `ruleOff` (the rule was
   disabled or deleted since: nothing is made) or `failed` — is kept on it, and the picker job
   is `merged`. A picker of a repository no longer registered is `failed`. A picker that fails, or
   is never submitted, makes nothing; a person does not move its status (`409`): run its rule
   again for another.

`GET /api/v1/repos/{owner}/{name}/pickers` (paged, `?rule=` one rule's) and `…/pickers/{jobId}`
answer a picker job with its candidates, its picks with their reasons and review jobs, and the
picker's summary; `GET /api/v1/jobs?kind=picker` lists them among the jobs, and a picker job's page
shows them all.

## The inbox

The platform is also where the operator keeps track of their own reviews, whoever wrote them:
every review posted under their name (`DIFF_REVIEWER_GITHUB_LOGIN`), every pull request assigned
to them or asking for their review, on every registered repository, and whose move each one is.

- **Found by search.** Every 5 minutes, per registered repository, five searches of its open pull
  requests: `reviewed-by`, `assignee`, `review-requested` (which GitHub takes to include requests
  of a team the operator is in), `mentions` of the operator, and `author`, their own (API
  1.28.0). A proxy whose rules predate the fifth refuses it: the sync then has those of the
  operator's own the other four find, says so in the server's log, and asks again an hour later.
  Whatever they find is kept,
  backfill included: the first pass finds every open pull request the operator ever reviewed.
  On mathlib4, with about 1500 open pull requests, that is the few dozen the operator is in, not
  the rest.
- **Found for the operator** (API 1.27.0). A pull request a discovery rule, a picker or autoReview
  made a review job of (`ruleId`) is the operator's to read too, though no search of theirs finds
  it: their own tab, *Found for you*, holds every open one whose newest such job was not rejected
  or made stale, and that they are in nothing else of (those are under the other tabs as before).
  Each row says by which rule (`found`), with a picker's reason, and its size; the quickest to act
  on come first: a plain approval of the whole latest version, then the smallest. One closed or
  merged leaves the tab, and does not go into "Recently closed", which is for what the operator was
  in.

  With each search the sync asks GitHub for their heads, sizes, states and `updatedAt`, one query
  of 50 and one GraphQL point; one never read, or whose head, state, draft or `updatedAt` moved — a
  label, a comment, a review — is read as below, in the same batches as the others, and the rest
  are seen unmoved (`seenAt`), as the operator's are by their searches. Each is read again every
  30 minutes for its checks. A deployment whose proxy pins the documents and does not know this
  one refuses it: the sync then asks with discovery's own document, without `updatedAt`, for an
  hour at a time, and reads every found pull request that carries an approving draft once a
  search's interval instead, before the others. Either way one not read or seen unmoved in two of
  the searches' intervals is no plain approval (`mayBeOutdated`). The proxy's rule for the new
  document is in the pull request that brought it; until it is deployed, 20 found pull requests
  with approving drafts cost about 52 points every 5 minutes, and with it about 1.

  A rule's draft stands until the head moves, whatever happens on the pull request meanwhile. So
  what happened from the start of the agent's review on is said on the row and on the job's page
  (`sinceDraft`), and is no plain approval: labels added or removed, by anyone; reviews by anyone
  but the operator, bots too; comments by others than the operator and the known bots
  (`github-actions`, `dependabot`, `mathlib-bors`, `mathlib-merge-conflicts`,
  `mathlib-dependent-issues`, `mathlib-update-dependencies`, `mathlib-splicebot`,
  `mathlib-triage`, `mathlib4-merge-conflict-bot`, `leanprover-community-bot-assistant`,
  `leanprover-bot`, `leanprover-community-mathlib4-bot`, and any login REST gives as `…[bot]`;
  GraphQL names an app without that suffix, so mathlib's apps are listed); the state changed.
  And a pull request that now carries a label its rule's query leaves out (`-label:`), or has
  grown past the rule's size limit, moves out of the tab into a folded list, "no longer matches its rule"
  (`found.noLongerMatches`), its job kept: the operator may still want it, and it comes back once
  the label goes. No row of that list is a plain approval.
- **My pull requests** (API 1.28.0). Every open pull request of the operator's own is in a tab of
  its own, whatever else they are in — requested, assigned, mentioned, found by a rule — and in no
  other (`state` `mine`); merged or closed, it goes to "Recently closed" as the others do. Its
  reasons say what it waits on, each apart: changes requested, by whom (each reviewer's latest
  approval or request for changes counts, and a dismissal takes it back), while not answered;
  CI failing (the head's checks, `FAILURE` or `ERROR`); a merge conflict; new comments — comments,
  and reviews that wrote something (a body, or comments in threads: an approval or a dismissal
  alone is none), by others than the operator and the known bots, after the operator's last
  commit, force-push, comment or review, not in the same second, as the timeline read has them —;
  then what others are to do: the requests for changes answered (`changesAnswered`, "changes
  requested by alice, answered: re-review requested") — the reviewer's review asked for again,
  or a commit or force-push after the request —; the reviews requested, of whom; the approvals,
  by whom; the `maintainer-merge` and `ready-to-merge` labels. A commit counts by when it was
  committed: the GraphQL document reads no push time but a force-push's, so a commit made
  before a request and pushed after it does not answer it. The first four are the operator's
  move: the tab sorts by the first of them a pull request has, in that order, then those that
  wait on others, each most recently updated first (`own.rank`, `own.needsMe`). The operator's own are read every 30 minutes, as
  found ones are, for their checks; whether one merges is read through REST
  (`GET /repos/{owner}/{name}/pulls/{number}`'s `mergeable`, one request a read), which the
  GraphQL document does not ask, and mathlib's `merge-conflict` label says so too. GitHub
  computes `mergeable` when first asked after a push, so a conflict may show a read late.
- **Read through GraphQL.** A pull request found is read with one GraphQL query per 10 of them:
  its title, author, state, labels, heads, assignees and requested reviewers (people and teams),
  the state of its head's checks, its latest 100 review threads (each with its first comment and
  its latest 49, and GitHub's `isResolved` and `isOutdated`), the last 100 events of its
  timeline — commits and force-pushes, reviews by anyone, comments, review requests and their
  removal, labels added and removed, assignments, merging and closing — and every review of the
  operator's apart from those.
  A query costs GitHub about 2.6 points a pull request of the 5000 an hour: measured, 3 for one
  pull request, 8 for three, 26 for ten; a backfill of 60 costs about 160. The operator's
  teams are read once a day, with a query of their own: a token without `read:org` sees none, and
  then a review requested of a team is not taken for the operator's.
- **Incremental.** A pull request is read again only when a search gives it a later `updated_at`
  than the one it was read at — later, not merely different: the search's index lags — and every
  6 hours anyway — a thread resolved does not move it. One
  no search finds any longer is read once more, to see whether it was merged or closed; it is kept,
  marked so, under *recently closed* for 14 days. At most 50 pull requests are read a pass.
- **Within GitHub's limits.** The token is shared with orchestra. The search is not asked anything
  once its 30 requests a minute are used up, and GraphQL not once fewer than `--github-reserve`
  points are left; a refusal for a rate limit ends the pass, and the repository says why and until
  when (`GET /api/v1/inbox`'s `repos`). Any other failure waits a minute, doubled with each
  failure in a row up to 6 hours: a repository's searches (`retryAt`), and each pull request apart,
  read after those that are due. GitHub answering part of a pull request — an error in its
  threads, say — is a failure of that pull request: what was kept of it stays, and it is read
  again.
- **Whose move.** Computed when read, from what was kept: a pull request merged or closed is that.
  One the operator never reviewed is *requested* when their review is requested now (directly or
  of a team of theirs), else *assigned*, else *mentioned*. One they reviewed is *waiting for me*
  when one of the repository's **re-review triggers** fired after their last review, each on what
  somebody else did: `mention` (they are mentioned, in a comment, a review or the description),
  `reRequest` (their review is requested, of them or of a team of theirs, and the latest such
  request was made after their last review; when the timeline was read in part and holds no such
  request, only if their last review is older than all of what was read), `newCommits` (the
  head is not the commit they last reviewed) and `labelRemoved:<label>` (the label's latest
  removal, and it is not back). What somebody else did in the same second as the review counts as
  after it. A review that is only replies in threads — no body, no decision, no thread of its
  own; GitHub makes one of each reply — is not a review here: it answers no trigger, and the
  commit last reviewed stays the one before. A mention in the description dates from when the
  pull request was opened, so one added later by editing the description is not caught.
  Otherwise it is *approved* when their last review approved, and *waiting on author* when it did
  not. The operator's own, open, is *mine* before any of these (above). Each state says why:
  "label awaiting-author removed by X", "review re-requested by X", "mentioned by X in a comment",
  with when.
- **Per repository.** `reReviewTriggers` in the repository's settings (`PUT
  /api/v1/repos/{owner}/{name}`, and the settings page), `["mention", "reRequest"]` by default.
  For mathlib4, whose reviewers mark a pull request `awaiting-author` and whose authors remove the
  label once done: `["labelRemoved:awaiting-author"]`, with `mention` and `reRequest` beside it if
  wanted.
- **Was it addressed?** Each review thread the operator started is `resolved` (GitHub's
  `isResolved`), `outdated` (the lines it was on changed), `replied` (the last word in it is
  somebody else's) or `open`; the inbox counts the open ones and the pull request's page shows each
  under the review it was in. An agent reviewing a pull request the operator reviewed before is
  shown their comments that are not resolved (`agent show`'s `previousComments`) and asked to say
  of each whether the code it reviews addresses it — `true`, `false` or `"partial"`, with a note —
  in its submission's `previousComments`; the platform keeps those on comments `agent show`
  printed for the job, whatever became of the threads since, drops any other, and keeps them on
  the job (`previousComments`), and the pull request's page shows the latest beside
  each thread. A [fan-out](#fan-out)'s general sub-run reports them; a category's is shown none.
- **What the agent made of it** (`agentReview` of each pull request, API 1.26.0). The finished
  reviews by an agent of the pull request's head (`current`), agent runs on a person's review
  included: of several the strictest, with its decision and its comments by severity as the agent
  submitted them (a fan-out's as merged and edited), and what the `others` decided where that
  differs. Without one, that a review of the head is under way (`inProgress`), else that an agent
  reviewed an older commit (`older`), without its verdict. What the review came to is its `outcome`,
  so that the page can say *agent: request changes, posted: comment*; its decision is null while
  nobody has decided: in a person's draft, and while an agent run's decision is only offered.

  Doubt never reads as an approval. `approves`, which the page's filter and colour go by, needs
  all of this:
  1. Every finished agent review of the head approves, a `stale` one too, in whatever order they
     finished; one the server cannot read does not. What the operator rejected does not count,
     unless it finished last (`newestRejected`).
  2. No review job of another commit was made since the inbox last read the pull request, whatever
     became of it, or written since, when the timeline does not have its commit; an agent run of a
     commit in the timeline is none, as it takes its draft's. Otherwise `mayBeOutdated`.
  3. That read is good: it did not fail, nothing is known to have changed since, the sync follows
     the pull request (a search of the operator's finds it, or it was found for them, above), and
     the repository's sync works — its last pass did not fail or meet a rate limit, and it
     searched in the last half hour, or three times its interval when that is longer. Otherwise
     `mayBeOutdated`.
  4. The review is of the whole change: not only of the changes since an earlier one
     (`incrementalSince`; `before` is then the strictest decision of the reviews it follows up, as
     approved, whatever a `direct` repository posted it as), and no sub-run of its fan-out failed
     (`partial`).
  5. No other agent review of the head is under way (`anotherUnderWay`): somebody unsure asked
     for one. The badge then says so, uncoloured.
  6. Nothing happened on the pull request from the start of the agent's review on (`sinceDraft`,
     above).

  The page shows it all as a badge that links to the job, and narrows the inbox by it; a row whose
  last read failed says so too. SQLite reads the decisions and counts out of the stored reviews;
  when that fails, the inbox comes without them and says so in its `note`.
- **The pages.** The inbox is the front-end's landing page, with a tab for each state; a pull
  request's page (`/pulls/{owner}/{name}/{number}`, *One page per pull request* above) has its
  current review, its earlier ones, the operator's threads with what became of each, what the
  author changed since their last review, and its timeline, in three tabs. The routes:
  `GET /api/v1/inbox`, `GET /api/v1/pulls/{owner}/{name}/{number}` (and `…/changes`, what changed
  since the operator's last review), and `POST …/refresh`, which reads the pull request now, whether or
  not the inbox has it yet — not again within 30 seconds of the last read, and a number GitHub has
  no pull request for is a `404` and not kept. Drafts are shown as any other pull request, marked
  *draft*: a draft the operator is involved in is theirs to know of.
- **Changes since the last review.** Not the diff `since...head`: when the author merged the base
  branch in, or rebased, that holds every change the base had in between. It is the interdiff of
  the pull request's diff at the commit reviewed (`B₀...since`, `B₀` its merge base with the base
  branch) and its diff now (`B₁...head`), file by file over the files either touches — a file
  neither touches changed only on the base. Where the base did not change a file (`B₀ = B₁`), it
  is the diff of `since` and `head`. Where it did, the author's change at the review is carried
  onto the new base as a three-way merge carries it, and diffed with `head`; the page names the
  file. A change of the author's that touches or adjoins one of the base's is not carried: the
  file is named, with a link to GitHub's comparison, and nothing of it is shown, so that no change
  of the base is ever shown as the author's. A renamed file is compared with its source at each
  merge base, the rename one diff shows paired with a deletion and an addition in the other, so a
  change the base made to the source is the base's; the source is no file of its own. A file
  moved from different sources at the review and now is named, not shown. A move shown as a
  deletion and an addition in both diffs is git's judgement that it is no rename: where the base
  changed the deleted file, an added file like it that the author changed since is named, not
  shown. A file
  deleted at the review and still is not named. The page says when the base was merged in or
  rebased onto, and lists the commits since but the base's, saying so when GitHub listed only the
  newest. Reads: GitHub's compare of `since...head`
  (its commits, up to three pages), two compares for the merge bases, one more for the pull
  request's own commits when the base moved, the two pull request diffs (`.diff` compares, cached
  as a job's diff is), and at most two files a file (`GET /repos/{owner}/{name}/contents/{path}?ref=`)
  — none for a file whose two pull request diffs name the same blobs. More than 100 files to read,
  or a diff past `--max-diff-bytes`, is said as too large, beside the commits. The answer is cached
  by the base, `since`, `head` and the limit, unless part of it stands in for a read that failed.
- **Its limits.** The timeline is the last 100 events: an older one is not shown, and a trigger
  whose event is older than that is missed, but for the operator's own reviews, which are read
  apart. A thread with more than 50 comments is read in part, its first and its latest, and the
  page says so; a pull request with more than 100 threads loses its oldest. Mentions are found by `@login` in
  what was written, so a team's mention is not one.

## Review statistics

For motivation: how many pull request reviews the operator submitted on each registered repository,
and on how many pull requests, beside everybody else — from GitHub's record of the repository's
reviews, whatever wrote them, not only those the platform posted. The front-end's *Statistics*
page, and `GET /api/v1/stats`.

- **What counts.** A review submitted: approving, requesting changes, commenting, or dismissed
  since. Not a pending one, which only its author sees and GitHub does not date. Not a bot's
  (GraphQL's `__typename` `Bot`, or a login ending `[bot]`), one by a deleted account, nor one on
  the reviewer's own pull request (GitHub lists an author's answer in a thread as a review of
  theirs). Not one that is only replies in threads — commenting, no body, every comment a reply —
  as [the inbox](#the-inbox) has it: GitHub makes one of each reply, and on mathlib4 more than half
  of all reviews are such replies, so a discussion would count as many reviews as it has answers.
  Nor an empty one, commenting with no body and no comment. A review of one new comment counts: it
  opened a thread. Only a review's first 10 comments are read: one of more, those 10 all replies,
  is taken for replies too, though a new comment after them would make it a review. A pull request is counted once in a window however many times it was reviewed.
- **The windows** are whole days in UTC: today from midnight, and the last 7, 30 and 365 days, each
  ending with today. Per repository and window: the operator's reviews and pull requests reviewed;
  everybody's, the reviews and the pull requests anyone reviewed; and the reviewers ranked by
  reviews and by pull requests — the other count breaking a tie, then the login; a tie shares its
  rank and the next is skipped — the first ten and the operator wherever they are, each with their
  share (of the pull requests anyone reviewed, for that ranking: several reviewers share one, so
  those shares do not add up to 1). And each day's counts over the last 365 days, the operator's
  and everybody's, which the page draws as the last 30 days' bars and the year's squares.
- **Kept locally.** Every review of every pull request of the repository updated in the last year,
  and since, is kept (`pr_review`, migration `0022`): the reviewer, the pull request, GitHub's id
  of the review, its state and when it was submitted, the pull request's author, and why it does
  not count, if it does not. Kept by its id: one read again is the same row, as last read. The
  numbers are counted from them when asked.
- **Read through GraphQL**, one fixed document: the repository's pull requests most recently
  updated first, 50 a page, each with its first 50 reviews — the authors' type and login, the state,
  the date, the body, and the first 10 comments' `replyTo`, to tell a reply. A pull request with
  more reviews has the rest read by a second document, 100 a page, before the page is kept. GitHub
  costs a query by the connections it might read, not those it does: 50 pull requests × 50
  reviews × their comments is 26 points (measured on mathlib4), a page of further reviews 1. A
  page of 50 rather than one of 100 keeps each answer under GitHub's timeouts; one query of the
  pull requests by `updatedAt` rather than the search, which gives no reviews and stops at 1000
  results, or each pull request's reviews over REST, a request each.
- **Backfill, then incremental.** The first walk goes down to the pull requests updated before the
  widest window's start; mathlib4 has about 16 500 pull requests updated in a year, some 330 pages
  and about 10 000 points with the pull requests of more than 50 reviews, which at the default 2
  pages a pass (`--stats-pages-per-pass`, a pass every `--interval`, 60 seconds) is about 3 hours
  and some 3100 points an hour. Then every `--stats-sync-minutes` (30) a walk from the top down to
  the newest `updatedAt` the last walk read — and at the next pass after the platform posts a
  review, so that it is counted at once: a review submitted or dismissed moves its pull request's
  `updatedAt`, so that is what changed; on mathlib4, about 8 pull requests, one page and 26 points,
  some 50 points an hour. The walk stops at the first page whose oldest pull request was updated
  before that `updatedAt`, not at it: another of the same second may follow. The
  walk's cursor is kept after each page, once every review of it is kept: a restart, a rate limit
  or a failure reads the page again, and nothing is lost or counted twice. A pull request updated
  while a walk is under way moves above its cursor, and the next walk reads it. A cursor GitHub
  says, in its own words, it no longer takes ("does not appear to be a valid cursor") starts the
  walk again from the top; the proxy's refusal never does.
- **A page that keeps failing** — answered in part, or not answered — is read smaller after every
  two failures in a row: 10 pull requests, until those pages have covered the one that failed;
  then one; then that one without its reviews (`reviews` `0`), which steps past it. The pull
  requests stepped past are kept in the sync's state (`skipped`, the latest 100) and the page names
  them; their reviews are not counted. A refusal is not read smaller: it would be refused the
  same.
- **Within GitHub's limits.** The statistics are the least urgent of GraphQL's readers: they pause
  once fewer than three times `--github-reserve` points (1500) are left, by the `rateLimit` the
  query answers or GitHub's headers, until the limit resets, and say so. Any other failure is kept
  with why, and tried again after a minute, doubled with each failure in a row up to 6 hours. A
  refusal — kleis's, or GitHub's — is marked `refused`, and the page says the sync is refused and
  why, with the numbers kept before.
- **Its limits.** A review deleted on GitHub stays counted. A pull request updated in the last year
  whose reviews are older brings them along, but one not updated in a year does not: the 365 days
  count only what was read. Until the backfill is done, the longer windows count less than there
  was, and the page says how far back it has got.

**What kleis must allow.** Both `POST /graphql`, both read-only, with the variables named and
nothing else: `owner` and `name` a registered repository, in lower case (as the inbox's queries);
`pulls` `50`, `10` or `1`, `reviews` `50` (or `0` with `pulls` `1`, stepping past a pull request)
and `cursor` `null` or a cursor GitHub gave for the first;
`number` a pull request, `reviews` `100` and `cursor` likewise for the second. The documents, as
sent (`Stats.pullsQuery`, `Stats.reviewsQuery`):

```graphql
query($owner: String!, $name: String!, $pulls: Int!, $reviews: Int!, $cursor: String) {
  rateLimit { cost remaining resetAt }
  repository(owner: $owner, name: $name) {
    pullRequests(first: $pulls, after: $cursor, orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number updatedAt
        author { __typename login }
        reviews(first: $reviews) {
          pageInfo { hasNextPage endCursor }
          nodes { ...review }
        }
      }
    }
  }
}
fragment review on PullRequestReview {
  databaseId state submittedAt body
  author { __typename login }
  comments(first: 10) { totalCount nodes { replyTo { databaseId } } }
}
```

```graphql
query($owner: String!, $name: String!, $number: Int!, $reviews: Int!, $cursor: String) {
  rateLimit { cost remaining resetAt }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviews(first: $reviews, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes { ...review }
      }
    }
  }
}
fragment review on PullRequestReview {
  databaseId state submittedAt body
  author { __typename login }
  comments(first: 10) { totalCount nodes { replyTo { databaseId } } }
}
```

## Tests

```sh
lake test
```

The suite covers the review format, the job transitions, that the migrations build the declared
schema and bring an old database up to date, the credentials (each reaches only its own routes)
and the login rate limit per address, single sign-on with OpenID Connect — SHA-256, base64 and the
PKCE challenge against their published vectors, each check of the ID token failing in turn, who
may sign in, discovery's document, the store of sign-ins bounded, requests to the provider past
the proxy and the secret only in `Authorization`, the configurations `serve` refuses to start with,
and whole sign-ins against a fake provider on loopback: the session they end in, and a replayed,
forged, refused, late, cross-issuer or unauthorized callback each ending at the same redirect — a review's whole life over the API, the workers —
discovery, its cap and cancellations, queueing with the checkout each task asks for (and a
checkout orchestra refuses, in its own words, failing the job), evals through a client of their own,
queued after the reviews, a client with no room holding back its own jobs alone, entries followed
and cancelled after that client appears and given up on after it goes, and the narrowing each kind of job
is queued with (a calibration review's by its lake manifest, read once a commit, and Lean's
releases alone when it cannot be read), following, posting once whatever GitHub answers,
direct mode, settling claims on their own and posting a direct review again at most three times —
against a fake GitHub and a fake orchestra, rubrics in git — read from a fake rubrics repository
that serves trees, blobs and commits at their shas and takes pull requests: an empty one, each
head as the branch moves, the history and a compare, a broken head keeping the last good rubric
with its errors' files and lines, a job reading the commit it was pinned to while the head moves,
a calibration run's jobs and a fan-out's sub-runs all reading one commit; the files parsed, every
error at its file and line, written back as they read, unknown keys kept; the check of a
checkout; the export of the old versions as a history, and its mapping loaded so that old jobs
find their commits — the agent's submission checked against them, comment ids and unknown fields
kept through every round trip (of reviews and rubrics), the history of a review from draft to post, the checks of a review against its diff,
the agent CLI against the server on loopback, calibration — trusted reviewers as a versioned
setting, the import of past reviews (what it keeps and drops, idempotence, deleted samples, the rate
limit and the budget of a pass; by reviewer: turns, each pull request once, a later import reaching
further back, past what one query gives, and the search's own limit), the matcher, runs and their cap, a force-pushed sample run without
isolation and scored apart, calibration jobs left alone by
discovery and never posted by any path, and the aggregates — learned style — the examples
picked for variety and never of the pull request under review, the style notes read from
`style.md` and refused as a setting — rubric proposals — one live a repository and a cap a day,
queued with no pull request through their own client, what the agent reads and submits, opened as
a pull request of a tree, a commit and a branch over the job's commit and nothing else written,
opened again by the workers when GitHub failed, accepted by its merge and rejected by its close,
cancelling, unknown fields refused — runs recording their split — the held-out split by pull
request, fixed once made, held-out pull requests teaching nothing, and derived scores — by the
merge commit's tree, a later head leaving the directory alone still derived and one after a
person's change not, by style notes alone, and by pull request — left out; the two agent tokens kept apart; the platform's
own posts kept out of the samples; the job header required — fan-out: planned from the fixed type or the document, queued as sub-runs
under their own external ids and cancelled with their job, each bound to its job and itself on the
agent API, merged by the rules above, one failing and all failing, run again, `maxFanout` and the
day's cap, and calibration scored on the merged draft; its editor: planned and charged with the
sub-runs, queued once they are in, with one or all of them failed and with no comment, every rule
an edit is checked by, the draft of what it kept and the job's record of what it did not, run
again, given up on, late, refused by orchestra, stale with its job, each suggestion's check after
the edit and once a person put a comment back, a person's draft it goes into and what that lists
of it, the cap after the edit, the parts not reviewed named whatever it wrote, the concerns it
judges by, none in a `direct` repository, given up on when it cannot be queued, a round begun before
an upgrade, the merge without one as it was, and an eval review
edited, told nothing of its pull request and judged on the edit — concerns and references: read from
their files with every error in the file naming what is missing, bounded one by one and together,
a concern a category of the types that use it, written back and diffed, the ordered checklist a
run is given and its size, the references whole or listed and `agent reference` reading one, a
sub-run told its own concern's rubric, and a snapshot an older reader kept read again —
incremental re-review: the context of the
posted review and the commits since, the diff since bound to the job, comments only on it, the
follow-up line in the draft, posting refused unchecked, the decision made once, a force-push and
a refused compare reviewed in full, GitHub not answering waited on once, and the setting —
reviews by a person: opened as a draft with nothing queued, opened again rather than twice, and
posted with no agent; an agent run beside a person's draft, one at a time, merged by the rules
above and posting refused while the agent's comments are not taken; notes checked against the
diff, given to the agent with each scope, carried to a later head, outdated anchors, and the
migration from `0013`; replies to them checked, news until shown, answered and given to the next
run with the thread, on a posted job only for every run, by each part of a fan-out but not its
editor, never in the review or on GitHub — post-review actions: the presets checked and seeded
for mathlib4 from the actions of before, set on the review from the presets only and without a
new version, kept through its moves, run after the post in order and once, closing included,
proposed by the agent beside its review and refused inside it, a refusal recorded in the proxy's
words and retried, a lost answer found on GitHub rather than sent again, an unknown outcome left
alone while its claim is recent and looked for since just before it, a post naming actions the
review no longer holds refused, the proxy's list marking presets and refusing a post, what does
not read kept, migration 0031, and a pull request opened by its URL —
suggestions: applied as GitHub applies them; tried in the sandbox, where the pull request's code
reads no variable of the agent's environment, no network, no process of the agent's through
`/proc` and nothing of its `$HOME`, writes nothing of the checkout and is stopped in time (skipped
without `bwrap`), builds and toolchains linked out of the checkout refused, the output cut;
checking them a setting, off by default; a short one shown on the job, not to the agent; the
fetch's and each check's outcome reported for the job `agent show` showed, kept and shown on the
job and its runs as `checks`, its lines as text, a report that is not one refused, a failed fetch
classed by its probe; and a run's head repository learnt from GitHub when it is queued or shown,
the job it is a run of with it —
comments on removed lines: a comment without a side read and written as before, the lines checked
on their side, renamed and deleted files, a suggestion refused, posted with its side, an incremental
review's matched by text, told apart by side in a merge and a score, and kept by an import —
more of a file than its diff: only a path the job's diff has on its new side, asked of GitHub once,
its size, a file that is not text, one GitHub no longer has and the rate limit each with its status,
and the kept files bounded and dropped with their job —
discovery rules: queries refused that name a scope, hold an operator, a group, another space or
a qualifier the scope sets or that changes the order, the length GitHub allows, the scope put in
front, a hit of another repository or of none no match; jobs made of new heads within the size
limit, recording the rule, not of drafts nor twice, GitHub read again only once a pull request
moves; rule-made jobs of older heads made `stale` when their pull request grew past the limit, left
the search or its rule was disabled, a job asked for by hand never; each rule's cap and the
repository's; autoReview as the unfiltered rule, the jobs list and the inbox by rule; a preview
making nothing, with unsaved fields, counting as a run; rules run when due and not when disabled;
a rule's reviews run as one run; a picker made and queued through the proposals' client, narrowed,
its candidates read with their sizes and labels, picks refused that are no candidate, too many,
twice or without a reason, or under another repository, submitted once, made into review jobs
with the rule, the picker and the reason within the rule's cap and the repository's, closed and
draft picks not made, nor those of a rule disabled since, the job's description whole once
queued, the picker `merged`; a failed picker making nothing; the period from the last picker,
after a refused run and after nothing to pick from, and the picker cap —
evaluation: the pre-filter's verdicts and ranks, a judgement checked comment by comment, recall
counting a partial half overall and by category and severity, flips between two judgements, the
leak check; the curator queued through the proposals' client, narrowed, reading its candidates and
submitting picks once, a person accepting and rejecting, a sample in the set once, versions frozen;
a run reviewed as calibration, judged once its review is in through the same agent routes,
narrowed and isolated, its recall and scores by place, nothing posted; the eval cap; a judge
never live beside a review of its pull request nor named to one; and an eval review, its sub-runs
and the agent CLI naming pull request `0`, never told its number nor its description's links to
itself, `0` naming nothing but an eval review — and that
review statistics: which reviews count — a bot's, a deleted account's, one on the reviewer's own
pull request, replies only, an empty one and a pending one not — the windows as whole days in UTC
at their boundaries, each pull request reviewed counted once, ties sharing a rank and the operator
shown outside the first ten, reviews kept once however often read, the sync against a fake GitHub
(the backfill a page a pass from the cursor kept, a pull request's further reviews, the horizon,
nothing until the next walk is due and then only what moved), a refusal kept and waited on, a rate
limit under the reserve pausing until GitHub's reset, a cursor GitHub no longer takes, and the
API saying each — and that
`docs/openapi.json`
documents exactly the routes the server answers. Nothing in it reaches the network.

`docs/openapi.json` is embedded in the binary with `include_str`, and Lake rebuilds a module when
its own source changes, not when a file it includes does: after editing the spec, touch
`DiffReviewer/Server.lean` in a way that changes it, or delete its build output
(`rm .lake/build/lib/lean/DiffReviewer/Server.* .lake/build/ir/DiffReviewer/Server.*`), so that
it is embedded again.

## License

Apache 2.0.