import type { CSSProperties } from "react";
import type { Token } from "../highlight";

/** A line's text as highlighted, each token an element whose text React escapes. */
export function Highlighted({ tokens }: { tokens: Token[] }) {
  return (
    <>
      {tokens.map((t, i) => {
        const style: Record<string, string> = {};
        if (t.light !== undefined) style["--tl"] = t.light;
        if (t.dark !== undefined) style["--td"] = t.dark;
        const cls = ["tok", t.italic ? "tok-i" : "", t.bold ? "tok-b" : ""]
          .filter((c) => c !== "")
          .join(" ");
        return (
          <span key={i} className={cls} style={style as CSSProperties}>
            {t.content}
          </span>
        );
      })}
    </>
  );
}