import type { ReactNode } from "react";
import type { InboxPull, PullLabel } from "../api";
import { ciOf } from "../inbox";
import { LabelChips, PullRef } from "./PullRef";

/** What the header says of a pull request, from its review job or from the inbox. */
export interface HeaderPull {
  owner: string;
  name: string;
  number: number;
  title: string | null;
  labels: PullLabel[] | null;
  prBody?: string | null;
  headSha: string | null;
}

export const inboxStateText: Record<string, string> = {
  waitingForMe: "Waiting for you",
  requested: "Your review is requested",
  assigned: "Assigned to you",
  mentioned: "You were mentioned",
  waitingOnAuthor: "Waiting on the author",
  approved: "You approved it",
  merged: "Merged",
  closed: "Closed",
  none: "Not yours to act on",
};

/**
 * The one header of a pull request's page: the way back (`crumbs`), its title, `owner/name#n`
 * linked to GitHub, its state there as the inbox read it (`gh`, when it did), its head and labels,
 * and what the review shown is (`review`). The same whichever review of it is shown.
 */
export function PullHeader({
  pull,
  gh,
  crumbs,
  review,
}: {
  pull: HeaderPull;
  gh: InboxPull | null;
  crumbs: ReactNode;
  review?: ReactNode;
}) {
  const title = gh?.title ?? pull.title;
  const head = gh?.headSha ?? pull.headSha;
  const labels = gh?.labels ?? pull.labels;
  const ci = gh === null ? null : ciOf(gh.ci);
  const body = pull.prBody ?? null;
  return (
    <header className="pull-header">
      <div className="crumbs">{crumbs}</div>
      <h1 className="pull-title">{title ?? `${pull.owner}/${pull.name}#${pull.number}`}</h1>
      <p className="pull-ref-line">
        <PullRef job={{ owner: pull.owner, name: pull.name, prNumber: pull.number }} />
        {gh !== null && (
          <>
            {" · "}
            {gh.prState}
            {gh.draft && ", draft"} · by <span className="data">{gh.author}</span>
            {ci !== null && (
              <>
                {" · checks "}
                <span className={`ci ci-${ci.tone}`}>{ci.text}</span>
              </>
            )}
          </>
        )}
        {head !== null && (
          <>
            {" · head "}
            <span className="data" title={head}>
              {head.slice(0, 10)}
            </span>
          </>
        )}
      </p>
      <LabelChips labels={labels} />
      {gh !== null && gh.state !== "none" && (
        <p className="pull-state small-text">
          <span className={`inbox-state st-${gh.state}`}>
            {inboxStateText[gh.state] ?? gh.state}
          </span>
          {gh.reasons[0] !== undefined && <span className="mute"> — {gh.reasons[0].text}</span>}
        </p>
      )}
      {body !== null && body.trim() !== "" && (
        <details className="pr-body">
          <summary>The pull request's description</summary>
          <p className="body">{body}</p>
        </details>
      )}
      {review !== undefined && <p className="pull-review-line">{review}</p>}
      <p className="pull-jump small-text">
        <a href="#review-h">The review</a> · <a href="#github-h">On GitHub: your comments, the
        changes since your last review, the timeline ↓</a>
      </p>
    </header>
  );
}