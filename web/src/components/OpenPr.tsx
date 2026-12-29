import { useEffect, useRef, useState, type FormEvent } from "react";
import { useNavigate } from "react-router-dom";
import { api, ApiError, UnauthorizedError } from "../api";
import { pullOfRef, reviewPath, typing } from "../reviewNav";

/**
 * The header's box: a pull request's GitHub URL (or `owner/repo#n`) pasted and Enter opens its
 * review — the one of its head, or an empty draft of it. `/` puts the cursor in it.
 */
export function OpenPr() {
  const navigate = useNavigate();
  const [ref, setRef] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const input = useRef<HTMLInputElement>(null);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "/" || typing(e)) return;
      e.preventDefault();
      input.current?.focus();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (ref.trim() === "") return;
    if (pullOfRef(ref) === null) {
      setProblem(
        "Not a pull request: paste its GitHub URL (https://github.com/owner/repo/pull/123) or write owner/repo#123.",
      );
      return;
    }
    setBusy(true);
    setProblem(null);
    api
      .open(ref.trim())
      .then((job) => {
        setRef("");
        input.current?.blur();
        navigate(reviewPath(job.owner, job.name, job.prNumber));
      })
      .catch((err: unknown) => {
        if (err instanceof UnauthorizedError) {
          window.location.reload();
          return;
        }
        setProblem(err instanceof ApiError ? err.message : String(err));
      })
      .finally(() => setBusy(false));
  };

  return (
    <form className="open-pr" role="search" onSubmit={submit}>
      <input
        ref={input}
        type="text"
        inputMode="url"
        aria-label="Open a pull request's review by its GitHub URL"
        placeholder="Open a PR: paste its GitHub URL  ( / )"
        value={ref}
        disabled={busy}
        aria-invalid={problem !== null}
        aria-describedby={problem !== null ? "open-pr-problem" : undefined}
        onChange={(e) => {
          setRef(e.target.value);
          setProblem(null);
        }}
        onKeyDown={(e) => {
          if (e.key === "Escape") {
            setProblem(null);
            input.current?.blur();
          }
        }}
      />
      {problem !== null && (
        <p id="open-pr-problem" className="open-pr-problem error small-text" role="alert">
          {problem}
        </p>
      )}
    </form>
  );
}