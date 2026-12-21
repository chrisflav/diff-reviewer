/-!
# HTTP requests, through curl

The platform talks to GitHub and to orchestra, and the agent CLI to the platform, over HTTPS. All
of it goes through `curl` rather than a TLS stack linked into the binary: curl honours
`HTTPS_PROXY` and the CA bundle (`CURL_CA_BUNDLE`, `SSL_CERT_FILE`) from the environment it
inherits, which is exactly how kleis sits in front of every request an orchestra sandbox — or the
platform itself — makes, and it is on every machine the binary runs on.

The request's options and headers are handed to curl as a config file on its standard input
(`--config -`), never on its command line: a bearer token on `argv` is readable by every process on
the machine. `-q` comes first, so that no `~/.curlrc` adds to it. A body goes through a temporary
file (`data-binary = @file`) rather than into the config, and the answer's headers come back through
another (`dump-header`), which every curl the binary meets understands. A header value holding a
line break is refused, and so is plain `http` to anything but loopback: nothing the platform sends
may be read on the way.
-/

namespace DiffReviewer.Http

/-- One request. -/
structure Request where
  method   : String := "GET"
  url      : String
  headers  : List (String × String) := []
  body     : Option String := none
  /-- Seconds before curl gives up. -/
  timeout  : Nat := 60
  /-- Refuse an answer larger than this many bytes (curl exits 63). -/
  maxBytes : Option Nat := none
  /-- A host reached directly, never through `HTTPS_PROXY`: `*` for every host, `""` for none,
      whatever `NO_PROXY` says. -/
  noproxy  : Option String := none
  /-- The proxy to use, in place of whatever `HTTPS_PROXY` names. -/
  proxy    : Option String := none

/-- What the server answered. -/
structure Response where
  status  : Nat
  body    : String
  /-- The answer's headers, their names in lower case, in the order sent. -/
  headers : List (String × String) := []

/-- Header `name` of `r`, in any case. -/
def Response.header? (r : Response) (name : String) : Option String :=
  r.headers.lookup name.toLower

/-- The headers of the last answer in what curl dumped (`dump-header`): a request through a proxy,
    or one answered `100 Continue` or redirected, dumps a block per answer, and only the last is
    the server's answer to the request. -/
def parseHeaders (dump : String) : List (String × String) :=
  let lines := (dump.splitOn "\n").map fun l => (l.dropEndWhile (· == '\r')).toString
  -- A block starts at its status line.
  let last := lines.foldl (init := []) fun acc l =>
    if l.startsWith "HTTP/" then [] else acc ++ [l]
  last.filterMap fun l => match l.splitOn ":" with
    | k :: v@(_ :: _) =>
      if k.isEmpty || k.contains ' ' then none
      else some (k.toLower, (":".intercalate v).trimAscii.toString)
    | _ => none

/-- Why a request has no `Response`. -/
inductive Failure where
  /-- Refused before anything was sent: the request was not one to make. -/
  | refused (why : String)
  /-- Sent, or perhaps sent, without an answer: no route, a refused handshake, a timeout. What the
      server did with it is unknown. -/
  | noAnswer (why : String) (exitCode : Nat)
  /-- Answered, with bytes that are not UTF-8: no `String` holds them. -/
  | notText (why : String)

def Failure.message : Failure → String
  | .refused why | .noAnswer why _ | .notText why => why

/-- `s` as a double-quoted curl config value: curl knows the escapes `\\`, `\"`, `\t`, `\n`, `\r`
    and `\v` there. -/
def quote (s : String) : String :=
  let esc := s.foldl (init := "") fun acc c =>
    match c with
    | '\\' => acc ++ "\\\\"
    | '"'  => acc ++ "\\\""
    | '\n' => acc ++ "\\n"
    | '\r' => acc ++ "\\r"
    | '\t' => acc ++ "\\t"
    | c    => acc.push c
  "\"" ++ esc ++ "\""

/-- The authority of an `http(s)://…` URL: what follows the scheme, up to the first `/`, `?` or
    `#`. -/
def authorityOf (url : String) : String :=
  let rest := match url.splitOn "://" with
    | [_, r] => r
    | _ => url
  String.ofList (rest.toList.takeWhile fun c => c != '/' && c != '?' && c != '#')

/-- The host of an `http(s)://host[:port]/…` URL. Meaningful only for a URL whose authority is
    `plainAuthority`: in `http://127.0.0.1@evil.example/` the host is `evil.example`. -/
def hostOf (url : String) : String :=
  let authority := authorityOf url
  if authority.startsWith "[" then ((authority.splitOn "]").headD "").drop 1 |>.toString
  else (authority.splitOn ":").headD ""

/-- Whether `url`'s authority is a plain `host[:port]`, a host curl reaches being the one `hostOf`
    reads: no userinfo (`user@`), which would make them differ, no backslash, nothing but
    printable ASCII, and a port of digits, if any. -/
