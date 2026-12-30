import DiffReviewer.Http
import Lean.Data.Json

open Lean (Json)

/-!
# Orchestra

The platform is one of orchestra's API clients: it queues a review with `POST /api/v1/queue` and
follows the entry with `GET /api/v1/queue/{id}`. The client file on orchestra's side
(`<config>/clients/diff-reviewer.json`) decides everything the platform does not ask for — the
backend, the budget, that the task is read-only and which kleis spec its credentials derive from —
so a request here names only the prompt, the pull request, the platform's own id for the work and
the run's budget.

**Budgets.** Every request names its budget (`budget`, in USD): `Limits.runBudget` for a run, and
`Limits.subagentRunBudget` for a review by subagents, which is one run doing the work of several.
Orchestra checks it against the client file's `queue_policy.max_budget`, which is also the budget
of a request that names none: a budget over it is refused (`400`, "budget … is over the … client
'…' may queue"), as is any budget when the file sets no `max_budget` ("may not choose the budget").
Such a refusal is not of the run (`budgetRefusal`): the platform asks again with no budget, so that
the run has the client's, and says so on the job.

**Models.** A review of an eval run that names a model (`Eval.Run.model`) names it (`model`);
every other request names none, and runs on the client file's model. Orchestra refuses (`400`) a
model its client file's `queue_policy.models` does not list (`modelRefusal`). That refusal is not
asked again without the model, which would measure another model than the run says: the review
fails, saying why.

A rubric proposal is of a repository, not of a pull request: its request names no
`issue_number`, which orchestra takes (a task with an upstream and no issue), and its task's
token carries no `task_issue` fact. It is queued through a client of its own
(`DIFF_REVIEWER_ORCHESTRA_PROPOSER_TOKEN_FILE`): a request cannot name its kleis spec — the client
file's `kleis_spec` is every task's — and a proposal's spec (`rubric-proposer`) allows routes a
review's (`reviewer`) must not.

Evals may have a third (`DIFF_REVIEWER_ORCHESTRA_EVAL_TOKEN_FILE`): a request cannot name its
priority either, and `max_active` counts all of a client's tasks.

As with `GitHub.Client`, a record of functions, so that the workers can be run against a fake.
-/

namespace DiffReviewer.Orchestra

/-- The commit a task's workspace is checked out at instead of the default branch (orchestra's
    `checkout`). Orchestra fetches it from the task's upstream before the sandbox exists — which a
    read-only task cannot do for itself — and fails the task if the commit cannot be had. -/
structure Checkout where
  /-- The full commit name, lower case. -/
  commit   : String
  /-- The upstream ref fetched for it, which must reach it: `refs/pull/<n>/head`. -/
  fetchRef : Option String := none
  /-- A repository holding only the commit and its history: no branches, no tags, no remotes, no
      reflog, nothing that came after it. -/
  isolate  : Bool := false
  deriving Repr, BEq

def Checkout.toJson (c : Checkout) : Json :=
  .mkObj ([("commit", (c.commit : Json))] ++
    (c.fetchRef.map fun r => [("fetch_ref", (r : Json))]).getD [] ++
    (if c.isolate then [("isolate", (true : Json))] else []))

/-- What the platform asks for. -/
structure QueueRequest where
  prompt      : String
  goal        : String
  /-- `owner/name`. -/
  upstream    : String
  /-- The pull request; `none` for a task of the repository, a rubric proposal. -/
  issueNumber : Option Nat
  /-- The platform's id for the work. Orchestra answers an entry it already holds for it rather
      than queueing a second, so a request whose answer was lost can be repeated. -/
  externalId  : String
  /-- Narrowings of the task's kleis token (`kleis_narrow`), in kleis's `service: only op, op`
      syntax, added to what the client file gives every task: a task can be given less than the
      client's spec, never more. Empty for a review. -/
  kleisNarrow : List String := []
  /-- The commit to check the task's repository out at (`checkout`), rather than its default
      branch: a review's head; `none` for a rubric proposal, which reads the default branch. -/
  checkout    : Option Checkout := none
  /-- The cluster node to run the task on (`node`), which the client's `queue_policy.nodes` must
      list; `none` sends nothing, and the task runs where orchestra's configuration puts it. -/
  node        : Option String := none
  /-- The run's budget in cents of a dollar (`budget`, sent in USD); `none` sends nothing, and the
      run has the client file's `queue_policy.max_budget`. -/
  budget      : Option Nat := none
  /-- The model to run it on (`model`), which the client's `queue_policy.models` must list; `none`
      sends nothing, and the task runs on the client's model. -/
  model       : Option String := none
  deriving Repr

/-- `cents` in dollars, as JSON: `1200` is `12.00`. -/
def dollars (cents : Nat) : Json := .num ⟨(cents : Int), 2⟩

/-- `cents` as a reader is told it: `$12`, `$2.50`. -/
def dollarsText (cents : Nat) : String :=
  let c := cents % 100
  if c == 0 then s!"${cents / 100}" else s!"${cents / 100}.{if c < 10 then "0" else ""}{c}"

