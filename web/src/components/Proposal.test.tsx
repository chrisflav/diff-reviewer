import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import type { RubricProposal, RubricProposalDiff } from "../api";
import { ProposalPull, PullLink } from "../pages/Proposals";
import { ProposalDiffView, ProposedDocumentView, Rationale, StyleNotesDiff } from "./Proposal";

const diff: RubricProposalDiff = {
  defaultRubric: { before: "No sorry.", after: "No sorry.\nNo admit." },
  typesAdded: [
    {
      name: "docs",
      description: "Only documentation.",
      rubric: "<img src=x onerror=alert(1)>",
      categories: [{ name: "typo", description: "A typo." }],
    },
  ],
  typesRemoved: ["refactor"],
  typesChanged: [
    {
      name: "feature",
      description: null,
      rubric: { before: "Check names.", after: "Check names and docstrings." },
      categoriesAdded: [{ name: "docs", description: "Missing documentation." }],
      categoriesRemoved: ["style"],
      categoriesChanged: [{ name: "naming", before: "Names.", after: "Against the convention." }],
    },
  ],
  styleNotes: { before: "", after: "Be brief." },
};

describe("ProposalDiffView", () => {
  const html = renderToStaticMarkup(<ProposalDiffView diff={diff} />);

  it("shows the default rubric as a line diff", () => {
    expect(html).toContain("Default rubric");
    expect(html).toMatch(/class="tl same">.*No sorry\./);
    expect(html).toMatch(/class="tl add">.*No admit\./);
  });

  it("lists the types added, removed and changed", () => {
    expect(html).toContain("Types added (1)");
    expect(html).toContain("Only documentation.");
    expect(html).toContain("Types removed (1)");
    expect(html).toContain("refactor");
    expect(html).toContain("Types changed (1)");
  });

  it("shows a changed type's rubric, and its categories added, removed and changed", () => {
    expect(html).toContain("Rubric of feature");
    expect(html).toMatch(/class="tl del">.*Check names\./);
    expect(html).toMatch(/class="tl add">.*Check names and docstrings\./);
    expect(html).toContain("Categories added");
    expect(html).toContain("Missing documentation.");
    expect(html).toContain("Categories removed");
    expect(html).toContain("style");
    expect(html).toContain("Category naming of feature");
    expect(html).toContain("Against the convention.");
    // A text that did not change says nothing.
    expect(html).not.toContain("Description of feature");
  });

  it("shows what it is given as text", () => {
    expect(html).not.toContain("<img");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
  });

  it("shows fan-out turned on or off, for the document and for a type", () => {
    const flips = renderToStaticMarkup(
      <ProposalDiffView
        diff={{
          defaultRubric: null,
          fanout: { before: false, after: true },
          typesAdded: [],
          typesRemoved: [],
          typesChanged: [
            {
              name: "feature",
              description: null,
              rubric: null,
              fanout: { before: true, after: false },
              categoriesAdded: [],
              categoriesRemoved: [],
              categoriesChanged: [],
            },
          ],
          styleNotes: null,
        }}
      />,
    );
    expect(flips).not.toContain("changes nothing of the rubric");
    expect(flips).toContain("Fan-out of every review");
    expect(flips).toMatch(/diff-removed">off<.*diff-added">on</);
    expect(flips).toContain("Fan-out of feature");
    expect(flips).toMatch(/Fan-out of feature<\/h5>.*diff-removed">on<.*diff-added">off</);
    expect(html).not.toContain("Fan-out");
  });

  it("says when the rubric is unchanged", () => {
    const none = renderToStaticMarkup(
      <ProposalDiffView
        diff={{
          defaultRubric: null,
          typesAdded: [],
          typesRemoved: [],
          typesChanged: [],
          styleNotes: null,
        }}
      />,
    );
    expect(none).toContain("changes nothing of the rubric");
  });

  it("shows the style notes as a diff, or that they are the same", () => {
    expect(renderToStaticMarkup(<StyleNotesDiff change={diff.styleNotes} />)).toMatch(
      /class="tl add">.*Be brief\./,
    );
    expect(renderToStaticMarkup(<StyleNotesDiff change={null} />)).toContain("say what the notes");
  });
});

describe("ProposedDocumentView", () => {
  it("shows the whole document, as text, when there is no diff", () => {
    const html = renderToStaticMarkup(
      <ProposedDocumentView doc={{ defaultRubric: "No sorry.", prTypes: diff.typesAdded }} />,
    );
    expect(html).toContain("No sorry.");
    expect(html).toContain("Types (1)");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
    expect(html).not.toContain("diff-added");
  });
});

