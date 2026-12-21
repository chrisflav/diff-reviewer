import { describe, expect, it, vi } from "vitest";
import { sendAnswer, takesRunsAt } from "./answer";
import { ApiError, type Job } from "./api";

const conflict = () => new ApiError(409, "job j has changed", null);
const jobAt = (version: number, status = "draft") => ({ id: "j", version, status }) as Job;

describe("sendAnswer", () => {
  it("reads the job once after a conflict, so that the next Send goes through", async () => {
    let known = { version: 3, status: "draft" };
    // The server's job is at version 5, changed in another tab.
    const send = vi.fn(() => (known.version === 5 ? Promise.resolve() : Promise.reject(conflict())));
    const read = vi.fn(() => Promise.resolve(jobAt(5)));
    const first = await sendAnswer(known, send, read, () => {});
    expect(first.refused).toContain("Send it again");
    expect(read).toHaveBeenCalledTimes(1);
    known = { version: first.now?.version ?? 0, status: "draft" };
    expect(await sendAnswer(known, send, read, () => {})).toEqual({ refused: null, now: null });
    expect(read).toHaveBeenCalledTimes(1);
  });

  it("tells of a job posted meanwhile, whose version the page had seen", async () => {
    const r = await sendAnswer(
      { version: 5, status: "draft" },
      () => Promise.reject(conflict()),
      () => Promise.resolve(jobAt(5, "posted")),
      () => {},
    );
    expect(r.refused).toContain("Send it again");
    expect(takesRunsAt(r.now?.status)).toBe(false);
  });

  it("gives the server's reason for a conflict that sending again does not settle", async () => {
    const r = await sendAnswer(
      { version: 5, status: "draft" },
      () => Promise.reject(conflict()),
      () => Promise.resolve(jobAt(5)),
      () => {},
    );
    expect(r.refused).toBe("job j has changed");
  });

  it("reads nothing after another error", async () => {
    const read = vi.fn(() => Promise.resolve(jobAt(5)));
    const seen = vi.fn();
    const r = await sendAnswer(
      { version: 5, status: "draft" },
      () => Promise.reject(new Error("no answer")),
      read,
      seen,
    );
    expect(r).toEqual({ refused: "no answer", now: null });
    expect(seen).toHaveBeenCalledTimes(1);
    expect(read).not.toHaveBeenCalled();
  });
});