import { Link } from "react-router-dom";
import { githubLink, type AgentReview, type SinceDraft } from "../api";
import { agentComments, agentVerdict, sinceDraftParts } from "../inbox";

/**
 * What the agent made of a pull request's latest version, in words, linking to the job to act on:
 * for an agent run, the one it ran for. Nothing where no agent reviewed it.
 */
export function AgentVerdict({
  review,
  pullUrlOf = null,
}: {
  review: AgentReview | null | undefined;
  /** The pull request on GitHub, for a link where an event has none of its own. */
  pullUrlOf?: string | null;
}) {
  const v = review == null ? null : agentVerdict(review);
  if (review == null || v === null) return null;
  const comments = agentComments(review);
  return (
    <>
      <Link
        className={`tag verdict v-${v.tone}`}
        to={`/jobs/${encodeURIComponent(review.runFor ?? review.jobId)}`}
      >
        {v.text}
        {comments !== "" && <span className="mute"> · {comments}</span>}
      </Link>
      <SinceDraftLine events={review.sinceDraft} url={pullUrlOf} />
    </>
  );
}

/**
 * What happened on the pull request since the agent's review began, linked to where it
 * happened: what the agent did not see. Nothing when nothing did.
 */
export function SinceDraftLine({
  events,
  url,
}: {
  events: SinceDraft[] | undefined;
  url: string | null;
}) {
  const parts = sinceDraftParts(events);
  if (parts.length === 0) return null;
  const href = githubLink(events?.find((e) => e.url !== null)?.url ?? url);
  return (
    <p className="since-draft small-text">
      Since the review began:{" "}
      {parts.map((p, i) => (
        <span key={i}>
          {i > 0 && "; "}
          {p.label !== null && (
            <>
              <code>{p.label}</code>{" "}
            </>
          )}
          {p.text}
        </span>
      ))}
      {href !== null && (
        <>
          {" "}
          <a href={href} target="_blank" rel="noopener noreferrer">
            on GitHub
          </a>
        </>
      )}
    </p>
  );
}