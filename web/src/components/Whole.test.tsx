// @vitest-environment jsdom
import { act } from "react-dom/test-utils";
import { createRoot } from "react-dom/client";
import { expect, it, vi } from "vitest";
import { parseDiff } from "../diff";
import { placeComments } from "../review";
import { DiffView } from "./DiffView";

const token = (content: string, light: string) => [{ content, light, italic: false, bold: false }];

// The hunk alone is guessed to be a comment; the file, once it is there, says it is not.
vi.mock("../highlight", async (original) => ({
  ...(await original<typeof import("../highlight")>()),
  cachedHighlight: (f: { hunks: { lines: { text: string }[] }[] }) =>
    f.hunks.map((h) => h.lines.map((l) => token(l.text, "#guess"))),
  cachedWhole: () => ({
    new: [null, null, null, null, token("x5", "#whole"), null, null, null, null],
    old: [null, null, null, null, token("y5", "#old"), null, null, null],
  }),
}));

it("takes a line the whole file has nothing to colour of as plain, not as the hunk's guess", async () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  window.scrollBy = vi.fn() as unknown as typeof window.scrollBy;
  const files = parseDiff(`diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -3,5 +3,6 @@
 x3
 x4
-y5
+x5
+x6
 x7
 x8
`);
  const host = document.body.appendChild(document.createElement("div"));
  const root = createRoot(host);
  const noop = () => {};
  act(() =>
    root.render(
      <DiffView
        files={files}
        placement={placeComments(files, [])}
        editable={false}
        canAdd={false}
        selection={null}
        onSelect={noop}
        onRangeChange={noop}
        actions={{ add: noop, update: noop, remove: noop, cancelSelection: noop }}
        suggestionSeed={() => null}
        source={{ load: async () => "x1\nx2\nx3\nx4\nx5\nx6\nx7\nx8\n", url: () => null }}
      />,
    ),
  );
  const colours = () =>
    [...host.querySelectorAll<HTMLElement>("tr.ln .tok")].map((t) => t.style.getPropertyValue("--tl"));
  expect(colours()).toEqual(Array(7).fill("#guess"));
  await act(async () => host.querySelector<HTMLButtonElement>("button.step")?.click());
  expect(host.querySelectorAll("tr.expanded")).toHaveLength(2);
  // The removed line by its old number, the new ones by theirs.
  expect(colours()).toEqual(["#old", "#whole"]);
  act(() => root.unmount());
});