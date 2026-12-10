import { describe, expect, it } from "vitest";
import { signInError, signInOptions } from "./signIn";

describe("signInOptions", () => {
  it("reads what the server offers", () => {
    const s = { authenticated: false, password: false, oidc: { name: "pyle" } };
    expect(signInOptions(s)).toEqual({ password: false, oidc: "pyle" });
    expect(signInOptions({ authenticated: false, password: true, oidc: null })).toEqual({
      password: true,
      oidc: null,
    });
  });

  it("offers the password alone to an older server", () => {
    expect(signInOptions({ authenticated: false })).toEqual({ password: true, oidc: null });
  });
});

describe("signInError", () => {
  it("says a sign-in failed, in its own words", () => {
    expect(signInError("?sign_in=failed", "pyle")).toContain("Signing in with pyle did not work");
    expect(signInError("?sign_in=busy", "pyle")).toContain("Too many sign-ins");
  });

  it("shows nothing of the URL", () => {
    expect(signInError("?sign_in=%3Cscript%3E", "pyle")).toBeNull();
    expect(signInError("?error=access_denied", "pyle")).toBeNull();
    expect(signInError("", "pyle")).toBeNull();
  });
});