/-- `s`, a budget in dollars (`3`, `2.50`, `12.5`), in cents; `none` unless it is one of at least
    a cent, with at most two decimals. -/
def centsOf? (s : String) : Option Nat := do
  let s := (s.trimAscii.toString.dropWhile (· == '$')).toString
  let (whole, frac) ← match s.splitOn "." with
    | [w] => some (w, "")
    | [w, f] => some (w, f)
    | _ => none
  guard (!whole.isEmpty && frac.length ≤ 2 && frac.all Char.isDigit)
  let w ← whole.toNat?
  let f := if frac.isEmpty then 0 else (frac ++ "".pushn '0' (2 - frac.length)).toNat!
  let c := w * 100 + f
  guard (c ≥ 1)
  return c

/-- Whether `why`, orchestra's refusal of a request, is of its budget alone: over the client's
    `max_budget`, or any budget when the client sets none (`SpawnPolicy.resolve` in orchestra's
    `Spawn.lean`, word for word). -/
def budgetRefusal (why : String) : Bool :=
  ["may not choose the budget", "' must be at least 0.01 USD"].any
      (fun w => (why.splitOn w).length > 1)
    || ((why.splitOn "budget ").length > 1 && (why.splitOn " is over the ").length > 1)

/-- Whether `why`, orchestra's refusal of a request, is of its model: one the client's policy does
    not list, or any when it lists none (`chooseFrom` in orchestra's `Spawn.lean`, as its API
    words it: `ApiClient.reword` makes "this task" "client '<name>'"). -/
def modelRefusal (why : String) : Bool :=
  (why.splitOn "may not choose the model").length > 1
    || ((why.splitOn "model '").length > 1 && (why.splitOn "' is not one ").length > 1)

/-- `r` pinned to `node`, unless it names a node itself. -/
def QueueRequest.onNode (r : QueueRequest) (node : Option String) : QueueRequest :=
  { r with node := r.node <|> node }

def QueueRequest.toJson (r : QueueRequest) : Json :=
  let fields : List (String × Json) :=
    [("prompt", (r.prompt : Json)), ("goal", r.goal), ("upstream", r.upstream)] ++
    (r.issueNumber.map fun n => [("issue_number", (n : Json))]).getD [] ++
    [("external_id", (r.externalId : Json))]
  let fields := if r.kleisNarrow.isEmpty then fields
    else fields ++ [("kleis_narrow", .arr (r.kleisNarrow.map Json.str).toArray)]
  let fields := match r.checkout with
    | some c => fields ++ [("checkout", c.toJson)]
    | none => fields
  let fields := fields ++ (r.node.map fun n => [("node", (n : Json))]).getD []
  let fields := fields ++ (r.model.map fun m => [("model", (m : Json))]).getD []
  .mkObj (fields ++ (r.budget.map fun c => [("budget", dollars c)]).getD [])

/-- What the platform reads of a queue entry. -/
structure Entry where
  id          : String
  /-- `pending`, `running`, `done`, `failed`, `unfinished` or `cancelled`. -/
  status      : String
  /-- The entry that carries this one's run on, after a restart resume or a retry. -/
  continuedBy : Option String := none
  deriving Repr, BEq

def Entry.ofJson (j : Json) : Except String Entry := do
  let id ← j.getObjValAs? String "id"
  let status ← j.getObjValAs? String "status"
  let continuedBy := (j.getObjValAs? String "continuedBy").toOption
  return { id, status, continuedBy }

/-- Whether an entry in this status will do nothing more. -/
def terminal (status : String) : Bool :=
  ["done", "failed", "unfinished", "cancelled"].contains status

/-- Why a request was not queued. -/
inductive QueueError where
  /-- Orchestra refused the request as it is (`400`): a checkout its backend does not make — any
      on `landrun` or `local` unless the operator allows hooks on the host, `isolate` on `local`
      at all, any on `merger` or `triage` (`refusesCheckout`) — or a field the client's policy
      does not allow. Asked again unchanged, it is refused again. -/
  | refused (why : String)
  /-- The client has as many tasks pending or running as its file's `max_active` allows (`429`):
      any other task of it is refused too, until one of them ends. -/
  | full (why : String)
  /-- Anything else — orchestra unreachable, its daemon down (`409`) — which may pass. -/
  | failed (why : String)
  deriving Repr, BEq

