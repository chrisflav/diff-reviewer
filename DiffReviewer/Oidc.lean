import Lean.Data.Json
import DiffReviewer.Http

open Lean (Json)

/-!
# Signing in with OpenID Connect

The platform is a confidential client of one OpenID provider (pyle, or any other), and signs its
operator in with the authorization code flow: `GET /api/oidc/login` sends the browser to the
provider's authorization endpoint with a fresh `state`, `nonce` and PKCE challenge (`S256`), and
`GET /api/oidc/callback` exchanges the code it comes back with at the token endpoint, authenticated
with the client secret (`client_secret_basic`). No token ever reaches the browser: what it gets in
the end is the platform's own session cookie, as a password login gives it.

**The ID token's signature is not checked.** OpenID Connect Core 1.0, §3.1.3.7, item 6: an ID
token received directly from the token endpoint, over TLS, in answer to a request authenticated
with the client secret, may be trusted on the TLS server authentication instead of its signature.
That is exactly how this client gets it — `https` (curl verifies the certificate against the CA
bundle), never redirected, never through a proxy unless one is configured for it — so the platform
needs no ES256 or RS256, and no key set to fetch and rotate. Everything else of §3.1.3.7 is
checked (`validateIdToken`): the issuer, the audience and `azp`, the expiry and the issue time, and
the nonce. A token whose header says `alg: none` is refused all the same.

Who may sign in is never "anyone the provider knows": `Config.check` refuses a configuration that
names neither subjects (`sub`) nor a group, and `authorize` lets in only a listed subject or a
member of the group (from the ID token's `groups`, or from the userinfo endpoint when the ID token
carries none).

SHA-256 (for the PKCE challenge) and base64 are here too, since nothing the platform links has
them.
-/

namespace DiffReviewer.Oidc

/-! ## SHA-256 and base64 -/

private def sha256K : Array UInt32 := #[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

private def rotr (x : UInt32) (n : UInt32) : UInt32 := (x >>> n) ||| (x <<< (32 - n))

/-- The SHA-256 digest of `msg` (FIPS 180-4). -/
def sha256 (msg : ByteArray) : ByteArray := Id.run do
  let mut m := msg.push 0x80
  while m.size % 64 != 56 do m := m.push 0
  let bits := msg.size * 8
  for i in [0:8] do
    m := m.push (bits >>> (8 * (7 - i))).toUInt8
  let mut h : Array UInt32 := #[0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f,
    0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
  for chunk in [0:m.size / 64] do
    let mut w : Array UInt32 := Array.mkEmpty 64
    for t in [0:16] do
      let b (j : Nat) : UInt32 := (m.get! (chunk * 64 + 4 * t + j)).toUInt32
      w := w.push ((b 0 <<< 24) ||| (b 1 <<< 16) ||| (b 2 <<< 8) ||| b 3)
    for t in [16:64] do
      let s0 := rotr w[t - 15]! 7 ^^^ rotr w[t - 15]! 18 ^^^ (w[t - 15]! >>> 3)
      let s1 := rotr w[t - 2]! 17 ^^^ rotr w[t - 2]! 19 ^^^ (w[t - 2]! >>> 10)
      w := w.push (w[t - 16]! + s0 + w[t - 7]! + s1)
    let mut a := h[0]!
    let mut b := h[1]!
    let mut c := h[2]!
    let mut d := h[3]!
    let mut e := h[4]!
    let mut f := h[5]!
    let mut g := h[6]!
    let mut hh := h[7]!
    for t in [0:64] do
      let s1 := rotr e 6 ^^^ rotr e 11 ^^^ rotr e 25
      let ch := (e &&& f) ^^^ (~~~e &&& g)
      let t1 := hh + s1 + ch + sha256K[t]! + w[t]!
      let s0 := rotr a 2 ^^^ rotr a 13 ^^^ rotr a 22
      let maj := (a &&& b) ^^^ (a &&& c) ^^^ (b &&& c)
      hh := g
      g := f
      f := e
      e := d + t1
      d := c
      c := b
      b := a
      a := t1 + s0 + maj
    h := #[h[0]! + a, h[1]! + b, h[2]! + c, h[3]! + d, h[4]! + e, h[5]! + f, h[6]! + g,
      h[7]! + hh]
  let mut out := ByteArray.emptyWithCapacity 32
  for x in h do
    for s in [24, 16, 8, 0] do
      out := out.push (x >>> s.toUInt32).toUInt8
  return out

