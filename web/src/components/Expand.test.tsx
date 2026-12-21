// @vitest-environment jsdom
import { act } from "react-dom/test-utils";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { parseDiff, type DiffFile } from "../diff";
import { placeComments, toLocal } from "../review";
import type { Selection } from "../selection";
import type { CommentActions } from "./Comments";
import { DiffView } from "./DiffView";
import { NOT_IN_DIFF, type FileSource } from "./Expand";

const actions: CommentActions = {
  add: () => {},
  update: () => {},
  remove: () => {},
  cancelSelection: () => {},
};

const before = Array.from({ length: 100 }, (_, i) => `line ${i + 1}`);
const after = before.map((l, i) => (i === 29 || i === 69 ? `${l} changed` : l));
const hunk = (at: number) =>
  [
    `@@ -${at - 3},7 +${at - 3},7 @@ fn${at}`,
    ...before.slice(at - 4, at - 1).map((l) => ` ${l}`),
    `-${before[at - 1]}`,
    `+${after[at - 1]}`,
    ...before.slice(at, at + 3).map((l) => ` ${l}`),
  ].join("\n");
// No language, so that no highlighter is asked for.
const files = parseDiff(`diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
${hunk(30)}
${hunk(70)}
diff --git a/new.txt b/new.txt
new file mode 100644
--- /dev/null
+++ b/new.txt
@@ -0,0 +1 @@
+new
`);

let root: Root;
let host: HTMLElement;
let onSelect: ReturnType<typeof vi.fn>;

function draw(
  source: FileSource | undefined,
  selection: Selection | null = null,
  shown: DiffFile[] = files,
) {
  const review = toLocal({
    decision: "comment",
    body: "",
    comments: [{ file: "a.txt", start_line: 28, end_line: 30, body: "the comment" }],
  });
  act(() =>
    root.render(
      <DiffView
        files={shown}
        placement={placeComments(shown, review.comments)}
        editable
        canAdd
        selection={selection}
        onSelect={onSelect}
        onRangeChange={() => {}}
        actions={actions}
        suggestionSeed={() => null}
        source={source}
      />,
    ),
  );
}

function sourceOf(load: FileSource["load"]) {
  const asked = vi.fn(load);
  return { asked, source: { load: asked, url: (p: string) => `https://github.com/o/n/${p}` } };
}

const good = () => sourceOf(async () => `${after.join("\n")}\n`);

const button = (name: string) =>
  host.querySelector<HTMLButtonElement>(`button[aria-label="${name}"]`);

async function press(name: string) {
  const b = button(name);
  if (b === null) throw new Error(`no button ${name}`);
  b.focus();
  await act(async () => b.click());
}

/** The numbers drawn of each line of the first file, on its old side and its new, in order. */
function columns(): string[] {
  const rows = host.querySelectorAll("table.lines > tbody > tr.ln");
  return [...rows].map((r) => `${r.children[0]?.textContent}/${r.children[1]?.textContent}`);
}

/**
 * Lay the first file's rows out one under another, each `ROW` high, as a browser would: jsdom has
 * no layout. Scrolling is recorded, not done.
 */
const ROW = 17;
function layOut() {
  vi.spyOn(Element.prototype, "getBoundingClientRect").mockImplementation(function (this: Element) {
    const rows = [...(host.querySelector("table.lines > tbody")?.children ?? [])];
    return { top: rows.indexOf(this) * ROW } as DOMRect;
  });
}

/** The new-side numbers drawn of the first file, in order. */
function numbers(): number[] {
  const table = host.querySelector("table.lines");
  return [...(table?.querySelectorAll(":scope > tbody > tr.ln") ?? [])].flatMap((r) => {
    const t = r.children[1]?.textContent ?? "";
    return t === "" ? [] : [Number(t)];
  });
}

const range = (a: number, b: number) => Array.from({ length: b - a + 1 }, (_, i) => a + i);
const headers = () =>
  [...host.querySelectorAll("details:first-of-type tr.hunk")].map((r) => r.lastElementChild?.textContent);

beforeEach(() => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  window.scrollBy = vi.fn() as unknown as typeof window.scrollBy;
  host = document.body.appendChild(document.createElement("div"));
  root = createRoot(host);
  onSelect = vi.fn();
});

afterEach(() => {
  vi.restoreAllMocks();
  act(() => root.unmount());
  host.remove();
});

