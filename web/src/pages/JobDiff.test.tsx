// @vitest-environment jsdom
import { act } from "react-dom/test-utils";
import { createRoot, type Root } from "react-dom/client";
import { createMemoryRouter, RouterProvider } from "react-router-dom";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { budgetText, JobPage } from "./Job";
import { PullPage } from "./Pull";
import { atTab } from "../components/ReviewNav";
import { pullPageOf } from "./Job";

const head = "a".repeat(40);
const lines = Array.from({ length: 30 }, (_, i) => `line ${i + 1}`);
const after = [...lines.slice(0, 19), "new 20", "new 21", ...lines.slice(20)];
const diff = `diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
@@ -17,7 +17,8 @@
 line 17
 line 18
 line 19
-line 20
+new 20
+new 21
 line 21
 line 22
 line 23
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-gone
diff --git a/run b/run
deleted file mode 100644
--- a/run
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
diff --git a/run b/run
new file mode 120000
--- /dev/null
+++ b/run
@@ -0,0 +1 @@
+target
`;
/** On a deleted file, and on each side of a file whose type changed: two entries of one path. */
const comments = [
  { file: "gone.txt", start_line: 1, end_line: 1, side: "LEFT", body: "on gone" },
  { file: "run", start_line: 1, end_line: 1, body: "on the new run" },
  { file: "run", start_line: 2, end_line: 2, side: "LEFT", body: "on the old run" },
];

let root: Root;
let host: HTMLElement;
let fileHead: string;
let saved: unknown;
let noted: unknown;
let withComments = false;
let notes: unknown[] = [];
let answered: unknown;
// Saves the server fails before it takes one.
let failSaves = 0;
// The writes of the review's actions, and how many the server refuses before it takes one.
let actionPuts: { actions: unknown[]; seq?: number }[] = [];
let refuseActions = 0;
// Whether the pull request's current review is the agent's, queued; what taking it over sent.
let agentQueued = false;
let tookOver: unknown;
const thanks = {
  id: "thanks",
  name: "Thanks",
  message: "Thanks!",
  addLabels: [],
  removeLabels: [],
  close: false,
  notAllowed: [],
};

const job = {
  id: "j",
  owner: "o",
  name: "n",
  prNumber: 1,
  headSha: head,
  status: "draft",
  review: { decision: "comment", body: "", comments: [] },
  reviewError: null,
  version: 1,
  createdAt: "2026-01-01T00:00:00Z",
  updatedAt: "2026-01-01T00:00:00Z",
  attempts: 0,
  queueEntry: null,
  baseSha: null,
  title: null,
  prBody: null,
  error: null,
  prType: null,
  postStartedAt: null,
  postedUrl: null,
  postNote: null,
  postedReview: null,
  rubricSha: null,
  rubricVersion: null,
};

/** The agent's review of the head, queued, and the person's draft taking it over makes. */
const agentsJob = { ...job, id: "a", status: "queued", review: null, startedBy: null };
const personsDraft = {
  ...job,
  id: "d",
  startedBy: "person",
  agentRuns: [
    {
      id: "a",
      status: "queued",
      headSha: head,
      error: null,
      attempts: 1,
      queueEntry: "e",
      createdAt: job.createdAt,
      updatedAt: job.updatedAt,
      takenOverAt: job.updatedAt,
    },
  ],
};

