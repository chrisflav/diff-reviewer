import Std.Http
import DiffReviewer
import DiffReviewerTest.Basic
import DiffReviewerTest.Server

open Lean (Json toJson)
open DiffReviewer
open DiffReviewer.Server
open Std.Net
open Std.Async
open Std.Http (Response Body Header Status)
open Std.Http.Server (Handler)
open DiffReviewerTest.Server (checkStatus bodyJson)

/-!
# Signing in with OpenID Connect

The pieces — SHA-256 and base64 for PKCE, the ID token's claims each failing in turn, who may sign
in, discovery's document, the store of sign-ins under way, the proxy, and the configuration
`serve` refuses to start with — and then the whole flow against a fake provider on loopback: the
redirect out, the code exchanged with the client secret and the PKCE verifier, the session it
ends in, and every way a callback is refused.
-/

namespace DiffReviewerTest.Oidc

def clientId : String := "diff-reviewer"

def clientSecret : String := "client-secret-0123456789abcdef"

def issuer : String := "https://id.example"

def alice : String := "alice-handle"

def oidcCfg : Oidc.Config :=
  { issuer, clientId, clientSecret, redirectUri := "https://reviews.example/api/oidc/callback"
  , allowedSubjects := [alice] }

def hex (b : ByteArray) : String :=
  String.join (b.toList.map fun x =>
    let d (n : Nat) : Char := "0123456789abcdef".toList[n % 16]!
    String.ofList [d (x.toNat / 16), d x.toNat])