describe("Rationale", () => {
  const hostile = [
    "# Why <script>alert('h')</script>",
    "",
    "<script>alert(1)</script>",
    "",
    'An image: <img src=x onerror="alert(2)">',
    "",
    "A [link](javascript:alert(3)) and [another](https://example.com).",
    "",
    "- **bold <b>not bold</b>**",
    "- `<code>`",
    "",
    "```html",
    "<iframe src=javascript:alert(4)></iframe>",
    "```",
  ].join("\n");
  const html = renderToStaticMarkup(<Rationale text={hostile} />);

  it("makes no element of what the agent wrote", () => {
    expect(html).not.toMatch(/<script/i);
    expect(html).not.toMatch(/<img/i);
    expect(html).not.toMatch(/<iframe/i);
    expect(html).not.toMatch(/<b>/);
    // No tag has an event handler: what reads like one is inside the text.
    expect(html).not.toMatch(/<[^>]*\son\w+=/i);
  });

  it("makes no link, of javascript: or anything else", () => {
    expect(html).not.toMatch(/<a\b/);
    expect(html).not.toMatch(/href=/);
    expect(html).toContain("link");
    expect(html).toContain("(javascript:alert(3))");
    expect(html).toContain("(https://example.com)");
  });

  it("shows the markup as escaped text", () => {
    expect(html).toContain("&lt;script&gt;alert(1)&lt;/script&gt;");
    expect(html).toContain("&lt;img src=x onerror=&quot;alert(2)&quot;&gt;");
    expect(html).toContain("&lt;iframe src=javascript:alert(4)&gt;&lt;/iframe&gt;");
  });

  it("keeps the subset it reads", () => {
    expect(html).toMatch(/<h4>Why /);
    expect(html).toContain("<strong>bold &lt;b&gt;not bold&lt;/b&gt;</strong>");
    expect(html).toContain("<code>&lt;code&gt;</code>");
    expect(html).toMatch(/<pre class="code-block data"><code>&lt;iframe/);
  });
});

describe("ProposalPull", () => {
  const p: RubricProposal = {
    id: "p1",
    owner: "o",
    name: "n",
    jobId: "j1",
    status: "pending",
    baseSha: "1111111111111111111111111111111111111111",
    currentSha: "1111111111111111111111111111111111111111",
    rationale: "",
    proposesStyleNotes: true,
    createdAt: "t",
    decidedAt: null,
    branch: "proposals/o/n/p1",
    pullRequest: {
      number: 12,
      url: "https://github.com/chrisflav/review-rubrics/pull/12",
      state: "open",
    },
    prError: null,
    mergeSha: null,
  };
  // The links are the router's: rendered inside one.
  const render = (q: RubricProposal) =>
    renderToStaticMarkup(
      <MemoryRouter>
        <ProposalPull p={q} />
      </MemoryRouter>,
    );

  it("links its pull request, and names its branch and base", () => {
    const html = render(p);
    expect(html).toContain('href="https://github.com/chrisflav/review-rubrics/pull/12"');
    expect(html).toContain("#12");
    expect(html).toContain("open");
    expect(html).toContain("proposals/o/n/p1");
    expect(html).toContain('href="/repos/o/n/rubric?sha=1111111111111111111111111111111111111111"');
    expect(html).toContain(">1111111<");
    // It is decided on GitHub: nothing here accepts or rejects it.
    expect(html).not.toMatch(/<button/);
  });

  it("says why the pull request could not be opened yet", () => {
    const html = render({ ...p, pullRequest: null, prError: "GitHub answered 403" });
    expect(html).toContain("could not be opened yet");
    expect(html).toContain("GitHub answered 403");
  });

  it("shows the commit a merged one made", () => {
    const merged = {
      ...p,
      status: "accepted",
      pullRequest: { ...p.pullRequest!, state: "merged" },
      mergeSha: "2222222222222222222222222222222222222222",
    };
    const html = render(merged);
    expect(html).toContain("Merged as");
    expect(html).toContain(">2222222<");
    expect(html).toContain("the proposal is accepted");
  });

  it("never links a pull request address that is not GitHub's", () => {
    const pullRequest = { number: 3, url: "javascript:alert(1)", state: "open" };
    const html = renderToStaticMarkup(<PullLink p={{ pullRequest, prError: null }} />);
    expect(html).not.toContain("href");
    expect(html).toContain("#3");
  });
});
describe("ProposalDiffView of concern notes", () => {
  const withNotes: RubricProposalDiff = {
    defaultRubric: null,
    typesAdded: [
      {
        name: "golf",
        description: "Shorter proofs.",
        rubric: "",
        categories: [],
        concerns: [
          { name: "proofs", note: "Shorter is not the goal." },
          { name: "scope", note: "" },
        ],
      },
    ],
    typesRemoved: [],
    typesChanged: [
      {
        name: "feature",
        description: null,
        rubric: null,
        categoriesAdded: [],
        categoriesRemoved: [],
        categoriesChanged: [],
        concerns: {
          before: [{ name: "naming", note: "Check every name." }],
          after: [{ name: "naming", note: "Check every new name." }],
        },
      },
    ],
    styleNotes: null,
  };
  const html = renderToStaticMarkup(<ProposalDiffView diff={withNotes} />);

  it("shows a changed note before and after", () => {
    expect(html).toContain("What feature adds to naming");
    expect(html).toMatch(/class="tl del">.*Check every name\./);
    expect(html).toMatch(/class="tl add">.*Check every new name\./);
  });

  it("shows an added type's notes", () => {
    expect(html).toContain("For proofs");
    expect(html).toContain("Shorter is not the goal.");
    expect(html).not.toContain("For scope");
  });
});
