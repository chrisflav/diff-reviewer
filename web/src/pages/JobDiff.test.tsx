// @vitest-environment jsdom
import { act } from "react-dom/test-utils";
import { createRoot, type Root } from "react-dom/client";
import { createMemoryRouter, RouterProvider } from "react-router-dom";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { JobPage } from "./Job";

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
`;

let root: Root;
let host: HTMLElement;
let fileHead: string;
let saved: unknown;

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

/** The server, as far as the page asks it; what else it asks for is not there. */
function answer(url: string, init?: RequestInit): Response {
  const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
  const path = url.split("?")[0];
  if (path === "/api/v1/jobs/j") return json(200, job);
  if (path === "/api/v1/jobs/j/diff") return json(200, { headSha: head, diff });
  if (path === "/api/v1/jobs/j/file")
    return json(200, { headSha: fileHead, path: "a.txt", text: `${after.join("\n")}\n` });
  if (path === "/api/v1/jobs/j/notes") return json(200, { items: [] });
  if (path === "/api/v1/jobs/j/review") {
    saved = JSON.parse(String(init?.body));
    return json(200, { ...job, version: 2, review: (saved as { review: unknown }).review });
  }
  return json(404, { error: "not found" });
}

const settle = () => act(async () => void (await new Promise((r) => setTimeout(r, 20))));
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

beforeEach(async () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  window.scrollBy = vi.fn() as unknown as typeof window.scrollBy;
  vi.stubGlobal("fetch", async (url: string, init?: RequestInit) => answer(url, init));
  fileHead = head;
  saved = undefined;
  host = document.body.appendChild(document.createElement("div"));
  root = createRoot(host);
  const router = createMemoryRouter(
    [{ path: "/jobs/:id", element: <JobPage onUnauthorized={() => {}} /> }],
    { initialEntries: ["/jobs/j"] },
  );
  act(() => root.render(<RouterProvider router={router} />));
  await settle();
});

afterEach(() => {
  act(() => root.unmount());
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
    const text = find<HTMLTextAreaElement>(".comment-form textarea");
    const set = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")?.set;
    await act(async () => {
      set?.call(text, "Used elsewhere.");
      text.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await click(find('.comment-form button[type="submit"]'));
    const save = [...host.querySelectorAll("button")].find((b) => b.textContent === "Save review");
    if (save === undefined) throw new Error("no way to save");
    await click(save);
    await settle();
    expect(saved).toMatchObject({
      review: {
        comments: [
          { file: "a.txt", start_line: 20, end_line: 20, side: "LEFT", body: "Used elsewhere." },
        ],
      },
    });
  });
});