def plainAuthority (url : String) : Bool :=
  let a := authorityOf url
  let port (p : String) : Bool := p.isEmpty || (p.startsWith ":" && p.length > 1 &&
    (p.drop 1).all Char.isDigit)
  !a.isEmpty && a.all (fun c => '!' ≤ c && c ≤ '~' && c != '@' && c != '\\') &&
    if a.startsWith "[" then
      match a.splitOn "]" with
      | [h, p] => h.length > 1 && port p
      | _ => false
    else match a.splitOn ":" with
      | [h] => !h.isEmpty
      | [h, p] => !h.isEmpty && port s!":{p}"
      | _ => false

/-- Whether `url` may be requested: `https`, or `http` to loopback, to a plain authority. -/
def allowedUrl (url : String) : Bool :=
  plainAuthority url && (url.startsWith "https://" ||
    (url.startsWith "http://" && ["127.0.0.1", "localhost", "::1"].contains (hostOf url)))

/-- The marker that separates the body from the status curl writes after it. -/
private def statusMarker : String := "\n--diff-reviewer-status:"

/-- The config file `request` is sent as, its body (if any) read from `bodyFile`, the answer's
    headers dumped into `headerFile`. -/
def config (r : Request) (bodyFile : Option System.FilePath := none)
    (headerFile : Option System.FilePath := none) : String :=
  let lines := [
    s!"url = {quote r.url}",
    s!"request = {quote r.method}",
    "silent", "show-error",
    s!"max-time = {r.timeout}",
    s!"write-out = {quote (statusMarker ++ "%{http_code}")}"] ++
    (r.maxBytes.map (s!"max-filesize = {·}")).toList ++
    (r.noproxy.map (s!"noproxy = {quote ·}")).toList ++
    (r.proxy.map (s!"proxy = {quote ·}")).toList ++
    r.headers.map (fun (k, v) => s!"header = {quote s!"{k}: {v}"}") ++
    (bodyFile.map (fun f => s!"data-binary = {quote ("@" ++ f.toString)}")).toList ++
    (headerFile.map (fun f => s!"dump-header = {quote f.toString}")).toList
  "\n".intercalate lines ++ "\n"

/-- Why `r` is not a request to make, if it is not. -/
def check (r : Request) : Option String :=
  if !allowedUrl r.url then some s!"{r.url}: only https (or http to loopback) is used"
  else if r.headers.any (fun (k, v) => (k ++ v).any (fun c => c == '\r' || c == '\n')) then
    some s!"{r.url}: a header holds a line break"
  else none

/-- Run curl, handed `config` on its standard input: its exit code, its standard output as it is,
    and its standard error. -/
private def curl (config : String) : IO (UInt32 × ByteArray × String) := do
  let child ← IO.Process.spawn { cmd := "curl", args := #["-q", "--config", "-"]
                                 stdin := .piped, stdout := .piped, stderr := .piped }
  -- In a block of its own, so that the handle goes, and curl reads to the end of its input.
  let child ← do
    let (stdin, child) ← child.takeStdin
    stdin.putStr config
    stdin.flush
    pure child
  let out ← IO.asTask child.stdout.readBinToEnd .dedicated
  let err ← child.stderr.readBinToEnd
  let code ← child.wait
  return (code, ← IO.ofExcept out.get, (String.fromUTF8? err).getD "curl failed")

/-- Run `request`. Any answer, `4xx` and `5xx` included, is a `Response`. -/
def send (request : Request) : IO (Except Failure Response) := do
  if let some why := check request then return .error (.refused why)
  let (hh, headerFile) ← IO.FS.createTempFile
  hh.flush
  let run (bodyFile : Option System.FilePath) :
      IO (Except Failure (UInt32 × ByteArray × String)) := do
    try
      return .ok (← curl (config request bodyFile (some headerFile)))
    catch e => return .error (.refused s!"curl could not be run: {e}")
  let (out, dump) ← try
      let out ← match request.body with
        | none => run none
        | some b =>
          let (h, path) ← IO.FS.createTempFile
          try
            h.putStr b
            h.flush
            run (some path)
          finally
            try IO.FS.removeFile path catch _ => pure ()
      let dump ← try IO.FS.readFile headerFile catch _ => pure ""
      pure (out, dump)
    finally
      try IO.FS.removeFile headerFile catch _ => pure ()
  let (exitCode, bytes, stderr) ← match out with
    | .ok o => pure o
    | .error e => return .error e
  if exitCode != 0 then
    let why := stderr.trimAscii.toString
    let why := if why.isEmpty then s!"curl exited {exitCode}" else why
    return .error (.noAnswer s!"{request.method} {request.url}: {why}" exitCode.toNat)
  let some stdout := String.fromUTF8? bytes
    | return .error (.notText s!"{request.method} {request.url}: the answer is not UTF-8 text")
  let parts := stdout.splitOn statusMarker
  let some code := parts.getLast?.bind (·.trimAscii.toString.toNat?)
    | return .error (.noAnswer s!"{request.method} {request.url}: curl did not report a status" 0)
  let body := statusMarker.intercalate (parts.dropLast)
  return .ok { status := code, body, headers := parseHeaders dump }

/-- A file's contents, trimmed: how every token the platform reads from disk is stored. -/
def readTokenFile (path : System.FilePath) : IO String := do
  return (← IO.FS.readFile path).trimAscii.toString

end DiffReviewer.Http