private def base64Alphabet (url : Bool) : String :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789" ++ if url then "-_" else "+/"

/-- `bs` in base64 (RFC 4648 §4), or with `url` in base64url without padding (§5), as JWTs and
    PKCE write it. -/
def base64 (bs : ByteArray) (url : Bool := false) : String := Id.run do
  let alpha := (base64Alphabet url).toList.toArray
  let mut out := ""
  let mut i := 0
  while i < bs.size do
    let n := bs.size - i
    let b0 := bs.get! i
    let b1 := if n > 1 then bs.get! (i + 1) else 0
    let b2 := if n > 2 then bs.get! (i + 2) else 0
    let x := (b0.toNat <<< 16) ||| (b1.toNat <<< 8) ||| b2.toNat
    out := out.push alpha[x >>> 18]!
    out := out.push alpha[(x >>> 12) % 64]!
    if n > 1 then out := out.push alpha[(x >>> 6) % 64]!
    else if !url then out := out.push '='
    if n > 2 then out := out.push alpha[x % 64]!
    else if !url then out := out.push '='
    i := i + 3
  return out

/-- The bytes a base64url text (RFC 4648 §5) stands for, its padding optional; `none` for any other
    character, or a length no encoding has. -/
def base64UrlDecode (s : String) : Option ByteArray := do
  let chars := (s.toList.reverse.dropWhile (· == '=')).reverse
  let alpha := (base64Alphabet true).toList
  let vals ← chars.mapM fun c => alpha.idxOf? c
  guard (vals.length % 4 != 1)
  let mut out := ByteArray.emptyWithCapacity (vals.length * 3 / 4)
  let mut acc := 0
  let mut nbits := 0
  for v in vals do
    acc := (acc <<< 6 ||| v) % 2 ^ 24
    nbits := nbits + 6
    if nbits ≥ 8 then
      nbits := nbits - 8
      out := out.push (acc >>> nbits).toUInt8
  return out

/-! ## URLs and forms -/

/-- `s` percent-encoded as a query string's or a form's value: every byte but RFC 3986's unreserved
    characters (letters, digits, `-._~`). -/
def encode (s : String) : String :=
  let hex (n : Nat) : Char := "0123456789ABCDEF".toList[n % 16]!
  String.join <| s.toUTF8.toList.map fun b =>
    let c := Char.ofNat b.toNat
    if (c.isAlphanum && b < 128) || "-._~".contains c then c.toString
    else String.ofList ['%', hex (b.toNat / 16), hex b.toNat]

