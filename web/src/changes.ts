/*
 * "Changes since your last review": what the page says around the interdiff the server sends.
 */

import type { ChangedFileNote, PullChanges } from "./api";

/** GitHub's comparison of two commits of `owner/name`, or null for names that are not GitHub's. */
export function compareUrl(owner: string, name: string, base: string, head: string): string | null {
  const part = /^[A-Za-z0-9._-]+$/;
  const sha = /^[0-9a-f]{7,64}$/;
  if (!part.test(owner) || !part.test(name) || owner.startsWith(".") || name.startsWith("."))
    return null;
  if (!sha.test(base) || !sha.test(head)) return null;
  return `https://github.com/${owner}/${name}/compare/${base}...${head}`;
}

/** The line under the heading: how the head stands to the commit reviewed. */
export function changesSummary(c: PullChanges): string {
  if (c.status === "identical") return "no change";
  const n = c.commits.length;
  const commits = `${n} commit${n === 1 ? "" : "s"} of the pull request`;
  if (c.baseMoved === "merged") return `${commits}, and the base branch merged in`;
  if (c.baseMoved === "rebased") return `rebased onto a newer base; ${commits}`;
  if (c.status === "diverged") return `force-pushed; ${commits}`;
  return commits;
}

/** What the page says above the diff when the pull request's base moved since the review. */
export function baseMovedText(c: PullChanges): string | null {
  const how =
    c.baseMoved === "merged"
      ? "The base branch was merged into the pull request since your review."
      : c.baseMoved === "rebased"
        ? "The pull request was rebased onto a newer base since your review."
        : null;
  if (how === null) return null;
  return `${how} What the base branch changed is left out: the diff is the pull request's own \
change now against its change at your review.`;
}

/** Files not shown, or shown with something to know, in the order the server gave them. */
export function notesByKind(c: PullChanges): {
  shown: ChangedFileNote[];
  hidden: ChangedFileNote[];
} {
  const files = c.files ?? [];
  const isShown = (f: ChangedFileNote) => f.kind === "baseToo" || f.kind === "mode";
  return {
    shown: files.filter(isShown),
    hidden: files.filter((f) => !isShown(f)),
  };
}

/** Whether there is nothing to show at all: no diff, no file named, nothing too large. */
export function nothingChanged(c: PullChanges): boolean {
  return c.diff === "" && (c.files ?? []).length === 0 && (c.tooLarge ?? null) === null;
}
