import { Link } from "react-router-dom";
import type { AgentReview } from "../api";
import { agentComments, agentVerdict } from "../inbox";

/**
 * What the agent made of a pull request's latest version, in words, linking to the job to act on:
 * for an agent run, the one it ran for. Nothing where no agent reviewed it.
 */
export function AgentVerdict({ review }: { review: AgentReview | null | undefined }) {
  const v = review == null ? null : agentVerdict(review);
  if (review == null || v === null) return null;
  const comments = agentComments(review);
  return (
    <Link
      className={`tag verdict v-${v.tone}`}
      to={`/jobs/${encodeURIComponent(review.runFor ?? review.jobId)}`}
    >
      {v.text}
      {comments !== "" && <span className="mute"> · {comments}</span>}
    </Link>
  );
}