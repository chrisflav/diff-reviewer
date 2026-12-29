import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import { noteFree, reviewed, unreadNotes, unreadReplies } from "../agentRuns";
import type { AgentNote, Job, NoteReply } from "../api";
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
    expect(html).toContain(">Start an agent review<");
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

describe("a note's thread", () => {
  const reply = (more: Partial<NoteReply>): NoteReply => ({
    id: "1",
    author: "agent",
    body: "It holds.",
    runJob: "r1",
    part: null,
    createdAt: "2026-01-02T00:00:00Z",
    unread: false,
    ...more,
  });
  const note: AgentNote = {
    id: "n",
    owner: "o",
    name: "n",
    prNumber: 1,
    jobId: "j",
    headSha: "aaaa",
    scope: "run",
    body: "Does it hold?",
    anchor: null,
    runJob: "r1",
    createdAt: "",
    deletedAt: null,
    replies: [
      reply({ body: "<b>It</b> holds.", part: "naming", unread: true }),
      reply({ id: "2", author: "operator", body: "Sure?", runJob: null }),
      reply({ id: "3", part: "general" }),
    ],
  };
  const card = (n: AgentNote, answer = true) =>
    renderToStaticMarkup(
      <MemoryRouter>
        <NoteCard
          note={n}
          jobId="j"
          {...(answer ? { onAnswer: () => Promise.resolve(null) } : {})}
        />
      </MemoryRouter>,
    );

  it("shows each reply with who it is of, as text, and marks the new one", () => {
    const html = card(note);
    expect(html).toContain("the agent on naming");
    expect(html).toContain("the agent, general review");
    expect(html).toContain("&lt;b&gt;It&lt;/b&gt; holds.");
    expect(html).toContain('href="/jobs/r1"');
    expect(html.match(/>new</g)).toHaveLength(1);
    expect(html).toContain('aria-label="Answer under the note “Does it hold?”"');
    expect(html).toContain(">Answer<");
  });

  it("takes no answer where none may be given", () => {
    expect(card(note, false)).not.toContain(">Answer<");
    expect(card({ ...note, deletedAt: "x" })).not.toContain(">Answer<");
    expect(card({ ...note, replies: [] })).not.toContain(">Answer<");
  });

  it("says an answered note is for the next run", () => {
    expect(card({ ...note, reopened: true })).toContain("answered: for the next agent run");
    expect(noteFree({ ...note, reopened: true }, [])).toBe(true);
    expect(unreadReplies([note])).toEqual(["1"]);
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

  const agents: AgentNote = {
    ...note,
    anchor: { ...note.anchor!, outdated: false },
    author: "agent",
    authorRun: "r1",
    part: "correctness",
    unread: true,
  };
  const agentCard = (n: AgentNote) =>
    renderToStaticMarkup(
      <MemoryRouter>
        <NoteCard
          note={n}
          jobId="j"
          onDelete={() => {}}
          onPromote={() => {}}
          onAnswer={() => Promise.resolve(null)}
        />
      </MemoryRouter>,
    );

  it("marks an agent's note, its part and its run, new until seen", () => {
    const html = agentCard(agents);
    expect(html).toContain("note from the agent on correctness");
    expect(html).toContain(">new<");
    expect(html).toContain('href="/jobs/r1"');
    expect(html).toContain("&lt;b&gt;Look&lt;/b&gt;");
    expect(unreadNotes([agents, note])).toEqual(["n1"]);
    expect(agentCard({ ...agents, unread: false })).not.toContain(">new<");
  });

  it("an agent's note is answered, resolved, or made part of the draft", () => {
    const html = agentCard(agents);
    expect(html).toContain(">Answer<");
    expect(html).toContain(">Resolve<");
    expect(html).toContain(">Make it a comment<");
    expect(html).toContain(">Add to the summary<");
    const moved = agentCard({ ...agents, anchor: { ...agents.anchor!, outdated: true } });
    expect(moved).not.toContain(">Make it a comment<");
    expect(moved).toContain(">Add to the summary<");
    expect(agentCard({ ...agents, anchor: null })).not.toContain(">Make it a comment<");
  });

  it("is made part of a review only once there is one", () => {
    expect(["draft", "approved", "rejected"].every(reviewed)).toBe(true);
    expect(["pending", "queued", "running", "posted", "stale"].some(reviewed)).toBe(false);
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