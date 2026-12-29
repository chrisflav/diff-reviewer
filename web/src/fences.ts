/*
 * The fenced code blocks of a markdown body — a review comment, a summary, a note, a reply — as
 * GitHub reads them: a line of three or more backticks or tildes (indented at most three spaces)
 * opens one, its first word naming the language; a line of at least as many of the same closes
 * it, or the body's end does. The rest of the body is left as it was written: no other markdown is
 * read here, inline `code` included.
 */

export type Piece =
  | { kind: "text"; text: string }
  | { kind: "code"; info: string; text: string };

const opening = /^ {0,3}(`{3,}|~{3,})(.*)$/;

/** `body` in its prose and its fenced code blocks, in order; prose as it was, fences left out. */
export function splitFences(body: string): Piece[] {
  const lines = body.split("\n");
  const out: Piece[] = [];
  let prose: string[] = [];
  const flush = () => {
    if (prose.length > 0) {
      // The blank lines around a block are its spacing, which the block's own margin gives.
      const text = prose.join("\n").replace(/^(?:[ \t]*\r?\n)+/, "").replace(/(?:\r?\n[ \t]*)+$/, "");
      if (text.trim() !== "") out.push({ kind: "text", text });
    }
    prose = [];
  };
  let i = 0;
  while (i < lines.length) {
    const line = lines[i] as string;
    const m = opening.exec(line.replace(/\r$/, ""));
    // A backtick fence's info string has no backtick: "```a```" is inline code, not a fence.
    if (m === null || (m[1]?.startsWith("`") === true && (m[2] ?? "").includes("`"))) {
      prose.push(line);
      i++;
      continue;
    }
    flush();
    const mark = m[1] as string;
    const closing = new RegExp(`^ {0,3}${mark[0] === "`" ? "`" : "~"}{${mark.length},}\\s*$`);
    const code: string[] = [];
    i++;
    while (i < lines.length && !closing.test((lines[i] as string).replace(/\r$/, ""))) {
      code.push(lines[i] as string);
      i++;
    }
    i++;
    out.push({ kind: "code", info: (m[2] ?? "").trim(), text: code.join("\n") });
  }
  flush();
  return out;
}