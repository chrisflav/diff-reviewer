import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import type { AgentNote, Job } from "../api";
import { NoteCard, NoteForm, RunPanel } from "./AgentPanel";

const job: Job = {
  id: "j",
  owner: "o",
  name: "n",
  prNumber: 1,
  headSha: "aaaa",
  status: "draft",
  queueEntry: null,
  review: null,
  reviewError: null,
  version: 3,
  createdAt: "",
  updatedAt: "",
  baseSha: null,
  title: null,
  prBody: null,
  error: null,
  prType: null,
  attempts: 0,
  postStartedAt: null,
  postedUrl: null,
  postNote: null,
  postedReview: null,
  rubricSha: null,
  rubricVersion: null,
  directPosts: 0,
  postDirect: false,
  kind: "review",
  agentRuns: [],
};

const panel = (j: Job, dirty = false) =>
  renderToStaticMarkup(
    <MemoryRouter>
      <RunPanel job={j} dirty={dirty} busy={false} onStart={() => {}} />
    </MemoryRouter>,
  );

const run = (status: string, error: string | null = null) => ({
  id: `r-${status}`,
  status,
  headSha: "aaaa",
  error,
  attempts: 1,
  queueEntry: null,
  createdAt: "",
  updatedAt: "2026-01-01T00:00:00Z",
});

describe("RunPanel", () => {
  it("offers a first run on a draft", () => {
    const html = panel(job);
    expect(html).toContain(">Run the agent<");
    expect(html).not.toContain("disabled");
  });

  it("shows a run under way, and a failed one with its error", () => {
    const busy = panel({ ...job, agentRuns: [run("running")] });
    expect(busy).toContain("The agent is at work…");
    expect(busy).toContain("disabled");
    const failed = panel({ ...job, agentRuns: [run("failed", "the task ended")] });
    expect(failed).toContain(">Run the agent again<");
    expect(failed).toContain("the task ended");
  });

  it("says why it cannot run", () => {
    expect(panel(job, true)).toContain("Not now: save or discard your edits first.");
  });
});

describe("NoteCard", () => {
  const note: AgentNote = {
    id: "n1",
    owner: "o",
    name: "n",
    prNumber: 1,
    jobId: "j",
    headSha: "aaaa",
    scope: "all",
    body: "<b>Look</b> at the proof.",
    anchor: {
      file: "A.lean",
      side: "RIGHT",
      startLine: 2,
      endLine: 3,
      code: "def y := 3",
      outdated: true,
    },
    runJob: null,
    createdAt: "",
    deletedAt: null,
  };

  it("is marked as a note, with its anchor, as text", () => {
    const html = renderToStaticMarkup(<NoteCard note={note} onDelete={() => {}} />);
    expect(html).toContain("note to the agent");
    expect(html).toContain("A.lean, lines 2–3");
    expect(html).toContain("outdated");
    expect(html).toContain("&lt;b&gt;Look&lt;/b&gt;");
    expect(html).toContain(">Delete<");
  });

  it("a note given to a run is not deleted", () => {
    const html = renderToStaticMarkup(
      <NoteCard note={{ ...note, scope: "run", runJob: "r1" }} onDelete={() => {}} />,
    );
    expect(html).toContain("given to run r1");
    expect(html).not.toContain(">Delete<");
  });

  it("a note given to a run that ended without a review may be deleted", () => {
    const html = renderToStaticMarkup(
      <NoteCard
        note={{ ...note, scope: "run", runJob: "r1" }}
        onDelete={() => {}}
        endedRuns={["r1"]}
      />,
    );
    expect(html).toContain(">Delete<");
  });

  it("says when whether its lines changed could not be checked", () => {
    const unread = { ...note, anchor: { ...note.anchor!, outdated: null } };
    const other = renderToStaticMarkup(<NoteCard note={unread} ownHead={false} />);
    expect(other).toContain("couldn&#x27;t check");
    expect(other).not.toContain(">outdated<");
    expect(renderToStaticMarkup(<NoteCard note={unread} />)).not.toContain("check");
  });
});

describe("NoteForm", () => {
  const form = (runScope: boolean) =>
    renderToStaticMarkup(
      <NoteForm anchor={null} busy={false} onSubmit={async () => true} runScope={runScope} />,
    );

  it("groups its scopes, and names the next run as the one you start", () => {
    const html = form(true);
    const names = [...html.matchAll(/type="radio" name="([^"]+)"/g)].map((m) => m[1]);
    expect(names.length).toBe(2);
    expect(new Set(names).size).toBe(1);
    expect(html).toContain("the next agent run you start");
  });

  it("offers no note for the next run where none is started", () => {
    const html = form(false);
    expect(html).not.toContain("the next agent run");
    expect(html).toContain('checked="" value="all"');
  });
});