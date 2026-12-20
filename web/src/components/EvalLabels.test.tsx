import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import type { EvalResult, HumanComment } from "../api";
import { Results } from "../pages/Eval";
import { LabelFields, LabelTag, SplitButton } from "./EvalLabels";

const comment = (id: number): HumanComment => ({
  id,
  path: "A.lean",
  start_line: id,
  line: id,
  body: `<b>${id}</b>`,
});

const result = (sampleId: string, split: "dev" | "test"): EvalResult => ({
  sampleId,
  prNumber: 13,
  title: `Title of ${sampleId}`,
  reviewer: "alice",
  facets: null,
  split,
  reviewJob: null,
  judgeJob: null,
  error: null,
  judged: true,
  judgedAt: null,
  suspect: false,
  leakUnknown: false,
  leaks: [],
  aggregate: null,
  human: [
    {
      ...comment(9),
      verdict: "caught",
      agentIds: ["a1"],
      category: "api",
      severity: "nit",
      note: null,
      label: "disputed",
      labelReason: "Overruled in the thread.",
    },
  ],
  agent: [],
});

describe("LabelTag", () => {
  it("says why a comment does not count, and nothing of one that does", () => {
    expect(renderToStaticMarkup(<LabelTag label="valid" />)).toBe("");
    expect(renderToStaticMarkup(<LabelTag label={undefined} />)).toBe("");
    const html = renderToStaticMarkup(<LabelTag label="repeat" of={7} reason="<i>Same.</i>" />);
    expect(html).toContain("repeat of 7");
    expect(html).toContain("&lt;i&gt;Same.&lt;/i&gt;");
  });
});

describe("LabelFields", () => {
  const fields = (label: Parameters<typeof LabelFields>[0]["label"]) =>
    renderToStaticMarkup(
      <LabelFields comment={comment(9)} label={label} others={[comment(10)]} onChange={() => {}} />,
    );

  it("asks why of a label that takes the comment out, and what a repeat repeats", () => {
    const valid = fields({ id: 9, label: "valid", reason: "" });
    expect(valid).toContain("&lt;b&gt;9&lt;/b&gt;");
    expect(valid).not.toContain("Why");
    expect(fields({ id: 9, label: "wrong", reason: "x" })).toContain("Why");
    const repeat = fields({ id: 9, label: "repeat", reason: "x", of: 10 });
    expect(repeat).toContain("A.lean:10 (10)");
  });
});

describe("SplitButton", () => {
  it("asks for the split, none chosen, and waits for it", () => {
    const html = renderToStaticMarkup(
      <SplitButton action="Accept" what="#12" onPick={() => {}} />,
    );
    expect(html).toContain('<option value="" selected="">split…</option>');
    expect(html.match(/selected/g)).toHaveLength(1);
    expect(html).toMatch(/<button[^>]*disabled[^>]*aria-label="Accept #12"/);
  });
});

describe("Results", () => {
  const html = renderToStaticMarkup(
    <MemoryRouter>
      <Results results={[result("s-dev", "dev"), result("s-test", "test")]} />
    </MemoryRouter>,
  );

  it("keeps the test split shut, behind what reading it costs", () => {
    const at = html.indexOf('<details class="held-out">');
    expect(at).toBeGreaterThan(html.indexOf("Title of s-dev"));
    expect(html.indexOf("Title of s-test")).toBeGreaterThan(at);
    expect(html).toContain("spoils the split");
  });

  it("shows each comment's label", () => {
    expect(html).toContain("disputed");
    expect(html).toContain("Overruled in the thread.");
  });

  it("says nothing of a split when no sample is held out", () => {
    const open = renderToStaticMarkup(
      <MemoryRouter>
        <Results results={[result("s-dev", "dev")]} />
      </MemoryRouter>,
    );
    expect(open).not.toContain("held-out");
  });
});