def hashingAndEncoding : Test := do
  let longA := String.ofList (List.replicate 1000 'a')
  let parsed := Oidc.queryParams "a=1&b=x%20y+z&c=%E2%9C%93"
  return checkEq (hex (Oidc.sha256 "abc".toUTF8))
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" "SHA-256 of abc"
    ++ checkEq (hex (Oidc.sha256 ByteArray.empty))
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" "SHA-256 of nothing"
    ++ checkEq (Oidc.base64 (Oidc.sha256 longA.toUTF8))
      "Qe3s5C1j6Nm/UVqbppMuHCDLyfWl0TRkWttdsblzfqM=" "SHA-256 over several blocks"
    -- RFC 7636, appendix B.
    ++ checkEq (Oidc.challenge "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
      "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" "the PKCE challenge of RFC 7636"
    ++ checkEq (Oidc.base64 "fooba".toUTF8) "Zm9vYmE=" "base64, padded"
    ++ checkEq (Oidc.base64 "fooba".toUTF8 (url := true)) "Zm9vYmE" "base64url, unpadded"
    ++ checkEq ((Oidc.base64UrlDecode "Zm9vYg").map String.fromUTF8!) (some "foob")
      "base64url decoded"
    ++ checkEq ((Oidc.base64UrlDecode "Zm9vYg==").map String.fromUTF8!) (some "foob")
      "base64url decoded, padded"
    ++ checkEq ((Oidc.base64UrlDecode "Zm9v+g").map String.fromUTF8!) none
      "base64 that is not url-safe"
    ++ checkEq (Oidc.encode "a b/ü&=") "a%20b%2F%C3%BC%26%3D" "a value percent-encoded"
    ++ checkEq parsed (some [("a", "1"), ("b", "x y z"), ("c", "✓")]) "a query decoded"
    ++ checkEq (Oidc.queryParams "a=%zz") none "a malformed escape"
    ++ check (Oidc.param [("state", "a"), ("state", "b")] "state" matches .error _)
      "a parameter given twice"
    ++ checkEq (Oidc.sanitize "bad\n\u001b[31mthing") "bad[31mthing" "a log line sanitized"

/-- A compact JWT of `claims`, its signature made up: the platform does not check it. -/
def jwt (claims : Json) (alg : String := "ES256") : String :=
  let part (j : Json) := Oidc.base64 j.compress.toUTF8 (url := true)
  s!"{part (.mkObj [("alg", alg), ("typ", "JWT")])}.{part claims}.c2lnbmF0dXJl"

def now : Int := 1800000000

def claimsOf (nonce : String) (now : Int) (sub : String := alice) : List (String × Json) :=
  [("iss", issuer), ("sub", sub), ("aud", clientId), ("exp", toJson (now + 300)),
   ("iat", toJson now), ("nonce", nonce)]

/-- `claims` with `k` replaced (`some`) or removed (`none`). -/
def with_ (claims : List (String × Json)) (k : String) (v : Option Json) : Json :=
  .mkObj ((claims.filter (·.1 != k)) ++ (v.map (k, ·)).toList)

def idTokenClaimsAreChecked : Test := do
  let base := claimsOf "n0nce" now
  let ok (cfg : Oidc.Config) (j : Json) := (Oidc.validateIdToken cfg j "n0nce" now).isOk
  let refused (what : String) (j : Json) (cfg := oidcCfg) : Array String :=
    check (!ok cfg j) s!"{what} is refused"
  let acrCfg := { oidcCfg with acrValues := ["phr", "phrh"] }
  let decoded := Oidc.decodeJwt (jwt (.mkObj base))
  return check (ok oidcCfg (.mkObj base)) "a good token"
    ++ checkEq ((Oidc.validateIdToken oidcCfg (.mkObj base) "n0nce" now).toOption.map (·.sub))
      (some alice) "its subject"
    ++ refused "another issuer" (with_ base "iss" (some "https://evil.example"))
    ++ refused "an issuer with a trailing slash" (with_ base "iss" (some (issuer ++ "/")))
    ++ refused "no issuer" (with_ base "iss" none)
    ++ refused "another audience" (with_ base "aud" (some "other-client"))
    ++ refused "no audience" (with_ base "aud" none)
    ++ check (ok oidcCfg (with_ base "aud" (some (.arr #[clientId]))))
      "one audience in a list"
    ++ refused "several audiences, no azp" (with_ base "aud" (some (.arr #[.str clientId, "x"])))
    ++ check (ok oidcCfg (.mkObj (base.filter (·.1 != "aud") ++
        [("aud", Json.arr #[.str clientId, "x"]), ("azp", Json.str clientId)])))
      "several audiences, azp the client"
    ++ refused "azp another client" (with_ base "azp" (some "other"))
    ++ refused "an expired token"
      (with_ base "exp" (some (toJson (now - Oidc.clockSkewSeconds - 1))))
    ++ check (ok oidcCfg (with_ base "exp" (some (toJson (now - 10))))) "expired within the skew"
    ++ refused "no expiry" (with_ base "exp" none)
    ++ refused "a token from the future" (with_ base "iat" (some (toJson (now + 3600))))
    ++ refused "an old token" (with_ base "iat" (some (toJson (now - 7200))))
    ++ refused "no iat" (with_ base "iat" none)
    ++ refused "another nonce" (with_ base "nonce" (some "other"))
    ++ refused "no nonce" (with_ base "nonce" none)
    ++ refused "no subject" (with_ base "sub" none)
    ++ refused "an empty subject" (with_ base "sub" (some ""))
    ++ refused "no acr when one is required" (.mkObj base) acrCfg
    ++ refused "a weaker acr" (with_ base "acr" (some "https://refeds.org/profile/mfa")) acrCfg
    ++ refused "an acr by a short name it is not" (with_ base "acr" (some "mfa")) acrCfg
    ++ check (ok acrCfg (with_ base "acr" (some "phr"))) "an acr asked for"
    -- The provider answers with the session's own level, which may be more than asked: accepted
    -- when listed, and only then.
    ++ check (ok acrCfg (with_ base "acr" (some "phrh"))) "a stronger level, listed"
    ++ refused "a stronger level, not listed" (with_ base "acr" (some "phrh"))
      { oidcCfg with acrValues := ["phr"] }
    ++ refused "groups that are not strings" (with_ base "groups" (some (.arr #[1])))
    ++ check (decoded.toOption.map (·.2.compress) == some (Json.mkObj base).compress)
      "a JWT decoded"
    ++ check (Oidc.decodeJwt (jwt (.mkObj base) (alg := "none")) matches .error _)
      "an unsigned token"
    ++ check (Oidc.decodeJwt "a.b" matches .error _) "not a JWT"
    ++ check (Oidc.decodeJwt "!!.!!.x" matches .error _) "not base64url"

def onlyTheAllowedSignIn : Test := do
  let byGroup := { oidcCfg with allowedSubjects := [], requiredGroup := some "reviewers" }
  let both := { oidcCfg with requiredGroup := some "reviewers" }
  return check (Oidc.authorize oidcCfg alice [] matches .ok ()) "a listed subject"
    ++ check (Oidc.authorize oidcCfg "mallory" ["reviewers"] matches .error _)
      "anyone else, with no group configured"
    ++ check (Oidc.authorize byGroup "bob" ["staff", "reviewers"] matches .ok ()) "a member"
    ++ check (Oidc.authorize byGroup "bob" ["staff"] matches .error _) "not a member"
    ++ check (Oidc.authorize byGroup alice [] matches .error _) "a subject listed nowhere"
    ++ check (Oidc.authorize both alice [] matches .ok ()) "either: the subject"
    ++ check (Oidc.authorize both "bob" ["reviewers"] matches .ok ()) "either: the group"
    ++ check (Oidc.authorize { oidcCfg with allowedSubjects := [] } alice ["reviewers"]
        matches .error _) "nobody, when nothing is configured"

def env (kvs : List (String × String)) : String → Option String := (kvs.lookup ·)

def goodEnv : List (String × String) :=
  [("DIFF_REVIEWER_OIDC_ISSUER", issuer), ("DIFF_REVIEWER_OIDC_CLIENT_ID", clientId),
   ("DIFF_REVIEWER_PUBLIC_URL", "https://reviews.example/"),
   ("DIFF_REVIEWER_OIDC_SUBJECTS", s!"{alice}, bob")]

def without (k : String) : List (String × String) := goodEnv.filter (·.1 != k)

def startUpRefusals : Test := do
  let parse (kvs : List (String × String)) (secret : Option String := some clientSecret) :=
    Oidc.Config.ofEnv (env kvs) secret
  let refused (what : String) (r : Except String (Option Oidc.Config)) : Array String :=
    check (r matches .error _) s!"{what} is refused"
  let good := parse goodEnv
  let srv := DiffReviewerTest.Server.cfg
  let oidcOnly : Config := { srv with password := none, oidc := some oidcCfg }
  return check (parse [] none matches .ok none) "no OIDC: off"
    ++ checkEq (good.toOption.join.map (·.redirectUri))
      (some "https://reviews.example/api/oidc/callback") "the redirect URI, from the public URL"
    ++ checkEq (good.toOption.join.map (·.allowedSubjects)) (some [alice, "bob"]) "the subjects"
    ++ checkEq (good.toOption.join.map (·.scopes)) (some ["openid"]) "the scopes"
    ++ checkEq (good.toOption.join.map (·.proxy)) (some none) "no proxy"
    ++ checkEq ((parse (without "DIFF_REVIEWER_OIDC_SUBJECTS" ++
        [("DIFF_REVIEWER_OIDC_GROUP", "reviewers")])).toOption.join.map (·.scopes))
      (some ["openid", "groups"]) "the groups scope, with a group"
    ++ refused "nobody who may sign in" (parse (without "DIFF_REVIEWER_OIDC_SUBJECTS"))
    ++ refused "an empty list of subjects"
      (parse (without "DIFF_REVIEWER_OIDC_SUBJECTS" ++ [("DIFF_REVIEWER_OIDC_SUBJECTS", " , ")]))
    ++ refused "no client id" (parse (without "DIFF_REVIEWER_OIDC_CLIENT_ID"))
    ++ refused "no client secret" (parse goodEnv none)
    ++ refused "a short client secret" (parse goodEnv (some "short"))
    ++ refused "no redirect URI" (parse (without "DIFF_REVIEWER_PUBLIC_URL"))
    ++ refused "a redirect URI elsewhere"
      (parse (goodEnv ++ [("DIFF_REVIEWER_OIDC_REDIRECT_URI", "https://reviews.example/cb")]))
    ++ refused "a plain-http issuer"
      (parse (without "DIFF_REVIEWER_OIDC_ISSUER" ++
        [("DIFF_REVIEWER_OIDC_ISSUER", "http://id.example")]))
    ++ check (parse (without "DIFF_REVIEWER_OIDC_ISSUER" ++
        [("DIFF_REVIEWER_OIDC_ISSUER", "http://127.0.0.1:9000")]) matches .ok (some _))
      "an http issuer on loopback"
    ++ refused "an http issuer whose loopback is userinfo"
      (parse (without "DIFF_REVIEWER_OIDC_ISSUER" ++
        [("DIFF_REVIEWER_OIDC_ISSUER", "http://127.0.0.1:80@evil.example")]))
    ++ refused "an https issuer with userinfo"
      (parse (without "DIFF_REVIEWER_OIDC_ISSUER" ++
        [("DIFF_REVIEWER_OIDC_ISSUER", "https://user@id.example")]))
    ++ refused "half a configuration" (parse (without "DIFF_REVIEWER_OIDC_ISSUER"))
    ++ refused "a client secret without an issuer" (parse [] (some clientSecret))
    ++ refused "scopes without openid" (parse (goodEnv ++ [("DIFF_REVIEWER_OIDC_SCOPES", "email")]))
    ++ check (oidcOnly.check matches .ok ()) "OIDC and no password"
    ++ check (({ srv with password := none } : Config).check matches .error _)
      "neither a password nor OIDC"
    ++ check (({ oidcOnly with apiToken := some clientSecret } : Config).check matches .error _)
      "the client secret as the API token"
    ++ check (({ srv with
          oidc := some { oidcCfg with clientSecret := DiffReviewerTest.Server.password } }
        : Config).check matches .error _) "the client secret as the password"
    ++ check (({ srv with oidc := some { oidcCfg with allowedSubjects := [] } } : Config).check
        matches .error _) "a server whose OIDC lets nobody in"

def discoveryIsChecked : Test := do
  let doc (kvs : List (String × Json)) : Json :=
    .mkObj (([("issuer", issuer), ("authorization_endpoint", s!"{issuer}/authorize"),
      ("token_endpoint", s!"{issuer}/token"), ("userinfo_endpoint", s!"{issuer}/userinfo"),
      ("code_challenge_methods_supported", .arr #["S256"])] : List (String × Json)).filter
        (fun (k, _) => !kvs.any (·.1 == k)) ++ kvs)
  let p := Oidc.Provider.ofJson oidcCfg
  return check (p (doc []) matches .ok _) "a good document"
    ++ check (p (doc [("issuer", "https://evil.example")]) matches .error _) "another issuer"
    ++ check (p (doc [("token_endpoint", "http://id.example/token")]) matches .error _)
      "a plain-http token endpoint"
    ++ check (p (doc [("authorization_endpoint", "https://id.example/a b")]) matches .error _)
      "an endpoint with a space"
    ++ check (p (doc [("code_challenge_methods_supported", .arr #["plain"])]) matches .error _)
      "no S256"
    ++ check (p (doc [("token_endpoint", "http://127.0.0.1:80@evil.example/token")])
        matches .error _) "a plain-http endpoint whose loopback is userinfo"
    ++ check (p (doc [("token_endpoint", "http://[::1]@evil.example/token")]) matches .error _)
      "a plain-http endpoint whose IPv6 loopback is userinfo"
    ++ check (p (doc [("userinfo_endpoint", "https://user@id.example/userinfo")])
        matches .error _) "an https endpoint with userinfo"
    ++ checkEq (Oidc.discoveryUrl "https://id.example/")
      s!"{issuer}/.well-known/openid-configuration" "the discovery URL"

def pendingIsBounded : Test := do
  let mk (i : Nat) (expires : Int) : Oidc.Pending :=
    { ref := s!"r{i}", state := "", nonce := "", verifier := "", expires }
  let full := (List.range (Oidc.maxPending + 10)).foldl
    (fun acc i => Oidc.Pending.insert acc (mk i (now + 600)) now) #[]
  let pruned := Oidc.Pending.insert #[mk 0 (now - 1), mk 1 (now + 1)] (mk 2 (now + 600)) now
  let p ← Oidc.Pending.new now
  let url := Oidc.authorizationUrl { oidcCfg with acrValues := ["phr", "phrh"] }
    { authorizationEndpoint := s!"{issuer}/authorize", tokenEndpoint := s!"{issuer}/token" } p
  let q := Oidc.queryParams ((url.splitOn "?").getD 1 "") |>.getD []
  return checkEq full.size Oidc.maxPending "at most maxPending"
    ++ checkEq (full.back?.map (·.ref)) (some s!"r{Oidc.maxPending + 9}") "the newest kept"
    ++ checkEq (full[0]?.map (·.ref)) (some "r10") "the oldest pushed out, not the new refused"
    ++ checkEq (pruned.map (·.ref)).toList ["r1", "r2"] "the expired dropped"
    ++ checkEq p.verifier.length 43 "a 43-character verifier"
    ++ check (p.state != p.nonce && p.ref != p.state) "fresh values"
    ++ checkEq (q.lookup "code_challenge") (some (Oidc.challenge p.verifier)) "the challenge"
    ++ checkEq (q.lookup "code_challenge_method") (some "S256") "S256"
    ++ checkEq (q.lookup "state") (some p.state) "the state"
    ++ checkEq (q.lookup "nonce") (some p.nonce) "the nonce"
    ++ checkEq (q.lookup "redirect_uri") (some oidcCfg.redirectUri) "the redirect URI"
    ++ checkEq (q.lookup "acr_values") (some "phr phrh") "every level listed, asked for"
    ++ checkEq (q.lookup "code_verifier") none "never the verifier"

def requestsAreDirect : Test := do
  let prov : Oidc.Provider :=
    { authorizationEndpoint := s!"{issuer}/authorize", tokenEndpoint := s!"{issuer}/token" }
  let tr := Oidc.tokenRequest oidcCfg prov "the-code" "the-verifier"
  let lines (c : Oidc.Config) := (Http.config (c.route tr)).splitOn "\n"
  let basic := (tr.headers.lookup "Authorization").getD ""
  let creds := (Oidc.base64UrlDecode ((basic.drop 6).toString.map fun c =>
    if c == '+' then '-' else if c == '/' then '_' else c)).map String.fromUTF8!
  let body := tr.body.getD ""
  return check ((lines oidcCfg).contains "noproxy = \"*\"") "no proxy by default"
    ++ check (!(lines oidcCfg).any (·.startsWith "proxy")) "and none named"
    ++ check ((lines { oidcCfg with proxy := some "http://proxy.example:3128" }).contains
        "proxy = \"http://proxy.example:3128\"") "the configured proxy"
    ++ check ((lines { oidcCfg with proxy := some "http://proxy.example:3128" }).contains
        "noproxy = \"\"") "whatever NO_PROXY says"
    ++ checkEq creds (some s!"{clientId}:{clientSecret}") "client_secret_basic"
    ++ check ((body.splitOn clientSecret).length == 1) "the secret is not in the body"
    ++ check ((body.splitOn "&").contains "code_verifier=the-verifier") "the verifier"
    ++ check ((body.splitOn "&").contains "grant_type=authorization_code") "the grant"
    ++ check ((body.splitOn "&").contains "code=the-code") "the code"

/-! ## Against a fake provider -/

/-- What the fake provider issues for a code: the PKCE challenge it was asked with, and the ID
    token's claims. -/
structure Grant where
  code      : String
  challenge : String
  claims    : Json
  groups    : Option (List String) := none

structure FakeIdp where
  base     : IO.Ref String
  grants   : IO.Ref (Array Grant)
  /-- What the token endpoint was sent: (Authorization, body). -/
  requests : IO.Ref (Array (String × String))

private def answer (status : Status) (body : String) : Async (Response Body.Any) :=
  Response.withStatus status |>.header! "Content-Type" "application/json" |>.fromBytes body.toUTF8

private def FakeIdp.handle (f : FakeIdp) (path auth body : String) : IO (Status × String) := do
  let base ← f.base.get
  if path == "/.well-known/openid-configuration" then
    return (.ok, (Json.mkObj [("issuer", base), ("authorization_endpoint", s!"{base}/authorize"),
      ("token_endpoint", s!"{base}/token"), ("userinfo_endpoint", s!"{base}/userinfo"),
      ("response_types_supported", .arr #["code"]),
      ("code_challenge_methods_supported", .arr #["S256"])]).compress)
  if path == "/token" then
    f.requests.modify (·.push (auth, body))
    let basic := Oidc.base64 s!"{clientId}:{clientSecret}".toUTF8
    unless auth == s!"Basic {basic}" do return (.unauthorized, "{\"error\":\"invalid_client\"}")
    let params := (Oidc.queryParams body).getD []
    let get (k : String) := (params.lookup k).getD ""
    -- A code is good once.
    let some g := (← f.grants.get).find? (·.code == get "code")
      | return (.badRequest, "{\"error\":\"invalid_grant\"}")
    f.grants.modify (·.filter (·.code != g.code))
    unless Oidc.challenge (get "code_verifier") == g.challenge do
      return (.badRequest, "{\"error\":\"invalid_grant\"}")
    unless get "redirect_uri" == "http://127.0.0.1/api/oidc/callback" do
      return (.badRequest, "{\"error\":\"invalid_grant\"}")
    let access := match g.groups with
      | some gs => s!"at:{",".intercalate gs}"
      | none => "at:"
    return (.ok, (Json.mkObj [("id_token", jwt g.claims), ("access_token", access),
      ("token_type", "Bearer"), ("expires_in", 300)]).compress)
  if path == "/userinfo" then
    let some gs := (auth.dropPrefix? "Bearer at:").map (·.toString)
      | return (.unauthorized, "{}")
    return (.ok, (Json.mkObj [("sub", "bob"),
      ("groups", .arr ((gs.splitOn ",").filter (!·.isEmpty) |>.map Json.str).toArray)]).compress)
  return (.notFound, "{}")

instance : Handler FakeIdp where
  onRequest f req := do
    let body : String ← if req.line.method == .post then
        req.body.readAll (maximumSize := some 65536)
      else pure ""
    let auth := ((req.line.headers.get? (Header.Name.ofString! "authorization")).map
      toString).getD ""
    let (status, out) ← f.handle (toString req.line.uri.path) auth body
    answer status out
  onFailure _ _ := pure ()

/-- Run `act` with a fake provider on loopback, handed its issuer. -/
def withFakeIdp (act : FakeIdp → String → IO α) : IO α := do
  let f : FakeIdp := { base := ← IO.mkRef "", grants := ← IO.mkRef #[], requests := ← IO.mkRef #[] }
  let server ← Async.block do
    Std.Http.Server.serve (SocketAddress.v4 { addr := IPv4Addr.ofParts 127 0 0 1, port := 0 }) f
  let port := match server.localAddr with
    | some (.v4 a) => a.port
    | _ => 0
  let base := s!"http://127.0.0.1:{port}"
  f.base.set base
  try act f base finally Async.block server.shutdownAndWait

def get (path : String) (query : String := "") (cookie : Option String := none)
    (peer : String := "127.0.0.1") : Req :=
  { method := .get, path, query, peer := some peer
  , header := fun n => if n == "cookie" then cookie else none }

def location (r : Reply) : String := (r.headers.lookup "Location").getD ""

def setCookies (r : Reply) : List String :=
  (r.headers.filter (·.1 == "Set-Cookie")).map (·.2)

/-- The value `name` is set to by `r`, if it is. -/
def cookieSet (r : Reply) (name : String) : Option String :=
  (setCookies r).findSome? fun c =>
    match ((c.splitOn ";").headD "").splitOn "=" with
    | [k, v] => if k == name && !v.isEmpty then some v else none
    | _ => none

/-- Start a sign-in, and play the provider's part of it: a code for `claims` (made from the
    sign-in's nonce), with the sign-in's challenge. Answers the cookie, the state and the code. -/
def begin (st : State) (f : FakeIdp) (claims : String → Json) (peer := "127.0.0.1")
    (groups : Option (List String) := none) : IO (Option (String × String × String)) := do
  let r ← route st (get "/api/oidc/login" (peer := peer))
  let some cookie := cookieSet r oidcCookieName | return none
  let some params := Oidc.queryParams ((location r).splitOn "?" |>.getD 1 "") | return none
  let some state := params.lookup "state" | return none
  let some nonce := params.lookup "nonce" | return none
  let some challenge := params.lookup "code_challenge" | return none
  let code ← Oidc.randomToken
  f.grants.modify (·.push { code, challenge, claims := claims nonce, groups })
  return some (s!"{oidcCookieName}={cookie}", state, code)

def callback (st : State) (cookie state code : String) (extra : String := "") : IO Reply :=
  route st (get Oidc.callbackPath s!"code={Oidc.encode code}&state={Oidc.encode state}{extra}"
    (cookie := some cookie))

def failed (r : Reply) (what : String) : Array String :=
  checkStatus' r 302 what ++ checkEq (location r) oidcFailedLocation s!"{what}: where it sends"
    ++ checkEq (cookieSet r sessionCookieName) none s!"{what}: no session"
where checkStatus' (r : Reply) (c : Nat) (w : String) :=
  check (r.status.toCode.toNat == c) s!"{w}: expected {c}, got {r.status.toCode}"

/-- The claims the fake issues for `sub` at `now`, as issuer `base`, with the sign-in's nonce. -/
def issued (base : String) (now : Int) (sub : String := alice) (nonce : String) : Json :=
  .mkObj ((claimsOf nonce now sub).map fun (k, v) =>
    if k == "iss" then (k, Json.str base) else (k, v))

def cfgFor (base : String) (o : Oidc.Config := oidcCfg) : Config :=
  { DiffReviewerTest.Server.cfg with
    password := none
    oidc := some { o with issuer := base, redirectUri := "http://127.0.0.1/api/oidc/callback" } }

/-- The whole flow, against the fake: the redirect out with its cookie, the code exchanged with
    the secret and the verifier, a session at the end that reaches the API — and a callback good
    once only. -/
def aSignInEndsInASession : Test := withTempDb <| withFakeIdp fun f base => do
  let st ← State.new (cfgFor base)
  let r ← route st (get "/api/oidc/login")
  let some cookieValue := cookieSet r oidcCookieName | return #["no cookie on the way out"]
  let cookieAttrs := (setCookies r).find? (·.startsWith oidcCookieName) |>.getD ""
  let nowS := (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val
  let some (cookie, state, code) ← begin st f (issued base nowS)
    | return #["the sign-in did not start"]
  let done ← callback st cookie state code s!"&iss={Oidc.encode base}"
  let some sid := cookieSet done sessionCookieName | return #[s!"no session: {location done}"]
  let session ← route st { get "/api/session" with
    header := fun n => if n == "cookie" then some s!"{sessionCookieName}={sid}" else none }
  let api ← route st { get "/api/v1/repos" with
    header := fun n => if n == "cookie" then some s!"{sessionCookieName}={sid}" else none }
  let replay ← callback st cookie state code
  let reqs ← f.requests.get
  let password ← route st { method := .post, path := "/api/login"
                          , body := s!"\{\"password\": \"{DiffReviewerTest.Server.password}\"}" }
  let byToken ← route st { method := .post, path := "/api/login"
                         , body := s!"\{\"token\": \"{DiffReviewerTest.Server.apiToken}\"}" }
  return checkStatus r 302 "the login"
    ++ check ((location r).startsWith s!"{base}/authorize?") "to the authorization endpoint"
    ++ check (!cookieValue.isEmpty) "a cookie naming the sign-in"
    ++ check ((cookieAttrs.splitOn "; ").contains "SameSite=Lax") "Lax"
    ++ check ((cookieAttrs.splitOn "; ").contains "HttpOnly") "HttpOnly"
    ++ check ((cookieAttrs.splitOn "; ").contains s!"Path={Oidc.callbackPath}") "the callback only"
    ++ check ((cookieAttrs.splitOn "; ").contains "Max-Age=600") "ten minutes"
    ++ checkStatus done 302 "the callback"
    ++ checkEq (location done) "/" "home"
    ++ check (setCookies done |>.any (·.startsWith s!"{oidcCookieName}=;"))
      "the sign-in's cookie cleared"
    ++ check ((setCookies done).any fun c => c.startsWith sessionCookieName &&
        (c.splitOn "; ").contains "SameSite=Strict") "the session cookie, Strict"
    ++ checkEq ((DiffReviewerTest.Server.bodyJson session).getObjValAs? Bool "authenticated"
        |>.toOption) (some true) "the session is signed in"
    ++ checkStatus api 200 "the API, by the session"
    ++ failed replay "the same callback again"
    ++ checkEq reqs.size 1 "one token request"
    ++ check (reqs.all fun (_, body) => !((body.splitOn clientSecret).length > 1))
      "the secret is never in the body"
    ++ checkStatus password 401 "a password, when there is none"
    ++ checkStatus byToken 200 "the API token signs in still"
    ++ checkEq ((DiffReviewerTest.Server.bodyJson session).getObjVal? "oidc" |>.toOption |>.map
        (·.compress)) (some "{\"name\":\"single sign-on\"}") "the session says how to sign in"

/-- Every way a callback goes wrong ends at the same redirect, with no session. -/
def callbacksAreRefused : Test := withTempDb <| withFakeIdp fun f base => do
  let byGroup := { oidcCfg with allowedSubjects := [], requiredGroup := some "reviewers" }
  let st ← State.new (cfgFor base)
  let grp ← State.new (cfgFor base byGroup)
  let nowS := (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val
  let good (sub := alice) (nonce : String) : Json := issued base nowS sub nonce
  let mut failures := #[]
  let run (what : String) (st : State) (claims : String → Json) (peer : String)
      (call : String → String → String → IO Reply) (groups : Option (List String) := none) :
      IO (Array String) := do
    let some (cookie, state, code) ← begin st f claims (peer := peer) (groups := groups)
      | return #[s!"{what}: the sign-in did not start"]
    return failed (← call cookie state code) what
  failures := failures ++ (← run "a wrong state" st (good (nonce := ·)) "10.0.0.1"
    fun c _ code => callback st c "not-the-state" code)
  failures := failures ++ (← run "no state" st (good (nonce := ·)) "10.0.0.2"
    fun c _ code => route st (get Oidc.callbackPath s!"code={code}" (cookie := some c)))
  failures := failures ++ (← run "no cookie" st (good (nonce := ·)) "10.0.0.3"
    fun _ s code => route st (get Oidc.callbackPath s!"code={code}&state={s}"))
  failures := failures ++ (← run "another browser's cookie" st (good (nonce := ·)) "10.0.0.4"
    fun _ s code => callback st s!"{oidcCookieName}=forged" s code)
  failures := failures ++ (← run "the provider's error" st (good (nonce := ·)) "10.0.0.5"
    fun c s _ => route st (get Oidc.callbackPath
      s!"error=access_denied&error_description=%3Cscript%3E&state={s}" (cookie := some c)))
  failures := failures ++ (← run "another issuer" st (good (nonce := ·)) "10.0.0.6"
    fun c s code => callback st c s code "&iss=https%3A%2F%2Fevil.example")
  failures := failures ++ (← run "the state twice" st (good (nonce := ·)) "10.0.0.7"
    fun c s code => callback st c s code s!"&state={s}")
  failures := failures ++ (← run "a wrong code" st (good (nonce := ·)) "10.0.0.8"
    fun c s _ => callback st c s "not-a-code")
  failures := failures ++ (← run "another nonce" st (fun _ => good (nonce := "other")) "10.0.0.9"
    fun c s code => callback st c s code)
  failures := failures ++ (← run "someone not listed" st (good (sub := "mallory") (nonce := ·))
    "10.0.0.10" fun c s code => callback st c s code)
  failures := failures ++ (← run "not in the group" grp (good (sub := "bob") (nonce := ·))
    "10.0.0.11" (groups := some ["staff"]) fun c s code => callback grp c s code)
  -- The group from userinfo, when the ID token names none.
  let some (c, s, code) ← begin grp f (good (sub := "bob") (nonce := ·)) (peer := "10.0.0.12")
      (groups := some ["reviewers"])
    | return failures.push "the group's sign-in did not start"
  let member ← callback grp c s code
  failures := failures ++ checkEq (location member) "/" "a member, by userinfo"
    ++ check (cookieSet member sessionCookieName).isSome "a member's session"
  -- An expired sign-in.
  let clock ← IO.mkRef nowS
  let late ← State.new (cfgFor base) (clock := clock.get)
  let some (c, s, code) ← begin late f (good (nonce := ·)) (peer := "10.0.0.13")
    | return failures.push "the late sign-in did not start"
  clock.modify (· + Oidc.pendingTtlSeconds + 1)
  failures := failures ++ failed (← callback late c s code) "a sign-in that took too long"
  return failures

/-- Starting sign-ins is rate-limited per address, and only per address: however many addresses
    have used up their starts, another may still start one. -/
def signInsAreRateLimited : Test := withTempDb <| withFakeIdp fun _ base => do
  let st ← State.new (cfgFor base)
  let mut failures := #[]
  for i in [0:oidcStartLimit] do
    let r ← route st (get "/api/oidc/login" (peer := "192.0.2.1"))
    failures := failures ++ check ((location r).startsWith base) s!"sign-in {i + 1}"
  let busy ← route st (get "/api/oidc/login" (peer := "192.0.2.1"))
  -- Far more starts, from many addresses, than the store holds.
  for a in [0:40] do
    for _ in [0:oidcStartLimit + 1] do
      let _ ← route st (get "/api/oidc/login" (peer := s!"198.51.100.{a}"))
  let other ← route st (get "/api/oidc/login" (peer := "192.0.2.2"))
  let off ← State.new DiffReviewerTest.Server.cfg
  let none_ ← route off (get "/api/oidc/login")
  let session ← route off (get "/api/session")
  return failures
    ++ checkEq (location busy) oidcBusyLocation "one too many"
    ++ check ((location other).startsWith base) "another address, after 440 starts from 40"
    ++ checkStatus none_ 404 "no OIDC configured"
    ++ checkEq ((DiffReviewerTest.Server.bodyJson session).getObjVal? "oidc" |>.toOption)
      (some .null) "the session says there is none"

def all : List (String × Test) :=
  [("hashingAndEncoding", hashingAndEncoding),
   ("idTokenClaimsAreChecked", idTokenClaimsAreChecked),
   ("onlyTheAllowedSignIn", onlyTheAllowedSignIn),
   ("startUpRefusals", startUpRefusals),
   ("discoveryIsChecked", discoveryIsChecked),
   ("pendingIsBounded", pendingIsBounded),
   ("requestsAreDirect", requestsAreDirect),
   ("aSignInEndsInASession", aSignInEndsInASession),
   ("callbacksAreRefused", callbacksAreRefused),
   ("signInsAreRateLimited", signInsAreRateLimited)]

end DiffReviewerTest.Oidc