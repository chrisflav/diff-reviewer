/*
 * A highlighting worker for the tests, in a real thread (`node:worker_threads`): Shiki's Markdown
 * grammar behind the protocol of `src/highlightCore.ts`, with no line-length cap, so that a
 * crafted line is as slow as it is in a browser's worker before the cap.
 */

import { parentPort } from "node:worker_threads";
import { createHighlighterCore } from "shiki/core";
import { createJavaScriptRegexEngine } from "shiki/engine/javascript";
import light from "@shikijs/themes/github-light-default";
import markdown from "@shikijs/langs/markdown";

const h = await createHighlighterCore({
  themes: [light],
  langs: [markdown],
  engine: createJavaScriptRegexEngine(),
});

parentPort.on("message", (req) => {
  parentPort.postMessage({ id: req.id, kind: "loaded" });
  const tokens = req.texts.map((t) =>
    h
      .codeToTokensBase(t, { lang: "markdown", theme: "github-light-default" })
      .map((line) => line.map((x) => ({ content: x.content, italic: false, bold: false }))),
  );
  parentPort.postMessage({ id: req.id, kind: "tokens", tokens });
});
