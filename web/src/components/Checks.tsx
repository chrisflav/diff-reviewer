import { Fragment } from "react";
import type { SuggestionChecks } from "../api";
import { buildLines, statusesText, suggestionsText } from "../checks";

/**
 * The facts of a review's build and suggestion checks, for the job's `dl.facts`: each fetch of
 * the build and what came of it, with its last lines for a failed one, and how the suggestions'
 * checks came out, and what each suggestion's last check came to (API 1.18.0): where the job has
 * suggestion statuses, they alone, with the count of check runs in their title. The lines are the
 * pull request's to write: shown as text.
 */
export function ChecksFacts({ checks }: { checks: SuggestionChecks }) {
  // A person's draft no agent ran has no build of its own: only its suggestions' statuses.
  const ran = checks.agentRan !== false;
  const statuses = statusesText(checks);
  return (
    <>
      {ran &&
        buildLines(checks).map((l) => (
          <Fragment key={l.label}>
            <dt>{l.label}</dt>
            <dd>
              {l.text}
              {l.build !== null && l.build.lines.length > 0 && (
                <details className="build-lines">
                  <summary className="small-text">What it said</summary>
                  <pre className="data">{l.build.lines.join("\n")}</pre>
                </details>
              )}
            </dd>
          </Fragment>
        ))}
      {statuses !== null ? (
        <>
          <dt>Suggestions</dt>
          <dd title={ran ? `Check runs: ${suggestionsText(checks)}` : undefined}>{statuses}</dd>
        </>
      ) : (
        ran && (
          <>
            <dt>Suggestions checked</dt>
            <dd>{suggestionsText(checks)}</dd>
          </>
        )
      )}
    </>
  );
}