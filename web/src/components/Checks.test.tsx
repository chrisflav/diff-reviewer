import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { SuggestionChecks } from "../api";
import { ChecksFacts } from "./Checks";

const facts = (c: SuggestionChecks) =>
  renderToStaticMarkup(
    <dl>
      <ChecksFacts checks={c} />
    </dl>,
  );

describe("ChecksFacts", () => {
  it("shows a failed fetch with its lines as text", () => {
    const html = facts({
      builds: [
        {
          subRun: null,
          exitCode: 1,
          durationMs: 38000,
          errorClass: "dns",
          lines: ["probe: github.com does not resolve", "<img src=x onerror=alert(1)>"],
          at: "",
        },
      ],
      compiled: 0,
      failed: 0,
      couldNotCheck: 0,
    });
    expect(html).toContain("<dt>Build</dt><dd>failed: dns, after 38s");
    expect(html).toContain("&lt;img src=x onerror=alert(1)&gt;");
    expect(html).not.toContain("<img");
    expect(html).toContain("<dt>Suggestions checked</dt><dd>none</dd>");
  });

  it("shows a build not run", () => {
    const html = facts({ builds: [], compiled: 0, failed: 0, couldNotCheck: 2 });
    expect(html).toContain("<dt>Build</dt><dd>not run</dd>");
    expect(html).toContain("0 compiled, 0 failed, 2 could not check");
  });

  it("shows a person's draft only its suggestions' statuses", () => {
    const html = facts({
      builds: [],
      compiled: 0,
      failed: 0,
      couldNotCheck: 0,
      agentRan: false,
      statuses: { compiled: 2, noBuild: 1 },
    });
    expect(html).not.toContain("Build");
    expect(html).not.toContain("Suggestions checked");
    expect(html).toContain("<dt>Suggestions</dt><dd>2 compiled, 1 no build</dd>");
  });

  it("shows an agent's job the statuses, the check runs in their title", () => {
    const html = facts({
      builds: [],
      compiled: 3,
      failed: 1,
      couldNotCheck: 0,
      agentRan: true,
      statuses: { compiled: 2, failed: 1 },
    });
    expect(html).not.toContain("Suggestions checked");
    expect(html).toContain(
      '<dt>Suggestions</dt><dd title="Check runs: 3 compiled, 1 failed, 0 could not check">' +
        "2 compiled, 1 failed</dd>",
    );
  });
});