private def hexVal (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

/-- A query string's value decoded: `+` is a space, `%XX` a byte; `none` for a malformed escape or
    bytes that are not UTF-8. -/
def decode (s : String) : Option String := do
  let rec go : List Char → ByteArray → Option ByteArray
    | [], acc => some acc
    | '%' :: h :: l :: rest, acc => do
      let v := (← hexVal h) * 16 + (← hexVal l)
      go rest (acc.push v.toUInt8)
    | '%' :: _, _ => none
    | '+' :: rest, acc => go rest (acc.push 32)
    | c :: rest, acc => go rest (acc ++ c.toString.toUTF8)
  String.fromUTF8? (← go s.toList ByteArray.empty)

/-- The parameters of a query string, decoded, in order; `none` if one does not decode. -/
def queryParams (query : String) : Option (List (String × String)) :=
  ((query.splitOn "&").filter (!·.isEmpty)).mapM fun kv =>
    match kv.splitOn "=" with
    | [k] => return (← decode k, "")
    | k :: v => return (← decode k, ← decode ("=".intercalate v))
    | [] => none

/-- Parameter `k` of `params`: `none` when absent, an error when it is there more than once (RFC
    6749 §3.1: a parameter is sent at most once). -/
def param (params : List (String × String)) (k : String) : Except String (Option String) :=
  match params.filter (·.1 == k) with
  | [] => .ok none
  | [(_, v)] => .ok (some v)
  | _ => .error s!"'{k}' is given more than once"

/-- The path of an `http(s)://host[:port]/path?query` URL, without its query or fragment. -/
def pathOf (url : String) : String :=
  let rest := match url.splitOn "://" with
    | [_, r] => r
    | _ => url
  let path := match rest.splitOn "/" with
    | _ :: p@(_ :: _) => "/" ++ "/".intercalate p
    | _ => "/"
  (((path.splitOn "?").headD "").splitOn "#").headD ""

/-- What a log line may quote of something the provider sent: printable ASCII, at most `n`
    characters. Nothing it says reaches a response. -/
def sanitize (s : String) (n : Nat := 64) : String :=
  String.ofList ((s.toList.filter fun c => ' ' ≤ c && c ≤ '~').take n)

/-! ## Configuration -/

/-- The path the provider sends the browser back to. -/
def callbackPath : String := "/api/oidc/callback"

/-- The OpenID provider, and who of its users may sign in. -/
structure Config where
  /-- The issuer, exactly as the provider names itself (`iss`). -/
  issuer : String
  clientId : String
  clientSecret : String
  /-- The callback's full URL, as registered with the provider. -/
  redirectUri : String
  scopes : List String := ["openid"]
  /-- The subjects (`sub`) that may sign in. -/
  allowedSubjects : List String := []
  /-- The group whose members may sign in. -/
  requiredGroup : Option String := none
  /-- The authentication levels a sign-in may have, every one of them listed, as the exact
      identifiers the provider puts in `acr`: the ID token's `acr` must be one of them, and they
      are all sent as `acr_values`. Levels are not ordered here — a provider may answer with a
      level stronger than asked (pyle answers with the session's own), so a stronger level that
      should be let in must be listed too. Empty: whatever the provider requires. -/
  acrValues : List String := []
  /-- What the sign-in button calls the provider. -/
  name : String := "single sign-on"
  /-- The proxy requests to the provider go through. None by default, whatever `HTTPS_PROXY`
      says: that proxy is kleis, there for GitHub, and has no business seeing the client secret or
      the tokens. -/
  proxy : Option String := none

/-- Why `cfg` is not one to sign in with, if it is not. -/
def Config.check (cfg : Config) : Except String Unit := do
  let url (what u : String) : Except String Unit := do
    unless Http.allowedUrl u do throw s!"{what} must be https (or http to loopback), not '{u}'"
    if u.contains '?' || u.contains '#' then throw s!"{what} must have no query or fragment"
  url "the OIDC issuer" cfg.issuer
  url "the OIDC redirect URI" cfg.redirectUri
  unless pathOf cfg.redirectUri == callbackPath do
    throw s!"the OIDC redirect URI must end in {callbackPath}, the path the platform answers"
  if cfg.clientId.isEmpty then throw "the OIDC client id is empty"
  if cfg.clientSecret.length < 16 then throw "the OIDC client secret is shorter than 16 characters"
  unless cfg.scopes.contains "openid" do throw "the OIDC scopes must include 'openid'"
  if cfg.allowedSubjects.isEmpty && cfg.requiredGroup.isNone then
    throw "OIDC is configured, but nobody may sign in with it: name the subjects that may \
(DIFF_REVIEWER_OIDC_SUBJECTS) or a group (DIFF_REVIEWER_OIDC_GROUP)"
  if cfg.requiredGroup == some "" then throw "the OIDC group is empty"
  if cfg.proxy == some "" then throw "the OIDC proxy is empty"

/-- The words of a list in the environment: separated by commas or whitespace. -/
def words (s : String) : List String :=
  ((s.map fun c => if c == ',' || c.isWhitespace then ' ' else c).splitOn " ").filter
    (!·.isEmpty)

/-- The variables that configure OpenID Connect, but for the client secret's file. -/
def envVars : List String :=
  ["DIFF_REVIEWER_OIDC_ISSUER", "DIFF_REVIEWER_OIDC_CLIENT_ID", "DIFF_REVIEWER_OIDC_REDIRECT_URI",
   "DIFF_REVIEWER_OIDC_SUBJECTS", "DIFF_REVIEWER_OIDC_GROUP", "DIFF_REVIEWER_OIDC_ACR",
   "DIFF_REVIEWER_OIDC_SCOPES", "DIFF_REVIEWER_OIDC_NAME", "DIFF_REVIEWER_OIDC_PROXY",
   "DIFF_REVIEWER_PUBLIC_URL"]

/-- The configuration the environment `env` describes, `secret` being the client secret read from
    `DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE`: `none` without `DIFF_REVIEWER_OIDC_ISSUER`, and an
    error for one that is incomplete or unsafe (`Config.check`) — above all, one that names
    nobody who may sign in. -/
def Config.ofEnv (env : String → Option String) (secret : Option String) :
    Except String (Option Config) := do
  let get (k : String) : Option String :=
    (env k).map (·.trimAscii.toString) |>.filter (!·.isEmpty)
  let some issuer := get "DIFF_REVIEWER_OIDC_ISSUER" | do
    -- Half a configuration is a mistake to stop for, not a reason to sign in without it.
    if secret.isSome then
      throw "DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE is set, but DIFF_REVIEWER_OIDC_ISSUER is not"
    if let some k := (envVars.filter (· != "DIFF_REVIEWER_PUBLIC_URL")).find? (get · |>.isSome) then
      throw s!"{k} is set, but DIFF_REVIEWER_OIDC_ISSUER is not"
    return none
  let some clientId := get "DIFF_REVIEWER_OIDC_CLIENT_ID"
    | throw "DIFF_REVIEWER_OIDC_ISSUER is set: set DIFF_REVIEWER_OIDC_CLIENT_ID too"
  let some clientSecret := secret
    | throw "DIFF_REVIEWER_OIDC_ISSUER is set: set DIFF_REVIEWER_OIDC_CLIENT_SECRET_FILE too"
  -- Never from a request's `Host`: the address is the operator's to say.
  let redirectUri ← match get "DIFF_REVIEWER_OIDC_REDIRECT_URI", get "DIFF_REVIEWER_PUBLIC_URL" with
    | some u, _ => pure u
    | none, some base => pure ((base.dropEndWhile (· == '/')).toString ++ callbackPath)
    | none, none =>
      throw "DIFF_REVIEWER_OIDC_ISSUER is set: set DIFF_REVIEWER_OIDC_REDIRECT_URI, or \
DIFF_REVIEWER_PUBLIC_URL to derive it from"
  let requiredGroup := get "DIFF_REVIEWER_OIDC_GROUP"
  let scopes := match get "DIFF_REVIEWER_OIDC_SCOPES" with
    | some s => words s
    | none => "openid" :: if requiredGroup.isSome then ["groups"] else []
  let cfg : Config :=
    { issuer, clientId, clientSecret, redirectUri, scopes, requiredGroup
    , allowedSubjects := (get "DIFF_REVIEWER_OIDC_SUBJECTS").elim [] words
    , acrValues := (get "DIFF_REVIEWER_OIDC_ACR").elim [] words
    , name := (get "DIFF_REVIEWER_OIDC_NAME").getD "single sign-on"
    , proxy := get "DIFF_REVIEWER_OIDC_PROXY" }
  cfg.check
  return some cfg

/-- `r` with the proxy `cfg` names, or none at all: never the one the environment names. -/
def Config.route (cfg : Config) (r : Http.Request) : Http.Request :=
  match cfg.proxy with
  | none => { r with noproxy := some "*", proxy := none }
  | some p => { r with proxy := some p, noproxy := some "" }

/-! ## Discovery -/

/-- What discovery says of the provider. -/
structure Provider where
  authorizationEndpoint : String
  tokenEndpoint : String
  userinfoEndpoint : Option String := none
  deriving Repr, BEq

def discoveryUrl (issuer : String) : String :=
  (issuer.dropEndWhile (· == '/')).toString ++ "/.well-known/openid-configuration"

/-- The provider a discovery document describes, checked: its issuer is the configured one,
    exactly, its endpoints are `https` (or `http` to loopback), and it offers the code flow with
    `S256`, when it says what it offers. -/
def Provider.ofJson (cfg : Config) (j : Json) : Except String Provider := do
  let str (k : String) : Except String String := do
    match j.getObjVal? k with
    | .ok (.str s) => pure s
    | _ => throw s!"the discovery document has no '{k}'"
  let iss ← str "issuer"
  unless iss == cfg.issuer do
    throw s!"the discovery document's issuer, '{sanitize iss 200}', is not the configured one"
  let endpoint (k : String) : Except String String := do
    let u ← str k
    unless Http.allowedUrl u do throw s!"'{k}' is not https: '{sanitize u 200}'"
    -- It goes into a `Location` header, or curl's config: printable ASCII and nothing else.
    unless u.all (fun c => '!' ≤ c && c ≤ '~') do throw s!"'{k}' is not a plain URL"
    pure u
  let authorizationEndpoint ← endpoint "authorization_endpoint"
  let tokenEndpoint ← endpoint "token_endpoint"
  let userinfoEndpoint ← match j.getObjVal? "userinfo_endpoint" with
    | .ok (.str _) => some <$> endpoint "userinfo_endpoint"
    | _ => pure none
  let offers (k v : String) : Bool := match j.getObjVal? k with
    | .ok (.arr xs) => xs.contains (.str v)
    | _ => true
  unless offers "code_challenge_methods_supported" "S256" do
    throw "the provider does not offer PKCE with S256"
  unless offers "response_types_supported" "code" do
    throw "the provider does not offer the authorization code flow"
  return { authorizationEndpoint, tokenEndpoint, userinfoEndpoint }

/-- The most a discovery, token or userinfo answer may hold. -/
def maxAnswerBytes : Nat := 262144

/-- Seconds before a request to the provider is given up. -/
def requestTimeout : Nat := 15

private def getJson (cfg : Config) (r : Http.Request) (what : String) :
    IO (Except String Json) := do
  let r := { r with maxBytes := some maxAnswerBytes, timeout := requestTimeout,
                    headers := ("Accept", "application/json") :: r.headers }
  match ← Http.send (cfg.route r) with
  | .error e => return .error s!"{what}: {e.message}"
  | .ok resp =>
    if resp.status != 200 then
      let err := match Json.parse resp.body with
        | .ok j => match j.getObjValAs? String "error" with
          | .ok e => s!" ({sanitize e})"
          | .error _ => ""
        | .error _ => ""
      return .error s!"{what}: the provider answered {resp.status}{err}"
    return (Json.parse resp.body).mapError (s!"{what}: the answer is not JSON: " ++ ·)

/-- Fetch and check the provider's discovery document. -/
def discover (cfg : Config) : IO (Except String Provider) := do
  return (← getJson cfg { url := discoveryUrl cfg.issuer } "discovery").bind
    (Provider.ofJson cfg)

/-! ## A sign-in under way -/

/-- What the platform keeps of a sign-in between sending the browser to the provider and its
    return: the cookie's value that names it, and the `state`, `nonce` and PKCE verifier it was
    sent with. -/
structure Pending where
  ref      : String
  state    : String
  nonce    : String
  verifier : String
  expires  : Int

/-- How long a sign-in may take, in seconds. -/
def pendingTtlSeconds : Nat := 600

/-- The most sign-ins under way at once; past it the oldest is forgotten. -/
def maxPending : Nat := 256

/-- 32 random bytes, base64url: 43 characters, as RFC 7636 asks of a verifier. -/
def randomToken : IO String := do
  return base64 (← IO.getRandomBytes 32) (url := true)

def Pending.new (now : Int) : IO Pending := do
  return { ref := ← randomToken, state := ← randomToken, nonce := ← randomToken
         , verifier := ← randomToken, expires := now + pendingTtlSeconds }

/-- The PKCE challenge of `verifier` (RFC 7636 §4.2, `S256`). -/
def challenge (verifier : String) : String :=
  base64 (sha256 verifier.toUTF8) (url := true)

/-- `pending` with `p` added, the expired dropped, and at most `maxPending` kept: past it, the
    oldest is pushed out.

    Pushing out rather than refusing the new sign-in is deliberate. With starts limited per
    address (`Server.oidcStartLimit`, 10 in 15 minutes), filling the store takes a few dozen
    addresses. Refused when full, they could keep it full — each entry lives ten minutes, about as
    long as an address must wait to start more — and nobody could start a sign-in at all. Pushed
    out, the operator's sign-in is lost only if the store is overrun in the seconds between its
    start and its callback, which needs those addresses to spend their starts at that very moment;
    and a second try then goes through, the addresses being held back by their limit. -/
def Pending.insert (pending : Array Pending) (p : Pending) (now : Int) : Array Pending :=
  let live := pending.filter (·.expires > now)
  let live := if live.size < maxPending then live else live.extract (live.size + 1 - maxPending)
  live.push p

/-- Where the browser is sent to sign in. -/
def authorizationUrl (cfg : Config) (prov : Provider) (p : Pending) : String :=
  let params := [("response_type", "code"), ("client_id", cfg.clientId),
    ("redirect_uri", cfg.redirectUri), ("scope", " ".intercalate cfg.scopes),
    ("state", p.state), ("nonce", p.nonce), ("code_challenge", challenge p.verifier),
    ("code_challenge_method", "S256")] ++
    (if cfg.acrValues.isEmpty then [] else [("acr_values", " ".intercalate cfg.acrValues)])
  let sep := if prov.authorizationEndpoint.contains '?' then "&" else "?"
  prov.authorizationEndpoint ++ sep ++ "&".intercalate (params.map fun (k, v) => s!"{k}={encode v}")

/-! ## The token endpoint -/

/-- The token endpoint's request for `code`: the client authenticated with `client_secret_basic`
    (RFC 6749 §2.3.1: the id and the secret form-encoded, then base64), the verifier and the
    redirect URI in the form. -/
def tokenRequest (cfg : Config) (prov : Provider) (code verifier : String) : Http.Request :=
  let basic := base64 s!"{encode cfg.clientId}:{encode cfg.clientSecret}".toUTF8
  { method := "POST", url := prov.tokenEndpoint
  , headers := [("Authorization", s!"Basic {basic}"),
                ("Content-Type", "application/x-www-form-urlencoded")]
  , body := some <| "&".intercalate <| [("grant_type", "authorization_code"), ("code", code),
      ("redirect_uri", cfg.redirectUri), ("code_verifier", verifier)].map
        fun (k, v) => s!"{k}={encode v}" }

/-- Exchange `code` for the token endpoint's answer. -/
def exchange (cfg : Config) (prov : Provider) (code verifier : String) :
    IO (Except String Json) :=
  getJson cfg (tokenRequest cfg prov code verifier) "the token endpoint"

/-- The userinfo endpoint's answer for `accessToken`. -/
def userinfo (cfg : Config) (url accessToken : String) : IO (Except String Json) :=
  getJson cfg { url, headers := [("Authorization", s!"Bearer {accessToken}")] } "userinfo"

/-! ## The ID token -/

/-- The header and the claims of a JWT (compact serialization), unverified. A header saying
    `alg: none` is refused: such a token was never signed, and no provider sends one in the code
    flow. -/
def decodeJwt (token : String) : Except String (Json × Json) := do
  let [h, p, _] := token.splitOn "." | throw "the ID token is not a JWT"
  let part (what s : String) : Except String Json := do
    let some bytes := base64UrlDecode s | throw s!"the ID token's {what} is not base64url"
    let some text := String.fromUTF8? bytes | throw s!"the ID token's {what} is not UTF-8"
    let j ← (Json.parse text).mapError fun _ => s!"the ID token's {what} is not JSON"
    unless j matches .obj _ do throw s!"the ID token's {what} is not an object"
    pure j
  let header ← part "header" h
  let claims ← part "claims" p
  match header.getObjValAs? String "alg" with
  | .ok alg => if alg.toLower == "none" then throw "the ID token is unsigned (alg none)"
  | .error _ => throw "the ID token's header has no 'alg'"
  return (header, claims)

/-- Seconds of clock difference with the provider tolerated. -/
def clockSkewSeconds : Int := 120

/-- How old an ID token may be when it arrives, by its `iat`, in seconds. -/
def maxTokenAgeSeconds : Int := 600

/-- Who the provider says signed in. -/
structure Identity where
  sub    : String
  /-- The `groups` claim, when there is one. -/
  groups : Option (List String) := none
  acr    : Option String := none
  deriving Repr, BEq

/-- The groups of a `groups` claim: `none` when absent, an error when not a list of strings. -/
def groupsOf (j : Json) : Except String (Option (List String)) :=
  match j.getObjVal? "groups" with
  | .error _ | .ok .null => .ok none
  | .ok (.arr xs) => match xs.toList.mapM (·.getStr?.toOption) with
    | some gs => .ok (some gs)
    | none => .error "'groups' is not a list of strings"
  | .ok _ => .error "'groups' is not a list of strings"

/-- Compare without stopping at the first difference. -/
def constantTimeEq (a b : String) : Bool := Id.run do
  let x := a.toUTF8
  let y := b.toUTF8
  let byte (b : ByteArray) (i : Nat) : UInt8 := if h : i < b.size then b[i] else 0
  let mut diff : UInt8 := if x.size == y.size then 0 else 1
  for i in [0:max x.size y.size] do
    diff := diff ||| (byte x i ^^^ byte y i)
  return diff == 0

/-- The ID token's claims checked as OpenID Connect Core §3.1.3.7 asks, but for the signature (see
    the module's comment): `iss` is the issuer, exactly; `aud` holds the client id and, with more
    than one audience, `azp` is the client id (and is whenever it is there); `exp` is still ahead
    and `iat` neither ahead nor older than `maxTokenAgeSeconds`, give or take `clockSkewSeconds`;
    `nonce` is the one sent; and `acr` is one of those asked for, if any were. -/
def validateIdToken (cfg : Config) (claims : Json) (nonce : String) (now : Int) :
    Except String Identity := do
  let str (k : String) : Except String String :=
    match claims.getObjVal? k with
    | .ok (.str s) => .ok s
    | .ok _ => .error s!"'{k}' is not a string"
    | .error _ => .error s!"the ID token has no '{k}'"
  let num (k : String) : Except String Int :=
    match claims.getObjVal? k with
    | .ok (.num n) => match n.mantissa, n.exponent with
      | m, 0 => .ok m
      | m, e => .ok (m / (10 ^ e : Nat))
    | .ok _ => .error s!"'{k}' is not a number"
    | .error _ => .error s!"the ID token has no '{k}'"
  let iss ← str "iss"
  unless iss == cfg.issuer do throw s!"the ID token's issuer is '{sanitize iss 200}'"
  let auds ← match claims.getObjVal? "aud" with
    | .ok (.str a) => pure [a]
    | .ok (.arr xs) => match xs.toList.mapM (·.getStr?.toOption) with
      | some as => pure as
      | none => throw "'aud' is not a list of strings"
    | .ok _ => throw "'aud' is not a string"
    | .error _ => throw "the ID token has no 'aud'"
  unless auds.contains cfg.clientId do throw "the ID token is not for this client ('aud')"
  match claims.getObjVal? "azp" with
  | .ok (.str azp) =>
    unless azp == cfg.clientId do throw "the ID token was issued to another client ('azp')"
  | .ok _ => throw "'azp' is not a string"
  | .error _ =>
    if auds.length > 1 then throw "the ID token has several audiences and no 'azp'"
  let exp ← num "exp"
  unless now < exp + clockSkewSeconds do throw "the ID token has expired"
  let iat ← num "iat"
  if iat > now + clockSkewSeconds then throw "the ID token was issued in the future ('iat')"
  if iat < now - maxTokenAgeSeconds - clockSkewSeconds then
    throw "the ID token was issued too long ago ('iat')"
  let n ← str "nonce"
  unless constantTimeEq n nonce do throw "the ID token's nonce is not the one sent"
  let sub ← str "sub"
  if sub.isEmpty then throw "the ID token's 'sub' is empty"
  let acr ← match claims.getObjVal? "acr" with
    | .ok (.str a) => pure (some a)
    | .error _ | .ok .null => pure none
    | .ok _ => throw "'acr' is not a string"
  unless cfg.acrValues.isEmpty do
    unless acr.any cfg.acrValues.contains do
      throw s!"the sign-in's level ('acr' {(acr.map (sanitize ·)).getD "absent"}) is not one \
asked for"
  return { sub, groups := ← groupsOf claims, acr }

/-- Whether `sub`, a member of `groups`, may sign in: a listed subject, or a member of the group.
    Nobody else, ever. -/
def authorize (cfg : Config) (sub : String) (groups : List String) : Except String Unit := do
  if cfg.allowedSubjects.contains sub then return
  if let some g := cfg.requiredGroup then
    if groups.contains g then return
  throw s!"'{sanitize sub}' may not sign in: neither a listed subject nor in the group"

/-- Whether `who` may sign in, asking the userinfo endpoint for the groups when the ID token
    names none and only a group would let it in. The answer's `sub` must be the ID token's
    (OpenID Connect Core §5.3.2). -/
def authorizeWith (cfg : Config) (prov : Provider) (who : Identity) (accessToken : Option String) :
    IO (Except String Unit) := do
  if cfg.allowedSubjects.contains who.sub then return .ok ()
  let some _ := cfg.requiredGroup | return authorize cfg who.sub []
  let groups ← match who.groups, prov.userinfoEndpoint, accessToken with
    | some gs, _, _ => pure gs
    | none, some url, some tok =>
      match ← userinfo cfg url tok with
      | .error e => return .error e
      | .ok info =>
        unless (info.getObjValAs? String "sub").toOption == some who.sub do
          return .error "userinfo is of another subject"
        match groupsOf info with
        | .ok gs => pure (gs.getD [])
        | .error e => return .error s!"userinfo: {e}"
    | none, _, _ => pure []
  return authorize cfg who.sub groups

end DiffReviewer.Oidc