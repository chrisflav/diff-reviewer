import { Fragment, useEffect, useMemo, useState } from "react";
import { cachedBlock, fenceLanguage, highlightBlock, type BlockTokens, type Lang } from "../highlight";
import { splitFences } from "../fences";
import type { Token } from "../highlight";
import { Highlighted } from "./Highlighted";

/**
 * The tokens of each line of `text` in `lang`, once the worker has read them (`highlightBlock`);
 * null while it has not, and for good when there is no language or the block stays plain.
 */
export function useBlockTokens(text: string | null, lang: Lang | null): BlockTokens | null {
  const known = text === null || lang === null ? null : cachedBlock(text, lang);
  const [read, setRead] = useState<{ text: string; lang: Lang; tokens: BlockTokens } | null>(null);
  useEffect(() => {
    if (text === null || lang === null || cachedBlock(text, lang) !== null) return;
    let live = true;
    void highlightBlock(text, lang).then((tokens) => {
      if (live && tokens !== null) setRead({ text, lang, tokens });
    });
    return () => {
      live = false;
    };
  }, [text, lang]);
  if (known !== null) return known;
  return read !== null && read.text === text && read.lang === lang ? read.tokens : null;
}

/** A fenced code block, highlighted in `lang` once it is read, plain text until then. */
export function CodeBlock({ text, lang }: { text: string; lang: Lang | null }) {
  const tokens = useBlockTokens(text, lang);
  const lines = text.split("\n");
  return (
    <pre className="code-block data" {...(lang === null ? {} : { "data-lang": lang })}>
      <code>
        {lines.map((l, i) => {
          const t = tokens?.[i] ?? null;
          return (
            <Fragment key={i}>
              {i > 0 && "\n"}
              {t !== null ? <Highlighted tokens={t} /> : l}
            </Fragment>
          );
        })}
      </code>
    </pre>
  );
}

/**
 * A markdown body as the page shows it: its text as written, each fenced code block highlighted
 * in its fence's language, or the language of the file it is on (`path`), else plain. A body with
 * no block is the one element it always was (`as`). Every piece is a text node, which React
 * escapes: nothing of the body is ever markup.
 */
export function Body({
  text,
  path = null,
  className = "body",
  as: Tag = "p",
}: {
  text: string;
  path?: string | null;
  className?: string;
  as?: "p" | "div" | "pre";
}) {
  const pieces = useMemo(() => splitFences(text), [text]);
  if (!pieces.some((p) => p.kind === "code")) return <Tag className={className}>{text}</Tag>;
  return (
    <div className={`${className} with-code`}>
      {pieces.map((p, i) =>
        p.kind === "text" ? (
          <p key={i} className="prose">
            {p.text}
          </p>
        ) : (
          <CodeBlock key={i} text={p.text} lang={fenceLanguage(p.info, path)} />
        ),
      )}
    </div>
  );
}

/**
 * A line's text as highlighted (`tokens`, when they are its own), with the code points `from` to
 * `to` of it marked, as a suggestion marks what it changes.
 */
export function MarkedTokens({
  text,
  tokens,
  changed,
}: {
  text: string;
  tokens: Token[] | null;
  changed?: { from: number; to: number } | undefined;
}) {
  const runs = tokens ?? [{ content: text, italic: false, bold: false }];
  if (changed === undefined) return tokens === null ? <>{text}</> : <Highlighted tokens={runs} />;
  const { from, to } = changed;
  const before: Token[] = [];
  const inside: Token[] = [];
  const after: Token[] = [];
  let at = 0;
  for (const t of runs) {
    const chars = Array.from(t.content);
    const cut = (a: number, b: number) => chars.slice(Math.max(0, a - at), Math.max(0, b - at));
    const part = (cs: string[]) => ({ ...t, content: cs.join("") });
    const b = cut(at, from);
    const m = cut(Math.max(at, from), to);
    const e = cut(Math.max(at, to), at + chars.length);
    if (b.length > 0) before.push(part(b));
    if (m.length > 0) inside.push(part(m));
    if (e.length > 0) after.push(part(e));
    at += chars.length;
  }
  const show = (ts: Token[]) =>
    tokens === null ? ts.map((t) => t.content).join("") : <Highlighted tokens={ts} />;
  return (
    <>
      {show(before)}
      {to > from && <mark>{show(inside)}</mark>}
      {show(after)}
    </>
  );
}