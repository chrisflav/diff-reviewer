import { useEffect, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import { api, ApiError, UnauthorizedError } from "../api";
import { pullPath } from "./Inbox";

/**
 * `/review/:owner/:name/:number`: the review of a pull request's head, opened at once — the one
 * there is, or an empty draft (`POST /api/v1/open`) — in place of this page in the history.
 */
export function OpenReviewPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const { owner = "", name = "", number = "" } = useParams();
  const navigate = useNavigate();
  const [problem, setProblem] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    api
      .open(`${owner}/${name}#${number}`)
      .then((job) => {
        if (live) navigate(`/jobs/${encodeURIComponent(job.id)}`, { replace: true });
      })
      .catch((e: unknown) => {
        if (!live) return;
        if (e instanceof UnauthorizedError) return onUnauthorized();
        setProblem(e instanceof ApiError ? e.message : String(e));
      });
    return () => {
      live = false;
    };
  }, [owner, name, number, navigate, onUnauthorized]);
  if (problem === null) return <p className="mute">Opening the review…</p>;
  return (
    <>
      <p className="error">{problem}</p>
      <p>
        <Link to={pullPath(owner, name, Number(number))}>
          {owner}/{name}#{number}: its reviews and history
        </Link>
      </p>
    </>
  );
}