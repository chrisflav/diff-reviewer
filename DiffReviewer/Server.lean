import Lean.Data.Json
import Std.Http
import Std.Net
import DiffReviewer.Platform
import DiffReviewer.Workers
import DiffReviewer.Proposal
import DiffReviewer.Style
import DiffReviewer.Oidc
import DiffReviewer.Inbox
import DiffReviewer.InboxSync
import DiffReviewer.Stats
import DiffReviewer.Interdiff
import DiffReviewer.Notes
import DiffReviewer.Runs
import DiffReviewer.Checks

open Lean (Json)
open Std.Net
open Std.Async
open Std.Http (Request Response Body Header Status Method)
open Std.Http.Server (Handler)

/-!
# The platform's HTTP server

`diff-reviewer serve` answers, on one port:

  * `GET /api/openapi.json` — the API's own description, uncredentialed.
  * `POST /api/login`, `POST /api/logout`, `GET /api/session`, and with OpenID Connect
    `GET /api/oidc/login` and `GET /api/oidc/callback` — the authentication surface.
  * `/api/v1/…` — the repositories and review jobs (with the agent runs a person starts,
    `/api/v1/jobs/{id}/runs`, notes for the agent, `/api/v1/jobs/{id}/notes`, and the actions
    run after a post, `/api/v1/jobs/{id}/actions`), calibration
    (`/api/v1/repos/{owner}/{name}/calibration/…`), evaluation
    (`/api/v1/repos/{owner}/{name}/eval/…`), rubric proposals
    (`/api/v1/repos/{owner}/{name}/proposals/…`), the inbox (`/api/v1/inbox`,
    `/api/v1/pulls/{owner}/{name}/{number}…`) and the review statistics (`/api/v1/stats`); see
    `docs/openapi.json`.
  * `/api/agent/v1/…` — what a reviewing agent reads and submits, through kleis: of a pull
    request (`…/pulls/{pr}…`) for a review, of the repository and the job
    (`…/proposals/{jobId}`) for a rubric proposal.
  * everything else — the front-end built into `web/dist` (`--site`), with a single-page-app
    fallback.

Routing is a pure-ish function from a `Req` to a `Reply` (`route`), so that the suite can drive
it without a socket; `serve` adapts `Std.Http` to it and back.

## Authentication

One person runs the platform — the one whose name approved reviews are posted under — and these
credentials reach it, none of which stands in for another:

  * **the password**, if there is one, only ever sent to `POST /api/login`, which exchanges it for
    an `HttpOnly`, `SameSite=Strict` session cookie. Failed attempts are rate-limited per client
    address, and over all addresses together: past the limit, every attempt — right or wrong — is
    an immediate `429` for a delay that doubles with each further failure, so the password cannot
    be guessed at the speed of the network. Nothing waits in the handler: a slow refusal would
    hold a request thread. With OpenID Connect configured the password is optional; without one,
    `POST /api/login` takes only the API token.
  * **a sign-in at the OpenID provider** (`DiffReviewer.Oidc`), when one is configured, which ends
    in the same session cookie. The platform is a confidential client using the authorization
    code flow with PKCE (`S256`), `state` and `nonce`; no token of the provider's reaches the
    browser. `GET /api/oidc/login` keeps the sign-in's `state`, `nonce` and PKCE verifier here,
    names them by a random value in an `HttpOnly`, `SameSite=Lax` cookie scoped to the callback
    and good for ten minutes (`Lax`, because the provider sends the browser back with a cross-site
    top-level `GET`), and sends the browser to the provider. Starting sign-ins is rate-limited per
    client address, as password attempts are, but not over all addresses together: that would
    let a few dozen addresses lock everyone out, the operator included (`oidcStartLimit`). At most
    `Oidc.maxPending` sign-ins are kept, a new one pushing out the oldest (`Oidc.Pending.insert`
    says why that and not a refusal). `GET /api/oidc/callback` takes
    the sign-in out of the store whatever happens next — once only — checks the `state` against
    it, exchanges the code at the token endpoint with the client secret, validates the ID token
    (trusting it on TLS rather than its signature, as OpenID Connect Core §3.1.3.7 allows for a
    token the client fetched itself: see `DiffReviewer.Oidc`), and lets in only a listed subject
    or a member of the configured group: the default is that nobody may sign in, and the
    platform refuses to start configured so. A callback that fails for any reason redirects to the
    sign-in screen with the same `sign_in=failed`, never quoting the provider; the reason goes to
    the log, never a code, a token or a secret. A browser that did not start the sign-in has no
    cookie naming it, so another site cannot sign it in to an account of its choosing. Requests to
    the provider never go through `HTTPS_PROXY` (kleis), only through the proxy configured for
    them, if any.
  * **the API token** (`apiToken`), what a script sends as `Authorization: Bearer` to `/api/v1/`.
    The session cookie reaches the same routes, and `POST /api/login` takes the token too, never
    rate-limited — it cannot be guessed — so that the operator can sign in while password
    attempts are refused.
  * **the agent token** (`agentToken`), the only credential of `/api/agent/v1/`, and good for
    nothing else. Agents never hold it: an agent's request goes through kleis, which replaces the
    placeholder the agent sends with this token, and only for the routes, repository and pull
    request its grant allows.
  * **the proposals' agent token** (`proposerAgentToken`), the only credential of a rubric
    proposal's agent routes (`/api/agent/v1/repos/{owner}/{name}/proposals/…`), which the agent
    token does not reach, as it reaches no other: should kleis's grants ever let a review agent's
    request through to them, or a proposal agent's to a pull request, the platform still refuses
    it. kleis holds it, under an account of its own.

Writes must be `application/json`, which with `SameSite=Strict` is what keeps a cross-site form
from making one. The two OpenID Connect routes are the only `GET`s that change anything, as the
protocol has them: the first only starts a sign-in, and the second needs the cookie the first set.
-/

namespace DiffReviewer.Server

/-! ## Requests and replies -/

/-- What `route` needs of a request. -/
structure Req where
  method  : Method
  /-- The path, without the query string, still percent-encoded. -/
  path    : String
  /-- Look up a header, case-insensitively. -/
  header  : String → Option String := fun _ => none
  body    : String := ""
  /-- The address of the socket's other end, when known. -/
  peer    : Option String := none
  /-- The query string, without the `?`, still percent-encoded. -/
  query   : String := ""

/-- What `route` answers. -/
structure Reply where
  status      : Status
  body        : ByteArray := ByteArray.empty
  contentType : String := "application/json"
  headers     : List (String × String) := []

def Reply.json (j : Json) (status : Status := .ok) : Reply :=
  { status, body := j.compress.toUTF8, headers := [("Cache-Control", "no-store")] }

def Reply.error (msg : String) (status : Status) : Reply :=
  .json (.mkObj [("error", msg)]) status

def Reply.noContent : Reply := { status := .noContent, contentType := "" }

/-! ## Server state -/

structure Config where
  /-- What a person signs in with (`DIFF_REVIEWER_PASSWORD`); optional with OpenID Connect. -/
  password : Option String := none
  /-- The OpenID provider a person signs in at, if any. -/
  oidc : Option Oidc.Config := none
  /-- The bearer for `/api/v1/` (`DIFF_REVIEWER_API_TOKEN_FILE`). Without one only a signed-in
      browser reaches the API. -/
  apiToken : Option String := none
  /-- The bearer for `/api/agent/v1/` (`DIFF_REVIEWER_AGENT_TOKEN_FILE`). Without one the agent API
      refuses everything. -/
  agentToken : Option String := none
  /-- The bearer of a rubric proposal's agent routes (`DIFF_REVIEWER_PROPOSER_AGENT_TOKEN_FILE`),
      and of nothing else. Without one they refuse everything. -/
  proposerAgentToken : Option String := none
  /-- The platform's tokens on orchestra, for reviews and for rubric proposals: not served with,
      but checked with the others, so that no two credentials are one. -/
  orchestraToken : Option String := none
  proposerToken : Option String := none
  /-- The platform's token on orchestra for evals (`DIFF_REVIEWER_ORCHESTRA_EVAL_TOKEN_FILE`): a
      third client, with a lower priority; without it they are queued as the reviews are. -/
  evalToken : Option String := none
  /-- The cluster node reviews are queued on (`--orchestra-node`, `DIFF_REVIEWER_ORCHESTRA_NODE`):
      sent as each review task's `node`; none sends nothing. Never a rubric proposal's. -/
  orchestraNode : Option String := none
  port : UInt16 := 8090
  /-- Loopback by default: the API is plain HTTP, so anything wider is a deliberate choice. -/
  host : String := "127.0.0.1"
  /-- The built front-end (`web/dist`), when it is served from here too. -/
  siteDir : Option System.FilePath := none
  sessionTtlSeconds : Nat := 43200
  /-- Add `Secure` to the session cookie; on whenever TLS terminates in front. -/
  secureCookie : Bool := false
  /-- The SQLite database file. -/
  dbPath : System.FilePath := "diff-reviewer.db"
  /-- Seconds between the passes of the background workers. -/
  interval : Nat := 60
  /-- The address of the reverse proxy in front, whose `X-Forwarded-For` names the client. A
      request from anywhere else is taken to come from its socket's peer. -/
  trustedProxy : Option String := none
  /-- The bounds the workers keep to. -/
  limits : Workers.Limits := {}

/-- Why `cfg`'s credentials are unsafe to serve with, if they are: no way for a person to sign
    in, a short secret, one secret used for two credentials, which would make them
    interchangeable, or an OpenID Connect configuration that lets nobody in or is unsafe. -/
