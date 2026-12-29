import { useEffect, useMemo, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { placeIn, recalledNav, typing, type NavContext } from "../reviewNav";

export type Nav = {
  ctx: NavContext;
  place: NonNullable<ReturnType<typeof placeIn>>;
  /** The tab of a pull request's page the page is on, kept moving on (`/conversation`, or ""). */
  tab: string;
};

/** `to`, a pull request's page, at the tab `tab`; any other page as it is. */
export function atTab(to: string, tab: string): string {
  if (tab === "") return to;
  const m = /^(\/pulls\/[^/?#]+\/[^/?#]+\/\d+)(\/[^?#]*)?(.*)$/.exec(to);
  return m === null ? to : `${m[1]}${tab}${m[3]}`;
}

/**
 * The list the page was opened from, and where the page is in it, by the keys it knows itself by
 * (none while it does not know them yet); `j`, `k` and `u` move on, never while typing. From a
 * tab of a pull request's page (`tab`, its path's end), the next is opened at the same tab.
 */
export function useReviewNav(keys: string[] | null, tab = ""): Nav | null {
  const navigate = useNavigate();
  const [ctx] = useState(recalledNav);
  const key = keys === null ? null : keys.join("\n");
  const nav = useMemo(() => {
    if (ctx === null || key === null) return null;
    // Shown only on a page of the list: one reached otherwise has its usual way back.
    const place = placeIn(ctx, key.split("\n"));
    return place === null ? null : { ctx, place, tab };
  }, [ctx, key, tab]);
  useEffect(() => {
    if (nav === null) return;
    const onKey = (e: KeyboardEvent) => {
      if (typing(e) || e.shiftKey || e.ctrlKey || e.metaKey || e.altKey) return;
      const step = e.key === "j" ? nav.place.next : e.key === "k" ? nav.place.prev : null;
      const to =
        step !== null && step !== undefined
          ? atTab(step.to, nav.tab)
          : e.key === "u"
            ? nav.ctx.back
            : undefined;
      if (to === undefined) return;
      e.preventDefault();
      navigate(to);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [nav, navigate]);
  return nav;
}

/** Back to the list, where the page is in it, and the previous and next of it. */
export function ReviewNavBar({ nav }: { nav: Nav }) {
  const { ctx, place } = nav;
  return (
    <nav className="review-nav" aria-label="Reviews">
      <Link to={ctx.back} title="Back to the list (u)">
        ← {ctx.label}
      </Link>
      <span className="mute small-text">
        {place.index + 1} of {ctx.items.length}
      </span>
      <span className="review-steps">
        {place.prev !== null ? (
          <Link to={atTab(place.prev.to, nav.tab)} title={`${place.prev.title} (k)`} rel="prev">
            ‹ Previous
          </Link>
        ) : (
          <span className="mute">‹ Previous</span>
        )}
        {place.next !== null ? (
          <Link to={atTab(place.next.to, nav.tab)} title={`${place.next.title} (j)`} rel="next">
            Next ›
          </Link>
        ) : (
          <span className="mute">Next ›</span>
        )}
      </span>
    </nav>
  );
}