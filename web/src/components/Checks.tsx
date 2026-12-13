import { Fragment } from "react";
import type { SuggestionChecks } from "../api";
import { buildLines, suggestionsText } from "../checks";

/**
 * The facts of a review's build and suggestion checks, for the job's `dl.facts`: each fetch of
 * the build and what came of it, with its last lines for a failed one, and how the suggestions'
 * checks came out. The lines are the pull request's to write: shown as text.
 */
export function ChecksFacts({ checks }: { checks: SuggestionChecks }) {
  return (
    <>
      {buildLines(checks).map((l) => (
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
      <dt>Suggestions checked</dt>
      <dd>{suggestionsText(checks)}</dd>
    </>
  );
}