/** The server, as far as the page asks it; what else it asks for is not there. */
function answer(url: string, init?: RequestInit): Response {
  const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
  const path = url.split("?")[0];
  if (agentQueued) {
    if (path === "/api/v1/open" || path === "/api/v1/jobs/a") return json(200, agentsJob);
    if (path === "/api/v1/jobs/a/take-over" && init?.method === "POST") {
      tookOver = JSON.parse(String(init.body));
      return json(201, personsDraft);
    }
    if (path === "/api/v1/jobs/d") return json(200, personsDraft);
  }
  if (path === "/api/v1/jobs/j")
    return json(200, withComments ? { ...job, review: { ...job.review, comments } } : job);
  // The pull request's current review is job j; job old is an earlier one, of another head.
  if (path === "/api/v1/open") return json(200, job);
  if (path === "/api/v1/jobs/old")
    return json(200, { ...job, id: "old", headSha: "b".repeat(40), status: "posted" });
  if (path === "/api/v1/pulls/o/n/1") return json(200, pullRead);
  if (path === "/api/v1/jobs/j/diff") return json(200, { headSha: head, diff });
  if (path === "/api/v1/jobs/j/file")
    return json(200, { headSha: fileHead, path: "a.txt", text: `${after.join("\n")}\n` });
  if (path === "/api/v1/jobs/j/notes") {
    if (init?.method === "POST") noted = JSON.parse(String(init.body));
    return json(200, { items: notes });
  }
  if (path === "/api/v1/jobs/j/notes/seen") return json(200, { seen: 1 });
  if (path === "/api/v1/jobs/j/notes/old/replies") {
    answered = JSON.parse(String(init?.body));
    return json(200, notes[0]);
  }
  if (path === "/api/v1/repos/o/n") return json(200, { owner: "o", name: "n", presets: [thanks] });
  if (path === "/api/v1/jobs/j/actions" && init?.method === "PUT") {
    const b = JSON.parse(String(init.body)) as { actions: unknown[]; seq?: number };
    actionPuts.push(b);
    if (refuseActions > 0) {
      refuseActions--;
      return json(400, { error: "the preset is not offered" });
    }
    const postActions = b.actions.map((a) => ({ ...(a as object), state: "pending" }));
    return json(200, { ...job, postActions });
  }
  if (path === "/api/v1/jobs/j/review") {
    if (failSaves > 0) {
      failSaves--;
      return json(503, { error: "the database is busy" });
    }
    saved = JSON.parse(String(init?.body));
    return json(200, { ...job, version: 2, review: (saved as { review: unknown }).review });
  }
  return json(404, { error: "not found" });
}

const settle = () => act(async () => void (await new Promise((r) => setTimeout(r, 20))));
/** Long enough for an edit to be saved by itself. */
const autosaved = () => act(async () => void (await new Promise((r) => setTimeout(r, 1000))));
const find = <T extends HTMLElement>(selector: string): T => {
  const el = host.querySelector<T>(selector);
  if (el === null) throw new Error(`nothing is ${selector}`);
  return el;
};
const number = (key: number) => find<HTMLButtonElement>(`button.lnum[data-line="${key}"]`);
const click = (el: HTMLElement, shiftKey = false) =>
  act(async () => void el.dispatchEvent(new MouseEvent("click", { bubbles: true, shiftKey })));
const selected = () =>
  [...host.querySelectorAll("tr.selected")].map((r) =>
    [r.children[0], r.children[1]].map((c) => c?.textContent).join("/"),
  );

/** Type `value` into a field, as React hears it. */
const type = (el: HTMLInputElement | HTMLTextAreaElement, value: string) =>
  act(async () => {
    const proto = el instanceof HTMLInputElement ? HTMLInputElement : HTMLTextAreaElement;
    Object.getOwnPropertyDescriptor(proto.prototype, "value")?.set?.call(el, value);
    el.dispatchEvent(new Event("input", { bubbles: true }));
  });
const press = (text: string) => {
  const b = [...host.querySelectorAll("button")].find((x) => x.textContent === text);
  if (b === undefined) throw new Error(`no button says ${text}`);
  return click(b);
};

let router: ReturnType<typeof createMemoryRouter>;

const thread = (id: string, status: string) => ({
  id,
  path: "a.txt",
  line: 20,
  originalLine: 20,
  resolved: false,
  outdated: false,
  resolvedBy: null,
  comments: [],
  truncated: false,
  mine: true,
  status,
  repliedBy: null,
  assessment: null,
});
/** What the inbox read of the pull request: three of the operator's threads, one answered. */
const pullRead = {
  owner: "o",
  name: "n",
  number: 1,
  title: "A pull request",
  author: "alice",
  prState: "open",
  draft: false,
  url: "https://github.com/o/n/pull/1",
  headSha: head,
  labels: [],
  ci: null,
  openedAt: null,
  updatedAt: null,
  closedAt: null,
  state: "waitingForMe",
  since: null,
  reasons: [],
  requested: null,
  assigned: false,
  lastReview: null,
  involvement: [],
  latestJob: null,
  syncedAt: null,
  dirty: false,
  error: null,
  events: [],
  threads: [thread("t1", "open"), thread("t2", "replied"), thread("t3", "resolved")],
  jobs: [],
  reReviewTriggers: [],
  truncated: false,
};
const key = (k: string, target: EventTarget = window) =>
  act(async () => void target.dispatchEvent(new KeyboardEvent("keydown", { key: k, bubbles: true })));
