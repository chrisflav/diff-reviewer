import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { GitHubMark, LabelChips, PullRef } from "./PullRef";

const job = { owner: "leanprover-community", name: "mathlib4", prNumber: 45399 };

describe("PullRef", () => {
  it("links to the pull request in a new tab, and says so", () => {
    const html = renderToStaticMarkup(<PullRef job={job} />);
    expect(html).toContain('href="https://github.com/leanprover-community/mathlib4/pull/45399"');
    expect(html).toContain('target="_blank"');
    expect(html).toContain('rel="noopener noreferrer"');
    expect(html).toContain("leanprover-community/mathlib4#45399");
    expect(html).toContain('class="external"');
    expect(html).toContain("opens in a new tab");
  });

  it("is plain text for a name that is not GitHub's", () => {
    const html = renderToStaticMarkup(<PullRef job={{ ...job, name: "a b" }} />);
    expect(html).not.toContain("<a");
    expect(html).toContain("leanprover-community/a b#45399");
  });

  it("has a marker alone for a row that links to the job", () => {
    const html = renderToStaticMarkup(<GitHubMark job={job} />);
    expect(html).toContain('href="https://github.com/leanprover-community/mathlib4/pull/45399"');
    expect(html).toContain('rel="noopener noreferrer"');
    expect(html).toContain("↗");
  });
});

describe("LabelChips", () => {
  it("colours each label as GitHub does, with its description as a tooltip", () => {
    const html = renderToStaticMarkup(
      <LabelChips
        labels={[
          { name: "t-algebra", color: "d4c5f9", description: "Algebra" },
          { name: "awaiting-author", color: "0E8A16", description: null },
        ]}
      />,
    );
    expect(html).toContain("background-color:#d4c5f9;color:#000000");
    expect(html).toContain("background-color:#0e8a16;color:#ffffff");
    expect(html).toContain('title="Algebra"');
    expect(html.match(/title=/g)?.length).toBe(1);
  });

  it("shows names and descriptions as text, and drops a colour that is not one", () => {
    const html = renderToStaticMarkup(
      <LabelChips
        labels={[
          {
            name: "<img src=x onerror=alert(1)>",
            color: "red;background:url(x)",
            description: '"><script>alert(1)</script>',
          },
        ]}
      />,
    );
    expect(html).not.toContain("<img");
    expect(html).not.toContain("<script");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
    expect(html).not.toContain("style=");
    expect(html).not.toContain("url(x)");
  });

  it("shows nothing for no labels, or labels not read yet", () => {
    expect(renderToStaticMarkup(<LabelChips labels={[]} />)).toBe("");
    expect(renderToStaticMarkup(<LabelChips labels={null} />)).toBe("");
    expect(renderToStaticMarkup(<LabelChips labels={undefined} />)).toBe("");
  });
});