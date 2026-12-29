/**
 * Moving between reviews: the list a review was opened from (an inbox tab, the reviews list, with
 * its filters), kept in the tab's storage, so that the review page leads back to it and on to the
 * next and previous ones; and the pull request references the header's box takes. Pure functions,
 * and the storage behind two calls.
 */

/** One entry of the list: where it opens, and the keys a review page knows itself by. */
export interface NavItem {
  to: string;
  /** `pr:owner/name#n` for a pull request, `job:<id>` for a job. */
  key: string;
  title: string;
}

/** The list a review was opened from. */
export interface NavContext {
  /** What the list is, as the breadcrumb says it: "Inbox: Waiting for me". */
  label: string;
  /** Where it is, filters and all. */
  back: string;
  items: NavItem[];
}

const storageKey = "diff-reviewer:review-nav";

/** The key of a pull request. */
export function pullKey(owner: string, name: string, number: number): string {
  return `pr:${owner.toLowerCase()}/${name.toLowerCase()}#${number}`;
}

/**
 * The path of a pull request's page, which opens the review of its head (`POST /api/v1/open`):
 * the one page of a pull request and its review.
 */
export function reviewPath(owner: string, name: string, number: number): string {
  return `/pulls/${encodeURIComponent(owner)}/${encodeURIComponent(name)}/${number}`;
}

/** Keep `ctx` for the review about to be opened. */
export function rememberNav(ctx: NavContext): void {
  try {
    sessionStorage.setItem(storageKey, JSON.stringify(ctx));
  } catch {
    /* without storage there is no next or previous; nothing else is lost */
  }
}

/** The list kept, if any. */
export function recalledNav(): NavContext | null {
  try {
    const raw = sessionStorage.getItem(storageKey);
    if (raw === null) return null;
    const v = JSON.parse(raw) as NavContext;
    return typeof v.label === "string" && typeof v.back === "string" && Array.isArray(v.items)
      ? v
      : null;
  } catch {
    return null;
  }
}

/** Where the page that knows itself by `keys` is in `ctx`, and its neighbours. */
export function placeIn(
  ctx: NavContext,
  keys: string[],
): { index: number; prev: NavItem | null; next: NavItem | null } | null {
  const index = ctx.items.findIndex((i) => keys.includes(i.key));
  if (index < 0) return null;
  return {
    index,
    prev: index > 0 ? (ctx.items[index - 1] ?? null) : null,
    next: ctx.items[index + 1] ?? null,
  };
}

/** Whether a key press is someone typing, which a shortcut leaves alone. */
export function typing(
  e: Pick<KeyboardEvent, "target" | "ctrlKey" | "metaKey" | "altKey">,
): boolean {
  if (e.ctrlKey || e.metaKey || e.altKey) return true;
  const t = e.target as HTMLElement | null;
  if (t === null || typeof t.tagName !== "string") return false;
  return (
    t.tagName === "INPUT" ||
    t.tagName === "TEXTAREA" ||
    t.tagName === "SELECT" ||
    t.isContentEditable === true
  );
}

/**
 * The pull request a reference names, as the server reads it (`Server.pullOfRef`): its GitHub URL,
 * a page of it, an anchor or query after it, or `owner/repo#n`. Null when it names none.
 */
export function pullOfRef(ref: string): { owner: string; name: string; number: number } | null {
  const s = ref.trim();
  const part = /^[A-Za-z0-9._-]+$/;
  const short = /^([^/\s#]+)\/([^/\s#]+)#(\d+)$/.exec(s);
  const of = (o: string, n: string, k: string) => {
    const number = Number(k);
    if (!part.test(o) || !part.test(n) || !Number.isInteger(number) || number < 1) return null;
    return { owner: o.toLowerCase(), name: n.toLowerCase(), number };
  };
  if (short !== null) return of(short[1] ?? "", short[2] ?? "", short[3] ?? "");
  const url =
    /^(?:https?:\/\/)?(?:www\.)?github\.com\/([^/]+)\/([^/]+)\/pull\/(\d+)(?:[/?#].*)?$/.exec(s);
  return url === null ? null : of(url[1] ?? "", url[2] ?? "", url[3] ?? "");
}