describe("expanding a file", () => {
  it("asks for the file at the first step, and once", async () => {
    const { asked, source } = good();
    draw(source);
    expect(asked).not.toHaveBeenCalled();
    // How far the file goes is not known before it is read.
    await press("Show lines from 74 on of a.txt");
    await press("Show lines 7–26 of a.txt");
    expect(asked).toHaveBeenCalledTimes(1);
    expect(asked).toHaveBeenCalledWith("a.txt");
  });

  it("goes down from a hunk, up from the next, and joins them", async () => {
    draw(good().source);
    await press("Show lines 34–53 of a.txt");
    expect(numbers()).toEqual([...range(27, 53), ...range(67, 73)]);
    expect(headers()).toEqual(["@@ -27,27 +27,27 @@ fn30", "@@ -67,7 +67,7 @@ fn70", ""]);
    // 13 lines are left: one step shows them, and the header between the hunks goes.
    await press("Show lines 54–66 of a.txt");
    expect(numbers()).toEqual(range(27, 73));
    expect(headers()).toEqual(["@@ -27,47 +27,47 @@ fn30", ""]);
  });

  it("goes up to the first line and down to the last", async () => {
    draw(good().source);
    await press("Show lines 7–26 of a.txt");
    await press("Show lines 1–6 of a.txt");
    await press("Show lines 74–93 of a.txt");
    await press("Show lines 94–100 of a.txt");
    expect(numbers()).toEqual([...range(1, 33), ...range(67, 100)]);
  });

  it("shows all of a file, and its diff alone again, from one button that keeps focus", async () => {
    draw(good().source);
    await press("Expand all lines of a.txt");
    expect(numbers()).toEqual(range(1, 100));
    expect(headers()).toEqual([]);
    expect(document.activeElement).toBe(button("Show only the diff of a.txt"));
    expect(host.querySelector("[role=status]")?.textContent).toBe("All 100 lines of a.txt shown.");
    await press("Show only the diff of a.txt");
    expect(numbers()).toEqual([...range(27, 33), ...range(67, 73)]);
  });

  it("keeps focus on the button while it lasts, and by it when it is gone", async () => {
    draw(good().source);
    await press("Show lines 7–26 of a.txt");
    expect(document.activeElement?.getAttribute("aria-label")).toBe("Show lines 1–6 of a.txt");
    await press("Show lines 1–6 of a.txt");
    // All shown: the line above the ones there were.
    expect(document.activeElement?.getAttribute("data-expanded")).toBe("6");
  });

  it("takes no comment on the lines it adds, and says why", async () => {
    draw(good().source, { file: "a.txt", side: "RIGHT", start: 29, end: 30, anchor: 29 });
    const picks = () => host.querySelectorAll("table.lines button.lnum").length;
    const n = picks();
    await press("Expand all lines of a.txt");
    expect(picks()).toBe(n);
    const row = host.querySelector('tr[data-expanded="50"]');
    expect(row?.querySelector("button")).toBeNull();
    expect(row?.children[1]?.getAttribute("title")).toBe(NOT_IN_DIFF);
    await act(async () => (row?.children[1] as HTMLElement).click());
    expect(onSelect).not.toHaveBeenCalled();
    expect(host.querySelectorAll("tr.expanded.selected")).toHaveLength(0);
    // The arrow keys go from the last line of a hunk to the first of the next.
    const last = host.querySelector<HTMLButtonElement>('button.lnum[data-line="33"]');
    last?.focus();
    act(() => {
      last?.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
    });
    expect((document.activeElement as HTMLElement).dataset.line).toBe("67");
  });

  it("leaves the comments and the open form under their lines", async () => {
    draw(good().source, { file: "a.txt", side: "RIGHT", start: 70, end: 70, anchor: 70 });
    const under = (row: Element | null | undefined) =>
      row?.previousElementSibling?.children[1]?.textContent;
    const form = host.querySelector("tr.composer textarea");
    await press("Expand all lines of a.txt");
    const thread = [...host.querySelectorAll("tr.anchor")].find((r) =>
      r.textContent?.includes("the comment"),
    );
    expect(under(thread)).toBe("30");
    expect(under(host.querySelector("tr.composer"))).toBe("70");
    // The same element: what was typed in it is not lost.
    expect(host.querySelector("tr.composer textarea")).toBe(form);
  });

  it("says why the file could not be had, by the button, and can be asked again", async () => {
    let fail = true;
    const { asked, source } = sourceOf(async () => {
      if (fail) throw new Error("GitHub's rate limit is reached");
      return `${after.join("\n")}\n`;
    });
    draw(source);
    await press("Show lines 34–53 of a.txt");
    const alert = host.querySelector('tr[data-gap="1"] [role=alert]');
    expect(alert?.textContent).toContain("GitHub's rate limit is reached");
    expect(alert?.querySelector("a")?.getAttribute("href")).toBe("https://github.com/o/n/a.txt");
    fail = false;
    await press("Show lines 34–53 of a.txt");
    expect(asked).toHaveBeenCalledTimes(2);
    expect(host.querySelector("[role=alert]")).toBeNull();
    expect(numbers()).toContain(50);
  });

  it("shows nothing of a file that is not the one the diff is of", async () => {
    draw(sourceOf(async () => `${before.join("\n")}\n`).source);
    await press("Expand all lines of a.txt");
    expect(host.querySelector("[role=alert]")?.textContent).toContain("not the one this diff is of");
    expect(numbers()).toEqual([...range(27, 33), ...range(67, 73)]);
  });

  it("does not show a very long file at once", async () => {
    const long = [...after, ...Array.from({ length: 6000 }, (_, i) => `more ${i}`)];
    draw(sourceOf(async () => long.join("\n")).source);
    await press("Expand all lines of a.txt");
    expect(host.querySelector("[role=alert]")?.textContent).toContain("6100 lines, too many");
    expect(numbers()).toHaveLength(14);
    await press("Show lines 74–93 of a.txt");
    expect(numbers()).toHaveLength(34);
  });

  it("offers nothing without a source, nor on a file that was added", () => {
    draw(undefined);
    expect(host.querySelector("button.step, .file-lines")).toBeNull();
    draw(good().source);
    expect(host.querySelectorAll(".file-lines")).toHaveLength(1);
  });

  it("gives a pick the side of its line, with the mouse and the keyboard", async () => {
    draw(good().source);
    const removed = host.querySelector<HTMLButtonElement>('button.lnum[data-line="-30"]');
    await act(async () => removed?.click());
    expect(onSelect).toHaveBeenLastCalledWith("a.txt", "LEFT", 30, false);
    // The arrow keys go through removed and new lines in the order they are shown.
    act(() => {
      removed?.focus();
      removed?.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
    });
    const next = document.activeElement as HTMLButtonElement;
    expect(next.dataset.line).toBe("30");
    await act(async () => next.click());
    expect(onSelect).toHaveBeenLastCalledWith("a.txt", "RIGHT", 30, false);
  });

  it("numbers the lines it adds on both sides, past lines added and removed above them", async () => {
    // Two lines more after old line 3, and one less at old line 40: +2, then +1.
    const grown = [...before.slice(0, 3), "more", "and more", ...before.slice(3)];
    grown.splice(grown.indexOf("line 40"), 1);
    const shifted = parseDiff(`diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
@@ -1,6 +1,8 @@
 line 1
 line 2
 line 3
+more
+and more
 line 4
 line 5
 line 6
@@ -37,7 +39,6 @@
 line 37
 line 38
 line 39
-line 40
 line 41
 line 42
 line 43
`);
    draw(sourceOf(async () => `${grown.join("\n")}\n`).source, null, shifted);
    await press("Show lines 9–28 of a.txt");
    expect(columns().slice(8, 11)).toEqual(["7/9", "8/10", "9/11"]);
    await press("Show lines 29–38 of a.txt");
    await press("Show lines 45–64 of a.txt");
    const rows = [...host.querySelectorAll("table.lines > tbody > tr.expanded")];
    expect(rows).toHaveLength(50);
    // Every line stands under the numbers it has in the two files.
    for (const r of rows) {
      const [old, now, text] = [...r.children].map((c) => c.textContent ?? "");
      expect(text?.trim()).toBe(before[Number(old) - 1]);
      expect(text?.trim()).toBe(grown[Number(now) - 1]);
    }
    expect(columns().slice(-1)).toEqual(["63/64"]);
  });

  it("keeps the hunk below in its place when lines go in above it", async () => {
    draw(good().source);
    layOut();
    await press("Show lines 7–26 of a.txt");
    expect(window.scrollBy).toHaveBeenLastCalledWith(0, 20 * ROW);
    await press("Show lines 47–66 of a.txt");
    expect(window.scrollBy).toHaveBeenCalledTimes(2);
    // The rest of that gap, from the hunk below: 13 lines more, and the row between gone.
    await press("Show lines 34–46 of a.txt");
    expect(window.scrollBy).toHaveBeenLastCalledWith(0, 12 * ROW);
    // Downwards, nothing above moves, and the page is left where it is.
    await press("Show lines 74–93 of a.txt");
    expect(window.scrollBy).toHaveBeenCalledTimes(3);
  });

  it("leaves the page where it is for the rest of a gap opened from the hunk above", async () => {
    draw(good().source);
    layOut();
    await press("Show lines from 74 on of a.txt");
    await press("Show lines 34–53 of a.txt");
    await press("Show lines 54–66 of a.txt");
    await press("Show lines 94–100 of a.txt");
    expect(window.scrollBy).not.toHaveBeenCalled();
  });

  it("says so, and keeps focus, when the file ends where its diff does", async () => {
    const short = (at: number) =>
      parseDiff(`diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n${hunk(at)}\n`);
    // Lines above the hunk, none below.
    draw(sourceOf(async () => `${after.slice(0, 33).join("\n")}\n`).source, null, short(30));
    await press("Show lines from 34 on of a.txt");
    expect(host.querySelector("[role=status]")?.textContent).toBe("a.txt has no more lines.");
    expect(document.activeElement?.textContent).toContain("line 33");
    // None above, either: the button that shows the whole file goes too.
    const four = ["line 1", "line 2 changed", "line 3", "line 4", "line 5"];
    const all = parseDiff(`diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
@@ -1,5 +1,5 @@
 line 1
-line 2
+line 2 changed
 line 3
 line 4
 line 5
`);
    draw(sourceOf(async () => `${four.join("\n")}\n`).source, null, all);
    await press("Expand all lines of a.txt");
    expect(document.activeElement?.textContent).toBe("The diff shows all of the file.");
    expect(host.querySelector("[role=status]")?.textContent).toContain("no more lines");
    expect(host.querySelector("button.step")).toBeNull();
  });
});