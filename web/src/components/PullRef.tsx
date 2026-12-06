import type { Job, PullLabel } from "../api";
import { labelStyle, pullUrl } from "../pull";

/**
 * `owner/name#N`, linked to the pull request on GitHub in a new tab, with a marker saying the
 * link leaves the platform. Plain text for a name that is not GitHub's.
 */
export function PullRef({ job }: { job: Pick<Job, "owner" | "name" | "prNumber"> }) {
  const text = `${job.owner}/${job.name}#${job.prNumber}`;
  const url = pullUrl(job.owner, job.name, job.prNumber);
  if (url === null) return <>{text}</>;
  return (
    <a className="pull-ref" href={url} target="_blank" rel="noopener noreferrer">
      {text}
      <span className="external" aria-hidden="true">
        ↗
      </span>
      <span className="sr-only"> (on GitHub, opens in a new tab)</span>
    </a>
  );
}

/**
 * The marker alone, linked to the pull request on GitHub: for a row whose `owner/name#N` already
 * links to the job.
 */
export function GitHubMark({ job }: { job: Pick<Job, "owner" | "name" | "prNumber"> }) {
  const url = pullUrl(job.owner, job.name, job.prNumber);
  if (url === null) return null;
  return (
    <a
      className="external-mark"
      href={url}
      target="_blank"
      rel="noopener noreferrer"
      title="On GitHub"
      aria-label={`${job.owner}/${job.name}#${job.prNumber} on GitHub (opens in a new tab)`}
    >
      ↗
    </a>
  );
}

/**
 * A pull request's labels, as GitHub colours them, each with its description as a tooltip. Their
 * names and descriptions are anyone's with triage rights: rendered as text only.
 */
export function LabelChips({ labels }: { labels: PullLabel[] | null | undefined }) {
  if (labels === null || labels === undefined || labels.length === 0) return null;
  return (
    <ul className="pr-labels" aria-label="Labels on GitHub">
      {labels.map((l, i) => (
        <li
          key={`${i}-${l.name}`}
          className="pr-label"
          style={labelStyle(l)}
          title={l.description ?? undefined}
        >
          {l.name}
        </li>
      ))}
    </ul>
  );
}