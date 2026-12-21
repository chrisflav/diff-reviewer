import { afterEach, describe, expect, it, vi } from "vitest";
import { api, ApiError } from "./api";

afterEach(() => vi.unstubAllGlobals());

const answer = (body: string, init: ResponseInit = {}) =>
  vi.stubGlobal("fetch", async () => new Response(body, init));

describe("an answer that is not the server's JSON", () => {
  it("is said to be none, not taken for nothing", async () => {
    answer("<html>Sign in to the network</html>");
    const got = api.file("j", "a.txt");
    await expect(got).rejects.toBeInstanceOf(ApiError);
    await expect(got).rejects.toThrow("The server's answer could not be read: it is not JSON.");
  });

  it("gives an error its status in words", async () => {
    answer("<html>Bad gateway</html>", { status: 502, statusText: "Bad Gateway" });
    await expect(api.file("j", "a.txt")).rejects.toThrow(
      "The server answered 502 Bad Gateway, without saying why.",
    );
    answer("", { status: 502 });
    await expect(api.file("j", "a.txt")).rejects.toThrow("The server answered 502, without");
  });

  it("is not made of the server's own words", async () => {
    answer('{"error": "GitHub is down"}', { status: 502 });
    await expect(api.file("j", "a.txt")).rejects.toThrow("GitHub is down");
    answer("null");
    await expect(api.file("j", "a.txt")).resolves.toBeNull();
  });
});