const tabs = () =>
  [...host.querySelectorAll(".pull-tabs a")].map(
    (a) => `${a.textContent}${a.getAttribute("aria-current") === "page" ? " *" : ""}`,
  );
const shownPanel = () =>
  [...host.querySelectorAll<HTMLElement>(".pull-tab")].findIndex((d) => !d.hidden);

async function open(at = "/jobs/j") {
  root = createRoot(host);
  router = createMemoryRouter(
    [
      { path: "/jobs/:id", element: <JobPage onUnauthorized={() => {}} /> },
      {
        path: "/pulls/:owner/:name/:number/:tab?",
        element: <PullPage onUnauthorized={() => {}} />,
      },
    ],
    { initialEntries: [at] },
  );
  act(() => root.render(<RouterProvider router={router} />));
  await settle();
}

beforeEach(async () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  window.scrollBy = vi.fn() as unknown as typeof window.scrollBy;
  window.scrollTo = vi.fn() as unknown as typeof window.scrollTo;
  vi.stubGlobal("fetch", async (url: string, init?: RequestInit) => answer(url, init));
  fileHead = head;
  saved = undefined;
  noted = undefined;
  withComments = false;
  notes = [];
  answered = undefined;
  failSaves = 0;
  actionPuts = [];
  refuseActions = 0;
  agentQueued = false;
  tookOver = undefined;
  Element.prototype.scrollIntoView = () => {};
  host = document.body.appendChild(document.createElement("div"));
  await open();
});

afterEach(() => {
  act(() => root.unmount());
  // What a test left unsaved is not offered to the next.
  sessionStorage.clear();
  host.remove();
  vi.unstubAllGlobals();
});

