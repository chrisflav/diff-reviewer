import { useEffect, useMemo, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { placeIn, recalledNav, typing, type NavContext } from "../reviewNav";

export type Nav = { ctx: NavContext; place: NonNullable<ReturnType<typeof placeIn>> };

/**
 * The list the page was opened from, and where the page is in it, by the keys it knows itself by
 * (none while it does not know them yet); `j`, `k` and `u` move on, never while typing.
 */
export function useReviewNav(keys: string[] | null): Nav | null {
  const navigate = useNavigate();
  const [ctx] = useState(recalledNav);
  const key = keys === null ? null : keys.join("\n");
  const nav = useMemo(() => {
    if (ctx === null || key === null) return null;
    // Shown only on a page of the list: one reached otherwise has its usual way back.
    const place = placeIn(ctx, key.split("\n"));
    return place === null ? null : { ctx, place };
  }, [ctx, key]);
  useEffect(() => {
    if (nav === null) return;
    const onKey = (e: KeyboardEvent) => {
      if (typing(e) || e.shiftKey || e.ctrlKey || e.metaKey || e.altKey) return;
      const to =
        e.key === "j"
          ? nav.place.next?.to
          : e.key === "k"
            ? nav.place.prev?.to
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
          <Link to={place.prev.to} title={`${place.prev.title} (k)`} rel="prev">
            ‹ Previous
          </Link>
        ) : (
          <span className="mute">‹ Previous</span>
        )}
        {place.next !== null ? (
          <Link to={place.next.to} title={`${place.next.title} (j)`} rel="next">
            Next ›
          </Link>
        ) : (
          <span className="mute">Next ›</span>
        )}
      </span>
    </nav>
  );
}