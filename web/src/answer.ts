/*
 * Sending the operator's answer under a note, and what to do when the job changed meanwhile.
 */

import { ApiError, type Job } from "./api";

/** What the page knows of the job an answer is sent on. */
export interface AnsweredJob {
  version: number;
  status: string;
}

export interface Sent {
  /** Why it was refused, for the form, which keeps the text; null when it was sent. */
  refused: string | null;
  /** The job as read after a refusal, for the next Send. */
  now: Job | null;
}

/**
 * Send with `send`; when that is refused with a conflict, read the job once with `read`, so that the
 * next Send is of the job as it is then and is not refused again for the same reason. Any other
 * error is `onError`'s first, and then the form's.
 */
export async function sendAnswer(
  known: AnsweredJob,
  send: () => Promise<unknown>,
  read: () => Promise<Job>,
  onError: (e: unknown) => void,
): Promise<Sent> {
  try {
    await send();
    return { refused: null, now: null };
  } catch (e) {
    onError(e);
    const why = e instanceof Error ? e.message : String(e);
    if (!(e instanceof ApiError) || e.status !== 409) return { refused: why, now: null };
    const now = await read().catch(() => null);
    if (now === null || (now.version <= known.version && now.status === known.status))
      return { refused: why, now };
    return {
      refused:
        "The job has changed since this page read it, and your answer was not sent. Send it again.",
      now,
    };
  }
}

/** Whether an agent run may still be started on a job of `status`. */
export function takesRunsAt(status: string | undefined): boolean {
  return status !== "posted" && status !== "stale";
}