describe("the job page's diff", () => {
  it("expands by the file at the diff's commit", async () => {
    await click(find('button[aria-label="Show lines 1–16 of a.txt"]'));
    await settle();
    expect(host.querySelectorAll("tr.expanded")).toHaveLength(16);
  });

  it("shows nothing of the file at another commit, and says so", async () => {
    fileHead = "b".repeat(40);
    await click(find('button[aria-label="Show lines 1–16 of a.txt"]'));
    await settle();
    expect(host.querySelectorAll("tr.expanded")).toHaveLength(0);
    expect(find("[role=alert]").textContent).toContain("moved to another commit");
    expect(find<HTMLAnchorElement>("[role=alert] a").href).toBe(
      `https://github.com/o/n/blob/${head}/a.txt`,
    );
  });

  it("selects the line picked, and a range from it, on its own side", async () => {
    await click(number(20));
    expect(selected()).toEqual(["/20"]);
    await click(number(23), true);
    expect(selected()).toEqual(["/20", "/21", "21/22", "22/23"]);
    // A removed line is of the other side: the selection starts anew on it.
    await click(number(-20), true);
    expect(selected()).toEqual(["20/"]);
  });

  it("saves a comment on a removed line with its side and its old number", async () => {
    await click(number(-20));
    await type(find(".comment-form textarea"), "Used elsewhere.");
    await press("Add comment");
    await autosaved();
    expect(saved).toMatchObject({
      review: {
        comments: [
          { file: "a.txt", start_line: 20, end_line: 20, side: "LEFT", body: "Used elsewhere." },
        ],
      },
    });
  });

  it("saves an edit by itself, and again after a failure the server may get over", async () => {
    failSaves = 1;
    await click(number(20));
    await type(find(".comment-form textarea"), "Why?");
    await press("Add comment");
    await autosaved();
    expect(saved).toBeUndefined();
    expect(host.querySelector(".save-state")?.textContent).toBe("Not saved, retrying");
    expect(host.querySelector(".savebar")?.textContent).toContain("Trying again in 2 s.");
    expect([...host.querySelectorAll("button")].some((b) => b.textContent === "Save review")).toBe(
      false,
    );
    await act(async () => void (await new Promise((r) => setTimeout(r, 2200))));
    expect(saved).toMatchObject({ review: { comments: [{ body: "Why?" }] } });
    expect(host.querySelector(".save-state")?.textContent).toBe("Saved");
    expect(host.querySelector(".savebar")).toBeNull();
  });

  it("shows a review on its pull request's page, the current one at the page's own address", () => {
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
    expect(router.state.location.search).toBe("");
    expect(host.querySelector(".pull-review-line")?.textContent).toContain("Current review");
    expect(host.querySelector(".other-review")).toBeNull();
  });

  it("says that an earlier review is not the current one, and leads back to it", async () => {
    act(() => root.unmount());
    await open("/jobs/old");
    await settle();
    expect(router.state.location.search).toBe("?job=old");
    const banner = host.querySelector(".other-review");
    expect(banner?.textContent).toContain("Not the current review.");
    expect(banner?.textContent).toContain("An earlier review, of head bbbbbbbbbb");
    expect(banner?.querySelector("a")?.getAttribute("href")).toBe("/pulls/o/n/1");
  });

  it("offers the agent's queued review to be reviewed by hand, then shows the draft", async () => {
    act(() => root.unmount());
    agentQueued = true;
    await open("/pulls/o/n/1");
    await settle();
    expect(host.textContent).toContain("The agent's review of this head is queued.");
    expect(host.textContent).not.toContain("The agent is at work…");
    await press("Review by hand now");
    await settle();
    expect(tookOver).toEqual({ version: 1 });
    expect(router.state.location.search).toBe("");
    expect(host.querySelector(".pull-review-line")?.textContent).toContain("Current review");
    expect(host.textContent).not.toContain("Review by hand now");
    expect(host.textContent).toContain("The agent is at work…");
    expect(host.textContent).toContain("the platform's review, taken over");
  });

  it("shows the pull request's page in tabs, each its own address, counting what they hold", () => {
    expect(tabs()).toEqual(["Review *", "Conversation (3 · 1 unanswered)", "Reviews (0)"]);
    expect([...host.querySelectorAll(".pull-tabs a")].map((a) => a.getAttribute("href"))).toEqual(
      ["/pulls/o/n/1", "/pulls/o/n/1/conversation", "/pulls/o/n/1/reviews"],
    );
    expect(shownPanel()).toBe(0);
  });

  it("keeps the review, its edits saved, on another tab, and its scroll position on each", async () => {
    await click(number(20));
    await type(find(".comment-form textarea"), "Why?");
    await press("Add comment");
    // The tab's place, as the window scrolled to it.
    Object.defineProperty(window, "scrollY", { value: 300, configurable: true });
    act(() => void window.dispatchEvent(new Event("scroll")));
    await key("2");
    await settle();
    expect(router.state.location.pathname).toBe("/pulls/o/n/1/conversation");
    expect(tabs()[1]).toContain("*");
    expect(shownPanel()).toBe(1);
    // Saved on switching, long before it would have been by itself.
    expect(saved).toMatchObject({ review: { comments: [{ body: "Why?" }] } });
    expect(window.scrollTo).toHaveBeenLastCalledWith(0, 0);
    await key("3");
    expect(router.state.location.pathname).toBe("/pulls/o/n/1/reviews");
    expect(host.querySelector("#history-h")?.textContent).toBe("Current review: its revisions");
    act(() => void router.navigate(-2));
    await settle();
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
    expect(window.scrollTo).toHaveBeenLastCalledWith(0, 300);
    // The same review, not a new one: what was written is there.
    expect(host.querySelector(".comment-body, .comment")?.textContent ?? "").toContain("Why?");
    Object.defineProperty(window, "scrollY", { value: 0, configurable: true });
  });

  it("switches tabs by 1, 2 and 3, never while typing or with a modifier", async () => {
    await click(number(20));
    await key("2", find(".comment-form textarea"));
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
    act(() => void window.dispatchEvent(new KeyboardEvent("keydown", { key: "3", ctrlKey: true })));
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
    await key("3");
    expect(router.state.location.pathname).toBe("/pulls/o/n/1/reviews");
    await key("1");
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
  });

  it("opens an earlier review on the Review tab, and an unknown tab as the page", async () => {
    act(() => void router.navigate("/pulls/o/n/1/reviews?job=old"));
    await settle();
    expect(shownPanel()).toBe(2);
    await key("1");
    await settle();
    expect(router.state.location.search).toBe("?job=old");
    expect(host.querySelector(".other-review")?.textContent).toContain("Not the current review.");
    act(() => void router.navigate("/pulls/o/n/1/nothing"));
    await settle();
    expect(router.state.location.pathname).toBe("/pulls/o/n/1");
  });

  it("numbers the writes of the actions, and keeps one that failed in the tab", async () => {
    refuseActions = 1;
    await press("Thanks");
    await settle();
    expect(actionPuts).toHaveLength(1);
    const seq = actionPuts[0]?.seq;
    expect(typeof seq).toBe("number");
    expect(host.textContent).toContain("Kept in this tab");
    expect(sessionStorage.getItem("diff-reviewer:actions:j")).not.toBeNull();
    // A page opened again sends them again, as they were numbered.
    act(() => root.unmount());
    await open();
    expect(actionPuts).toHaveLength(2);
    expect(actionPuts[1]?.seq).toBe(seq);
    expect(sessionStorage.getItem("diff-reviewer:actions:j")).toBeNull();
    // A later change comes after it.
    await press("Remove");
    await settle();
    expect(actionPuts[2]?.seq).toBeGreaterThan(seq ?? 0);
  });

  it("follows a range typed into the form, on the selection's side", async () => {
    await click(number(-20));
    const from = find<HTMLInputElement>(".comment-form .range-fields input");
    await type(from, "18");
    expect(selected()).toEqual(["18/18", "19/19", "20/"]);
    // Old line 10 is not shown: the selection stays.
    await type(from, "10");
    expect(selected()).toEqual(["18/18", "19/19", "20/"]);
    // Line 24 is shown, but of the new side alone.
    await type(from, "18");
    await type(host.querySelectorAll<HTMLInputElement>(".comment-form .range-fields input")[1]!, "24");
    expect(selected()).toEqual(["18/18", "19/19", "20/"]);
  });

  it("drops a suggestion begun when the pick moves to a removed line", async () => {
    await click(number(20));
    await type(find(".comment-form textarea"), "Why?");
    await click(find('.comment-form input[type="checkbox"]'));
    expect(host.querySelector('textarea[aria-label="Suggested change"]')).not.toBeNull();
    await click(number(-20), true);
    expect(host.querySelector('textarea[aria-label="Suggested change"]')).toBeNull();
    await press("Add comment");
    await autosaved();
    const [c] = (saved as { review: { comments: Record<string, unknown>[] } }).review.comments;
    expect(c).toMatchObject({ side: "LEFT", start_line: 20, body: "Why?" });
    expect(c).not.toHaveProperty("suggestion");
  });

  it("anchors a note to the agent on the side picked", async () => {
    await click(number(-20));
    await type(find(".note-compose textarea"), "Look here.");
    await press("Leave the note");
    await settle();
    expect(noted).toMatchObject({
      anchor: { file: "a.txt", side: "LEFT", startLine: 20, endLine: 20 },
    });
  });

  it("jumps to a comment on a deleted file, and on the right entry of a changed type", async () => {
    act(() => root.unmount());
    withComments = true;
    await open();
    const entries = () => [...host.querySelectorAll<HTMLDetailsElement>("details.file")];
    // Each entry counts the comments it shows.
    const counts = entries().map(
      (e) => [...e.querySelectorAll("summary .tag")].filter((t) => t.textContent === "1 comment").length,
    );
    expect(counts).toEqual([0, 1, 1, 1]);
    const jump = async (text: string) => {
      await press("Collapse all");
      const row = [...host.querySelectorAll("ol.overview li")].find(
        (li) => li.querySelector(".excerpt")?.textContent === text,
      );
      await click(row?.querySelector("button.where") as HTMLElement);
      await settle();
      const at = entries().findIndex((e) => e.open);
      expect(entries().filter((e) => e.open)).toHaveLength(1);
      expect(entries()[at]?.textContent).toContain(text);
      return at;
    };
    expect(await jump("on gone")).toBe(1);
    expect(await jump("on the old run")).toBe(2);
    expect(await jump("on the new run")).toBe(3);
  });

  it("keeps a tab stop in the entry a selection is not in", async () => {
    await click(find('button.lnum[aria-label="Comment on line 1 of run (added)"]'));
    const old = host.querySelectorAll("details.file")[2];
    expect(old?.querySelectorAll('button.lnum[tabindex="0"]')).toHaveLength(1);
  });

  it("shows a note on a removed line under it, with its replies, and takes an answer", async () => {
    act(() => root.unmount());
    const note = (id: string, side: string, body: string, replies: unknown[]) => ({
      id,
      owner: "o",
      name: "n",
      prNumber: 1,
      jobId: "j",
      headSha: head,
      scope: "all",
      body,
      anchor: { file: "a.txt", side, startLine: 20, endLine: 20, code: "line 20", outdated: false },
      runJob: null,
      createdAt: "2026-01-01T00:00:00Z",
      deletedAt: null,
      reopened: false,
      replies,
    });
    const reply = {
      id: "r",
      author: "agent",
      body: "It was not used.",
      runJob: "run1",
      part: null,
      createdAt: "2026-01-02T00:00:00Z",
      unread: true,
    };
    notes = [
      note("old", "LEFT", "Why was it removed?", [reply]),
      note("new", "RIGHT", "Is this one right?", []),
    ];
    await open();
    const under = (key: number) => number(key).closest("tr")?.nextElementSibling;
    // Line 20 of each side has its own note, though the numbers are the same.
    expect(under(-20)?.className).toBe("anchor notes");
    expect(under(-20)?.textContent).toContain("Why was it removed?");
    expect(under(-20)?.textContent).toContain("It was not used.");
    expect(under(-20)?.textContent).not.toContain("Is this one right?");
    expect(under(20)?.textContent).toContain("Is this one right?");
    // The list names the side.
    expect(find(".agent-notes").textContent).toContain("a.txt, line 20 of the old version");
    await click(under(-20)?.querySelector('button[aria-label^="Answer"]') as HTMLElement);
    await type(under(-20)?.querySelector("textarea") as HTMLTextAreaElement, "It was, in b.txt.");
    const send = [...(under(-20)?.querySelectorAll("button") ?? [])].find(
      (b) => b.textContent === "Send",
    );
    await click(send as HTMLElement);
    await settle();
    expect(answered).toMatchObject({ body: "It was, in b.txt." });
  });
});

