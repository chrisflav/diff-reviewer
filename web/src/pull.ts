/*
 * A job's pull request on GitHub: its address and its labels, coloured as GitHub colours them.
 */

import type { InboxJob, PullLabel } from "./api";

/** The pull request on github.com, or null for a name that is not one. */
export function pullUrl(owner: string, name: string, prNumber: number): string | null {
  const part = /^[A-Za-z0-9._-]+$/;
  if (!part.test(owner) || !part.test(name) || owner.startsWith(".") || name.startsWith("."))
    return null;
  if (!Number.isInteger(prNumber) || prNumber < 1) return null;
  return `https://github.com/${owner}/${name}/pull/${prNumber}`;
}

/** File `path` of `owner/name` at commit `sha` on GitHub, or null when a part is not one. */
export function blobUrl(owner: string, name: string, sha: string, path: string): string | null {
  const pull = pullUrl(owner, name, 1);
  if (pull === null || !/^[0-9a-f]{7,64}$/i.test(sha)) return null;
  const parts = path.split("/");
  if (parts.some((p) => p === "" || p === "." || p === "..")) return null;
  return `https://github.com/${owner}/${name}/blob/${sha}/${parts.map(encodeURIComponent).join("/")}`;
}

/** `color` if it is six hexadecimal digits, in lower case; the server checks, and so does this. */
export function labelColor(color: string | null | undefined): string | null {
  return typeof color === "string" && /^[0-9a-fA-F]{6}$/.test(color) ? color.toLowerCase() : null;
}

/**
 * A colour's perceived lightness, from 0 to 1: its channels weighted by how bright each looks,
 * as GitHub weighs them to pick a label's text colour.
 */
export function lightness(hex: string): number {
  const c = (i: number): number => parseInt(hex.slice(i, i + 2), 16);
  return (0.2126 * c(0) + 0.7152 * c(2) + 0.0722 * c(4)) / 255;
}

/**
 * The text colour readable on a label's background: black on a light one, white on a dark one,
 * at the threshold GitHub's own labels switch at, so that a chip reads as it does there.
 */
export function labelTextColor(hex: string): "#000000" | "#ffffff" {
  return lightness(hex) > 0.453 ? "#000000" : "#ffffff";
}

/** The inline style of a label's chip; none for a label without a valid colour. */
export function labelStyle(
  label: Pick<PullLabel, "color">,
): { backgroundColor: string; color: string } | undefined {
  const c = labelColor(label.color);
  return c === null ? undefined : { backgroundColor: `#${c}`, color: labelTextColor(c) };
}

const underWay = ["pending", "queued", "running", "draft", "approved"];

/**
 * The reviews a person started on a pull request whose head is `head`, among its jobs `jobs`:
 * the one of that head still under way, which its page opens in place of starting another, and
 * those of earlier heads still under way. The platform's own reviews and agent runs are neither:
 * a person reviews the head beside them.
 */
export function ownReviews(
  jobs: InboxJob[],
  head: string | null,
): { current: InboxJob | null; earlier: InboxJob[] } {
  const mine = jobs.filter(
    (j) =>
      j.startedBy === "person" &&
      (j.runFor ?? null) === null &&
      j.kind === "review" &&
      underWay.includes(j.status),
  );
  return {
    current: mine.find((j) => head !== null && j.headSha === head) ?? null,
    earlier: mine.filter((j) => head === null || j.headSha !== head),
  };
}