/-- What orchestra says when its backend does not make a checkout
    (`ExecutionConfig.checkoutRefusal?` in orchestra's `Config.lean`): on `merger` or `triage`,
    `isolate` on `local`, and any checkout on a backend that runs hooks on the host. Phrases of
    its refusals, word for word. -/
def checkoutRefusals : List String :=
  ["runs no agent on a checkout; 'checkout' is for tasks that do",
   "'isolate' is refused on the 'local' execution backend",
   "a task checked out at a commit runs its repository's hooks in that commit's tree"]

/-- Whether refusal `why` is of the request's `checkout` (`checkoutRefusals`), rather than of a
    field the client file does not allow — a repository its `queue_policy` does not list, say,
    which the operator may yet add, and whose name may well have "checkout" in it. -/
def refusesCheckout (why : String) : Bool :=
  checkoutRefusals.any fun w => (why.splitOn w).length > 1

instance : ToString QueueError where
  toString
    | .refused why | .full why | .failed why => why

/-- Queue `req` with `queue`, and when orchestra refuses its budget (`budgetRefusal`), again with
    none, which the client's `max_budget` then sets: the entry, and what became of the budget when
    it was not as asked, for the job to say. -/
def queueBudgeted (queue : QueueRequest → IO (Except QueueError Entry)) (req : QueueRequest) :
    IO (Except QueueError Entry × Option String) := do
  match ← queue req, req.budget with
  | .error (.refused why), some c =>
    if budgetRefusal why then
      let note := s!"orchestra refused the budget of {dollarsText c} ({why}); queued with the \
client's default budget, its queue_policy.max_budget"
      return (← queue { req with budget := none }, some note)
    return (.error (.refused why), none)
  | r, _ => return (r, none)

structure Client where
  /-- Queue a task; an `Entry` answers it, or the one an `externalId` seen before made. -/
  queue  : QueueRequest → IO (Except QueueError Entry)
  entry  : (id : String) → IO (Except String Entry)
  /-- Stop the run of entry `id`, or withdraw it if it has not started. -/
  cancel : (id : String) → IO (Except String Unit)

/-- Whether `why`, the error of `entry` or `cancel`, is that orchestra has no such entry — or none
    of this client's: another client's entry is answered as if there were none. -/
def unknownEntry (why : String) : Bool := why.startsWith "orchestra answered 404"

/-- `c`, which asks `other` after an entry it does not know: the platform's clients on one orchestra
    each see their own entries alone, and one of them may have queued it. It queues as `c`. -/
def Client.orElse (c other : Client) : Client where
  queue := c.queue
  entry id := do
    match ← c.entry id with
    | .error why => if unknownEntry why then other.entry id else return .error why
    | .ok e => return .ok e
  cancel id := do
    match ← c.cancel id with
    | .error why => if unknownEntry why then other.cancel id else return .error why
    | .ok () => return .ok ()

private def errorOf (r : Http.Response) : String :=
  let msg := ((Json.parse r.body).toOption.bind (·.getObjValAs? String "error" |>.toOption))
  s!"orchestra answered {r.status}{(msg.map (": " ++ ·)).getD ""}"

/-- What answer `r` refuses a request with, if it does: the request itself (`400`), which would be
    refused again, and a client with no room (`429`) are told apart. -/
def refusalOf (r : Http.Response) : Option QueueError :=
  if r.status == 400 then some (.refused (errorOf r))
  else if r.status == 429 then some (.full (errorOf r))
  else if 200 ≤ r.status && r.status < 300 then none
  else some (.failed (errorOf r))

/-- The client that talks to orchestra at `url` with `token`, through curl. Orchestra is reached
    directly, never through `HTTPS_PROXY`: the proxy is kleis, there for GitHub, and the orchestra
    token is the platform's own, not one kleis should see. With `node`, every task it queues is
    pinned to that node, unless the request names one itself. -/
def Client.curl (url token : String) (node : Option String := none) : Client :=
  let url := (url.dropEndWhile (· == '/')).toString
  let send (method path : String) (body : Option Json) :
      IO (Except QueueError Http.Response) := do
    let headers := [("Authorization", s!"Bearer {token}"), ("Accept", "application/json")] ++
      (if body.isSome then [("Content-Type", "application/json")] else [])
    match ← Http.send { method, url := url ++ path, headers, body := body.map (·.compress)
                      , noproxy := some (Http.hostOf url) } with
    | .error e => return .error (.failed e.message)
    | .ok r =>
      return match refusalOf r with
        | some e => .error e
        | none => .ok r
  let call (method path : String) (body : Option Json) : IO (Except QueueError Entry) := do
    return (← send method path body).bind fun r =>
      (Json.parse r.body).bind Entry.ofJson |>.mapError
        (.failed <| s!"orchestra's answer is not a queue entry: " ++ ·)
  { queue := fun req =>
      call "POST" "/api/v1/queue" (some (req.onNode node).toJson)
    entry := fun id => return (← call "GET" s!"/api/v1/queue/{id}" none).mapError toString
    cancel := fun id => do
      return (← send "POST" s!"/api/v1/queue/{id}/cancel" (some (.mkObj []))).map (fun _ => ())
        |>.mapError toString }

/-- The client configured by `DIFF_REVIEWER_ORCHESTRA_URL` and the token file `tokenVar` names
    (`DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE` unless it says), or `none` unless both are set. -/
def Client.fromEnv (tokenVar := "DIFF_REVIEWER_ORCHESTRA_TOKEN_FILE") : IO (Option Client) := do
  let some url ← IO.getEnv "DIFF_REVIEWER_ORCHESTRA_URL" | return none
  let some path ← IO.getEnv tokenVar | return none
  return some (Client.curl url (← Http.readTokenFile path))

end DiffReviewer.Orchestra