describe("a job's budget", () => {
  it("says the amount, and of what run", () => {
    expect(budgetText({ runBudget: 12, subagents: true })).toBe("$12, one run by subagents");
    expect(budgetText({ runBudget: 3, subagents: false })).toBe("$3");
    expect(budgetText({ runBudget: 2.5, subRuns: [{} as never] })).toBe("$2.50 each run");
    expect(budgetText({ runBudget: null })).toBe("the orchestra client's default");
  });
});
describe("the tabs of a pull request's page", () => {
  it("are kept moving on to another pull request, and are one page", () => {
    expect(atTab("/pulls/o/n/2", "/conversation")).toBe("/pulls/o/n/2/conversation");
    expect(atTab("/pulls/o/n/2/reviews?job=x", "/conversation")).toBe(
      "/pulls/o/n/2/conversation?job=x",
    );
    expect(atTab("/pulls/o/n/2?job=x", "")).toBe("/pulls/o/n/2?job=x");
    expect(atTab("/jobs/x", "/reviews")).toBe("/jobs/x");
    expect(pullPageOf("/pulls/o/n/2/reviews")).toBe("/pulls/o/n/2");
    expect(pullPageOf("/pulls/o/n/2")).toBe("/pulls/o/n/2");
    expect(pullPageOf("/jobs/reviews")).toBe("/jobs/reviews");
  });
});