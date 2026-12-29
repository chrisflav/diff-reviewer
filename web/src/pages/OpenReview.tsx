import { Navigate, useParams } from "react-router-dom";
import { reviewPath } from "../reviewNav";

/**
 * `/review/:owner/:name/:number` (0.22.0): the pull request's page, which opens the review of its
 * head, in place of this address in the history.
 */
export function OpenReviewPage() {
  const { owner = "", name = "", number = "" } = useParams();
  return <Navigate replace to={reviewPath(owner, name, Number(number))} />;
}