def Config.check (cfg : Config) : Except String Unit := do
  if cfg.password.isNone && cfg.oidc.isNone then
    throw "set DIFF_REVIEWER_PASSWORD, or configure OpenID Connect (DIFF_REVIEWER_OIDC_ISSUER): \
otherwise nobody can sign in"
  if let some p := cfg.password then
    if p.length < 12 then throw "the password is shorter than 12 characters"
  if let some o := cfg.oidc then o.check
  -- Every token stands for one credential only: the platform's own, its three on orchestra — which
  -- refuses a token two clients share, and a token of one side that reached the other must not
  -- open it — and its client secret at the OpenID provider.
  let tokens : List (String × String × Nat) :=
    [("the API token", cfg.apiToken, 32), ("the agent token", cfg.agentToken, 32),
     ("the proposals' agent token", cfg.proposerAgentToken, 32),
     ("the orchestra token", cfg.orchestraToken, 32),
     ("the orchestra proposer token", cfg.proposerToken, 32),
     ("the orchestra eval token", cfg.evalToken, 32),
     ("the OIDC client secret", cfg.oidc.map (·.clientSecret), 16)].filterMap
      fun (w, t, n) => t.map (w, ·, n)
  for ((what, tok, n), i) in tokens.zipIdx do
    if tok.length < n then throw s!"{what} is shorter than {n} characters"
    if some tok == cfg.password then throw s!"{what} is the password"
    for (other, tok', _) in tokens.drop (i + 1) do
      if tok == tok' then throw s!"{what} and {other} are the same"

private def nowEpoch : IO Int :=
  return (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val

/-- The failed logins of one client, or of all: their times within the window, and until when
    attempts are refused. -/
structure Lockout where
  failures    : Array Int := #[]
  lockedUntil : Int := 0
  deriving Inhabited

structure State where
  cfg : Config
  /-- Session ids with their expiry, in epoch seconds. In memory: a restart logs everyone out. -/
  sessions : IO.Ref (Array (String × Int))
  /-- GitHub, orchestra, and the posting guard. -/
  services : Workers.Services
  /-- Failed logins by client address. -/
  loginByAddress : IO.Ref (Array (String × Lockout))
  /-- Failed logins from everywhere. -/
  loginGlobal : IO.Ref Lockout
  /-- OpenID Connect sign-ins under way. -/
  oidcPending : IO.Ref (Array Oidc.Pending)
  /-- What discovery said of the provider, and when. -/
  oidcProvider : IO.Ref (Option (Oidc.Provider × Int))
  /-- OpenID Connect sign-ins started, by client address. -/
  oidcByAddress : IO.Ref (Array (String × Lockout))
  /-- The files GitHub had no text of (`fileReply`), by job repository, commit and path, each with
      the answer and until when it is given without asking again. -/
  fileRefusals : IO.Ref (Array (String × Reply × Int))
  /-- The current epoch second; replaced in the suite. -/
  clock : IO Int := nowEpoch

def State.new (cfg : Config) (services : Option Workers.Services := none)
    (clock : IO Int := nowEpoch) : IO State := do
  let services ← match services with
    | some s => pure s
    | none => Workers.Services.new
  return { cfg, sessions := ← IO.mkRef #[], services, loginByAddress := ← IO.mkRef #[]
         , loginGlobal := ← IO.mkRef {}, oidcPending := ← IO.mkRef #[]
         , oidcProvider := ← IO.mkRef none, oidcByAddress := ← IO.mkRef #[]
         , fileRefusals := ← IO.mkRef #[], clock }

def sessionCookieName : String := "diff_reviewer_session"

/-- Length-independent comparison, so a wrong secret takes as long to refuse as a right one takes
    to accept. -/
def constantTimeEq (a b : String) : Bool := Oidc.constantTimeEq a b

private def issueSession (st : State) : IO String := do
  let id ← randomHex 32
  let now ← st.clock
  st.sessions.modify fun ss =>
    (ss.filter (fun (_, exp) => exp > now)).push (id, now + st.cfg.sessionTtlSeconds)
  return id

private def sessionValid (st : State) (id : String) : IO Bool := do
  let now ← st.clock
  return (← st.sessions.get).any fun (sid, exp) => exp > now && constantTimeEq sid id

def cookieValue (raw : String) (name : String) : Option String :=
  (raw.splitOn ";").findSome? fun part =>
    match (part.trimAscii.toString.splitOn "=") with
    | k :: rest => if k == name then some ("=".intercalate rest) else none
    | [] => none

private def cookieHeader (st : State) (value : String) (maxAge : Nat) : String :=
  let attrs := s!"{sessionCookieName}={value}; HttpOnly; SameSite=Strict; Path=/; Max-Age={maxAge}"
  if st.cfg.secureCookie then attrs ++ "; Secure" else attrs

/-- The bearer token a request carries. -/
def bearer (r : Req) : Option String := do
  let auth ← r.header "authorization"
  guard (auth.startsWith "Bearer ")
  return (auth.drop "Bearer ".length).trimAscii.toString

/-- Whether a request carries the API token, or a session obtained with the password. -/
def authenticated (st : State) (r : Req) : IO Bool := do
  if let (some tok, some expected) := (bearer r, st.cfg.apiToken) then
    if constantTimeEq tok expected then return true
  if let some sid := (r.header "cookie").bind (cookieValue · sessionCookieName) then
    return ← sessionValid st sid
  return false

/-- Whether a request carries the agent token — or, with `proposal`, the proposals' agent token.
    Nothing else counts: not a session, not the API token, not the other agent token. -/
def agentAuthenticated (st : State) (r : Req) (proposal := false) : Bool :=
  match bearer r, (if proposal then st.cfg.proposerAgentToken else st.cfg.agentToken) with
  | some tok, some expected => constantTimeEq tok expected
  | _, _ => false

/-! ## Login rate limiting -/

/-- Failed logins allowed from one address within `loginWindowSeconds` before its attempts are
    refused. -/
def loginFailureLimit : Nat := 5

/-- Failed logins from all addresses together within the window past which every password
    attempt is refused for a while: a guess spread over many addresses is stopped too. The
    operator is never locked out by it — `POST /api/login` also takes the API token, which no
    limit counts — and nothing waits: a refusal is an immediate `429`, so no request thread is
    held. -/
def loginGlobalLimit : Nat := 100

def loginWindowSeconds : Int := 900

/-- The most addresses whose failures are remembered; past it the least recent is forgotten. -/
def loginMaxAddresses : Nat := 4096

/-- How long attempts are refused after the `n`th failure in the window (`n ≥ limit`): 15 seconds,
    doubling, at most the window. -/
def loginBackoff (n : Nat) (limit : Nat := loginFailureLimit) : Int :=
  min loginWindowSeconds (15 * 2 ^ (min 10 (n - limit)))

def Lockout.wait (l : Lockout) (now : Int) : Option Int :=
  if now < l.lockedUntil then some (l.lockedUntil - now) else none

def Lockout.fail (l : Lockout) (now : Int) (limit : Nat) : Lockout :=
  let failures := (l.failures.filter (· > now - loginWindowSeconds)).push now
  { failures
  , lockedUntil := if failures.size ≥ limit then now + loginBackoff failures.size limit
                   else l.lockedUntil }

/-- Whether `l` holds nothing a later attempt is judged by. -/
private def Lockout.expired (l : Lockout) (now : Int) : Bool :=
  l.lockedUntil ≤ now && l.failures.all (· ≤ now - loginWindowSeconds)

/-- The groups of an IPv6 address, all eight, or `none` if it is not one. -/
def ipv6Groups (a : String) : Option (List String) := do
  let parts := a.splitOn "::"
  let split (s : String) : List String := if s.isEmpty then [] else s.splitOn ":"
  let groups ← match parts with
    | [whole] => pure (split whole)
    | [h, t] =>
      let (h, t) := (split h, split t)
      guard (h.length + t.length < 8)
      pure (h ++ List.replicate (8 - h.length - t.length) "0" ++ t)
    | _ => none
  guard (groups.length == 8 && groups.all fun g =>
    !g.isEmpty && g.length ≤ 4 &&
      g.all (fun c => c.isDigit || ('a' ≤ c.toLower && c.toLower ≤ 'f')))
  return groups.map fun g =>
    let g := (g.toLower.dropWhile (· == '0')).toString
    if g.isEmpty then "0" else g

/-- The key failed logins are counted under for `addr`: an IPv4 address as it is (an IPv4-mapped
    IPv6 one as its IPv4 address), an IPv6 address as its /64 — what one subscriber holds, and can
    pick any address of for each guess. -/
def addressKey (addr : String) : String :=
  let last := (addr.splitOn ":").getLast!
  if addr.contains ':' && last.contains '.' then last
  else match ipv6Groups addr with
    | some gs => ":".intercalate (gs.take 4) ++ "::/64"
    | none => addr

/-- The client a request is from: the last address of `X-Forwarded-For` when the request comes
    from the trusted proxy — the one that proxy added — and otherwise the socket's peer. A header
    from anyone else is ignored, or any client could claim a fresh address for every guess. The
    answer is the address's `addressKey`. -/
def clientAddress (st : State) (r : Req) : String :=
  let peer := r.peer.getD "unknown"
  addressKey <| if st.cfg.trustedProxy == some peer then
    match (r.header "x-forwarded-for").bind fun h =>
        ((h.splitOn ",").map (·.trimAscii.toString)).filter (!·.isEmpty) |>.getLast? with
    | some a => a
    | none => peer
  else peer

/-- What one rate limit counts: by address, how many attempts the window allows one, and — for
    the password — over all addresses, with how many the window allows them together. -/
private structure Limiter where
  byAddress : IO.Ref (Array (String × Lockout))
  limit     : Nat
  global    : Option (IO.Ref Lockout × Nat) := none

private def State.passwordLimiter (st : State) : Limiter :=
  { byAddress := st.loginByAddress, limit := loginFailureLimit
  , global := some (st.loginGlobal, loginGlobalLimit) }

/-- OpenID Connect sign-ins one address may start within `loginWindowSeconds` before it must
    wait. A sign-in that succeeds clears its address's count.

    There is no limit over all addresses together, as there is for the password: it would count
    every start, and a few hundred from a few dozen addresses would lock everyone out — the
    operator too, who may have no password and no API token to fall back on. A start guesses
    nothing, so there is nothing to slow down over all addresses; what a flood of starts could
    exhaust is the store of sign-ins under way, which is bounded (`Oidc.maxPending`, each kept at
    most `Oidc.pendingTtlSeconds`) on its own. -/
def oidcStartLimit : Nat := 10

private def State.oidcLimiter (st : State) : Limiter :=
  { byAddress := st.oidcByAddress, limit := oidcStartLimit }

/-- The seconds an attempt from `addr` must still wait, and whether because of its own address
    (`true`) or of all addresses together, or `none` if it may be made. -/
private def Limiter.wait (l : Limiter) (now : Int) (addr : String) :
    IO (Option (Int × Bool)) := do
  let mine := ((← l.byAddress.get).find? (·.1 == addr)).map (·.2)
  if let some w := mine.bind (·.wait now) then return some (w, true)
  if let some (global, _) := l.global then
    if let some w := (← global.get).wait now then return some (w, false)
  return none

/-- Count an attempt from `addr` against `l`. -/
private def Limiter.record (l : Limiter) (now : Int) (addr : String) : IO Unit := do
  if let some (global, limit) := l.global then
    -- Only whether the window holds `limit` attempts matters, so no more are kept.
    global.modify fun g =>
      let g := g.fail now limit
      { g with failures := g.failures.extract (g.failures.size - limit) g.failures.size }
  l.byAddress.modify fun t =>
    let mine := ((t.find? (·.1 == addr)).map (·.2)).getD {}
    let rest := (t.filter fun (a, x) => a != addr && !x.expired now)
    -- Bounded: forget the address whose last attempt is oldest.
    let rest := if rest.size < loginMaxAddresses then rest else
      (rest.qsort fun x y => x.2.failures.back?.getD 0 > y.2.failures.back?.getD 0).pop
    rest.push (addr, mine.fail now l.limit)

private def Limiter.clear (l : Limiter) (addr : String) : IO Unit :=
  l.byAddress.modify (·.filter (·.1 != addr))

/-- The seconds a password attempt from `addr` must still wait, and why, or `none` if it may be
    made: its own address's lock first, then the one over all addresses. -/
private def loginWait (st : State) (addr : String) : IO (Option (Int × String)) := do
  match ← st.passwordLimiter.wait (← st.clock) addr with
  | some (w, true) => return some (w, s!"too many failed logins; try again in {w} seconds")
  | some (w, false) =>
    return some (w, s!"too many failed logins from everywhere; try again in {w} seconds, or sign \
in with the API token")
  | none => return none

private def loginFailed (st : State) (addr : String) : IO Unit := do
  st.passwordLimiter.record (← st.clock) addr

private def loginSucceeded (st : State) (addr : String) : IO Unit :=
  st.passwordLimiter.clear addr

/-! ## Paths -/

def isJsonContentType : Option String → Bool
  | none   => false
  | some raw =>
    let ty := ((raw.splitOn ";").headD "").trimAscii.toString.toLower
    ty == "application/json" || (ty.startsWith "application/" && ty.endsWith "+json")

/-- The segments of an `/api/v1/…` path, each of which may name only itself: letters, digits,
    `-`, `_` and `.`, not `.` or `..`. Percent-escapes are not decoded, so `%2e%2e` is refused as a
    segment rather than read as a second spelling of `..`. -/
def apiSegments (path : String) : Option (List String) := do
  guard (path.startsWith "/api/v1/")
  let segs := ((path.drop "/api/v1/".length).toString.splitOn "/").filter (!·.isEmpty)
  guard (!segs.isEmpty)
  guard (segs.all fun s => s != "." && s != ".." &&
    s.all fun c => c.isAlphanum || c == '-' || c == '_' || c == '.')
  return segs

/-- The paths reachable without a credential. -/
def publicPaths : Array String :=
  #["/api/login", "/api/logout", "/api/session", "/api/openapi.json", "/api/oidc/login",
    Oidc.callbackPath]

/-! ## The API -/

/-- `docs/openapi.json`, embedded so that the spec describes the binary answering. Lake keys this
    module's build on its own source, not on the file it includes: after editing the spec, change
    this module too (or delete its build output) so that it is embedded again. -/
def openApiSpec : String := include_str "../docs/openapi.json"

private def items (xs : Array Json) : Json := .mkObj [("items", .arr xs)]

/-- The most items one page of a history holds, and what a page holds unless `limit` says. -/
def maxPageSize : Nat := 200

def defaultPageSize : Nat := 50

/-- Value `k` of a query string, undecoded. -/
def queryParam (query k : String) : Option String :=
  (query.splitOn "&").findSome? fun kv => match kv.splitOn "=" with
    | [a, b] => if a == k then some b else none
    | _ => none

/-- One page of `xs`, as `?limit=n&offset=m` names it (`defaultPageSize` and 0 unless they say):
    `{"items": [...], "nextOffset": …}`, `nextOffset` null on the last page. -/
private def page (query : String) (xs : Array Json) : IO Reply := do
  let num (k : String) (dflt : Nat) : Except String Nat :=
    match queryParam query k with
    | none => .ok dflt
    | some v => match v.toNat? with
      | some n => .ok n
      | none => .error s!"'{k}' must be a whole number"
  let (limit, offset) ← match num "limit" defaultPageSize, num "offset" 0 with
    | .ok l, .ok o => pure (l, o)
    | .error e, _ | _, .error e => return .error e .badRequest
  unless 1 ≤ limit && limit ≤ maxPageSize do
    return .error s!"'limit' must be between 1 and {maxPageSize}" .badRequest
  let next : Json := if offset + limit < xs.size then (offset + limit : Nat) else .null
  return .json (.mkObj [("items", .arr (xs.extract offset (offset + limit))),
                        ("nextOffset", next)])

private def parseBody (body : String) : Except String Json :=
  (Json.parse body).mapError (s!"the body is not valid JSON: " ++ ·)

/-- `readyTarget` of a write of a repository's settings: left out keeps it (`none`), `null` clears
    it, a whole number from 1 to `maxReadyTarget` sets it. -/
def readyTargetOf (j : Json) : Except String (Option (Option Nat)) :=
  match j.getObjVal? "readyTarget" with
  | .error _ => .ok none
  | .ok .null => .ok (some none)
  | .ok v => match v.getNat? with
    | .ok n => if 1 ≤ n && n ≤ maxReadyTarget then .ok (some (some n))
      else .error s!"'readyTarget' must be a whole number from 1 to {maxReadyTarget}, or null"
    | .error _ => .error s!"'readyTarget' must be a whole number from 1 to {maxReadyTarget}, or \
null"

/-- What the GitHub proxy lets post-review actions do on `repo`: the deployment's list
    (`DIFF_REVIEWER_POST_ALLOWLIST_FILE`), or, without one, what the repository's post-review
    actions of before did, which the proxy was set up for (`PostActions.allowedOfActions`). -/
def allowlistFor (st : State) (repo : Repo) : PostActions.Allowlist :=
  match st.services.limits.postAllowlist with
  | some l => l
  | none => [(repo.slug.toLower, PostActions.allowedOfActions repo.postActions)]

/-- `repo` as the API answers it: each preset with what the GitHub proxy would refuse of it
    (`notAllowed`, `PostActions.presetRefusals`), whether the deployment names what the proxy
    allows (`postAllowlist`), and where what is allowed is read from (`allowedFrom`). -/
def repoJson (st : State) (repo : Repo) : Json :=
  let list := allowlistFor st repo
  let presets := repo.presets.map fun p =>
    p.toJson.setObjVal! "notAllowed"
      (.arr ((PostActions.presetRefusals (some list) repo.slug p).map Json.str).toArray)
  let file := st.services.limits.postAllowlist.isSome
  repo.toJson.setObjVal! "presets" (.arr presets.toArray)
    |>.setObjVal! "postAllowlist" file
    |>.setObjVal! "allowedFrom" (if file then "file" else "legacyActions")

/-- Register a repository or change its settings. Every field is optional. `prType` fixes the pull
    request type of the repository's reviews (a type of its current rubric; `""` for none, the
    agent's pick), which a fan-out needs (`DiffReviewer.Fanout`), and `maxFanout` bounds the
    sub-runs one review fans out to; `incremental` turns incremental re-review on or off, and
    `checkSuggestions` whether the agent is asked to check its suggestions; `reReviewTriggers`
    names what puts a pull request back in the inbox's *waiting for me* (`Trigger.ofString?`);
    `presets` lists the triage presets a review's post-review actions are taken from
    (`PostActions.presetsOfJson`); `readyTarget` how many pull requests discovery keeps ready
    (`readyTargetOf`: `null` clears it). All seven are kept when left out. `mode` and
    `autoReview` take their defaults when left out, as they always have; `trustedReviewers` keeps
    what it was, so that a client that does not know it cannot wipe it. The style notes are no
    setting: they are the rubrics repository's `<owner>/<name>/style.md`, and `styleNotes` (or
    `fromProposal`) is refused, saying so.
    `version`, when given, is the version of the settings last read (0 for a repository not
    registered), and the write is a `409` if they have changed since. -/
private def putRepo (st : State) (owner name body : String) : IO Reply := do
  unless validSlugPart owner && validSlugPart name do
    return .error s!"'{owner}/{name}' is not a GitHub repository name" .badRequest
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let mode ← match j.getObjVal? "mode" with
    | .error _ | .ok .null => pure PostingMode.staged
    | .ok (.str s) => match PostingMode.ofString? s with
      | some m => pure m
      | none => return .error s!"'mode' must be 'staged' or 'direct', not '{s}'" .badRequest
    | .ok _ => return .error "'mode' must be a string" .badRequest
  let autoReview ← match j.getObjVal? "autoReview" with
    | .error _ | .ok .null => pure false
    | .ok (.bool b) => pure b
    | .ok _ => return .error "'autoReview' must be true or false" .badRequest
  let trusted ← match j.getObjVal? "trustedReviewers" with
    | .error _ | .ok .null => pure none
    | .ok (.arr xs) =>
      let some logins := xs.toList.mapM (·.getStr?.toOption)
        | return .error "'trustedReviewers' must be an array of GitHub logins" .badRequest
      if let some bad := logins.find? (!validLogin ·) then
        return .error s!"'{bad}' is not a GitHub login" .badRequest
      if logins.length > maxTrustedReviewers then
        return .error s!"'trustedReviewers' names {logins.length} logins; at most \
{maxTrustedReviewers}" .badRequest
      pure (some logins)
    | .ok _ => return .error "'trustedReviewers' must be an array of GitHub logins" .badRequest
  for k in ["styleNotes", "fromProposal"] do
    if (j.getObjVal? k).isOk then
      return .error s!"'{k}': the style notes are no setting of the platform's; they are \
{owner.toLower}/{name.toLower}/style.md in the rubrics repository — change them there" .badRequest
  let evalShare ← match j.getObjVal? "evalShare" with
    | .error _ | .ok .null => pure none
    | .ok v => match v.getNat? with
      | .ok n =>
        unless n ≤ 100 do return .error "'evalShare' must be between 0 and 100" .badRequest
        pure (some n)
      | .error _ => return .error "'evalShare' must be a whole number of percent" .badRequest
  let expected ← match j.getObjVal? "version" with
    | .error _ | .ok .null => pure none
    | .ok v => match v.getNat? with
      | .ok n => pure (some n)
      | .error _ => return .error "'version' must be a whole number" .badRequest
  -- The fixed type must be one the rubric names now; `""` clears it.
  let prType ← match j.getObjVal? "prType" with
    | .error _ | .ok .null => pure none
    | .ok (.str "") => pure (some none)
    | .ok (.str t) =>
      let doc ← Rubrics.current owner.toLower name.toLower
      unless (doc.bind (·.findType? t)).isSome do
        return .error s!"'prType' must name a pull request type of the repository's rubric, \
or be \"\" for none; '{t}' is not one" .badRequest
      pure (some (some t))
    | .ok _ => return .error "'prType' must be a pull request type's name, or \"\"" .badRequest
  let maxFanout ← match j.getObjVal? "maxFanout" with
    | .error _ | .ok .null => pure none
    | .ok v => match v.getNat? with
      | .ok n =>
        unless 1 ≤ n && n ≤ maxFanoutLimit do
          return .error s!"'maxFanout' must be between 1 and {maxFanoutLimit}" .badRequest
        pure (some n)
      | .error _ => return .error "'maxFanout' must be a whole number" .badRequest
  let incremental ← match j.getObjVal? "incremental" with
    | .error _ | .ok .null => pure none
    | .ok (.bool b) => pure (some b)
    | .ok _ => return .error "'incremental' must be true or false" .badRequest
  let checkSuggestions ← match j.getObjVal? "checkSuggestions" with
    | .error _ | .ok .null => pure none
    | .ok (.bool b) => pure (some b)
    | .ok _ => return .error "'checkSuggestions' must be true or false" .badRequest
  let triggers ← match j.getObjVal? "reReviewTriggers" with
    | .error _ | .ok .null => pure none
    | .ok (.arr xs) =>
      let some names := xs.toList.mapM (·.getStr?.toOption)
        | return .error "'reReviewTriggers' must be an array of trigger names" .badRequest
      if names.length > maxTriggers then
        return .error s!"'reReviewTriggers' names {names.length} triggers; at most {maxTriggers}"
          .badRequest
      let mut ts : List Trigger := []
      for n in names do
        let some t := Trigger.ofString? n
          | return .error s!"'{n}' is not a re-review trigger: mention, reRequest, newCommits or \
labelRemoved:<label>" .badRequest
        unless ts.contains t do ts := ts ++ [t]
      pure (some ts)
    | .ok _ => return .error "'reReviewTriggers' must be an array of trigger names" .badRequest
  if (j.getObjVal? "postActions").isOk then
    return .error "'postActions' is replaced by 'presets' (API 1.33.0): a review's actions are \
taken from the repository's presets" .badRequest
  let presets ← match j.getObjVal? "presets" with
    | .error _ | .ok .null => pure none
    | .ok a => match PostActions.presetsOfJson a with
      | .ok ps => pure (some ps)
      | .error e => return .error e .badRequest
  let readyTarget ← match readyTargetOf j with
    | .ok t => pure t
    | .error e => return .error e .badRequest
  match ← Platform.putRepo owner name
      { mode, autoReview, trustedReviewers := trusted, evalShare, prType, maxFanout
      , incremental, checkSuggestions, reReviewTriggers := triggers, presets, readyTarget
      , expected } with
  | .ok (existed, repo) => return .json (repoJson st repo) (if existed then .ok else .created)
  | .error (.invalid why) => return .error why .badRequest
  | .error (.conflict why) => return .error why .conflict
  | .error .notFound => return .error "not found" .notFound

/-- A job as `GET` answers it: with the states of its sub-runs, when it is fanned out (empty when it
    is not), what the editor dropped and merged of their reviews (`edited`, `Fanout.editedJson`) —
    counted alone in a list (`listed`, `editedCounts`) — the agent runs a person started on it
    (`agentRuns`, newest first, at most `Runs.maxRunsShown`), how many replies to the operator's
    notes are news on it (`unreadReplies`, of `Notes.unreadByJob`), and — for a
    job of before rubrics
    lived in git — the commit its rubric version was exported as (`Rubrics.withLegacySha`). -/
private def jobJson (job : Job) (subs : Array Fanout.SubRun) (runs : Array Job)
    (unread : Std.HashMap String Nat) (listed := false) : IO Json :=
  let edited := if listed then ("editedCounts", Fanout.editedJson subs Edit.State.countsJson)
    else ("edited", Fanout.editedJson subs)
  Rubrics.withLegacySha job (job.toJson.setObjVal! "subRuns" (.arr (subs.map (·.toJson)))
    |>.setObjVal! edited.1 edited.2
    |>.setObjVal! "unreadReplies" (unread.getD job.id 0)
    |>.setObjVal! "agentRuns" (.arr ((runs.extract 0 Runs.maxRunsShown).map Runs.runJson)))

/-- `job` as `GET /api/v1/jobs/{id}` answers it, with whether its run is an eval run
    (`evalRun`): a review of one, or a judge. -/
private def oneJobJson (job : Job) : IO Json := do
  let runs ← Runs.runsOf job.id
  let j ← jobJson job (← Fanout.current job.id) runs (← Notes.unreadByJob (some job.id))
  -- What its agent's build and suggestion checks came to, and each agent run's (`Checks`).
  let checkSuggestions := (← Platform.findRepo job.owner job.name).any (·.checkSuggestions)
  let listed := runs.extract 0 Runs.maxRunsShown
  let shown ← (listed.zip (← Checks.runsJson listed checkSuggestions)).mapM fun (r, c) => do
    -- What the editor of a run left out of what went into this draft.
    let edited ← if r.status? == some .merged then
        Fanout.editedJson <$> Fanout.current r.id else pure Json.null
    return (Runs.runJson r).setObjVal! "checks" c |>.setObjVal! "edited" edited
  let j ← if job.kind? == some .picker then
      pure (j.setObjVal! "picker" (← Discovery.pickerJson job))
    else pure j
  let evalRun := job.kind? == some .judge || (← Eval.isEvalJob job)
  return j.setObjVal! "evalRun" evalRun
    |>.setObjVal! "heldOut" (evalRun && (← Eval.isHeldOut job))
    |>.setObjVal! "checks" (← Checks.jobJson job checkSuggestions)
    |>.setObjVal! "agentRuns" (.arr shown)

/-- A review a person starts without the agent (`"agent": false`): the pull request is read from
    GitHub, which must have it open, at `headSha` when that is named; the review job of its head
    under way is answered (`200`), or a new draft (`201`) (`Runs.openForHead`). -/
private def openReview (st : State) (repo : Repo) (prNumber : Nat) (headSha : Option String) :
    IO Reply := do
  let some gh := st.services.github
    | return .error Workers.DiffError.unavailable.message .serviceUnavailable
  let p ← match ← gh.getPull repo.owner repo.name prNumber with
    | .ok p => pure p
    | .error e => return .error s!"the pull request could not be read: {e.message}" .badGateway
  if p.state != "open" then
    return .error s!"{repo.slug}#{prNumber} is {p.state}; only an open pull request is reviewed"
      .conflict
  if let some sha := headSha then
    unless sha == p.headSha.toLower do
      let why := s!"the head of {repo.slug}#{prNumber} is {p.headSha} now, not {sha}; reload it"
      return .error why .conflict
  let (made, job) ← Runs.openForHead repo p
  return .json (← oneJobJson job) (if made then .created else .ok)

/-- The pull request a reference names: its GitHub URL —
    `https://github.com/<owner>/<repo>/pull/<n>`, with or without the scheme, `www.`, a page after it (`/files`, `/commits`, …), a query, an
    anchor or a trailing slash — or `owner/repo#n`. Names in lower case. -/
def pullOfRef (ref : String) : Option (String × String × Nat) := do
  let s := ref.trimAscii.toString
  let part (p : String) : Option String :=
    if p.isEmpty || !p.all (fun c => c.isAlphanum || c == '-' || c == '_' || c == '.') then none
    else some p.toLower
  let number (n : String) : Option Nat := do
    let k ← n.toNat?
    if k == 0 then none else some k
  if let [o, rn] := s.splitOn "/" then
    if let [r, n] := rn.splitOn "#" then
      return (← part o, ← part r, ← number n)
  let s := (s.splitOn "#").head!
  let s := (s.splitOn "?").head!
  let s := if s.startsWith "https://" then (s.drop 8).toString
    else if s.startsWith "http://" then (s.drop 7).toString else s
  let s := if s.startsWith "www." then (s.drop 4).toString else s
  match (s.splitOn "/").filter (!·.isEmpty) with
  | "github.com" :: o :: r :: "pull" :: n :: _ => return (← part o, ← part r, ← number n)
  | _ => none

/-- `POST /api/v1/open` with `{"ref": …}`: the review of a pull request, from its GitHub URL or
    `owner/repo#n` (`pullOfRef`), for the header's box. The review job of its head as GitHub has it
    now — any that stands (under way, a draft, posted or rejected), the agent's included, but no
    agent run of another, no calibration or eval review — is answered (`200`); else a person's
    empty draft of that head, which queues nothing (`201`, as `"agent": false` makes one). A
    reference that is no pull request is a `400`, a repository not registered a `404`. -/
private def openRef (st : State) (body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let ref := (j.getObjValAs? String "ref").toOption.getD ""
  let some (owner, name, number) := pullOfRef ref
    | return .error s!"'{ref.trimAscii}' is not a pull request: paste its GitHub URL \
(https://github.com/<owner>/<repo>/pull/<n>) or write owner/repo#n" .badRequest
  unless number ≤ maxPrNumber do
    return .error s!"#{number} is past the pull requests the platform reviews" .badRequest
  let some repo ← Platform.findRepo owner name
    | return .error s!"{owner}/{name} is not registered on the platform; register it under \
Repositories first" .notFound
  let some gh := st.services.github
    | return .error Workers.DiffError.unavailable.message .serviceUnavailable
  let p ← match ← gh.getPull repo.owner repo.name number with
    | .ok p => pure p
    | .error e =>
      let why := s!"{repo.slug}#{number} could not be read from GitHub: {e.message}"
      return .error why .badGateway
  let standing : List JobStatus := [.pending, .queued, .running, .draft, .approved, .posted,
    .rejected]
  for job in ← Platform.jobsOfPull repo.owner repo.name number do
    if job.isReview && !job.isRun && job.headSha == some p.headSha.toLower &&
        job.status?.any (standing.contains ·) then
      unless ← Eval.isEvalJob job do return .json (← oneJobJson job)
  if p.state != "open" then
    return .error s!"{repo.slug}#{number} is {p.state} and has no review of its head; only an \
open pull request is reviewed" .conflict
  let (made, job) ← Runs.openForHead repo p
  return .json (← oneJobJson job) (if made then .created else .ok)

private def createJob (st : State) (body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let some owner := (j.getObjValAs? String "owner").toOption
    | return .error "the body must name the repository's 'owner'" .badRequest
  let some name := (j.getObjValAs? String "name").toOption
    | return .error "the body must name the repository's 'name'" .badRequest
  let some prNumber := (j.getObjValAs? Nat "prNumber").toOption
    | return .error "the body must name the pull request as a whole number 'prNumber'" .badRequest
  unless 1 ≤ prNumber && prNumber ≤ maxPrNumber do
    return .error s!"'prNumber' must be between 1 and {maxPrNumber}" .badRequest
  let headSha ← match j.getObjVal? "headSha" with
    | .error _ | .ok .null => pure none
    | .ok (.str sha) =>
      let sha := sha.toLower
      unless validSha sha do
        return .error s!"'headSha' must be a whole commit id (40 or 64 hex digits), not '{sha}'"
          .badRequest
      pure (some sha)
    | .ok _ => return .error "'headSha' must be a string" .badRequest
  let agent ← match j.getObjVal? "agent" with
    | .error _ | .ok .null => pure true
    | .ok (.bool b) => pure b
    | .ok _ => return .error "'agent' must be true or false" .badRequest
  let some repo ← Platform.findRepo owner.toLower name.toLower
    | return .error s!"{owner}/{name} is not a registered repository" .notFound
  unless agent do return ← openReview st repo prNumber headSha
  let job ← Platform.createJob repo prNumber headSha
  return .json job.toJson .created

/-- The `version` a write names: the version of the job the client last read. -/
private def versionOf (j : Json) : Except String Nat :=
  match j.getObjValAs? Nat "version" with
  | .ok v => .ok v
  | .error _ => .error "the body must carry the job's 'version', as last read"

private def updateReply : Except Platform.UpdateError Job → Reply
  | .ok job => .json job.toJson
  | .error .notFound => .error "not found" .notFound
  | .error (.conflict why) => .error why .conflict
  | .error (.invalid why) => .error why .badRequest

/-- `updateReply`, the job as `GET` answers it (`oneJobJson`): for the writes the job's page makes,
    which shows what they answer, its checks and what its editor left out among it. -/
private def wholeReply : Except Platform.UpdateError Job → IO Reply
  | .ok job => return .json (← oneJobJson job)
  | .error e => return updateReply (.error e)

/-- The checks every person's write makes on the job it is about: this build understands its
    status, and it is the version the client read. -/
private def current (job : Job) (version : Nat) : Except Platform.UpdateError JobStatus := do
  let some st := job.status?
    | throw (.conflict s!"job {job.id} is '{job.statusRaw}', a status this build does not know; \
it is left as it is")
  unless job.version == version do
    throw (.conflict s!"job {job.id} has changed since it was read (version {version}, now \
{job.version}); reload it")
  return st

/-- The rubric a job's review is checked against: the one it was reviewed by — at the commit it
    is pinned to, or its version of before — and for a job that names none (not reviewed by the
    agent) the repository's in use now; `none` when there is none. An error when that cannot be
    read. -/
private def rubricOfJob (st : State) (job : Job) : IO (Except String (Option Rubric)) := do
  if job.rubricSha.isNone && job.rubricVersion.isNone then
    return .ok (← Rubrics.current job.owner job.name)
  return (← Rubrics.ofJob st.services.rubricsAt job).map (·.rubric)

/-- Whether a person may edit `job`'s review now, read at `version`. -/
private def reviewEditable (version : Nat) (job : Job) : Except Platform.UpdateError Unit := do
  let id := job.id
  let st ← current job version
  if let some why := job.claimBlocks then throw (.conflict why)
  -- A calibration job's review is what the agent submitted, scored as it was; an agent run's
  -- goes into its job's draft, which is edited instead.
  unless job.isReview do
    throw (.conflict s!"job {id} is a {job.kindRaw.getD "review"} job; its review is not edited")
  if let some p := job.runFor then
    throw (.conflict s!"job {id} is an agent run of job {p}; edit that job's review")
  unless st.personCanEdit do
    throw (.conflict s!"job {id} is {st.toString}; its review is not edited now")
  if let some (.error e) := job.review? then
    throw (.conflict s!"job {id}'s stored review cannot be read by this build ({e}); it is \
left as it is")

/-- Replace a job's review. The body is `{"version": n, "review": {...}}`. Editing makes the job a
    draft again — an approval was of the review as it was. The categories are checked against the
    rubric the job was reviewed against, comments without an id are given one, and the review is
    appended to the job's history as a person's. -/
private def putReview (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let review ← match j.getObjVal? "review" >>= Review.ofJson with
    | .ok r => pure r
    | .error e => return .error s!"'review' is not a review: {e}" .badRequest
  if let .error e := review.validate then return .error s!"'review': {e}" .badRequest
  let editable := reviewEditable version
  let some job ← Platform.findJob id | return .error "not found" .notFound
  -- The checks of the job first: a stale page is told to reload before anything else.
  if let .error e := editable job then return updateReply (.error e)
  -- Only a category the edit adds or changes is checked: one the agent gave under the rubric it
  -- reviewed by is the agent's, and stays as it was.
  let stored := match job.review? with
    | some (.ok r) => r.comments
    | _ => []
  let changed (c : InlineComment) : Bool := match c.id with
    | none => true
    | some i => (stored.find? (·.id == some i)).map (·.category) != some c.category
  match ← rubricOfJob st job with
  | .error e => return .error e .conflict
  | .ok doc =>
    let allowed := (doc.map (·.categoriesFor job.prType)).getD []
    if let .error e := review.checkCategories allowed changed then
      return .error s!"'review': {e}" .badRequest
  let review ← review.assignIds
  wholeReply <| ← Platform.updateJob id (revision := Job.revisionBy .person) fun job => do
    editable job
    -- A person's edit ends the platform's own attempts to post; the review keeps its actions.
    return { job.setReview review with
               statusRaw := JobStatus.draft.toString, postDirect := false }

/-- The reply to an eval write refused. -/
private def evalError : Eval.Error → Reply
  | .notFound => .error "not found" .notFound
  | .invalid why => .error why .badRequest
  | .conflict why => .error why .conflict
  | .capped why => .error why .tooManyRequests

/-- Make a person's decision on a job. The body is `{"status": …, "version": n}`. A review is not
    approved on its own any more: it is posted (`postJob`). The review's post-review actions stay
    with it through every move but another run (`pending`). Running a failed calibration job again
    charges its repository's daily cap of calibration jobs, as a new one does: `429` past it; an
    eval review or judge, the daily cap of eval jobs. -/
private def setStatus (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let some to := (j.getObjValAs? String "status").toOption.bind JobStatus.ofString?
    | return .error "'status' must be rejected, stale, draft or pending" .badRequest
  if to == .approved then
    return .error "a review is not approved any more, it is posted: POST \
/api/v1/jobs/{id}/post (API 1.33.0)" .badRequest
  if (j.getObjVal? "postActions").isOk then
    return .error "'postActions' are the review's own now: PUT /api/v1/jobs/{id}/actions \
(API 1.33.0)" .badRequest
  -- A proposal is decided as a proposal, and a failed one asked for again as a new one: its job's
  -- status is the platform's.
  if let some job ← Platform.findJob id then
    if job.kind? == some .proposal then
      return .error s!"job {id} is a rubric proposal: merge or close the pull request of the \
proposal it wrote, or ask for a new one" .conflict
    -- A run's status is the platform's: it is run again from its job, as a new run.
    if let some p := job.runFor then
      return .error s!"job {id} is an agent run of job {p}; run the agent again from that job"
        .conflict
    if job.kind? == some .curation then
      return .error s!"job {id} is an eval curator: accept or reject its picks, or ask for a \
new one" .conflict
    if job.kind? == some .picker then
      return .error s!"job {id} is a picker: its picks are made into review jobs by the \
platform; run its rule again for a new one" .conflict
    -- An eval job — a review of an eval run, or a judge — is run again against the eval cap.
    let evalReview ← Eval.isEvalJob job
    if job.kind? == some .judge || (evalReview && to == .pending) then
      unless to == .pending do
        return .error s!"job {id} is an eval judge; its judgement is the platform's, and a \
failed one is only run again (pending)" .conflict
      return match ← Eval.retryJob id version st.services.limits.maxEvalJobsPerDay with
        | .ok j => .json j.toJson
        | .error e => evalError e
  if to == .pending then
    if let some job ← Platform.findJob id then
      if job.kind? == some .calibration then
        return match ← Calibration.retryJob id version
            st.services.limits.maxCalibrationJobsPerDay with
          | .ok j => .json j.toJson
          | .error .notFound => .error "not found" .notFound
          | .error (.invalid why) => .error why .badRequest
          | .error (.conflict why) => .error why .conflict
          | .error (.capped why) => .error why .tooManyRequests
  wholeReply <| ← Platform.updateJob id fun job => do
    let st ← current job version
    if let some why := job.claimBlocks then throw (.conflict why)
    unless st.personCanMove to do
      throw (.conflict s!"job {id} is {st.toString} and cannot be made {to.toString} from here")
    -- Another run: the entry of the last one is history, and so is why it failed.
    if to == .pending then
      return { job with statusRaw := to.toString, queueEntry := none, error := none
                        postDirect := false, fanoutRound := none, incrementalHead := none
                        postActionsRaw := none, postActionsByPerson := false
                        postActionsSeq := none }
    -- A person's move ends the platform's own attempts to post. The review keeps its actions.
    return { job with statusRaw := to.toString, postDirect := false }

/-- Why job `job`'s review is not posted as it is: what the agent proposed and the person has not
    taken or left, or no review. -/
private def postBlocked (job : Job) : Option String :=
  let id := job.id
  match job.review? with
  | some (.ok r) =>
    -- What the agent proposed is the person's to take or leave before anything is posted.
    let n := Runs.proposals r
    if n > 0 then
      some s!"job {id}'s review holds {n} comment{if n == 1 then "" else "s"} the agent \
proposed; accept or delete {if n == 1 then "it" else "them"} first"
    else if Runs.summaryPending r then
      some s!"job {id}'s review holds the summary and decision an agent run proposed; use them \
or set them aside first"
    else none
  | some (.error e) => some s!"job {id}'s review does not parse ({e})"
  | none => some s!"job {id} has no review to post"

/-- Why the review's post-review actions are not posted as they are: not those the page showed
    (`seen`, the actions as `Action.toJson` gives them, when it names them), or one the GitHub
    proxy would refuse (`PostActions.refusal`). -/
private def actionsBlocked (list : PostActions.Allowlist) (job : Job) (seen : Option Json) :
    Option String :=
  let stored := job.postActions.toList.map (·.action)
  let differs := match seen with
    | none => !stored.isEmpty
    | some (.arr xs) => match xs.toList.mapM PostActions.Action.ofJson with
      | .ok as => as.length != stored.length || (as.zip stored).any fun (a, b) => !a.same b
      | .error _ => true
    | some _ => true
  if differs then
    some s!"job {job.id}'s post-review actions changed since the page read them; reload it"
  else
    let refused := (job.postActions.toList.filter (·.state != .done)).filterMap fun r =>
      (PostActions.refusal (some list) s!"{job.owner}/{job.name}" r.action).map
        (s!"{r.action.name}: " ++ ·)
    if refused.isEmpty then none
    else some s!"the GitHub proxy would refuse what job {job.id} does after the post — \
{"; ".intercalate refused}. Remove those actions, or have the proxy allow them first"

/-- Post a review to GitHub, with its post-review actions after it: what approving and posting
    were, in one step. The body is `{"version": n}` and, from the page, `"actions"`, the review's
    actions as it showed them, which must be what the review holds (`409` otherwise). A draft
    becomes `approved` — its post asked for — and is posted at once; an `approved` one, whose post
    failed, is posted again. `502` when GitHub refuses, with the job — `approved`, the reason in
    its `error` — beside the message. -/
private def postJob (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let seen := (j.getObjVal? "actions").toOption
  let some job ← Platform.findJob id | return .error "not found" .notFound
  -- What runs after the post is what the page showed: a post of a review holding actions names
  -- them, rather than posting whatever is stored.
  if seen.isNone && !job.postActions.isEmpty then
    return .error s!"job {id}'s review holds post-review actions: name those shown in 'actions' \
(API 1.33.0)" .badRequest
  let list ← match ← Platform.findRepo job.owner job.name with
    | some repo => pure (allowlistFor st repo)
    | none => pure []
  let check := fun (j : Job) => actionsBlocked list j seen
  let version ← if job.status? == some .draft then
      let asked ← Platform.updateJob id fun job => do
        let _ ← current job version
        if let some why := job.claimBlocks then throw (.conflict why)
        if let some why := job.notPostable then throw (.conflict why)
        if let some why := postBlocked job then throw (.conflict why)
        if let some why := check job then throw (.conflict why)
        return { job with statusRaw := JobStatus.approved.toString, postDirect := false
                          error := none }
      match asked with
      | .ok j => pure j.version
      | .error e => return updateReply (.error e)
    else
      if let some why := check job then return .error why .conflict
      pure version
  -- Checked again in the claim's transaction: the actions are written without a new version.
  match ← Workers.postJob st.services id (some version) (actionsCheck := check) with
  | .ok job => return .json job.toJson
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict
  | .error .unavailable =>
    return .error "GitHub is not configured (DIFF_REVIEWER_GITHUB_TOKEN_FILE)" .serviceUnavailable
  | .error (.github why job) =>
    return .json (.mkObj [("error", s!"GitHub refused the review: {why}"), ("job", job.toJson)])
      .badGateway

/-- Set the post-review actions of a job's review: `PUT /api/v1/jobs/{id}/actions` with
    `{"actions": [...]}`, each `{"preset": id}` or one action of a preset as the page shows it
    (`PostActions.plan`). Taken from the repository's presets only. Written without a new version
    (`Platform.setReviewActions`), so that edits of the review under way are not refused for it;
    the post names the actions it shows. Not on a job whose review is not edited now. -/
private def putActions (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let some wanted := (j.getObjVal? "actions").toOption
    | return .error "the body must carry 'actions', an array" .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  let some repo ← Platform.findRepo job.owner job.name
    | return .error s!"{job.owner}/{job.name} is not registered any more" .conflict
  let runs ← match PostActions.plan repo.presets wanted with
    | .ok rs => pure rs
    | .error e => return .error e .badRequest
  let seq ← match j.getObjVal? "seq" with
    | .error _ | .ok .null => pure none
    | .ok v => match v.getNat? with
      | .ok n => pure (some n)
      | .error _ => return .error "'seq' must be a whole number" .badRequest
  -- Nothing the GitHub proxy would refuse is added; one the review held before may stay, to be
  -- removed.
  let list := allowlistFor st repo
  let held := job.postActions.toList.map (·.action)
  let refused := (runs.toList.filter fun r => !held.any (·.same r.action)).filterMap fun r =>
    (PostActions.refusal (some list) repo.slug r.action).map (s!"{r.action.name}: " ++ ·)
  unless refused.isEmpty do
    return .error s!"not allowed yet — {"; ".intercalate refused}" .badRequest
  let set ← Platform.setReviewActions id (seq := seq) fun job => do
    if let some why := job.claimBlocks then throw (.conflict why)
    unless job.isReview && job.runFor.isNone do
      throw (.conflict s!"job {id} is no review a person posts; it holds no post-review actions")
    unless job.status?.any (·.personCanEdit) do
      throw (.conflict s!"job {id} is {job.statusRaw}; its post-review actions are not changed \
now")
    return if runs.isEmpty then none else some (PostActions.runsToRaw runs)
  match set with
  | .ok j => return .json (← oneJobJson j)
  | .error e => return updateReply (.error e)

/-- Run the post-review actions of a posted job that are not done: a person's retry
    (`Workers.runPostActions`), the only way an action left `pending` by a crash after the post is
    run. An action the job keeps that this build does not read is never run. The body is
    `{"version": n}`. Answers the job, each action with what became of it. -/
private def runActions (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  unless job.version == version do
    return .error s!"job {id} has changed since it was read (version {version}, now \
{job.version}); reload it" .conflict
  match ← Workers.runPostActions st.services id with
  | .ok job => return .json (← oneJobJson job)
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict
  | .error .unavailable =>
    return .error "GitHub is not configured (DIFF_REVIEWER_GITHUB_TOKEN_FILE)" .serviceUnavailable
  | .error (.github why _) => return .error why .badGateway

/-- Settle a claimed job without posting. The body is `{"version": n}`. -/
private def reconcileJob (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  match ← Workers.reconcileJob st.services id version with
  | .ok job => return .json job.toJson
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict
  | .error .unavailable =>
    return .error "GitHub is not configured (DIFF_REVIEWER_GITHUB_TOKEN_FILE)" .serviceUnavailable
  | .error (.github why job) =>
    return .json (.mkObj [("error", why), ("job", job.toJson)]) .badGateway

private def diffReply (st : State) (job : Job) (text : Bool) : IO Reply := do
  match ← Workers.diffOf st.services job with
  | .ok (head, diff) =>
    if text then
      return { status := .ok, body := diff.toUTF8, contentType := "text/plain; charset=utf-8"
             , headers := [("Cache-Control", "no-store")] }
    return .json (.mkObj [("headSha", head), ("diff", diff)])
  | .error .noHead => return .error Workers.DiffError.noHead.message .conflict
  | .error .unavailable => return .error Workers.DiffError.unavailable.message .serviceUnavailable
  | .error (.tooLarge why) => return .error why .payloadTooLarge
  | .error (.github why) => return .error s!"the diff could not be read: {why}" .badGateway

/-- The largest file `fileReply` answers: 1 MiB. -/
def maxFileBytes : Nat := 1024 * 1024

/-- How long a file GitHub has no text of is not asked for again, in seconds: too large, not text,
    or not there. -/
def fileRefusalSeconds : Int := 600

/-- The most such files remembered: the newest. -/
def maxFileRefusals : Nat := 200

/-- `GET /api/v1/jobs/{id}/file?path=…`: file `path` of the job's repository at the job's head
    commit, for the front-end to show more of it around the diff's hunks. Only a file the job's diff
    shows on its new side: another path is refused before GitHub is asked, and so are one the diff
    deletes or renames away and a binary one. Read with `GitHub.Client.fileAt`, then kept as the
    diffs are (`Platform.cacheFile`). -/
private def fileReply (st : State) (job : Job) (query : String) : IO Reply := do
  let some params := Oidc.queryParams query
    | return .error "the query does not decode" .badRequest
  let path ← match Oidc.param params "path" with
    | .ok (some p) => pure p
    | .ok none => return .error "name the file: ?path=…" .badRequest
    | .error e => return .error e .badRequest
  let (head, diff) ← match ← Workers.diffOf st.services job with
    | .ok d => pure d
    | .error .noHead => return .error Workers.DiffError.noHead.message .conflict
    | .error .unavailable =>
      return .error Workers.DiffError.unavailable.message .serviceUnavailable
    | .error (.tooLarge why) => return .error why .payloadTooLarge
    | .error (.github why) => return .error s!"the diff could not be read: {why}" .badGateway
  let patches := Interdiff.parse diff
  let some patch := patches.find? (·.newPath == some path)
    | return .error (if patches.any (·.oldPath == some path) then
        s!"the pull request deletes {path}, or renames it: it is not there at {head}"
        else s!"the diff of job {job.id} does not name {path}") .notFound
  let binary := s!"{path} is not a text file"
  if patch.binary then return .error binary .unsupportedMediaType
  let answer (text : String) : Reply :=
    .json (.mkObj [("headSha", head), ("path", path), ("text", text)])
  if let some text ← Platform.cachedFile job.owner job.name head path then return answer text
  let now ← st.clock
  let key := s!"{job.owner}/{job.name}@{head}:{path}"
  if let some (_, reply, until_) := (← st.fileRefusals.get).find? (·.1 == key) then
    if now < until_ then return reply
  let some gh := st.services.github
    | return .error Workers.DiffError.unavailable.message .serviceUnavailable
  let refuse (why : String) (status : Status) : IO Reply := do
    let reply := Reply.error why status
    st.fileRefusals.modify fun rs =>
      let rs := (rs.filter fun (k, _, t) => k != key && now < t).push
        (key, reply, now + fileRefusalSeconds)
      rs.extract (rs.size - maxFileRefusals) rs.size
    return reply
  let tooLarge := s!"{path} is larger than {maxFileBytes} bytes, the most the platform shows"
  match ← gh.fileAt job.owner job.name path head with
  | .ok none =>
    refuse s!"GitHub has no {path} at {head}: the commit may be gone from it" .notFound
  | .ok (some text) =>
    if text.utf8ByteSize > maxFileBytes then return ← refuse tooLarge .payloadTooLarge
    if text.contains '\x00' then return ← refuse binary .unsupportedMediaType
    Platform.cacheFile job.owner job.name head path text
    return answer text
  | .error (.tooLarge _) => refuse tooLarge .payloadTooLarge
  | .error (.notText _) =>
    refuse s!"{path} is not UTF-8 text, which is all the platform shows" .unsupportedMediaType
  | .error (.rateLimited why) =>
    return .error s!"GitHub's rate limit is reached, try again later: {why}" .serviceUnavailable
  | .error e => return .error s!"{path} could not be read: {e.message}" .badGateway

/-- The diff of the changes an incremental re-review reviews, as text: `since` must be the head its
    previous review was of (`400` otherwise, saying which), so that an agent reads the range its
    job is bound to and no other. -/
private def rangeDiffReply (st : State) (job : Job) (since : String) : IO Reply := do
  let some expected := job.incrementalSince
    | return .error s!"job {job.id} is a full review, not an incremental one; read its diff \
without 'since'" .badRequest
  unless since.toLower == expected do
    return .error s!"job {job.id} follows up the review of {expected}; ask for the diff since it \
('since={expected}')" .badRequest
  match ← Workers.rangeDiffOf st.services job with
  | .ok diff =>
    return { status := .ok, body := diff.toUTF8, contentType := "text/plain; charset=utf-8"
           , headers := [("Cache-Control", "no-store")] }
  | .error .noHead => return .error Workers.DiffError.noHead.message .conflict
  | .error .unavailable => return .error Workers.DiffError.unavailable.message .serviceUnavailable
  | .error (.tooLarge why) => return .error why .payloadTooLarge
  | .error (.github why) => return .error s!"the diff could not be read: {why}" .badGateway

/-- `POST /api/v1/jobs/{id}/runs`: run the agent on a draft (`Runs.start`). The body is
    `{"version": n}`. Answers the run, `pending`; the job is not written. `429` past
    `Runs.maxRunsPerDay` runs of the job in 24 hours. -/
private def startRun (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  match ← Runs.start id version with
  | .ok run => return .json (← oneJobJson run) .created
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict
  | .error (.capped why) => return .error why .tooManyRequests

/-- `POST /api/v1/jobs/{id}/take-over`: review by hand the agent's review of a head that is not in
    yet (`Runs.takeOver`). The body is `{"version": n}`. Answers the person's draft the job is now
    an agent run of: made (`201`), or theirs already (`200`), as for a job taken over before. -/
private def takeOverJob (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  match ← Runs.takeOver id version with
  | .ok (made, draft) => return .json (← oneJobJson draft) (if made then .created else .ok)
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict

/-- The diff of `job`, when it can be had: what notes are anchored in and judged outdated by. -/
private def diffText (st : State) (job : Job) : IO (Option String) := do
  match ← Workers.diffOf st.services job with
  | .ok (_, d) => return some d
  | .error _ => return none

/-- `GET /api/v1/jobs/{id}/notes`: the notes job `id`'s page shows (`Notes.ofJob`), deleted ones
    too, each anchored one judged outdated or not against the job's head and diff — or, when
    that diff cannot be read, neither (`null`). -/
private def notesReply (st : State) (id : String) : IO Reply := do
  let some job ← Platform.findJob id | return .error "not found" .notFound
  let notes ← Notes.ofJob job
  -- The diff only when a note of another head needs it.
  let diff ← if notes.any (fun n => n.anchor.isSome && n.headSha != job.headSha) then
      diffText st job else pure none
  let replies ← Notes.repliesOf job
  return .json (.mkObj [("items", .arr (notes.map (·.toJson job.headSha diff replies)))])

/-- The anchor a note's body asks for, checked against `job`'s diff: the lines must be within one
    hunk on their side, and are kept with their text. -/
private def anchorOf (st : State) (job : Job) (a : Json) : IO (Except Reply Notes.Anchor) := do
  let bad (why : String) : IO (Except Reply Notes.Anchor) :=
    return .error (.error s!"'anchor': {why}" .badRequest)
  let some file := (a.getObjValAs? String "file").toOption | bad "it must name a 'file'"
  if file.isEmpty || file.length > Notes.maxPathChars then
    return ← bad s!"'file' must be 1 to {Notes.maxPathChars} characters"
  let some side := (a.getObjValAs? String "side").toOption.bind Side.ofString?
    | bad "'side' must be RIGHT or LEFT"
  let (some start, some stop) :=
      ((a.getObjValAs? Nat "startLine").toOption, (a.getObjValAs? Nat "endLine").toOption)
    | bad "'startLine' and 'endLine' must be whole numbers"
  if start == 0 || stop < start then
    return ← bad "lines start at 1, and 'endLine' is not before 'startLine'"
  if stop + 1 - start > Notes.maxAnchorLines then
    return ← bad s!"a note covers at most {Notes.maxAnchorLines} lines"
  let diff ← match ← Workers.diffOf st.services job with
    | .ok (_, d) => pure d
    | .error e => return .error (.error s!"the diff could not be read to anchor the note: \
{e.message}" .badGateway)
  match Notes.linesOf diff file side start stop with
  | .error e => bad e
  | .ok code =>
    if code.length > Notes.maxCodeChars then
      return ← bad s!"the lines are {code.length} characters, more than a note keeps \
({Notes.maxCodeChars})"
    return .ok { file, side, startLine := start, endLine := stop, code }

private def noteReply : Except Notes.WriteError Notes.Note → Job → Reply
  | .ok n, job => .json (n.toJson job.headSha none) .created
  | .error .notFound, _ => .error "not found" .notFound
  | .error (.conflict why), _ => .error why .conflict
  | .error (.invalid why), _ => .error why .badRequest

/-- `POST /api/v1/jobs/{id}/notes`: a note for the agent (`Notes.create`). The body is
    `{"version": n, "scope": "run" | "all", "body": …, "anchor": null | {"file", "side",
    "startLine", "endLine"}}`. -/
private def createNote (st : State) (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  if let some why := Notes.refusal job then return .error why .conflict
  let some scope := (j.getObjValAs? String "scope").toOption
    | return .error "'scope' must be run or all" .badRequest
  let some text := (j.getObjValAs? String "body").toOption
    | return .error "the body must carry the note's text as 'body'" .badRequest
  let draft : Notes.Draft := { scope, body := text }
  if let .error e := draft.check then return .error e .badRequest
  let anchor ← match j.getObjVal? "anchor" with
    | .error _ | .ok .null => pure none
    | .ok a@(.obj _) => match ← anchorOf st job a with
      | .ok a => pure (some a)
      | .error reply => return reply
    | .ok _ => return .error "'anchor' must be an object or null" .badRequest
  return noteReply (← Notes.create id version { draft with anchor }) job

/-- `POST /api/v1/jobs/{id}/notes/{noteId}/replies`: the operator's answer under a note
    (`Notes.answer`). The body is `{"version", "body", "scope"?}`: `scope` `all` makes a note for
    the next run one for every run of the pull request. Answers the note with its thread. -/
private def answerNote (id noteId body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let some text := (j.getObjValAs? String "body").toOption
    | return .error "the body must carry the answer's text as 'body'" .badRequest
  let widen ← match j.getObjVal? "scope" with
    | .error _ | .ok .null => pure false
    | .ok (.str "all") => pure true
    | .ok _ =>
      return .error "'scope' may only be all, to make the note one for every run" .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  match ← Notes.answer id noteId version text widen with
  | .ok n =>
    return .json (n.toJson job.headSha none (← Notes.repliesOf job)) .created
  | .error e => return noteReply (.error e) job

/-- `POST /api/v1/jobs/{id}/notes/seen`: the operator was shown the replies `{"replies": [ids]}`,
    and the agents' notes `"notes": [ids]` (optional), on the job's page (`Notes.seen`). -/
private def notesSeen (id body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let some ids := (j.getObjValAs? (Array String) "replies").toOption
    | return .error "'replies' must be an array of the ids of the replies shown" .badRequest
  let notes ← match j.getObjVal? "notes" with
    | .error _ | .ok .null => pure #[]
    | .ok v => match (Lean.FromJson.fromJson? v : Except String (Array String)) with
      | .ok ns => pure ns
      | .error _ =>
        return .error "'notes' must be an array of the ids of the notes shown" .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  return .json (.mkObj [("seen", ← Notes.seen job ids.toList notes.toList)])

/-- `DELETE /api/v1/jobs/{id}/notes/{noteId}` (`Notes.delete`). -/
private def deleteNote (id noteId : String) : IO Reply := do
  let some job ← Platform.findJob id | return .error "not found" .notFound
  match ← Notes.delete id noteId with
  | .ok n => return .json (n.toJson job.headSha none)
  | .error e => return noteReply (.error e) job

/-- `POST /api/v1/jobs/{id}/notes/{noteId}/promote`: make a note, the operator's or an agent's, part
    of the job's draft, as a person's edit of it is (`putReview`), and resolve it. The body is
    `{"version": n, "to"?: "comment" | "summary"}`: an anchored note becomes an inline comment on
    its lines, which must not be outdated; a general one, or one sent `to` `summary`, a paragraph
    appended to the summary. -/
private def promoteNote (st : State) (id noteId body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let version ← match versionOf j with
    | .ok v => pure v
    | .error e => return .error e .badRequest
  let to ← match j.getObjVal? "to" with
    | .error _ | .ok .null => pure none
    | .ok (.str "comment") => pure (some true)
    | .ok (.str "summary") => pure (some false)
    | .ok _ => return .error "'to' must be comment or summary" .badRequest
  let some job ← Platform.findJob id | return .error "not found" .notFound
  -- A job not reviewed yet would become a person's draft, and its review never run.
  let promotable (job : Job) : Except Platform.UpdateError Unit := do
    reviewEditable version job
    unless [JobStatus.draft, .approved, .rejected].any (job.status? == some ·) do
      throw (.conflict s!"job {id} is {job.statusRaw}: a note is made part of a review once \
there is one (draft, approved or rejected)")
  if let .error e := promotable job then return updateReply (.error e)
  let some note := (← Notes.ofJob job).find? (·.id == noteId) | return .error "not found" .notFound
  if note.deletedAt.isSome then return .error s!"note {noteId} was deleted" .conflict
  let stored := match job.review? with
    | some (.ok r) => r
    | _ => { decision := .comment, body := "", comments := [] }
  let review ← match note.anchor, to.getD note.anchor.isSome with
    | some a, true =>
      let outdated ← if note.headSha == job.headSha then pure (some false) else
        pure (Notes.outdated a note.headSha job.headSha (← diffText st job))
      if outdated != some false then
        return .error s!"note {noteId}'s lines changed since it was written, or could not be \
checked; promote it to the summary (\"to\": \"summary\")" .conflict
      let c : InlineComment := { file := a.file, range := ⟨a.startLine, a.endLine⟩, side := a.side
                                 body := note.body, suggestion := none }
      pure { stored with comments := stored.comments ++ [c] }
    | none, true =>
      return .error s!"note {noteId} is about no lines; promote it to the summary" .badRequest
    | _, false =>
      let body := if stored.body.trimAscii.isEmpty then note.body
        else stored.body ++ "\n\n" ++ note.body
      pure { stored with body }
  if let .error e := review.validate then return .error s!"the draft it would make: {e}" .conflict
  let review ← review.assignIds
  let now ← nowIso
  let resolve : Sqlite.M Unit := do
    let rows ← HasModel.fetch <| query% do
      let n ← from Store.NoteRow
      guard n.id = noteId
      select n
    for r in rows do
      HasModel.save { r with deleted_at := r.deleted_at <|> some now
                             seen_at := if r.author == some "agent" then r.seen_at <|> some now
                               else r.seen_at }
  wholeReply <| ← Platform.updateJob id (revision := Job.revisionBy .person) (within := resolve)
    fun job => do
      promotable job
      return { job.setReview review with
               statusRaw := JobStatus.draft.toString, postDirect := false }

/-! ## Calibration -/

/-- Whether an aggregate's query asks for stale scores too (`?stale=include`). -/
private def staleIn (query : String) : Bool := queryParam query "stale" == some "include"

/-- Whether it asks for derived scores too (`?derived=include`). -/
private def derivedIn (query : String) : Bool := queryParam query "derived" == some "include"

/-- Whether it takes in the scores of jobs not checked out isolated at their commit, as it does
    unless asked not to (`?unisolated=exclude`). -/
private def unisolatedIn (query : String) : Bool :=
  queryParam query "unisolated" != some "exclude"

/-- Answer `k` for registered repository `owner/name`, or `404`. -/
private def withRepo (owner name : String) (k : Repo → IO Reply) : IO Reply := do
  match ← Platform.findRepo owner.toLower name.toLower with
  | some repo => k repo
  | none => return .error "not found" .notFound

/-- Queue an import of past reviews. The body is `{"limit": n, "mode": m}`, every field optional:
    `n` closed pull requests (50 unless it says, at most 200), those the trusted reviewers
    reviewed (`byReviewer`, the default) or the most recently updated (`recent`). `202` with the
    import; `409` with the import under way while one is, or when the repository names no trusted
    reviewers. -/
private def calibrationImport (st : State) (owner name body : String) : IO Reply :=
  withRepo owner name fun repo => do
    let j ← match parseBody body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let limit ← match j.getObjVal? "limit" with
      | .error _ | .ok .null => pure Calibration.defaultImportLimit
      | .ok v => match v.getNat? with
        | .ok n =>
          unless 1 ≤ n && n ≤ Calibration.maxImportLimit do
            return .error s!"'limit' must be between 1 and {Calibration.maxImportLimit}" .badRequest
          pure n
        | .error _ => return .error "'limit' must be a whole number" .badRequest
    let mode ← match j.getObjVal? "mode" with
      | .error _ | .ok .null => pure (Calibration.ImportMode.default repo)
      | .ok v => match v.getStr?.toOption.bind Calibration.ImportMode.ofString? with
        | some m => pure m
        | none => return .error "'mode' must be 'byReviewer' or 'recent'" .badRequest
    if repo.trustedReviewers.isEmpty then
      return .error s!"{repo.slug} names no trusted reviewers; set 'trustedReviewers' first"
        .conflict
    if st.services.github.isNone then
      return .error "GitHub is not configured (DIFF_REVIEWER_GITHUB_TOKEN_FILE)" .serviceUnavailable
    match ← Calibration.requestImport repo limit mode with
    | .ok i => return .json i.toJson .accepted
    | .error cur =>
      return .json (.mkObj [("error", s!"import {cur.id} of {repo.slug} is under way"),
                            ("import", cur.toJson)]) .conflict

/-- Ask for a calibration run. The body is `{"samples": [id, …]}`, or `{"count": n}` for the `n`
    samples reviewed by the fewest runs so far; at most `Calibration.maxRunSamples` either way.
    `"split"` is `eval` (the default: what calibration measures by) or `pool` (evidence for
    rubric proposals, never aggregated); every sample must be of it. `201` with the run; `429`
    when its jobs would pass the daily cap of calibration jobs. -/
private def calibrationRun (st : State) (owner name body : String) : IO Reply :=
  withRepo owner name fun repo => do
    let j ← match parseBody body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let most := Calibration.maxRunSamples
    let split ← match j.getObjVal? "split" with
      | .error _ | .ok .null => pure "eval"
      | .ok (.str "eval") => pure "eval"
      | .ok (.str "pool") => pure "pool"
      | .ok _ => return .error "'split' must be eval or pool" .badRequest
    let ids ← match j.getObjVal? "samples", j.getObjVal? "count" with
      | .ok (.arr xs), .error _ =>
        let some ids := xs.toList.mapM (·.getStr?.toOption)
          | return .error "'samples' must be an array of sample ids" .badRequest
        if ids.eraseDups.length != ids.length then
          return .error "'samples' names a sample twice" .badRequest
        pure ids
      | .error _, .ok v => match v.getNat? with
        | .ok n =>
          unless 1 ≤ n && n ≤ most do
            return .error s!"'count' must be between 1 and {most}" .badRequest
          Calibration.pickSamples repo n split
        | .error _ => return .error "'count' must be a whole number" .badRequest
      | .ok _, .error _ => return .error "'samples' must be an array of sample ids" .badRequest
      | _, _ => return .error "the body names either 'samples' or a 'count'" .badRequest
    if ids.isEmpty then
      return .error s!"{repo.slug} has no {split} samples to review; import some first"
        .badRequest
    if ids.length > most then
      return .error s!"a run reviews at most {most} samples" .badRequest
    match ← Calibration.createRun repo ids st.services.limits.maxCalibrationJobsPerDay split
        (rubricsConfigured := st.services.rubrics.isSome) with
    | .ok (run, _) => return .json (← Calibration.runJson run (detail := true)) .created
    | .error .notFound => return .error "not found" .notFound
    | .error (.invalid why) => return .error why .badRequest
    | .error (.conflict why) => return .error why .conflict
    | .error (.capped why) => return .error why .tooManyRequests

/-! ## Rubric proposals -/

/-- Ask for a rubric proposal. The body is `{}`. `201` with the proposal job; `409` while the
    repository has a live one, or when there is no rubrics repository to open its pull request on
    — none configured, or no branch of it read — and `429` past `--max-proposals-per-day`. -/
private def createProposal (st : State) (owner name body : String) : IO Reply :=
  withRepo owner name fun repo => do
    if let .error e := parseBody body then return .error e .badRequest
    let some src := st.services.rubrics
      | return .error "a rubric proposal is a pull request on the rubrics repository, and none is \
configured (DIFF_REVIEWER_RUBRICS_REPO)" .conflict
    -- Read, and with no commit to make it over: refused. Not read yet: the job waits, as a review
    -- does, until it is.
    if let some h ← Rubrics.headOf repo.owner repo.name then
      if h.readAt.isSome && h.goodSha.isNone then
        return .error s!"a rubric proposal is a pull request on {src.slug}, and no commit of it \
is in use for {repo.slug}: {Rubrics.errorsLine h.errors}" .conflict
    match ← Proposal.createJob repo st.services.limits.maxProposalsPerDay with
    | .ok job => return .json job.toJson .created
    | .error (.live why) => return .error why .conflict
    | .error (.capped why) => return .error why .tooManyRequests

/-- Cancel proposal job `jobId`: a pending, queued or running one is `failed`, its orchestra run
    cancelled through the proposals' client (`Workers.retire`). The body is `{}`. `409` for a job
    that is not live. -/
private def cancelProposalJob (st : State) (owner name jobId body : String) : IO Reply :=
  withRepo owner name fun repo => do
    if let .error e := parseBody body then return .error e .badRequest
    let some job ← Platform.findJob jobId | return .error "not found" .notFound
    unless job.kind? == some .proposal && job.owner == repo.owner && job.name == repo.name do
      return .error "not found" .notFound
    unless job.status?.any (Proposal.liveStatuses.contains ·) do
      return .error s!"job {jobId} is {job.statusRaw}; only a pending, queued or running proposal \
job is cancelled" .conflict
    Workers.retire st.services job .failed "cancelled by a person"
    let some after ← Platform.findJob jobId | return .error "not found" .notFound
    unless after.status? == some .failed do
      return .error s!"job {jobId} moved on while it was cancelled; it is {after.statusRaw}"
        .conflict
    return .json after.toJson

/-! ## Discovery rules -/

private def ruleError : Discovery.Error → Reply
  | .notFound => .error "not found" .notFound
  | .invalid why => .error why .badRequest
  | .conflict why | .busy why | .empty why => .error why .conflict
  | .capped why => .error why .tooManyRequests
  | .failed why => .error why .badGateway

/-- A rule as the API answers it, with how many review jobs it made in the last 24 hours. -/
private def ruleJson (rule : Discovery.Rule) : IO Json := do
  let since := isoOfEpoch ((← nowEpoch) - 86400)
  return rule.toJson (some (← Discovery.ruleJobsSince rule.owner rule.name rule.id since))

/-- The operator's login, in lower case: whose reviews the inbox follows. -/
private def operator (st : State) : Option String :=
  st.services.limits.githubLogin.map String.toLower

/-- Where `repo`'s ready target stands: the target (`null` for none), the pool
    (`Discovery.poolNow`, `null` without a target) and the settings' version. -/
private def targetJson (st : State) (repo : Repo) : IO Json := do
  let pool ← Discovery.poolNow repo ((operator st).getD "")
  return .mkObj [("readyTarget", (repo.readyTarget.map fun n => (n : Json)).getD .null),
    ("pool", (pool.map (·.toJson)).getD .null), ("version", repo.version)]

/-- `/api/v1/repos/{owner}/{name}/rules…`, `…/pickers…` and `…/ready-target` of registered
    repository `repo`. -/
private def rulesRoute (st : State) (repo : Repo) (rest : List String) (m : Method) (r : Req) :
    IO Reply := do
  let body : IO (Except Reply Json) := do
    match parseBody r.body with
    | .ok j => return .ok j
    | .error e => return .error (.error e .badRequest)
  let withRule (id : String) (k : Discovery.Rule → IO Reply) : IO Reply := do
    match ← Discovery.findRule id with
    | some rule =>
      if rule.owner == repo.owner && rule.name == repo.name then k rule
      else return .error "not found" .notFound
    | none => return .error "not found" .notFound
  match rest, m with
  | ["rules"], .get =>
    return .json (.mkObj [("items", .arr (← (← Discovery.rulesOf repo.owner repo.name).mapM
      ruleJson)), ("autoReview", repo.autoReview),
      ("readyTarget", (repo.readyTarget.map fun n => (n : Json)).getD .null),
      ("pool", ((← Discovery.poolNow repo ((operator st).getD "")).map (·.toJson)).getD .null)])
  | ["ready-target"], .get => return .json (← targetJson st repo)
  -- The target alone, so that the rules page cannot change the other settings.
  | ["ready-target"], .put =>
    let j ← match ← body with
      | .ok j => pure j
      | .error rep => return rep
    let readyTarget ← match readyTargetOf j with
      | .ok (some t) => pure t
      | .ok none => return .error "'readyTarget' is missing: a whole number, or null" .badRequest
      | .error e => return .error e .badRequest
    let expected ← match j.getObjVal? "version" with
      | .error _ | .ok .null => pure none
      | .ok v => match v.getNat? with
        | .ok n => pure (some n)
        | .error _ => return .error "'version' must be a whole number" .badRequest
    match ← Platform.putRepo repo.owner repo.name { readyTarget := some readyTarget, expected } with
    | .ok (_, repo) => return .json (← targetJson st repo)
    | .error (.invalid why) => return .error why .badRequest
    | .error (.conflict why) => return .error why .conflict
    | .error .notFound => return .error "not found" .notFound
  | ["rules"], .post =>
    let j ← match ← body with
      | .ok j => pure j
      | .error rep => return rep
    match ← Discovery.createRule repo j with
    | .ok rule => return .json (← ruleJson rule) .created
    | .error e => return ruleError e
  | ["rules", id], .get => withRule id fun rule => return .json (← ruleJson rule)
  | ["rules", id], .put =>
    let j ← match ← body with
      | .ok j => pure j
      | .error rep => return rep
    match ← Discovery.updateRule repo.owner repo.name id j with
    | .ok rule => return .json (← ruleJson rule)
    | .error e => return ruleError e
  | ["rules", id], .delete =>
    if ← Discovery.deleteRule repo.owner repo.name id then return .noContent
    return .error "not found" .notFound
  | ["rules", id, "preview"], .post =>
    let j ← match ← body with
      | .ok j => pure j
      | .error rep => return rep
    withRule id fun rule => do
      -- What the page holds and has not saved yet, tried as it would be saved.
      let rule ← match rule.update j with
        | .ok r => pure r
        | .error e => return .error e .badRequest
      match ← Workers.previewRule st.services repo rule with
      | .ok p => return .json p
      | .error why => return .error why .badGateway
  | ["rules", id, "run"], .post =>
    withRule id fun rule => do
      match ← Workers.runRuleNow st.services repo rule with
      | .ok j => return .json j
      | .error e => return ruleError e
  | ["pickers"], .get =>
    let jobs ← Discovery.pickerJobs repo.owner repo.name
    let jobs ← match queryParam r.query "rule" with
      | none => pure jobs
      | some rule => jobs.filterM fun j => return (← Discovery.ruleOfPicker j) == some rule
    page r.query (← jobs.mapM Discovery.pickerJson)
  | ["pickers", jobId], .get =>
    match ← Platform.findJob jobId with
    | some job =>
      if job.kind? == some .picker && job.owner == repo.owner && job.name == repo.name then
        return .json (← Discovery.pickerJson job)
      return .error "not found" .notFound
    | none => return .error "not found" .notFound
  | ["rules"], _ | ["rules", _], _ | ["rules", _, "preview"], _ | ["rules", _, "run"], _
  | ["pickers"], _ | ["pickers", _], _ | ["ready-target"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | _, _ => return .error "not found" .notFound

/-! ## The inbox -/

/-- The review jobs of `t`'s pull request among `jobs`, newest first, as `jobs` is, its agent runs
    with them. -/
private def reviewsOf (jobs : Array Job) (t : Inbox.Tracked) : Array Job :=
  jobs.filter fun j => j.prNumber == t.number && j.name == t.name && j.owner == t.owner &&
    j.isReview

/-- `reviewsOf` without the agent runs: a run is its job's. -/
private def jobsOf (jobs : Array Job) (t : Inbox.Tracked) : Array Job :=
  (reviewsOf jobs t).filter (!·.isRun)

/-- The agent's review of each of `pulls` (`Inbox.agentReviews`), and why there is none when they
    could not be read: that costs a page these, not the rest of it. -/
private def agentReviewsOf (st : State) (pulls : Array Inbox.Asked) :
    IO (Array Json × Option String) := do
  try return (← Inbox.agentReviews pulls, none)
  catch e =>
    st.services.log s!"the agent's reviews in the inbox: {e}"
    return (pulls.map fun _ => .null, some "The agent's reviews could not be read: no row says \
whether it has one. The server's log says why.")

/-- Whether the sync of `repo`'s pull requests works (`Inbox.SyncState.follows`): it searched in the
    time of three searches, or of `Inbox.followedSeconds`. -/
private def followed (st : State) (sync : Inbox.SyncState) : IO Bool := do
  let seconds := match operator st with
    | some me => max Inbox.followedSeconds (3 * (st.services.limits.inbox me).searchSeconds)
    | none => Inbox.followedSeconds
  return sync.follows (isoOfEpoch ((← nowEpoch) - seconds))

/-- The name of the discovery rule of id `id` among `rules`; autoReview's is its own. -/
private def ruleName (rules : Array Discovery.Rule) (id : Option String) : Option String :=
  if id == some Discovery.autoReviewId then some "autoReview" else
    id.bind fun id => (rules.find? (·.id == id)).map (·.label)

/-- Why pull request `t`, found by `job`, no longer matches the rule among `rules` that made it
    (`Discovery.Rule.leftOut`); none of autoReview's, which has no query. -/
private def leftOutOf (rules : Array Discovery.Rule) (job : Job) (t : Inbox.Tracked) :
    Option String := do
  let r ← rules.find? fun r => some r.id == job.ruleId
  let lines := match t.additions, t.deletions with
    | some a, some d => some (a + d)
    | _, _ => none
  r.leftOut (t.labels.toList.map (·.name)) lines t.changedFiles

/-- Whether a pull request discovery found was read, or seen unmoved, within two of the searches'
    intervals (`Inbox.pick`'s line 3): its sync's stand-in for the operator's searches. -/
private def foundFreshness (st : State) : IO (Inbox.Tracked → Bool) := do
  let seconds := match operator st with
    | some me => 2 * (st.services.limits.inbox me).searchSeconds
    | none => 600
  let since := isoOfEpoch ((← nowEpoch) - seconds)
  return fun t => t.syncedAt.any (since ≤ ·) || t.seenAt.any (since ≤ ·)

/-- `GET /api/v1/inbox`: every pull request of a registered repository the operator is involved
    in — their own too (`mine`) — that is open, or was merged or closed in the last
    `Inbox.recentDays` days, as a row (`Inbox.rowJson`), with how far the sync has got with each repository. Without
    `DIFF_REVIEWER_GITHUB_LOGIN` it is empty, and says why. -/
private def inboxReply (st : State) (rule : Option String := none) : IO Reply := do
  let some me := operator st
    | return .json (.mkObj [("login", .null), ("items", .arr #[]), ("repos", .arr #[]),
        ("note", "DIFF_REVIEWER_GITHUB_LOGIN is not set: the inbox has nobody's reviews to \
follow")])
  let cutoff := isoOfEpoch ((← nowEpoch) - Inbox.recentDays * 86400)
  let jobs ← Platform.listJobs
  let unread ← Notes.unreadByJob
  let mut pulls := #[]
  let mut rows := #[]
  let mut repos := #[]
  for repo in ← Platform.listRepos do
    let sync ← Inbox.findSync repo.owner repo.name
    let rules ← Discovery.rulesOf repo.owner repo.name
    let tracked ← Inbox.ofRepo repo.owner repo.name (threads := false)
    -- Where its ready target stands, for the found tab's "N of 20 ready".
    let pool := repo.readyTarget.map (Discovery.poolOf me sync.teams repo rules tracked jobs ·)
    repos := repos.push ((sync.toJson.setObjVal! "reReviewTriggers"
      (.arr (repo.reReviewTriggers.map (Json.str ·.toString)).toArray)).setObjVal! "pool"
      ((pool.map (·.toJson)).getD .null))
    let followed ← followed st sync
    let foundFresh ← foundFreshness st
    for t in tracked do
      let state := (Inbox.status me sync.teams repo.reReviewTriggers t).state
      -- One the operator is in nothing of: shown when discovery found it for them.
      let found := (Inbox.isFound state t (jobsOf jobs t)).map fun j => (j, ruleName rules j.ruleId)
      if state == "none" && found.isNone then continue
      -- Closed or merged: the operator's to see only if they were in it, not if discovery found it.
      if (state == "merged" || state == "closed") &&
          (Inbox.status me sync.teams repo.reReviewTriggers { t with state := "open" }).state ==
            "none" then continue
      if t.state != "open" && !t.closedAt.any (· ≥ cutoff) then continue
      -- Of one discovery rule's: a review job of the pull request that rule found.
      if let some id := rule then
        unless (jobsOf jobs t).any (·.ruleId == some id) do continue
      let reviews := reviewsOf jobs t
      pulls := pulls.push { pull := t, me, jobs := reviews, followed, foundFresh := foundFresh t }
      -- What agents said on its reviews the operator has not seen: notes and replies.
      let news := (reviews.filter (!·.isRun)).foldl (fun n j => n + unread.getD j.id 0) 0
      rows := rows.push fun agent =>
        (Inbox.rowJson me sync.teams repo.reReviewTriggers (reviews.filter (!·.isRun)) agent t found
          (found.bind fun (j, _) => leftOutOf rules j t)).setObjVal! "unreadNotes" news
  let (agents, failed) ← agentReviewsOf st pulls
  let items := (rows.zip agents).map fun (row, agent) => row agent
  return .json (.mkObj ([("login", (me : Json)), ("items", .arr items), ("repos", .arr repos)] ++
    (failed.map fun why => [("note", (why : Json))]).getD []))

/-- Answer `k` for pull request `number` of registered repository `owner/name` in the inbox, with
    the operator's teams in its owner; `404` when it is not there. -/
private def withTracked (owner name number : String)
    (k : Repo → List String → Inbox.Tracked → IO Reply) : IO Reply :=
  withRepo owner name fun repo => do
    let some n := number.toNat?
      | return .error s!"'{number}' is not a pull request number" .badRequest
    let some t ← Inbox.find repo.owner repo.name n
      | return .error s!"{repo.slug}#{n} is not in the inbox; refresh it to read it from GitHub"
          .notFound
    k repo (← Inbox.findSync repo.owner repo.name).teams t

/-- `GET /api/v1/pulls/{owner}/{name}/{number}`: the pull request as its page shows it
    (`Inbox.pullJson`). -/
private def pullReply (st : State) (owner name number : String) : IO Reply :=
  withTracked owner name number fun repo teams t => do
    let reviews := reviewsOf (← Platform.jobsOfPull repo.owner repo.name t.number) t
    let followed ← followed st (← Inbox.findSync repo.owner repo.name)
    let asked : Inbox.Asked :=
      { pull := t, me := (operator st).getD "", jobs := reviews, followed
        foundFresh := (← foundFreshness st) t }
    let agent := (← agentReviewsOf st #[asked]).1[0]?.getD .null
    let jobs := reviews.filter (!·.isRun)
    let me := (operator st).getD ""
    let rules ← Discovery.rulesOf repo.owner repo.name
    let found := (Inbox.isFound (Inbox.status me teams repo.reReviewTriggers t).state t jobs).map
      fun j => (j, ruleName rules j.ruleId)
    let leftOut := found.bind fun (j, _) => leftOutOf rules j t
    return .json ((Inbox.pullJson me teams repo.reReviewTriggers jobs agent t found leftOut)
      |>.setObjVal! "login" ((operator st).map Json.str |>.getD .null)
      |>.setObjVal! "reReviewTriggers"
        (.arr (repo.reReviewTriggers.map (Json.str ·.toString)).toArray))

/-- `GET /api/v1/pulls/{owner}/{name}/{number}/changes`: what the author changed since the
    operator's last review — the commit it was of (`since`), the head, how GitHub compares them
    (`ahead`, or `diverged` after a force-push), the commits since but the base branch's, whether
    the base was merged in or rebased onto (`baseMoved`), and the interdiff (`Interdiff`): the
    pull request's diff now against its diff at `since`, file by file, never a change of the base
    branch. Too large to show is no error: `tooLarge` says why, beside the commits. The answer is
    cached by the base, `since` and `head`, which fix it. `404` when they never reviewed it. -/
private def changesReply (st : State) (owner name number : String) : IO Reply :=
  withTracked owner name number fun repo teams t => do
    let me := (operator st).getD ""
    let status := Inbox.status me teams repo.reReviewTriggers t
    let some since := status.lastReview.bind (·.commit)
      | return .error s!"{t.slug} has no review of yours to compare with" .notFound
    let some head := t.headSha
      | return .error s!"{t.slug} has not been read from GitHub yet" .conflict
    let some base := t.baseSha
      | return .error s!"{t.slug} has not been read from GitHub yet" .conflict
    -- Versioned, so that an answer an earlier build computed is not served; the limit decides
    -- what is too large.
    let key := s!"interdiff:v2:{st.services.limits.maxDiffBytes}:{base}:{since}"
    if let some cached ← Platform.cachedDiff repo.owner repo.name key head then
      if let .ok j := Json.parse cached then return .json j
    if since != head && st.services.github.isNone then
      return .error Workers.DiffError.unavailable.message .serviceUnavailable
    match ← Interdiff.changes st.services repo.owner repo.name base since head with
    | .error why => return .error why .badGateway
    | .ok r =>
      let j := r.toJson since head
      if r.keep then
        Platform.cacheDiff repo.owner repo.name key head j.compress
      return .json j

/-- `POST /api/v1/pulls/{owner}/{name}/{number}/refresh`: read the pull request from GitHub now,
    whether or not the inbox has it yet, and answer it as `GET` does. -/
private def refreshReply (st : State) (owner name number : String) : IO Reply :=
  withRepo owner name fun repo => do
    let some n := number.toNat?
      | return .error s!"'{number}' is not a pull request number" .badRequest
    unless 1 ≤ n && n ≤ maxPrNumber do
      return .error s!"'{number}' is not a pull request number" .badRequest
    let some gh := st.services.github
      | return .error Workers.DiffError.unavailable.message .serviceUnavailable
    let some me := operator st
      | return .error "DIFF_REVIEWER_GITHUB_LOGIN is not set: the inbox follows nobody" .conflict
    match ← InboxSync.refreshOne gh (st.services.limits.inbox me) repo n with
    | .ok _ => pullReply st owner name number
    | .error (.missing why) => return .error why .notFound
    | .error (.failed why) => return .error why .badGateway

/-! ## Evaluation -/

/-- Whether the samples the leak check flagged are counted: they are, apart, unless
    `?suspect=exclude`. -/
private def suspectIn (query : String) : Bool := queryParam query "suspect" != some "exclude"

/-- The version a query or body names, or the latest; `none` when there is none. -/
private def versionNamed (repo : Repo) (n : Option Nat) : IO (Option Eval.Version) := do
  match n with
  | some v => Eval.findVersion repo.owner repo.name v
  | none => return (← Eval.versionsOf repo.owner repo.name)[0]?

/-- The rubric an eval run of `repo` would be pinned to, and its document: `sha` when it is given
    — a commit of the rubrics repository whose rubric for the repository reads — or the one in use
    now. Why not, as a reply: a commit that cannot be read, or a rubrics repository never read. -/
private def evalPin (st : State) (repo : Repo) (sha : Option String) :
    IO (Except Reply (Option String × Option Rubric)) := do
  match sha with
  | some sha =>
    let sha := sha.toLower
    unless validSha sha do
      return .error (.error s!"'rubricSha' must be a whole commit id, not '{sha}'" .badRequest)
    let some (gh, src) := st.services.rubricsAt
      | return .error (.error "no rubrics repository is configured" .conflict)
    match ← Rubrics.snapshot gh src sha repo.owner repo.name with
    | .error e => return .error (.error e .notFound)
    | .ok snap => match snap.rubric? with
      | .ok doc => return .ok (some sha, doc)
      | .error es => return .error (.error s!"the rubric of {repo.slug} at {sha} does not read: \
{Rubrics.errorsLine es}" .conflict)
  | none =>
    if st.services.rubrics.isSome then
      if (← Rubrics.headOf repo.owner repo.name).all (·.readAt.isNone) then
        return .error (.error s!"the rubrics repository has not been read for {repo.slug} yet; \
the run waits for it" .conflict)
    return .ok (← Rubrics.pinFor repo.owner repo.name, ← Rubrics.current repo.owner repo.name)

/-- What `repo`'s evaluation stands at: the pre-filter's progress, the set, its versions and runs,
    the curator at work if one is, and the day's cap. -/
private def evalOverview (st : State) (repo : Repo) : IO Reply := do
  let (samples, assessed) ← Eval.coverage repo
  let passed := (← Eval.candidatesOf repo).size
  let items ← Eval.itemsOf repo.owner repo.name
  let count (s : String) : Nat := (items.filter (·.status == s)).size
  let versions ← Eval.versionsOf repo.owner repo.name
  let curators ← Eval.jobsOfKind repo.owner repo.name .curation
  let live := curators.find? Eval.isLive
  return .json (.mkObj [
    ("owner", repo.owner), ("name", repo.name),
    ("candidates", .mkObj [("evalSamples", samples), ("assessed", assessed), ("passed", passed),
      ("filterVersion", EvalFilter.filterVersion)]),
    ("set", .mkObj [("accepted", count "accepted"), ("proposed", count "proposed"),
      ("rejected", count "rejected")]),
    ("versions", versions.size),
    ("latestVersion", (versions[0]?.map fun v => (v.version : Json)).getD .null),
    ("runs", (← Eval.runsOf repo.owner repo.name).size),
    ("curator", (← live.mapM Eval.curationJson).getD .null),
    ("defaultSetSize", Eval.defaultSetSize), ("maxSetSize", Eval.maxSetSize),
    ("cap", st.services.limits.maxEvalJobsPerDay),
    ("chargedToday", ← Eval.chargesSince repo.owner repo.name)])

/-- The routes under `/api/v1/repos/{owner}/{name}/eval`, of a registered repository. -/
private def evalRoute (st : State) (repo : Repo) (rest : List String) (m : Method) (r : Req) :
    IO Reply := do
  let cap := st.services.limits.maxEvalJobsPerDay
  match rest, m with
  | [], .get => evalOverview st repo
  | ["candidates"], .get =>
    let passedOnly ← match queryParam r.query "passed" with
      | none | some "only" => pure true
      | some "include" => pure false
      | some v => return .error s!"'passed' must be only or include, not '{v}'" .badRequest
    let cands ← Eval.candidatesOf repo passedOnly
    page r.query (cands.map fun (s, row) => Eval.candidateJson s row)
  | ["curations"], .get =>
    page r.query (← (← Eval.jobsOfKind repo.owner repo.name .curation).mapM Eval.curationJson)
  | ["curations"], .post =>
    let j ← match parseBody r.body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let target ← match j.getObjVal? "target" with
      | .error _ | .ok .null => pure Eval.defaultSetSize
      | .ok v => match v.getNat? with
        | .ok n => pure n
        | .error _ => return .error "'target' must be a whole number" .badRequest
    match ← Eval.createCuration repo target cap with
    | .ok job => return .json (← Eval.curationJson job) .created
    | .error e => return evalError e
  | ["items"], .get =>
    let samples ← Calibration.listSamples repo.owner repo.name (deleted := true)
    let rows ← Eval.candidateRows repo.owner repo.name
    page r.query ((← Eval.itemsOf repo.owner repo.name).map fun i =>
      Eval.itemJson i (samples.find? (·.id == i.sampleId))
        (rows.find? (·.sample_id == i.sampleId)))
  | ["items"], .post =>
    let j ← match parseBody r.body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let some sid := (j.getObjValAs? String "sampleId").toOption
      | return .error "'sampleId' must name an eval sample" .badRequest
    let rationale := (j.getObjValAs? String "rationale").toOption.getD ""
    let split ← match j.getObjVal? "split" with
      | .error _ | .ok .null => pure Eval.defaultSplit
      | .ok (.str s) => pure s
      | .ok _ => return .error "'split' must be dev or test" .badRequest
    match ← Eval.addItem repo sid rationale split with
    | .ok i => return .json (Eval.itemJson i (← Calibration.findSample sid) none) .created
    | .error e => return evalError e
  | ["items", id], .post =>
    let j ← match parseBody r.body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let text (k : String) : Except String (Option String) := match j.getObjVal? k with
      | .error _ | .ok .null => .ok none
      | .ok (.str s) => .ok (some s)
      | .ok _ => .error s!"'{k}' must be a string"
    let labels : Except String (Option (List EvalLabel.Label)) := match j.getObjVal? "labels" with
      | .error _ | .ok .null => .ok none
      | .ok ls => some <$> EvalLabel.listOfJson ls
    let version : Except String (Option Nat) := match j.getObjVal? "version" with
      | .error _ | .ok .null => .ok none
      | .ok v => some <$> v.getNat?.mapError fun _ => "'version' must be a whole number"
    let update : Except String Eval.ItemUpdate := do
      return { status := ← text "status", split := ← text "split", labels := ← labels
             , version := ← version }
    let update ← match update with
      | .ok u => pure u
      | .error e => return .error e .badRequest
    match ← Eval.updateItem repo id update with
    | .ok i => return .json (Eval.itemJson i (← Calibration.findSample i.sampleId) none)
    | .error e => return evalError e
  | ["versions"], .get =>
    page r.query ((← Eval.versionsOf repo.owner repo.name).map (·.toJson false))
  | ["versions"], .post =>
    let j ← match parseBody r.body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    match ← Eval.freeze repo ((j.getObjValAs? String "note").toOption.getD "") with
    | .ok v => return .json (v.toJson true) .created
    | .error e => return evalError e
  | ["versions", v], .get =>
    let some n := v.toNat? | return .error "not found" .notFound
    match ← Eval.findVersion repo.owner repo.name n with
    | some ver => return .json (ver.toJson true)
    | none => return .error "not found" .notFound
  | ["estimate"], .get =>
    let n ← match queryParam r.query "version" with
      | none => pure none
      | some v => match v.toNat? with
        | some n => pure (some n)
        | none => return .error "'version' must be a whole number" .badRequest
    let some ver ← versionNamed repo n
      | return .error s!"{repo.slug} has no such frozen version of its eval set" .notFound
    let items := (queryParam r.query "items").map fun s => (s.splitOn ",").filter (!·.isEmpty)
    let part ← match queryParam r.query "split", items with
      | none, none => pure Eval.Part.whole
      | some s, none => pure (.split s)
      | none, some ids => pure (.items ids)
      | some _, some _ => return .error "name 'split' or 'items', not both" .badRequest
    let ver ← match ← ver.only part with
      | .ok v => pure v
      | .error e => return evalError e
    match ← evalPin st repo (queryParam r.query "rubricSha") with
    | .error reply => return reply
    | .ok (pin, doc) =>
      let model := queryParam r.query "model"
      if let some why := model.bind Eval.modelProblem then return .error why .badRequest
      let e ← Eval.estimateJson repo ver doc cap
      return .json ((e.setObjVal! "rubricSha" ((pin.map Json.str).getD .null)).setObjVal! "model"
        ((model.map Json.str).getD .null))
  | ["runs"], .get =>
    let runs ← Eval.runsOf repo.owner repo.name
    page r.query (← runs.mapM (Eval.runJson · (detail := false) (suspectIn r.query)))
  | ["runs"], .post =>
    let j ← match parseBody r.body with
      | .ok j => pure j
      | .error e => return .error e .badRequest
    let n ← match j.getObjVal? "version" with
      | .error _ | .ok .null => pure none
      | .ok v => match v.getNat? with
        | .ok n => pure (some n)
        | .error _ => return .error "'version' must be a whole number" .badRequest
    let sha ← match j.getObjVal? "rubricSha" with
      | .error _ | .ok .null => pure none
      | .ok (.str s) => pure (some s)
      | .ok _ => return .error "'rubricSha' must be a commit id, or null" .badRequest
    let label := (j.getObjValAs? String "label").toOption.getD ""
    -- The model its reviews are queued with; its judges keep the client's default.
    let model ← match j.getObjVal? "model" with
      | .error _ | .ok .null => pure none
      | .ok (.str m) => match Eval.modelProblem m with
        | some why => return .error why .badRequest
        | none => pure (some m)
      | .ok _ => return .error "'model' must be a model's name, or null" .badRequest
    let some ver ← versionNamed repo n
      | return .error s!"{repo.slug} has no such frozen version of its eval set; freeze \
one first" .notFound
    let split ← match j.getObjVal? "split" with
      | .error _ | .ok .null => pure none
      | .ok (.str s) => pure (some s)
      | .ok _ => return .error "'split' must be dev or test" .badRequest
    let items ← match j.getObjVal? "items" with
      | .error _ | .ok .null => pure none
      | .ok v => match v.getArr?.bind (·.mapM (·.getStr?)) with
        | .ok ids => pure (some ids.toList)
        | .error _ => return .error "'items' must be an array of items' ids" .badRequest
    let part ← match split, items with
      | none, none => pure Eval.Part.whole
      | some s, none => pure (.split s)
      | none, some ids => pure (.items ids)
      | some _, some _ => return .error "name 'split' or 'items', not both" .badRequest
    let ver ← match ← ver.only part with
      | .ok v => pure v
      | .error e => return evalError e
    match ← evalPin st repo sha with
    | .error reply => return reply
    | .ok (pin, doc) =>
      match ← Eval.createRun repo ver pin doc label cap split model with
      | .ok run => return .json (← Eval.runJson run (detail := true)) .created
      | .error e => return evalError e
  | ["runs", id], .get =>
    match ← Eval.findRun repo.owner repo.name id with
    | some run => return .json (← Eval.runJson run (detail := true) (suspectIn r.query))
    | none => return .error "not found" .notFound
  | ["compare"], .get =>
    let (some a, some b) := (queryParam r.query "a", queryParam r.query "b")
      | return .error "'a' and 'b' must both name an eval run" .badRequest
    match ← Eval.findRun repo.owner repo.name a, ← Eval.findRun repo.owner repo.name b with
    | some ra, some rb =>
      let force := queryParam r.query "force" == some "true"
      match ← Eval.compareJson ra rb (suspectIn r.query) force with
      | .ok j => return .json j
      | .error why => return .error why .conflict
    | _, _ => return .error "not found" .notFound
  | [], _ | ["candidates"], _ | ["curations"], _ | ["items"], _ | ["items", _], _
  | ["versions"], _ | ["versions", _], _ | ["estimate"], _ | ["runs"], _ | ["runs", _], _
  | ["compare"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | _, _ => return .error "not found" .notFound

/-- Every route under `/api/v1/`, with the methods it answers. `DiffReviewerTest.Server` checks
    this against `docs/openapi.json`, so a route without a spec entry fails the suite. -/
def apiRoutes : Array (String × Array String) :=
  #[("repos",                    #["get"]),
    ("repos/{owner}/{name}",     #["get", "put", "delete"]),
    ("jobs",                     #["get", "post"]),
    ("open",                     #["post"]),
    ("jobs/{id}",                #["get"]),
    ("jobs/{id}/review",         #["put"]),
    ("jobs/{id}/status",         #["post"]),
    ("jobs/{id}/post",           #["post"]),
    ("jobs/{id}/reconcile",      #["post"]),
    ("jobs/{id}/diff",           #["get"]),
    ("jobs/{id}/file",           #["get"]),
    ("jobs/{id}/revisions",      #["get"]),
    ("jobs/{id}/runs",           #["post"]),
    ("jobs/{id}/take-over",      #["post"]),
    ("jobs/{id}/actions",        #["put", "post"]),
    ("jobs/{id}/notes",          #["get", "post"]),
    ("jobs/{id}/notes/seen",     #["post"]),
    ("jobs/{id}/notes/{noteId}", #["delete"]),
    ("jobs/{id}/notes/{noteId}/replies", #["post"]),
    ("jobs/{id}/notes/{noteId}/promote", #["post"]),
    ("repos/{owner}/{name}/rubrics",         #["get"]),
    ("repos/{owner}/{name}/rubrics/history", #["get"]),
    ("repos/{owner}/{name}/rubrics/commits/{sha}", #["get"]),
    ("repos/{owner}/{name}/rubrics/compare", #["get"]),
    ("repos/{owner}/{name}/calibration/import",       #["get", "post"]),
    ("repos/{owner}/{name}/calibration/import/{id}/cancel", #["post"]),
    ("repos/{owner}/{name}/calibration/samples",      #["get"]),
    ("repos/{owner}/{name}/calibration/samples/{id}", #["get", "delete"]),
    ("repos/{owner}/{name}/calibration/runs",         #["get", "post"]),
    ("repos/{owner}/{name}/calibration/runs/{id}",    #["get"]),
    ("repos/{owner}/{name}/calibration/summary",      #["get"]),
    ("repos/{owner}/{name}/proposals",                #["get", "post"]),
    ("repos/{owner}/{name}/proposals/{id}",           #["get"]),
    ("repos/{owner}/{name}/proposals/jobs/{jobId}/cancel", #["post"]),
    ("repos/{owner}/{name}/eval",                     #["get"]),
    ("repos/{owner}/{name}/eval/candidates",          #["get"]),
    ("repos/{owner}/{name}/eval/curations",           #["get", "post"]),
    ("repos/{owner}/{name}/eval/items",               #["get", "post"]),
    ("repos/{owner}/{name}/eval/items/{id}",          #["post"]),
    ("repos/{owner}/{name}/eval/versions",            #["get", "post"]),
    ("repos/{owner}/{name}/eval/versions/{version}",  #["get"]),
    ("repos/{owner}/{name}/eval/estimate",            #["get"]),
    ("repos/{owner}/{name}/eval/runs",                #["get", "post"]),
    ("repos/{owner}/{name}/eval/runs/{id}",           #["get"]),
    ("repos/{owner}/{name}/eval/compare",             #["get"]),
    ("repos/{owner}/{name}/rules",                    #["get", "post"]),
    ("repos/{owner}/{name}/rules/{ruleId}",           #["get", "put", "delete"]),
    ("repos/{owner}/{name}/rules/{ruleId}/preview",   #["post"]),
    ("repos/{owner}/{name}/rules/{ruleId}/run",       #["post"]),
    ("repos/{owner}/{name}/pickers",                  #["get"]),
    ("repos/{owner}/{name}/ready-target",             #["get", "put"]),
    ("repos/{owner}/{name}/pickers/{jobId}",          #["get"]),
    ("inbox",                                     #["get"]),
    ("pulls/{owner}/{name}/{number}",             #["get"]),
    ("pulls/{owner}/{name}/{number}/changes",     #["get"]),
    ("pulls/{owner}/{name}/{number}/refresh",     #["post"]),
    ("stats",                                     #["get"])]

private def apiRoute (st : State) (r : Req) (segs : List String) : IO Reply := do
  match segs, r.method with
  | ["repos"], .get =>
    return .json (items ((← Platform.listRepos).map (repoJson st)))
  | ["repos", owner, name], .get => withRepo owner name fun repo => return .json (repoJson st repo)
  | ["repos", owner, name], .put => putRepo st owner name r.body
  | ["repos", owner, name], .delete =>
    if ← Platform.deleteRepo owner name then return .noContent
    else return .error "not found" .notFound
  | ["jobs"], .get =>
    -- Review jobs unless `kind` says otherwise: calibration jobs are never acted on, and are read
    -- with their runs. A fan-out job carries its sub-runs.
    let kind := queryParam r.query "kind"
    let keep ← match kind with
      | none | some "review" => pure fun (j : Job) => j.isReview
      | some "calibration" => pure fun (j : Job) => j.kind? == some .calibration
      | some "proposal" => pure fun (j : Job) => j.kind? == some .proposal
      | some "judge" => pure fun (j : Job) => j.kind? == some .judge
      | some "curation" => pure fun (j : Job) => j.kind? == some .curation
      | some "picker" => pure fun (j : Job) => j.kind? == some .picker
      | some "all" => pure fun (_ : Job) => true
      | some k =>
        return .error s!"'kind' must be review, calibration, proposal, judge, curation, picker or \
all, not '{k}'" .badRequest
    -- The discovery rule that found it: a rule's id, `autoReview`, or `none` for a job asked for
    -- by hand.
    let ofRule : Job → Bool := match queryParam r.query "rule" with
      | none => fun _ => true
      | some "none" => fun j => j.ruleId.isNone
      | some id => fun j => j.ruleId == some id
    let all ← Platform.listJobs
    let jobs := all.filter fun j => keep j && ofRule j
    let subs ← Fanout.currentByJob jobs
    -- Each job's runs, from the list already read: newest first, as it is.
    let runsOf (j : Job) : Array Job := all.filter (·.runFor == some j.id)
    let unread ← Notes.unreadByJob
    return .json (items (← jobs.mapM fun j => jobJson j ((subs.lookup j.id).getD #[]) (runsOf j)
      unread (listed := true)))
  | ["jobs"], .post => createJob st r.body
  | ["open"], .post => openRef st r.body
  | ["jobs", id], .get =>
    match ← Platform.findJob id with
    | some j =>
      -- What happened on its pull request since the agent drafted it, which only `GET` says.
      let since ← if j.isReview then Inbox.sinceDraftOf ((operator st).getD "") j
        else pure (.arr #[])
      return .json ((← oneJobJson j).setObjVal! "sinceDraft" since)
    | none   => return .error "not found" .notFound
  | ["jobs", id, "runs"], .post => startRun id r.body
  | ["jobs", id, "take-over"], .post => takeOverJob id r.body
  | ["jobs", id, "actions"], .post => runActions st id r.body
  | ["jobs", id, "notes"], .get => notesReply st id
  | ["jobs", id, "notes"], .post => createNote st id r.body
  | ["jobs", id, "notes", "seen"], .post => notesSeen id r.body
  | ["jobs", id, "notes", noteId], .delete => deleteNote id noteId
  | ["jobs", id, "notes", noteId, "promote"], .post => promoteNote st id noteId r.body
  | ["jobs", id, "notes", noteId, "replies"], .post => answerNote id noteId r.body
  | ["jobs", id, "review"], .put => putReview st id r.body
  | ["jobs", id, "status"], .post => setStatus st id r.body
  | ["jobs", id, "post"], .post => postJob st id r.body
  | ["jobs", id, "actions"], .put => putActions st id r.body
  | ["jobs", id, "reconcile"], .post => reconcileJob st id r.body
  | ["jobs", id, "diff"], .get =>
    match ← Platform.findJob id with
    | some j => diffReply st j (text := false)
    | none   => return .error "not found" .notFound
  | ["jobs", id, "file"], .get =>
    match ← Platform.findJob id with
    | some j => fileReply st j r.query
    | none   => return .error "not found" .notFound
  | ["jobs", id, "revisions"], .get =>
    if (← Platform.findJob id).isNone then return .error "not found" .notFound
    page r.query ((← Platform.revisions id).map (·.toJson))
  | ["repos", owner, name, "rubrics"], .get =>
    withRepo owner name fun repo => do
      return .json (← Rubrics.currentJson st.services.rubrics repo.owner repo.name)
  | ["repos", owner, name, "rubrics", "history"], .get =>
    withRepo owner name fun repo => do
      let some (gh, src) := st.services.rubricsAt | page r.query #[]
      match ← Rubrics.historyJson gh src repo.owner repo.name with
      | .ok items => page r.query items
      | .error why => return .error why .badGateway
  | ["repos", owner, name, "rubrics", "commits", sha], .get =>
    withRepo owner name fun repo => do
      let sha := sha.toLower
      unless validSha sha do return .error s!"'{sha}' is not a whole commit id" .badRequest
      let some (gh, src) := st.services.rubricsAt
        | return .error "no rubrics repository is configured" .notFound
      match ← Rubrics.atJson gh src repo.owner repo.name sha with
      | .ok j => return .json j
      | .error why => return .error why .notFound
  | ["repos", owner, name, "rubrics", "compare"], .get =>
    withRepo owner name fun repo => do
      let (some base, some head) := (queryParam r.query "base", queryParam r.query "head")
        | return .error "'base' and 'head' must both name a commit" .badRequest
      let (base, head) := (base.toLower, head.toLower)
      unless validSha base && validSha head do
        return .error "'base' and 'head' must be whole commit ids" .badRequest
      let some (gh, src) := st.services.rubricsAt
        | return .error "no rubrics repository is configured" .notFound
      match ← Rubrics.compareJson gh src repo.owner repo.name base head with
      | .ok j => return .json j
      | .error why => return .error why .notFound
  | ["repos", _, _, "rubrics"], _ | ["repos", _, _, "rubrics", "history"], _
  | ["repos", _, _, "rubrics", "commits", _], _ | ["repos", _, _, "rubrics", "compare"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | ["repos", owner, name, "calibration", "import"], .post =>
    calibrationImport st owner.toLower name.toLower r.body
  | ["repos", owner, name, "calibration", "import"], .get =>
    withRepo owner name fun repo => do
      page r.query ((← Calibration.importsOf repo.owner repo.name).map (·.toJson))
  | ["repos", owner, name, "calibration", "import", id, "cancel"], .post =>
    withRepo owner name fun repo => do
      match ← Calibration.cancelImport repo.owner repo.name id with
      | some (.ok i) => return .json i.toJson
      | some (.error i) =>
        return .json (.mkObj [("error", s!"import {id} is {i.status}; only a queued or running \
import is cancelled"), ("import", i.toJson)]) .conflict
      | none => return .error "not found" .notFound
  | ["repos", owner, name, "calibration", "samples"], .get =>
    withRepo owner name fun repo => do
      let deleted ← match queryParam r.query "deleted" with
        | none | some "exclude" => pure false
        | some "include" => pure true
        | some v => return .error s!"'deleted' must be include or exclude, not '{v}'" .badRequest
      page r.query ((← Calibration.listSamples repo.owner repo.name deleted).map (·.toJson))
  | ["repos", owner, name, "calibration", "samples", id], .get =>
    withRepo owner name fun repo => do
      match ← Calibration.findSample id with
      | some s =>
        if s.owner == repo.owner && s.name == repo.name && s.deletedAt.isNone then
          return .json s.toJson
        return .error "not found" .notFound
      | none => return .error "not found" .notFound
  | ["repos", owner, name, "calibration", "samples", id], .delete =>
    withRepo owner name fun repo => do
      if ← Calibration.deleteSample repo.owner repo.name id then return .noContent
      return .error "not found" .notFound
  | ["repos", owner, name, "calibration", "runs"], .post =>
    calibrationRun st owner.toLower name.toLower r.body
  | ["repos", owner, name, "calibration", "runs"], .get =>
    withRepo owner name fun repo => do
      let runs ← Calibration.runsOf repo.owner repo.name
      page r.query (← runs.mapM (Calibration.runJson · (detail := false) (staleIn r.query)
        (derivedIn r.query) (unisolatedIn r.query)))
  | ["repos", owner, name, "calibration", "runs", id], .get =>
    withRepo owner name fun repo => do
      match ← Calibration.findRun repo.owner repo.name id with
      | some run =>
        return .json (← Calibration.runJson run (detail := true) (staleIn r.query)
          (derivedIn r.query) (unisolatedIn r.query))
      | none => return .error "not found" .notFound
  | ["repos", owner, name, "calibration", "summary"], .get =>
    withRepo owner name fun repo => do
      return .json (← Calibration.summaryJson repo.owner repo.name (staleIn r.query)
        (derivedIn r.query) (includeUnisolated := unisolatedIn r.query))
  | ["repos", owner, name, "proposals"], .post =>
    createProposal st owner.toLower name.toLower r.body
  | ["repos", owner, name, "proposals"], .get =>
    withRepo owner name fun repo => do
      let current ← Rubrics.pinFor repo.owner repo.name
      let ps ← Proposal.proposalsOf repo.owner repo.name
      page r.query (← ps.mapM (·.toJson current (detail := false)))
  | ["repos", owner, name, "proposals", id], .get =>
    withRepo owner name fun repo => do
      match ← Proposal.findProposal repo.owner repo.name id with
      | some p =>
        return .json (← p.toJson (← Rubrics.pinFor repo.owner repo.name) (detail := true))
      | none => return .error "not found" .notFound
  | ["repos", owner, name, "proposals", "jobs", jobId, "cancel"], .post =>
    cancelProposalJob st owner name jobId r.body
  | ["repos", _, _, "proposals", "jobs", _, "cancel"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | ["repos", _, _, "proposals"], _ | ["repos", _, _, "proposals", _], _ =>
    return .error "method not allowed" .methodNotAllowed
  | ["repos", _, _, "calibration", "import"], _ | ["repos", _, _, "calibration", "samples"], _
  | ["repos", _, _, "calibration", "import", _, "cancel"], _
  | ["repos", _, _, "calibration", "samples", _], _ | ["repos", _, _, "calibration", "runs"], _
  | ["repos", _, _, "calibration", "runs", _], _ | ["repos", _, _, "calibration", "summary"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | "repos" :: owner :: name :: "eval" :: rest, m =>
    withRepo owner name fun repo => evalRoute st repo rest m r
  | "repos" :: owner :: name :: "rules" :: rest, m =>
    withRepo owner name fun repo => rulesRoute st repo ("rules" :: rest) m r
  | "repos" :: owner :: name :: "pickers" :: rest, m =>
    withRepo owner name fun repo => rulesRoute st repo ("pickers" :: rest) m r
  | "repos" :: owner :: name :: "ready-target" :: rest, m =>
    withRepo owner name fun repo => rulesRoute st repo ("ready-target" :: rest) m r
  | ["inbox"], .get => inboxReply st (queryParam r.query "rule")
  | ["pulls", owner, name, number], .get => pullReply st owner name number
  | ["pulls", owner, name, number, "changes"], .get => changesReply st owner name number
  | ["pulls", owner, name, number, "refresh"], .post => refreshReply st owner name number
  | ["stats"], .get =>
    let syncOn := st.services.github.isSome && st.services.limits.statsPagesPerPass > 0
    return .json (← Stats.statsJson (operator st) (← st.clock) syncOn)
  | ["inbox"], _ | ["pulls", _, _, _], _ | ["pulls", _, _, _, "changes"], _
  | ["pulls", _, _, _, "refresh"], _ | ["stats"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | ["repos"], _ | ["repos", _, _], _ | ["jobs"], _ | ["jobs", _], _
  | ["jobs", _, "review"], _ | ["jobs", _, "status"], _ | ["jobs", _, "post"], _
  | ["jobs", _, "reconcile"], _ | ["jobs", _, "revisions"], _
  | ["jobs", _, "diff"], _ | ["jobs", _, "file"], _
  | ["jobs", _, "runs"], _ | ["jobs", _, "notes"], _
  | ["jobs", _, "actions"], _ | ["jobs", _, "take-over"], _
  | ["jobs", _, "notes", _], _ =>
    return .error "method not allowed" .methodNotAllowed
  | _, _ => return .error "not found" .notFound

/-! ## The agent API -/

/-- Every route under `/api/agent/v1/`, with the methods it answers; checked against
    `docs/openapi.json` like `apiRoutes`. A review's are under `repos/{owner}/{name}/pulls/{pr}`,
    so that a kleis grant can bind them to the task's repository and pull request; a rubric
    proposal's under `repos/{owner}/{name}/proposals/{jobId}`, of the repository and the job, with
    no pull request — a grant binds them to the task's repository, and only a spec for proposals
    (`rubric-proposer`, not `reviewer`) allows them. -/
def agentRoutes : Array (String × Array String) :=
  #[("repos/{owner}/{name}/pulls/{pr}",        #["get"]),
    ("repos/{owner}/{name}/pulls/{pr}/diff",   #["get"]),
    ("repos/{owner}/{name}/pulls/{pr}/review", #["post"]),
    ("repos/{owner}/{name}/pulls/{pr}/references/{reference}", #["get"]),
    ("repos/{owner}/{name}/pulls/{pr}/outcomes", #["post"]),
    ("repos/{owner}/{name}/proposals/{jobId}", #["get", "post"])]

/-- The segments of an `/api/agent/v1/…` path, checked as `apiSegments` checks them. -/
def agentSegments (path : String) : Option (List String) :=
  if path.startsWith "/api/agent/v1/" then
    apiSegments ("/api/v1/" ++ (path.drop "/api/agent/v1/".length).toString)
  else none

/-- The job an agent is running for a pull request: the one it names (`X-Diff-Reviewer-Job`, from
    `--job`), which must be a review or calibration job of that pull request, `queued` or
    `running`. A request that names none is refused (`400`), whatever the pull request has
    running: guessing would let the run of a superseded head take over the review of the new one.
    A job of another kind — a rubric proposal — is refused (`404`): it has routes of its own.

    A fan-out job is run by its sub-runs, each named `<job>.<key>` — `<job>.<key>.<n>` for its
    `n`th run (`DiffReviewer.Fanout`): a request naming the job alone is refused (`409`), and one
    naming a sub-run must name a run the platform made of one of its current round (the job's
    attempt's) that has not submitted, failed or been cancelled. The answer is the job, the sub-run
    and the run named.

    kleis binds an agent's requests to its task's pull request, not to its job, so an agent could
    name another active job of the same pull request. Of the active jobs at one commit, only the one
    made last (to the second, as creation times are kept) is answered: an older run of that commit —
    a job asked for again by hand — is refused rather than let take over the newer one, and a run
    never shares its sample with another (`Calibration.createRun`). A job of another commit of the
    same pull request can still be named; closing that needs kleis to bind the header to a fact of
    the task (its orchestra `external_id`), which it does not have.

    An eval review's agent names its pull request by `Workers.hiddenPr` (`0`), as its prompt does:
    that number is resolved to the pull request of the job the request names, which must be an eval
    review (`Eval.isEvalJob`) of `owner/name`; for any other job, or none, it is refused (`404`) as
    a pull request with no such job is. The job must still be active, and a review of that pull
    request. One thing is looser: kleis binds the path's number to the task's (`task_issue`), which
    for every eval review is `0`, so it no longer keeps an eval review's agent to its own pull
    request's jobs, only to its repository's eval reviews. Naming another of them takes its job id,
    which is random and never shown to another agent. Its real number is still taken, as for a
    task queued before numbers were withheld. Replies name the pull request as the request did. -/
private def activeJob (owner name : String) (pr : Nat) (jobId : Option String) :
    IO (Except Reply (Job × Option (Fanout.SubRun × Nat))) := do
  let some ref := jobId
    | return .error (Reply.error "name the job you run: X-Diff-Reviewer-Job (`--job <id>`, as \
the prompt gives it)" .badRequest)
  -- A sub-run of a fan-out is named `<job>.<key>`, and its `n`th run `<job>.<key>.<n>`.
  let (id, key, attempt) := match ref.splitOn "." with
    | [i, k] => (i, some k, 1)
    | [i, k, n] => (i, some k, n.toNat?.getD 0)
    | i :: k :: _ => (i, some k, 0)
    | _ => (ref, none, 1)
  let notRun : Except Reply (Job × Option (Fanout.SubRun × Nat)) :=
    .error (Reply.error s!"job {id} is not a review of {owner}/{name}#{pr} being run" .notFound)
  -- The withheld number names the pull request of the eval review named, and of nothing else.
  let real ← if pr != Workers.hiddenPr then pure (some pr) else do
    match ← Platform.findJob id with
    | some j =>
      let ours := j.owner == owner.toLower && j.name == name.toLower
      pure (if ours && (← Eval.isEvalJob j) then some j.prNumber else none)
    | none => pure none
  let some real := real | return notRun
  let active := (← Platform.jobsOfPull owner.toLower name.toLower real).filter fun j =>
    (j.status? == some .queued || j.status? == some .running) &&
      (j.isReview || j.kind? == some .calibration || j.kind? == some .judge)
  let some j := active.find? (·.id == id) | return notRun
  -- Made later, to the second: two jobs made in one second are both answered. Only a review is
  -- superseded by a newer review of its commit, within its lineage: a person's agent run
  -- (`runFor`) of a draft at this head neither supersedes the platform's own review of it nor is
  -- superseded by one. A calibration job or an eval judge is of its sample, not of its commit:
  -- two samples at one commit are two jobs, each run; only a newer job of the same kind, sample
  -- and run supersedes it. A review is never told a judge's id, nor a judge a review's.
  let supersedes (k : Job) : Bool :=
    k.id != j.id && k.headSha == j.headSha && k.kindRaw == j.kindRaw &&
      k.createdAt > j.createdAt &&
      if j.isReview then k.runFor == j.runFor
      else k.sampleId == j.sampleId && k.runId == j.runId
  if let some newer := active.find? supersedes
  then
    return .error (Reply.error s!"job {id} has been superseded by job {newer.id}, a newer review \
of the same commit; it is not run" .conflict)
  let subs ← Fanout.current j.id
  match key with
  | none =>
    if subs.isEmpty then return .ok (j, none)
    return .error (Reply.error s!"job {id} is reviewed in sub-runs, one per category: name yours, \
`--job {id}.<key>`, as your prompt gives it" .conflict)
  | some k =>
    match subs.find? (·.key == k) with
    | some sub =>
      -- A run given up on (`pending`, waiting to run again, or an older run's name) may still
      -- submit; a run the platform never made may not.
      unless 1 ≤ attempt && attempt ≤ sub.attempts do
        return .error (Reply.error s!"sub-run {ref} names no run of the platform's" .notFound)
      if ["pending", "queued", "running"].contains sub.status then
        return .ok (j, some (sub, attempt))
      return .error (Reply.error s!"sub-run {ref} is {sub.status}, not being run" .notFound)
    | none => return .error (Reply.error s!"job {id} has no sub-run '{k}' being run" .notFound)

/-- The rubric job `job` is reviewed by, with the style notes: at the commit of the rubrics
    repository it is pinned to — a fan-out's sub-runs at their job's — never the branch's head
    since (`Rubrics.ofJob`); none when it is pinned to none. A `409` reply when it cannot be read:
    the agent is not to review by a default the repository never wrote. -/
private def jobRubric (st : State) (job : Job) : IO (Except Reply Rubrics.JobRubric) := do
  match ← Rubrics.ofJob st.services.rubricsAt job with
  | .ok r => return .ok r
  | .error e => return .error (.error s!"{e}; the review waits for it to be fixed" .conflict)

/-- What an incremental re-review's agent is given of what it follows up: the head the earlier
    review was of and its job, the review as GitHub holds it (`postedReview`) with the comments it
    was posted with — what GitHub last holds of it in the job's history — the commits since, and
    the command that prints their diff. `null` for a full review. -/
private def incrementalJson (job : Job) (ref : String) : IO Json := do
  let some since := job.incrementalSince | return .null
  let prev ← match job.previousJob with
    | some id => Platform.findJob id
    | none => pure none
  -- The body as a person reads it on GitHub, without the platform's hidden marker.
  let postedRaw := prev.bind (·.postedReview) |>.bind (Json.parse · |>.toOption)
  let posted : Json := match prev, postedRaw with
    | some p, some j => match j.getObjValAs? String "body" with
      | .ok b => j.setObjVal! "body" (Workers.stripMarker p.id b)
      | .error _ => j
    | _, _ => .null
  -- The comments as posted: GitHub's revision of the job, or its own review failing that.
  let revs ← match prev with
    | some p => Platform.revisions p.id
    | none => pure #[]
  let raw := ((revs.filter (·.author == Author.github.toString)).back?.map (·.reviewRaw)) <|>
    (prev.bind (·.reviewRaw))
  let comments : Json := match raw.map Review.ofJsonString with
    | some (.ok r) => .arr (r.comments.map InlineComment.toJson).toArray
    | _ => .arr #[]
  let commits := (job.incrementalCommitsRaw.bind (Json.parse · |>.toOption)).getD (.arr #[])
  return .mkObj [("previousJobId", (job.previousJob.map Json.str).getD .null),
                 ("sinceSha", since), ("postedReview", posted), ("postedComments", comments),
                 ("commits", commits),
                 ("diffCommand", s!"diff-reviewer agent diff {job.owner}/{job.name} \
{job.prNumber} --since {since} --job {ref}")]

/-- What an incremental re-review's `instructions` end with; the `editor`'s, of the merge of one. -/
private def incrementalInstructions (since : String) (editor := false) : String :=
  if editor then
    s!"\n\n# This review follows up an earlier one\n\nThe pull request was reviewed at \
`{since}`, and that review was posted: `incremental` holds it as GitHub does, with its comments, \
and the commits since. The merged review is of the changes since, whose diff \
`incremental.diffCommand` prints. Drop a comment that only repeats a point of the earlier review. \
Keep in the summary what `merged.summary` says of which earlier points the new commits resolve, \
and which still stand."
  else
  s!"\n\n# This review follows up an earlier one\n\nThe pull request was reviewed at `{since}`, \
and that review was posted: `incremental` holds it as GitHub does, with its comments, and the \
commits since. Review the changes since — `incremental.diffCommand` prints their diff, and every \
inline comment must be on a line of it (a comment with `side` `LEFT` on a line it removes, by the \
line's number in the whole diff, which the command prints without `--since`) — and do not repeat a \
point the earlier review made, resolved or not. Say in the summary which of its points the new commits resolve, and which still \
stand."

/-- The operator's earlier inline comments an agent reviewing `job` reports on
    (`Inbox.previousComments`), and their ids: those of the threads the operator started on its
    pull request that are not resolved, as the inbox last read them. None for anything but a
    review — a calibration job is never told of later reviews — for a sub-run of a category, which
    leaves them to the general one, and when the inbox does not have the pull request. -/
private def previousCommentsOf (st : State) (job : Job) (category : Option String) :
    IO (Array Json × List Nat) := do
  unless job.isReview && category.isNone do return (#[], [])
  let some me := operator st | return (#[], [])
  let some t ← Inbox.find job.owner job.name job.prNumber | return (#[], [])
  return (Inbox.previousComments me t, Inbox.offeredIds me t)

/-- What the `instructions` of a review shown the operator's earlier comments end with. -/
def previousCommentsInstructions : String :=
  "\n\n# The operator's earlier comments\n\n`previousComments` lists the inline comments the \
operator made in earlier reviews of this pull request that are not resolved on GitHub: where each \
was, what it said, its `status` (`outdated` when the lines it was on have changed, `replied` when \
the last word in its thread is somebody else's, `open` otherwise) and the replies. For each, judge \
whether the code at the head commit addresses it, and report every one in the submission, beside \
`review`: `\"previousComments\": [{\"id\": <its id>, \"addressed\": true, false or \"partial\", \
\"note\": \"a sentence or two: what was done, or what is still missing\"}]`. Do not raise these \
points again as comments of your own."

/-- The assessments of `previousComments` in submission `j` of `job`'s review, checked against
    the comments `agent show` offered this job (`Job.previousOfferedRaw`) and offers now
    (`Inbox.assessmentsOfJson`), as the job stores them; none when it has none. -/
private def assessmentsOf (st : State) (job : Job) (category : Option String) (j : Json) :
    IO (Except String (Option String)) := do
  match j.getObjVal? "previousComments" with
  | .error _ | .ok .null => return .ok none
  | .ok v =>
    if category.isSome then
      return .error s!"'previousComments': this review covers the category '{category.getD ""}' \
only; the general review reports on the earlier comments"
    let (_, now) ← previousCommentsOf st job none
    let offered := offeredIds job.previousOfferedRaw ++ now
    return (Inbox.assessmentsOfJson v offered).map fun as_ =>
      some (Json.arr (as_.map (·.toJson))).compress

/-- A reference as `agent show` lists it: with its text, or, served on request, without. -/
private def referenceJson (x : Reference) (withText : Bool) : Json :=
  .mkObj ([("name", (x.name : Json)), ("description", x.description),
           ("bytes", x.text.utf8ByteSize)] ++
    (if withText then [("text", (x.text : Json))] else []))

/-- What a run is given of the rubric beyond the default rubric: `extra`, the end of its
    instructions — its concerns, and what is said of the references — and the `references`. -/
structure RunRubric where
  extra      : String := ""
  references : List Reference := []
  onRequest  : Bool := false

/-- What `agent show` answers of `job`. With `hidden`, an eval review's (`Workers.hiddenPr`): the
    pull request's number is the withheld one, and its title and description say nothing of which
    it is (`Workers.withoutOwnLinks`). -/
private def agentJobJson (job : Job) (rubric : Rubrics.JobRubric)
    (examples : Array Style.Example) (checkSuggestions := false) (run : RunRubric := {})
    (hidden := false) (editor := false) : Json :=
  let doc := rubric.rubric
  let own (text : String) : String :=
    if hidden then Workers.withoutOwnLinks job.owner job.name job.prNumber text else text
  .mkObj [("jobId", job.id), ("owner", job.owner), ("name", job.name),
          ("prNumber", Workers.shownPr job hidden),
          ("headSha", (job.headSha.map Json.str).getD .null),
          ("baseSha", (job.baseSha.map Json.str).getD .null),
          ("headRepo", (if hidden then none else job.headRepo).map Json.str |>.getD .null),
          ("title", own (job.title.getD "")),
          ("body", own (Workers.stripHtmlComments (job.prBody.getD ""))),
          ("status", job.statusRaw),
          ("instructions",
            Workers.instructionsFor doc rubric.styleNotes checkSuggestions run.extra editor
              (verdicts := checkSuggestions && job.isReview)),
          ("prTypes", .arr ((doc.map fun d => d.prTypes.map d.agentTypeJson).getD []).toArray),
          ("references", .arr (run.references.map (referenceJson · !run.onRequest)).toArray),
          ("rubricSha", (rubric.sha.map Json.str).getD .null),
          ("examples", .arr (examples.map (·.toJson)))]

/-- What a run of `job` is given of the rubric beyond the default rubric (`RunRubric`): a sub-run,
    its concern and the references it and the type point to; the editor of a fan-out, every concern
    its sub-runs reviewed by and their references; a run of a fixed type `fixed`, the
    type's concerns and their references; a run of no type, every concern and every reference a
    type points to. `ref` is what its agent names the job by, and `hidden` whether it names the pull
    request by `Workers.hiddenPr`. -/
private def runRubric (st : State) (job : Job) (doc : Option Rubric)
    (scope : Option Workers.Scope) (fixed : Option String) (ref : String) (hidden := false) :
    RunRubric :=
  match doc with
  | none => {}
  | some d =>
    let onRequest := st.services.referencesOnRequest
    let (concernsMd, prType, concerns) : String × Option String × List Concern :=
      match scope with
      | some sc =>
        -- The editor judges what every concern's sub-run wrote: it is given all their rubrics.
        if sc.isEditor then (d.concernsMarkdown job.prType (editing := true), job.prType,
          (d.concernsFor job.prType).map Prod.fst)
        else ("", job.prType, (sc.concern.map Prod.fst).toList)
      | none => (d.concernsMarkdown fixed, fixed, (d.concernsFor fixed).map Prod.fst)
    let references := d.referencesFor prType concerns
    let refs := if references.isEmpty then "" else
      Workers.referencesInstructions s!"{job.owner}/{job.name}" (Workers.shownPr job hidden) ref
        onRequest
    let concernsMd := if concernsMd.isEmpty then "" else "\n\n" ++ concernsMd
    { extra := concernsMd ++ refs, references, onRequest }

/-- What `answer` weighs, in bytes of JSON — the whole, then its instructions, its types, its
    references and its examples — for the log: what the agent reads of it, which it is not told. -/
def promptSizeText (answer : Json) : String :=
  let size (k : String) : String := match answer.getObjVal? k with
    | .ok v => bytesText v.compress.utf8ByteSize
    | .error _ => bytesText 0
  s!"{bytesText answer.compress.utf8ByteSize}: instructions {size "instructions"}, types \
{size "prTypes"}, references {size "references"}, examples {size "examples"}"

/-- The type `repo` fixes for its reviews (`Repo.prType`), when `doc` still names it: a type the
    rubric has dropped since is no longer fixed, and the agent picks again. -/
private def fixedType (repo : Repo) (doc : Option Rubric) : Option String :=
  repo.prType.filter fun t => (doc.bind (·.findType? t)).isSome

/-- What a sub-run is told beside the job: its scope, at the end of its instructions — but an
    editor's, which are of the whole review — and as `subRun`, and the type its review is of
    (`prType`), which the platform fixed. -/
private def withScope (answer : Json) (job : Job) (scope : Workers.Scope) : Json :=
  let instructions := (answer.getObjValAs? String "instructions").toOption.getD ""
  let scopeText := if scope.isEditor then "" else Workers.scopeInstructions scope
  answer.setObjVal! "instructions" (instructions ++ scopeText)
    |>.setObjVal! "prType" ((job.prType.map Json.str).getD .null)
    |>.setObjVal! "subRun" (.mkObj [
      ("key", scope.sub.key), ("id", scope.ref),
      ("category", ((scope.category.map (·.name)).map Json.str).getD .null),
      ("description", ((scope.category.map (·.description)).map Json.str).getD .null),
      ("others", .arr (scope.others.map Json.str).toArray)])

/-- What the editor of job `job` is given to edit (`merged` of its `agent show`): the merge of the
    sub-runs' reviews, each comment with the `subRun` that wrote it and — of a review whose
    repository checks suggestions, as a calibration review's agents report no check — what the
    platform knows of its suggestion's `check` (`Checks.ofMerged`); and the sub-runs that failed. -/
private def mergedJson (job : Job) (state : Edit.State) (checkSuggestions : Bool) : IO Json := do
  let checks ← if checkSuggestions && job.isReview then Checks.ofMerged job state.merged
    else pure []
  let comments := state.merged.comments.zipIdx.map fun ((c : InlineComment), i) =>
    let j := c.toJson.setObjVal! "subRun"
      (((c.id.bind state.originOf).map Json.str).getD .null)
    match checks.lookup i with
    | some (v : Checks.Verdict) => j.setObjVal! "check" v.status.toString
    | none => j
  return .mkObj [("decision", state.merged.decision.toJson), ("summary", state.merged.body),
                 ("notReviewed", .arr (state.notReviewed.map Json.str).toArray),
                 ("comments", .arr comments.toArray)]

/-- What an eval judge reads (`Eval.judgeJson`); the first read of a queued one moves it to
    `running`, as a review's does. -/
private def judgeShow (st : State) (job : Job) : IO Reply := do
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  match ← Eval.judgeJson job rubric.rubric Workers.stripHtmlComments with
  | .error why => return .error why .conflict
  | .ok answer =>
    if job.status? != some .queued then return .json answer
    match ← Platform.updateJob job.id fun j => do
        unless j.status? == some .queued do return j
        return { j with statusRaw := JobStatus.running.toString } with
    | .ok j => return .json (answer.setObjVal! "status" j.statusRaw)
    | .error _ => return .error "not found" .notFound

/-- `job`, a review, with the repository of its pull request's head branch, which `agent show`
    names (`headRepo`) for `agent fetch-build --repo`: read from GitHub where the job has none — a
    job queued before the platform kept it (`0017`), or a run of a job written before — and kept
    on the job and the job it is a run of (`Platform.setHeadRepo`). Where GitHub cannot be read,
    the job as it is. -/
private def withHeadRepo (st : State) (job : Job) : IO Job := do
  unless job.isReview && job.headRepo.isNone do return job
  let some gh := st.services.github | return job
  match ← gh.getPull job.owner job.name job.prNumber with
  | .ok p =>
    if p.headRepo.isEmpty then return job
    discard <| Platform.setHeadRepo job.id p.headRepo
    return { job with headRepo := some p.headRepo }
  | .error e =>
    st.services.log s!"reading the head repository of job {job.id}: {e.message}"
    return job

/-- Who reads the notes, and replies: the one run of a review, or sub-run `sub` of its fan-out. -/
private def readerOf (sub : Option Fanout.SubRun) : Notes.Reader :=
  match sub with
  | none => .whole
  | some s => if s.isEditor then .editor else match s.category with
    | some c => .category c
    | none => .general

/-- The replies to the operator's notes in submission `j` of `job`, or of sub-run `sub` of it,
    checked against the notes it was given (`Notes.repliesOfJson`), and kept once the submission
    is accepted (`Notes.keepReplies`): what it answers does so. The editor of a fan-out sends
    none. -/
private def noteRepliesOf (job : Job) (sub : Option Fanout.SubRun) (j : Json) :
    IO (Except String (Sqlite.M Unit)) := do
  -- `Review.ofJson` keeps a field it does not know: inside, they would be lost, and stored with it.
  for k in ["review", "edit"] do
    if let .ok inner := j.getObjVal? k then
      if (inner.getObjVal? "noteReplies").isOk then
        return .error s!"'noteReplies' is inside '{k}': put `noteReplies` beside `{k}`"
  let replies := match j.getObjVal? "noteReplies" with
    | .error _ | .ok .null => Json.arr #[]
    | .ok v => v
  if replies matches .arr #[] then return .ok (pure ())
  let reader := readerOf sub
  if reader matches .editor then
    return .error "'noteReplies': the editor does not reply to the operator's notes, the agents \
whose reviews it edits do; leave it out"
  let notes ← Store.run (Notes.ofPullIn job.owner job.name job.prNumber)
  let thread ← Notes.repliesOf job
  let given' := (notes.filter (·.givenTo job)).toList.map (·.id)
  match Notes.repliesOfJson replies given' with
  | .error e => return .error e
  | .ok rs =>
    -- An agent's note is answered by an agent only once the operator has spoken under it last.
    for ((note, _), i) in rs.zipIdx do
      if (notes.find? (·.id == note)).any (·.byAgent) then
        let last := (thread.filter (·.noteId == note)).back?
        unless last.any (!·.byAgent) do
          return .error s!"'noteReplies' entry {i + 1}: note '{note}' is an agent's, and the \
operator has not answered under it since; an agent replies to an agent's note only to answer \
the operator — leave the entry out"
    return .ok (Notes.keepReplies job reader.part rs)

/-- The notes for the operator in submission `j` of `job`, or of sub-run `sub` of it
    (`Notes.notesOfJson`), each anchored one checked against the job's diff as the operator's are
    (`anchorOf`), and kept once the submission is accepted (`Notes.keepNotes`), with its replies
    (`noteRepliesOf`). Only a review writes notes, and not the editor of a fan-out. -/
private def agentNotesOf (st : State) (job : Job) (sub : Option Fanout.SubRun) (j : Json) :
    IO (Except String (Sqlite.M Unit)) := do
  let replies ← match ← noteRepliesOf job sub j with
    | .ok k => pure k
    | .error e => return .error e
  for k in ["review", "edit"] do
    if let .ok inner := j.getObjVal? k then
      if (inner.getObjVal? "notes").isOk then
        return .error s!"'notes' is inside '{k}': put `notes` beside `{k}`"
  let raw := match j.getObjVal? "notes" with
    | .error _ | .ok .null => Json.arr #[]
    | .ok v => v
  if raw matches .arr #[] then return .ok replies
  let reader := readerOf sub
  if reader matches .editor then
    return .error "'notes': the editor writes no notes for the operator, the agents whose reviews \
it edits do; leave it out"
  unless job.isReview do return .error s!"'notes': a {job.kindRaw.getD "review"} job takes no notes"
  if ← Eval.isEvalJob job then return .error "'notes': an eval review takes no notes"
  let notes ← Store.run (Notes.ofPullIn job.owner job.name job.prNumber)
  -- A review by subagents names the part each note came from: a category of the type it names,
  -- or `general`.
  let parts ← if !job.subagents || sub.isSome then pure none else do
    let doc := match ← Rubrics.ofJob st.services.rubricsAt job with
      | .ok r => r.rubric
      | .error _ => none
    let prType := (j.getObjValAs? String "prType").toOption
    pure (some ((doc.map fun d => (Workers.subagentParts d prType).map (·.1)).getD [] ++
      ["general"]))
  let drafts ← match Notes.notesOfJson raw (Notes.agentRoom notes) parts with
    | .ok d => pure d
    | .error e => return .error e
  let mut checked : List (String × Option Notes.Anchor × Option String) := []
  for ((body, anchor, part), i) in drafts.zipIdx do
    match anchor with
    | none => checked := checked ++ [(body, none, part)]
    | some a => match ← anchorOf st job a with
      | .ok a => checked := checked ++ [(body, some a, part)]
      | .error r =>
        let why := ((Json.parse (String.fromUTF8! r.body)).toOption.bind fun j =>
          (j.getObjValAs? String "error").toOption).getD "its anchor could not be checked"
        return .error s!"'notes' entry {i + 1}: {why}"
  return .ok (do replies; Notes.keepNotes job reader.part checked)

/-- What a review is told of the repository's presets (`presets` in `agent show`). -/
def actionsInstructions (bySubagents : Bool) : String :=
  s!"\n\n# Actions after the post\n\nThe repository's triage presets are in `presets`: each \
posts a fixed comment, adds or removes labels, or closes the pull request, once the review is \
posted. When one clearly fits what your review asks of the author — `awaiting-author` with a \
request for changes, say, or asking to split a pull request that does several things — propose \
it beside `review` in your submission: `\"actions\": [\{\"preset\": \"<id>\"}]`. Only the \
presets listed, by their `id`; propose none when none fits, and never one that closes the pull \
request unless the review says why. The operator sees each proposal and decides before \
anything is posted.{if bySubagents then " The subagents propose none: you choose, when you \
compose the review." else ""}"

/-- The post-review actions submission `j` of `job` proposes (`"actions"`, beside `review`): each
    `{"preset": id}` of the repository's presets (`PostActions.plan`). Only the whole review — not
    a sub-run or the editor of a fan-out, not a calibration or eval review — proposes any. `none`
    when it proposes none. -/
private def agentActionsOf (st : State) (job : Job) (sub : Option Fanout.SubRun) (j : Json) :
    IO (Except String (Option String)) := do
  for k in ["review", "edit"] do
    if let .ok inner := j.getObjVal? k then
      if (inner.getObjVal? "actions").isOk then
        return .error s!"'actions' is inside '{k}': put `actions` beside `{k}`"
  let wanted := match j.getObjVal? "actions" with
    | .error _ | .ok .null => Json.arr #[]
    | .ok v => v
  if wanted matches .arr #[] then return .ok none
  if sub.isSome then
    return .error "'actions': only the whole review proposes post-review actions, not a part of \
a fan-out nor its editor; leave it out"
  unless job.isReview do
    return .error s!"'actions': a {job.kindRaw.getD "review"} job proposes no post-review actions"
  if ← Eval.isEvalJob job then return .error "'actions': an eval review proposes none"
  let some repo ← Platform.findRepo job.owner job.name
    | return .error s!"{job.owner}/{job.name} is not registered any more"
  match PostActions.plan repo.presets wanted with
  | .ok rs =>
    let refused := rs.toList.filterMap fun r =>
      (PostActions.refusal (some (allowlistFor st repo)) repo.slug r.action).map
        (s!"{r.action.name}: " ++ ·)
    unless refused.isEmpty do
      return .error s!"'actions': not allowed yet — {"; ".intercalate refused}; propose only \
presets the GitHub proxy allows"
    return .ok (if rs.isEmpty then none else some (PostActions.runsToRaw rs))
  | .error e => return .error e

/-- The first read of a queued job is the run starting: it moves to `running`; so does a sub-run,
    and its job with it. The examples of the repository's review style leave out every sample of
    the job's pull request (`Style.examplesFor`). A sub-run is shown the rubric its job fanned out
    under, and its scope; the editor, the merged review (`mergedJson`). A review is given the
    operator's notes for it (`Notes.forRun`). -/
private def agentShow (st : State) (job : Job) (named : Option (Fanout.SubRun × Nat)) :
    IO Reply := do
  if job.kind? == some .judge then return ← judgeShow st job
  let job ← withHeadRepo st job
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  let some repo ← Platform.findRepo job.owner job.name | return .error "not found" .notFound
  let examples ← Style.examplesFor repo job
  let scope ← match named with
    | some (s, n) => pure (((← Workers.scopesOf st.services job (← Fanout.current job.id))
        |>.find? (·.sub.id == s.id)).map fun sc => { sc with ref := s.agentIdFor n })
    | none => pure none
  let editor := scope.any (·.isEditor)
  let merged ← match scope.bind (·.sub.edit?) with
    | some state => some <$> mergedJson job state repo.checkSuggestions
    | none =>
      if editor then
        return .error "the merged review cannot be read by this build" .conflict
      pure none
  let fixed := fixedType repo rubric.rubric
  -- An eval review is told nothing of which pull request it is (`Workers.hiddenPr`).
  let hidden ← Eval.isEvalJob job
  let run := runRubric st job rubric.rubric scope fixed ((scope.map (·.ref)).getD job.id) hidden
  -- A calibration job, an eval review's too, is scored against what a trusted reviewer wrote of
  -- its pull request: its instructions say not to look, as its prompt does, before the style
  -- notes, which end them.
  let run := if job.kind? != some .calibration then run else
    { run with extra := run.extra ++ s!"\n\n# What you review from\n\n{Workers.noLookingRule}" }
  let answer (j : Job) :=
    let a := agentJobJson j rubric examples repo.checkSuggestions run hidden editor
    let a := match merged with
      | some m => a.setObjVal! "merged" m
      | none => a
    match scope, fixed with
    | some sc, _ => withScope a j sc
    | none, some t =>
      let instructions := (a.getObjValAs? String "instructions").toOption.getD ""
      a.setObjVal! "prType" t |>.setObjVal! "instructions" (instructions ++ s!"\n\n# The pull \
request type\n\nThe repository fixes the type of its reviews: `{t}`. Review by its rubric, and \
submit with `prType` `{t}`.")
    | none, none => a
  let incremental ← incrementalJson job ((scope.map (·.ref)).getD job.id)
  let answer (j : Job) : Json :=
    let a := answer j
    if incremental matches .null then a.setObjVal! "incremental" .null else
    let instructions := (a.getObjValAs? String "instructions").toOption.getD ""
    a.setObjVal! "incremental" incremental
      |>.setObjVal! "instructions"
        (instructions ++ incrementalInstructions (j.incrementalSince.getD "") editor)
  -- The general review reports on them, not the editor.
  let (previous, offered) ← if editor then pure (#[], []) else
    previousCommentsOf st job (scope.bind (·.category.map (·.name)))
  -- What the submission is checked against, whatever becomes of the threads before it.
  Platform.addPreviousOffered job.id offered
  let answer (j : Job) : Json :=
    let a := (answer j).setObjVal! "previousComments" (.arr previous)
    if previous.isEmpty then a else
    let instructions := (a.getObjValAs? String "instructions").toOption.getD ""
    a.setObjVal! "instructions" (instructions ++ previousCommentsInstructions)
  -- The operator's notes, each anchored one judged against this run's diff when it was written at
  -- another head.
  let notes ← Notes.forRun job
  let diff ← if notes.any (fun n => n.anchor.isSome && n.headSha != job.headSha) then
      diffText st job else pure none
  let replies ← if notes.isEmpty then pure #[] else Notes.repliesOf job
  if job.isRun && scope.isNone then Notes.readBy job replies
  let given' := Notes.agentJson notes job.headSha diff replies job.id
  let reader := readerOf (scope.map (·.sub))
  -- What notes for the operator are for: every review of a pull request may write some, but not
  -- an eval review, which is told nothing of its pull request.
  let writes := job.isReview && !hidden && !(reader matches .editor)
  let answer (j : Job) : Json :=
    let a := (answer j).setObjVal! "operatorNotes" given'
    let instructions := (a.getObjValAs? String "instructions").toOption.getD ""
    let instructions := if notes.isEmpty then instructions
      else instructions ++ Notes.instructions reader
    let instructions :=
      if writes then instructions ++ Notes.writingInstructions reader else instructions
    -- A review by subagents, as it was queued: how to run them and compose their findings. Only
    -- a review, or an eval's review (of kind calibration), is queued so (`Workers`).
    let bySubagents := job.subagents && (job.isReview || job.kind? == some .calibration) &&
      scope.isNone
    let parts := match rubric.rubric, fixed with
      | some d, some t => some (Workers.subagentParts d (some t))
      | _, _ => none
    let instructions := if bySubagents then
        instructions ++ Workers.subagentInstructions parts writes
      else instructions
    -- The repository's presets the GitHub proxy allows, which the whole review — no sub-run,
    -- nor an eval review — may propose actions from.
    let usable := repo.presets.filter fun p =>
      (PostActions.presetRefusals (some (allowlistFor st repo)) repo.slug p).isEmpty
    let proposes := job.isReview && !hidden && scope.isNone && !usable.isEmpty
    let instructions := if proposes then instructions ++ actionsInstructions bySubagents
      else instructions
    let a := if proposes then a.setObjVal! "presets" (.arr (usable.map
        (·.toJson)).toArray) else a
    a.setObjVal! "instructions" instructions |>.setObjVal! "subagents" bySubagents
  -- Built once a reply, and weighed for the log.
  let respond (j : Job) : IO Reply := do
    let a := answer j
    st.services.log s!"agent show of job {(scope.map (·.ref)).getD job.id}: {promptSizeText a}"
    return .json a
  if let some (s, n) := named then
    if s.status == "queued" && n == s.attempts then
      let _ ← Fanout.update s.id fun _ cur => do
        unless cur.status == "queued" || cur.status == "running" do throw "moved on"
        return { cur with status := "running" }
  -- The notes are of the commit the job is pinned to, as the rubric is: what its score is judged
  -- derived by. The first read starts the job.
  if job.status? != some .queued then return ← respond job
  match ← Platform.updateJob job.id fun j => do
      unless j.status? == some .queued do return j
      return { j with statusRaw := JobStatus.running.toString }
  with
  | .ok j => respond j
  | .error _ => return .error "not found" .notFound

/-- The rubric proposal job `id` of `owner/name` an agent is running: a `proposal` job of that
    repository, `queued` or `running` — or, for a submission (`live` false), in any status, so
    that a second submission is told the job has its proposal (`409`) rather than that it is not
    one. kleis binds the agent's request to its task's repository; this binds it to the job, which
    is the repository's one live proposal job. -/
private def activeProposal (owner name id : String) (live := true) :
    IO (Except Reply (Repo × Job)) := do
  let (owner, name) := (owner.toLower, name.toLower)
  let notRun := Reply.error s!"job {id} is not a rubric proposal of {owner}/{name} being run"
    .notFound
  let some repo ← Platform.findRepo owner name | return .error notRun
  let some job ← Platform.findJob id | return .error notRun
  unless job.ofRepository && job.owner == owner &&
      job.name == name && (!live || job.status? == some .queued || job.status? == some .running) do
    return .error notRun
  return .ok (repo, job)

/-- What a proposal agent reads; the first read of a queued job moves it to `running`. -/
private def agentProposalShow (st : State) (repo : Repo) (job : Job) : IO Reply := do
  let job ← if job.status? != some .queued then pure job else
    match ← Platform.updateJob job.id fun j => do
        unless j.status? == some .queued do return j
        return { j with statusRaw := JobStatus.running.toString }
    with
    | .ok j => pure j
    | .error _ => return .error "not found" .notFound
  if job.kind? == some .picker then
    return .json (← Discovery.pickerShowJson repo job)
  if job.kind? == some .curation then
    let doc := match ← Rubrics.ofJob st.services.rubricsAt job with
      | .ok r => r.rubric
      | .error _ => none
    return .json (← Eval.curatorJson repo job doc)
  return .json (← Proposal.contextJson st.services.rubrics repo job)

/-- A proposal agent's submission: `{"rubric", "styleNotes", "rationale"}` (and `baseSha`, which
    must be the commit the job is pinned to), checked as rubric files are, and stored as a pending
    proposal; the job is then a `draft`. Its pull request is opened at once if it can be, and by
    the workers otherwise (`Proposal.openPull`): the agent is told which. -/
private def agentProposalSubmit (st : State) (repo : Repo) (job : Job) (body : String) :
    IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  -- A picker's picks, through the proposals' routes as a curator's: `{"rubric": {},
  -- "rationale", "picks"}`, made into review jobs by the workers.
  if job.kind? == some .picker then
    return match ← Discovery.submitPicks job j with
      | .ok picks => .json (.mkObj [("jobId", job.id), ("status", "draft"),
          ("picks", picks.size),
          ("message", s!"Accepted ({picks.size} pick(s) of job {job.id}): the platform makes a \
review job of each, within its daily caps.")])
      | .error e => ruleError e
  -- An eval curator's picks, through the proposals' routes: `{"rubric": {}, "rationale",
  -- "picks"}`, the `rubric` only there for the command's check.
  if job.kind? == some .curation then
    return match ← Eval.submitCuration repo job j with
      | .ok items => .json (.mkObj [("jobId", job.id), ("status", "draft"),
          ("picks", items.length),
          ("message", s!"Accepted ({items.length} pick(s) of job {job.id}): a person accepts or \
rejects each.")])
      | .error e => evalError e
  let sub ← match Proposal.Submission.ofJson j with
    | .ok s => pure s
    | .error e => return .error e .badRequest
  match ← Proposal.submit repo job.id sub with
  | .ok p =>
    let p ← match st.services.rubricsAt with
      | some (gh, src) => pure ((← Proposal.openPull gh src p).toOption.getD p)
      | none => pure p
    return .json (.mkObj [("proposalId", p.id), ("jobId", job.id), ("status", p.status),
      ("pullRequest", (p.prUrl.map Json.str).getD .null),
      ("prError", (p.prError.map Json.str).getD .null)])
  | .error .notFound => return .error "not found" .notFound
  | .error (.conflict why) => return .error why .conflict
  | .error (.invalid why) => return .error why .badRequest

/-- What `agent submit` tells the agent its accepted review became, in a sentence: a draft that
    waits for a person, a review posted, or one whose post failed. The platform does not know the
    address people read it at, so the job is named by its id, not linked. -/
def submittedMessage (job : Job) : String :=
  let named := s!"job {job.id}, version {job.version}"
  if job.kind? == some .calibration then
    s!"Accepted ({named}): a calibration review, scored against its sample and never posted."
  else if job.kind? == some .judge then
    s!"Accepted ({named}): a judgement, kept with its eval run and never posted."
  else match job.status? with
  | some .draft =>
    s!"Accepted as a draft ({named}): a person reads it, may edit it, and approves it before it \
is posted to GitHub."
  | some .posted =>
    s!"Accepted and posted to GitHub ({named}){(job.postedUrl.map (s!": " ++ ·)).getD ""}."
  | some .approved =>
    s!"Accepted ({named}), but posting it failed: {job.error.getD "no reason recorded"}; it \
waits, approved, for a person to post it again."
  | _ => s!"Accepted ({named}): the job is {job.statusRaw}."

/-- What `agent submit` answers for an accepted review: the job, its version and status, where it
    was posted (`postedUrl`, once it was), and what it became in a sentence (`message`). Nothing
    of what a person may question in it (`Review.suggestionWarnings`): the agent cannot submit
    again, and the person approving the draft is shown it instead. -/
def submittedJson (job : Job) (message : String) : List (String × Json) :=
  [("jobId", job.id), ("version", job.version), ("status", job.statusRaw),
   ("error", (job.error.map Json.str).getD .null),
   ("postedUrl", (job.postedUrl.map Json.str).getD .null), ("message", message)]

/-- Keep `raw` as what run `attempt` of sub-run `sub` of `job` submitted, of the head `headSha`:
    then settle the job, which may make its draft or queue its editor at once
    (`Workers.settleFanout`). `before` is run between the two; `accepted` is what the answer says
    of it. -/
private def keepSubmission (st : State) (job : Job) (sub : Fanout.SubRun) (attempt : Nat)
    (headSha raw accepted : String) (before : IO Unit := pure ())
    (within : Sqlite.M Unit := pure ()) : IO Reply := do
  let headSha := headSha.toLower
  let check (j : Job) (cur : Fanout.SubRun) : Except String Fanout.SubRun := do
    -- Its latest run once it has started; a run given up on whenever it is still unsettled.
    let given' := attempt < cur.attempts || cur.status == "pending"
    unless cur.status == "running" ||
        (given' && ["pending", "queued", "running"].contains cur.status) do
      throw s!"sub-run {cur.agentIdFor attempt} is {cur.status}, not running; run \
`diff-reviewer agent show` first"
    unless j.status? == some .queued || j.status? == some .running do
      throw s!"job {j.id} is {j.statusRaw}, not being run"
    unless j.headSha == some headSha do
      throw s!"the review is of {headSha}, but job {j.id} is of {j.headSha.getD "no commit"}"
    return { cur with status := "submitted", reviewRaw := some raw
                      error := none }
  let submitted ← Fanout.updateM sub.id fun j cur => do
    let next := check j cur
    if next.isOk then within
    return next
  let done ← match submitted with
    | .ok d => pure d
    | .error why => return .error why .conflict
  before
  -- A run given up on submitted after all: the run that replaced it, as the row now holds it, is
  -- not wanted.
  if attempt < done.attempts then
    if let (some entry, some orch) := (done.queueEntry, st.services.orchestraFor job) then
      if let .error e ← orch.cancel entry then
        IO.eprintln s!"diff-reviewer: cancelling entry {entry} of sub-run {done.agentId}: {e}"
  Workers.settleFanout st.services job.id
  let after := (← Platform.findJob job.id).getD job
  let running := after.status? == some .running || after.status? == some .queued
  let message := accepted ++ " " ++
    if running then s!"Job {job.id} is still running." else submittedMessage after
  return .json (.mkObj ([("subRun", (sub.key : Json)), ("subRunStatus", "submitted")] ++
    submittedJson after message))

/-- What the editor submits (`DiffReviewer.Edit`): `{"headSha", "edit"}`, checked against the
    merged review it was given (`Edit.State.check`) and kept with it on its sub-run. -/
private def editorSubmit (st : State) (job : Job) (sub : Fanout.SubRun) (attempt : Nat)
    (headSha : String) (j : Json) : IO Reply := do
  let some state := sub.edit?
    | return .error "the merged review cannot be read by this build" .conflict
  let edit ← match j.getObjVal? "edit" with
    | .ok e@(.obj _) => pure e
    | .ok .null | .error _ =>
      return .error "this run edits the merged review: submit {\"headSha\", \
\"edit\"}, as its instructions describe, not a review" .badRequest
    | .ok _ => return .error "'edit' must be an object" .badRequest
  let edit ← match Edit.Submission.ofJson edit with
    | .ok e => pure e
    | .error e => return .error s!"'edit': {e}" .badRequest
  if let .error e := state.check edit then return .error s!"'edit': {e}" .badRequest
  if let .error e ← agentNotesOf st job sub j then return .error e .badRequest
  if let .error e ← agentActionsOf st job (some sub) j then return .error e .badRequest
  keepSubmission st job sub attempt headSha
    { state with submission := some edit }.toJson.compress
    "Accepted the edit: the platform makes the comments it keeps the job's review."

/-- A sub-run's partial review, checked as the agent's review is — against the rubric commit its
    job fanned out under, with `prType` the job's (or left out) — and, for a category's sub-run,
    with every comment of its category. It is kept on the sub-run, not the job: once every sub-run
    is in, the platform merges them into the job's draft (`Workers.settleFanout`), which may be at
    once. The editor's is another (`editorSubmit`). -/
private def subRunSubmit (st : State) (job : Job) (sub : Fanout.SubRun) (attempt : Nat)
    (body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let some headSha := (j.getObjValAs? String "headSha").toOption
    | return .error "the body must name the 'headSha' that was reviewed" .badRequest
  if sub.isEditor then return ← editorSubmit st job sub attempt headSha j
  match j.getObjVal? "prType" with
  | .error _ | .ok .null => if job.prType.isSome then
      return .error s!"'prType' is '{job.prType.getD ""}', the type this review is of" .badRequest
  | .ok (.str t) => unless job.prType == some t do
      return .error s!"'prType' is {(job.prType.map (s!"'{·}'")).getD "null"}, the type this \
review is of, not '{t}'" .badRequest
  | .ok _ => return .error "'prType' must be a string or null" .badRequest
  -- Each suggestion as `try-suggestion` checked it, and as it is posted.
  let review ← match j.getObjVal? "review" >>= Review.ofJson with
    | .ok r => pure r.normaliseSuggestions
    | .error e => return .error s!"'review' is not a review: {e}" .badRequest
  if let .error e := review.validate then return .error s!"'review': {e}" .badRequest
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  let doc := rubric.rubric.getD {}
  match sub.category with
  | some c =>
    for (cm, i) in review.comments.zipIdx do
      unless cm.category == some c do
        return .error s!"'review': comment {i + 1}: this review covers the category '{c}' only; \
give every comment the category '{c}'" .badRequest
  | none =>
    if let .error e := review.checkCategories (doc.categoriesFor job.prType) then
      return .error s!"'review': {e}" .badRequest
  if let .error e ← Workers.checkDiffs st.services job review then
    return .error s!"'review': {e}" .badRequest
  let assessments ← match ← assessmentsOf st job sub.category j with
    | .ok a => pure a
    | .error e => return .error e .badRequest
  let keepReplies ← match ← agentNotesOf st job sub j with
    | .ok k => pure k
    | .error e => return .error e .badRequest
  if let .error e ← agentActionsOf st job (some sub) j then return .error e .badRequest
  let review ← review.assignIds
  -- What the general sub-run said of the earlier comments is the job's: the merge carries reviews.
  let before : IO Unit := do
    if let some raw := assessments then
      let _ ← Platform.setPreviousComments job.id raw
  try
    keepSubmission st job sub attempt headSha review.toJson.compress
      s!"Accepted sub-run {sub.key}'s review: the platform merges it with the other sub-runs' \
into the job's review once they are all in." before keepReplies
  catch e => match Notes.roomError? e with
    | some why => return .error why .badRequest
    | none => throw e

/-- An eval judge's submission (`Eval.submitJudgement`): checked against what it was shown, its
    review's comments looked over for leaks against the diff, and kept with its eval run. -/
private def judgeSubmit (st : State) (job : Job) (body : String) : IO Reply := do
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  -- The diff the leak check reads; none when it cannot be read, and the check's answer unknown.
  let diff := match ← Workers.diffOf st.services job with
    | .ok (_, d) => some d
    | .error _ => none
  match ← Eval.submitJudgement job j rubric.rubric diff with
  | .ok after => return .json (.mkObj (submittedJson after (submittedMessage after)))
  | .error e => return evalError e

/-- The agent's review. The body is `{"headSha", "prType", "review"}`; the job must be running and
    at that head. `prType` must be a type of the rubric at the commit the job is pinned to (or
    `null` when it names none) — the one the repository fixes (`Repo.prType`), when it fixes one —
    and every comment's category one of that type's; the job records the type, comments without an
    id are given one, and the review is the first revision
    of the job's history. A `direct` repository's review is then posted at once; if that fails the
    job is left `approved` with the reason, for a person to post again, and the submission still
    stands. A calibration job's review is never posted, in any mode: it is scored against its
    sample instead. A sub-run of a fan-out submits its partial review instead
    (`subRunSubmit`). -/
private def agentSubmit (st : State) (job : Job) (sub : Option (Fanout.SubRun × Nat))
    (body : String) : IO Reply := do
  if let some (s, n) := sub then return ← subRunSubmit st job s n body
  if job.kind? == some .judge then return ← judgeSubmit st job body
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let some headSha := (j.getObjValAs? String "headSha").toOption
    | return .error "the body must name the 'headSha' that was reviewed" .badRequest
  let prType ← match j.getObjVal? "prType" with
    | .error _ | .ok .null => pure none
    | .ok (.str t) => pure (some t)
    | .ok _ => return .error "'prType' must be a string or null" .badRequest
  -- Each suggestion as `try-suggestion` checked it, and as it is posted.
  let review ← match j.getObjVal? "review" >>= Review.ofJson with
    | .ok r => pure r.normaliseSuggestions
    | .error e => return .error s!"'review' is not a review: {e}" .badRequest
  if let .error e := review.validate then return .error s!"'review': {e}" .badRequest
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  let doc := rubric.rubric.getD {}
  if let .error e := doc.checkPrType prType then return .error e .badRequest
  if let some repo ← Platform.findRepo job.owner job.name then
    if let some t := fixedType repo rubric.rubric then
      unless prType == some t do
        return .error s!"'prType' must be '{t}': the repository fixes the type of its reviews"
          .badRequest
  if let .error e := review.checkCategories (doc.categoriesFor prType) then
    return .error s!"'review': {e}" .badRequest
  -- GitHub refuses a comment off the diff, and an incremental re-review takes none off the changes
  -- since its previous review; the agent is told now, while it can still fix it.
  if let .error e ← Workers.checkDiffs st.services job review then
    return .error s!"'review': {e}" .badRequest
  let assessments ← match ← assessmentsOf st job none j with
    | .ok a => pure a
    | .error e => return .error e .badRequest
  let keepReplies ← match ← agentNotesOf st job none j with
    | .ok k => pure k
    | .error e => return .error e .badRequest
  let proposed ← match ← agentActionsOf st job none j with
    | .ok a => pure a
    | .error e => return .error e .badRequest
  -- An incremental re-review's draft names the review it follows up, for a person to read.
  let review ← Workers.followUp job (← review.assignIds)
  let headSha := headSha.toLower
  let draft := Platform.updateJob job.id (revision := Job.revisionBy .agent)
      (within := keepReplies) fun j => do
    unless j.status? == some .running do
      throw (.conflict s!"job {j.id} is {j.statusRaw}, not running; run `diff-reviewer agent \
show` first")
    unless j.headSha == some headSha do
      throw (.conflict s!"the review is of {headSha}, but job {j.id} is of \
{j.headSha.getD "no commit"}")
    -- What the agent proposes after the post, unless a person set the review's actions already.
    let postActionsRaw := if j.postActions.isEmpty && !j.postActionsByPerson then
      proposed <|> j.postActionsRaw else j.postActionsRaw
    return { j.setReview review with statusRaw := JobStatus.draft.toString, prType, error := none
                                     previousCommentsRaw := assessments <|> j.previousCommentsRaw
                                     postActionsRaw }
  let drafted ← try draft catch e => match Notes.roomError? e with
    | some why => return .error why .badRequest
    | none => throw e
  let job ← match drafted with
    | .ok j => pure j
    | .error e => return updateReply (.error e)
  let job ← Workers.afterDraft st.services job
  return .json (.mkObj (submittedJson job (submittedMessage job)))

/-- Reference `name` of the rubric `job` is pinned to, as markdown: what `agent reference` prints.
    Any reference of the rubric, not only those `agent show` lists: a rubric may point to one in
    its text. -/
private def agentReference (st : State) (job : Job) (name : String) : IO Reply := do
  let rubric ← match ← jobRubric st job with
    | .ok r => pure r
    | .error reply => return reply
  let some x := rubric.rubric.bind (·.findReference? name)
    | let names := ((rubric.rubric.map (·.references.map (·.name))).getD [])
      let known := if names.isEmpty then "the rubric has none" else
        s!"it has {", ".intercalate names}"
      return .error s!"the rubric has no reference '{name}'; {known}" .notFound
  let head := if x.description.trimAscii.isEmpty then s!"# {x.name}\n\n"
    else s!"# {x.name}\n\n{x.description}\n\n"
  return { status := .ok, body := (head ++ x.text ++ "\n").toUTF8
         , contentType := "text/markdown; charset=utf-8" }

/-- A report of `agent fetch-build`, `agent try-suggestion` or `agent try-lean`
    (`DiffReviewer.Outcome`), kept with the review job the agent runs, and its sub-run
    (`Checks.record`): for the operator, on the job's page, and for the person reading the review,
    shown what each suggestion's check came to (`Checks.verdicts`). The command prints nothing of
    the answer. -/
private def agentOutcome (job : Job) (sub : Option (Fanout.SubRun × Nat)) (body : String) :
    IO Reply := do
  unless job.isReview do
    return .error s!"job {job.id} is a {job.kindRaw.getD "review"} job; only a review's checks \
are reported" .notFound
  let j ← match parseBody body with
    | .ok j => pure j
    | .error e => return .error e .badRequest
  let report ← match Outcome.Report.ofJson j with
    | .ok r => pure r
    | .error e => return .error e .badRequest
  match ← Checks.record job.id (sub.map (·.1.key)) report (headSha := job.headSha) with
  | .ok () => return .json (.mkObj [("jobId", job.id), ("recorded", true)]) .created
  | .error why => return .error why .tooManyRequests

private def agentRoute (st : State) (r : Req) : IO Reply := do
  -- A rubric proposal's routes take the proposals' agent token, and every other the agent token.
  let proposalRoute := match agentSegments r.path with
    | some ("repos" :: _ :: _ :: "proposals" :: _) => true
    | _ => false
  unless agentAuthenticated st r proposalRoute do return .error "unauthorized" .unauthorized
  let some segs := agentSegments r.path | return .error "not found" .notFound
  if r.method == .post && !isJsonContentType (r.header "content-type") then
    return .error "writes must be sent as application/json" .unsupportedMediaType
  let pull (owner name pr : String) (k : Job → Option (Fanout.SubRun × Nat) → IO Reply) :
      IO Reply := do
    let some n := pr.toNat? | return .error "not found" .notFound
    match ← activeJob owner name n (r.header "x-diff-reviewer-job") with
    | .ok (job, sub) => k job sub
    | .error reply => return reply
  let proposal (owner name id : String) (k : Repo → Job → IO Reply) : IO Reply := do
    match ← activeProposal owner name id (live := r.method != .post) with
    | .ok (repo, job) => k repo job
    | .error reply => return reply
  match segs, r.method with
  | ["repos", o, n, "pulls", pr], .get => pull o n pr (agentShow st)
  | ["repos", o, n, "pulls", pr, "diff"], .get =>
    pull o n pr fun job _ => match queryParam r.query "since" with
      | none => diffReply st job (text := true)
      | some since => rangeDiffReply st job since
  | ["repos", o, n, "pulls", pr, "review"], .post => pull o n pr (agentSubmit st · · r.body)
  | ["repos", o, n, "pulls", pr, "references", x], .get =>
    pull o n pr fun job _ => agentReference st job x
  | ["repos", o, n, "pulls", pr, "outcomes"], .post => pull o n pr (agentOutcome · · r.body)
  | ["repos", o, n, "proposals", id], .get => proposal o n id (agentProposalShow st)
  | ["repos", o, n, "proposals", id], .post =>
    proposal o n id (agentProposalSubmit st · · r.body)
  | ["repos", _, _, "pulls", _], _ | ["repos", _, _, "pulls", _, "diff"], _
  | ["repos", _, _, "pulls", _, "review"], _ | ["repos", _, _, "proposals", _], _
  | ["repos", _, _, "pulls", _, "references", _], _
  | ["repos", _, _, "pulls", _, "outcomes"], _ =>
    return .error "method not allowed" .methodNotAllowed
  | _, _ => return .error "not found" .notFound

/-! ## Static files -/

private def contentTypeOf (name : String) : String :=
  if      name.endsWith ".html" then "text/html; charset=utf-8"
  else if name.endsWith ".css"  then "text/css; charset=utf-8"
  else if name.endsWith ".js"   then "text/javascript; charset=utf-8"
  else if name.endsWith ".json" then "application/json; charset=utf-8"
  else if name.endsWith ".svg"  then "image/svg+xml"
  else if name.endsWith ".png"  then "image/png"
  else if name.endsWith ".ico"  then "image/x-icon"
  else if name.endsWith ".woff2" then "font/woff2"
  else "application/octet-stream"

/-- The file a path names under `root`, or `none` if it would leave it. `.` and `..` are refused
    rather than normalised, and nothing is percent-decoded. -/
def staticCandidate (root : System.FilePath) (path : String) : Option System.FilePath :=
  let segs := (path.splitOn "/").filter (!·.isEmpty)
  if segs.any (fun s => s == "." || s == ".." || s.contains '\\') then none
  else some (segs.foldl (fun (p : System.FilePath) (s : String) => p / s) root)

/-- Serve a file of the site, falling back to `index.html` for a path without an extension — a
    client-side route — so that reloading `/jobs/abc` answers the app. -/
private def serveStatic (root : System.FilePath) (path : String) : IO Reply := do
  let shell := root / "index.html"
  let lastHasDot := ((path.splitOn "/").filter (!·.isEmpty)).getLast?.any (·.contains '.')
  let file? ← match staticCandidate root path with
    | none => pure none
    | some f =>
      if ← f.isDir then
        pure (if ← (f / "index.html").pathExists then some (f / "index.html") else none)
      else if ← f.pathExists then pure (some f)
      else pure none
  let file? ← match file? with
    | some f => pure (some f)
    | none => pure (if !lastHasDot && (← shell.pathExists) then some shell else none)
  let some file := file? | return { status := .notFound, body := "not found\n".toUTF8,
                                    contentType := "text/plain; charset=utf-8" }
  let cache := if path.startsWith "/assets/" then "public, max-age=31536000, immutable"
    else "no-cache"
  return { status := .ok, body := ← IO.FS.readBinFile file
         , contentType := contentTypeOf file.toString, headers := [("Cache-Control", cache)] }

/-! ## OpenID Connect -/

/-- The cookie naming a sign-in under way. -/
def oidcCookieName : String := "diff_reviewer_oidc"

/-- `Lax`, so that the provider's redirect back — a cross-site top-level `GET` — carries it, and
    only to the callback. -/
private def oidcCookieHeader (st : State) (value : String) (maxAge : Nat) : String :=
  let attrs := s!"{oidcCookieName}={value}; HttpOnly; SameSite=Lax; Path={Oidc.callbackPath}; \
Max-Age={maxAge}"
  if st.cfg.secureCookie then attrs ++ "; Secure" else attrs

/-- Where a sign-in that failed sends the browser: the sign-in screen, which says so in words of
    its own. -/
def oidcFailedLocation : String := "/?sign_in=failed"

/-- Where a browser starting too many sign-ins is sent. -/
def oidcBusyLocation : String := "/?sign_in=busy"

/-- A redirect to `location`, setting `cookies`. -/
def Reply.redirect (location : String) (cookies : List String := []) : Reply :=
  { status := .found, contentType := ""
  , headers := [("Location", location), ("Cache-Control", "no-store")] ++
      cookies.map (("Set-Cookie", ·)) }

/-- How long discovery's answer is used before it is asked again, in seconds. -/
def oidcDiscoveryTtlSeconds : Int := 3600

/-- The provider as discovery describes it: asked once an hour at most. -/
def oidcProvider (st : State) (o : Oidc.Config) : IO (Except String Oidc.Provider) := do
  let now ← st.clock
  if let some (p, at_) ← st.oidcProvider.get then
    if now < at_ + oidcDiscoveryTtlSeconds then return .ok p
  match ← Oidc.discover o with
  | .ok p =>
    st.oidcProvider.set (some (p, now))
    return .ok p
  | .error e => return .error e

private def oidcLog (msg : String) : IO Unit :=
  IO.eprintln s!"diff-reviewer: OpenID Connect: {msg}"

/-- `GET /api/oidc/login`: start a sign-in, and send the browser to the provider. -/
private def oidcLogin (st : State) (o : Oidc.Config) (r : Req) : IO Reply := do
  let now ← st.clock
  let addr := clientAddress st r
  if let some (w, mine) ← st.oidcLimiter.wait now addr then
    oidcLog s!"too many sign-ins started {if mine then s!"from {addr}" else "from everywhere"}; \
refused for {w} seconds"
    return .redirect oidcBusyLocation
  st.oidcLimiter.record now addr
  let prov ← match ← oidcProvider st o with
    | .ok p => pure p
    | .error e =>
      oidcLog s!"discovery failed: {e}"
      return .redirect oidcFailedLocation
  let p ← Oidc.Pending.new now
  st.oidcPending.modify (Oidc.Pending.insert · p now)
  return .redirect (Oidc.authorizationUrl o prov p)
    [oidcCookieHeader st p.ref Oidc.pendingTtlSeconds]

/-- `GET /api/oidc/callback`: finish the sign-in the cookie names, once, or refuse it. Every
    refusal is the same redirect; why goes to the log. -/
private def oidcCallback (st : State) (o : Oidc.Config) (r : Req) : IO Reply := do
  let clear := oidcCookieHeader st "" 0
  let fail (why : String) : IO Reply := do
    oidcLog s!"sign-in refused: {why}"
    return .redirect oidcFailedLocation [clear]
  let some ref := (r.header "cookie").bind (cookieValue · oidcCookieName)
    | fail "no sign-in was started in this browser (no cookie)"
  let now ← st.clock
  -- Taken out of the store whatever happens next: a sign-in is finished once, or not at all.
  let pending ← st.oidcPending.modifyGet fun ps =>
    (ps.find? (constantTimeEq ·.ref ref), ps.filter fun p => !constantTimeEq p.ref ref)
  let some p := pending | fail "no such sign-in under way (unknown, or already finished)"
  if p.expires ≤ now then return ← fail "the sign-in took too long"
  let some params := Oidc.queryParams r.query | fail "the query string does not decode"
  let get (k : String) : Except String (Option String) := Oidc.param params k
  let (state, error, code, iss) ← match get "state", get "error", get "code", get "iss" with
    | .ok s, .ok e, .ok c, .ok i => pure (s, e, c, i)
    | .error e, _, _, _ | _, .error e, _, _ | _, _, .error e, _ | _, _, _, .error e =>
      return ← fail e
  unless state.any (constantTimeEq · p.state) do
    return ← fail "the state is not the sign-in's"
  if let some e := error then
    return ← fail s!"the provider answered error '{Oidc.sanitize e}'"
  -- RFC 9207: an authorization response naming its issuer must name this one.
  if let some i := iss then
    unless i == o.issuer do return ← fail s!"the response is from issuer '{Oidc.sanitize i 200}'"
  let some code := code.filter (!·.isEmpty) | fail "the response has no code"
  let prov ← match ← oidcProvider st o with
    | .ok prov => pure prov
    | .error e => return ← fail s!"discovery failed: {e}"
  let tokens ← match ← Oidc.exchange o prov code p.verifier with
    | .ok t => pure t
    | .error e => return ← fail e
  let some idToken := (tokens.getObjValAs? String "id_token").toOption
    | fail "the token endpoint's answer has no ID token"
  let who ← match Oidc.decodeJwt idToken >>= fun (_, claims) =>
      Oidc.validateIdToken o claims p.nonce now with
    | .ok who => pure who
    | .error e => return ← fail e
  let access := (tokens.getObjValAs? String "access_token").toOption
  if let .error e ← Oidc.authorizeWith o prov who access then return ← fail e
  st.oidcLimiter.clear (clientAddress st r)
  let sid ← issueSession st
  oidcLog s!"'{Oidc.sanitize who.sub}' signed in"
  return .redirect "/" [clear, cookieHeader st sid st.cfg.sessionTtlSeconds]

/-- What the sign-in screen needs to know: whether there is a password to ask for, and the
    provider's name if there is one. -/
private def signInOptions (st : State) : List (String × Json) :=
  [("password", Json.bool st.cfg.password.isSome),
   ("oidc", match st.cfg.oidc with
     | some o => .mkObj [("name", o.name)]
     | none => .null)]

/-! ## Routing -/

/-- Answer one request. The credential is required first, before any route runs, except for the
    public paths and the site — checking once is what keeps a route from being open by omission.

    Two things keep a write from being forged by another site: the cookie is `SameSite=Strict`,
    and a write has to be JSON (or a `DELETE`), which from another origin needs a CORS preflight
    this server never grants. So: no CORS headers, and no `GET` that changes anything but the two
    of OpenID Connect, which the protocol makes `GET`s (see the module's comment). -/
def route (st : State) (r : Req) : IO Reply := do
  if r.path.startsWith "/api/agent/" then
    try return ← agentRoute st r
    catch e =>
      IO.eprintln s!"diff-reviewer: {r.path}: {e}"
      return .error "internal error; see the server log" .internalServerError
  let isSite := r.method == .get && !r.path.startsWith "/api/"
  unless publicPaths.contains r.path || isSite || (← authenticated st r) do
    return .error "unauthorized" .unauthorized
  if r.path == "/api/openapi.json" then
    return { status := .ok, body := openApiSpec.toUTF8, headers := [("Cache-Control", "no-cache")] }
  if r.path == "/api/login" then
    unless r.method == .post do return .error "method not allowed" .methodNotAllowed
    let body := (Json.parse r.body).toOption
    let field (k : String) := body.bind (·.getObjValAs? String k |>.toOption)
    -- The API token signs in too, unlimited: it is 32 characters or more of randomness, which no
    -- rate of guessing reaches, and it is how the operator gets in while password attempts from
    -- everywhere are refused.
    if let some tok := field "token" then
      let ok := match st.cfg.apiToken with
        | some expected => constantTimeEq tok expected
        | none => false
      unless ok do return .error "invalid token" .unauthorized
    else
      let some p := field "password"
        | return .error "expected a JSON body of the form {\"password\": \"…\"} or \
{\"token\": \"…\"}" .badRequest
      let some password := st.cfg.password
        | return .error "there is no password: sign in with single sign-on or the API token"
            .unauthorized
      let addr := clientAddress st r
      if let some (wait, why) ← loginWait st addr then
        return { Reply.error why .tooManyRequests with
                 headers := [("Cache-Control", "no-store"), ("Retry-After", toString wait)] }
      unless constantTimeEq p password do
        loginFailed st addr
        return .error "invalid password" .unauthorized
      loginSucceeded st addr
    let sid ← issueSession st
    return { Reply.json (.mkObj [("authenticated", true)]) with
             headers := [("Cache-Control", "no-store"),
                         ("Set-Cookie", cookieHeader st sid st.cfg.sessionTtlSeconds)] }
  if r.path == "/api/logout" then
    unless r.method == .post do return .error "method not allowed" .methodNotAllowed
    if let some sid := (r.header "cookie").bind (cookieValue · sessionCookieName) then
      st.sessions.modify (·.filter fun (s, _) => !constantTimeEq s sid)
    return { Reply.json (.mkObj [("authenticated", false)]) with
             headers := [("Cache-Control", "no-store"), ("Set-Cookie", cookieHeader st "" 0)] }
  if r.path == "/api/session" then
    return .json (.mkObj (("authenticated", Json.bool (← authenticated st r)) :: signInOptions st))
  if r.path == "/api/oidc/login" || r.path == Oidc.callbackPath then
    let some o := st.cfg.oidc | return .error "not found" .notFound
    unless r.method == .get do return .error "method not allowed" .methodNotAllowed
    try
      return ← if r.path == Oidc.callbackPath then oidcCallback st o r else oidcLogin st o r
    catch e =>
      oidcLog s!"{r.path}: {e}"
      return .redirect oidcFailedLocation
  if isSite then
    match st.cfg.siteDir with
    | some root => return ← serveStatic root r.path
    | none => return { status := .notFound, body := "not found\n".toUTF8,
                       contentType := "text/plain; charset=utf-8" }
  let some segs := apiSegments r.path | return .error "not found" .notFound
  if r.method == .post || r.method == .put then
    unless isJsonContentType (r.header "content-type") do
      return .error "writes must be sent as application/json" .unsupportedMediaType
  -- The reason goes to the log, not the response: it can quote SQL and stored values.
  try apiRoute st r segs
  catch e =>
    IO.eprintln s!"diff-reviewer: {r.path}: {e}"
    return .error "internal error; see the server log" .internalServerError

/-! ## Serving -/

/-- Cap on a request body: a review with many comments is the largest thing written. -/
private def maxBodyBytes : UInt64 := 1048576

private structure Server where
  st : State

private def toResponse (rep : Reply) : Async (Response Body.Any) := do
  let b := Response.withStatus rep.status
    |>.header! "X-Content-Type-Options" "nosniff"
    |>.header! "X-Frame-Options" "DENY"
    |>.header! "Referrer-Policy" "no-referrer"
    -- Review text is written by agents reading pull requests, so it is untrusted: the app renders
    -- it as text, and this keeps anything that slipped through from loading or running.
    |>.header! "Content-Security-Policy"
      "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'"
  let b := if rep.contentType.isEmpty then b else b.header! "Content-Type" rep.contentType
  let b := rep.headers.foldl (fun b (k, v) => b.header! k v) b
  b.fromBytes rep.body

private instance : Handler Server where
  onRequest s req := do
    let body : String ← if req.line.method == .post || req.line.method == .put then
        req.body.readAll (maximumSize := some maxBodyBytes)
      else pure ""
    let peer := (req.extensions.get Std.Http.Server.RemoteAddr).map fun a =>
      match a.addr with
      | .v4 v => toString v.addr
      | .v6 v => toString v.addr
    let r : Req :=
      { method := req.line.method, path := toString req.line.uri.path, body, peer
      , query := req.line.uri.query.toRawString
      , header := fun n => (req.line.headers.get? (Header.Name.ofString! n)).map toString }
    toResponse (← route s.st r)
  onFailure _ _ := pure ()

private def httpConfig : Std.Http.Config where
  maxRequests := 0
  maxBodySize := maxBodyBytes.toNat
  maxUriLength := 4096

/-- Start serving. Returns the bound port and a function that stops the server. -/
def serve (cfg : Config) (services : Workers.Services) : IO (UInt16 × IO Unit) := do
  let some hostAddr := IPv4Addr.ofString cfg.host
    | throw (.userError s!"'{cfg.host}' is not an IPv4 address")
  let st ← State.new cfg services
  let server ← Async.block do
    Std.Http.Server.serve (SocketAddress.v4 { addr := hostAddr, port := cfg.port })
      (Server.mk st) httpConfig
  let boundPort := match server.localAddr with
    | some (.v4 a) => a.port
    | some (.v6 a) => a.port
    | none         => cfg.port
  return (boundPort, Async.block server.shutdownAndWait)

end DiffReviewer.Server