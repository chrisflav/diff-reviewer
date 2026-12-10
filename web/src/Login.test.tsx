import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { Login } from "./App";

const noop = () => {};

describe("Login", () => {
  it("offers single sign-on above the password", () => {
    const html = renderToStaticMarkup(
      <Login options={{ password: true, oidc: "pyle" }} onSignedIn={noop} />,
    );
    expect(html).toContain('href="/api/oidc/login"');
    expect(html).toContain("Sign in with pyle");
    expect(html).toContain("Password");
    expect(html.indexOf("Sign in with pyle")).toBeLessThan(html.indexOf("Password"));
    expect(html).toContain("Sign in with API token");
  });

  it("has no password form without a password, but the API token still", () => {
    const html = renderToStaticMarkup(
      <Login options={{ password: false, oidc: "pyle" }} onSignedIn={noop} />,
    );
    expect(html).toContain("Sign in with pyle");
    expect(html).not.toContain("Password");
    expect(html).not.toContain('type="password"');
    expect(html).toContain("Sign in with API token");
  });

  it("is the password form alone without single sign-on", () => {
    const html = renderToStaticMarkup(
      <Login options={{ password: true, oidc: null }} onSignedIn={noop} />,
    );
    expect(html).not.toContain("/api/oidc/login");
    expect(html).toContain("Password");
  });

  it("says why single sign-on came back refused", () => {
    const html = renderToStaticMarkup(
      <Login
        options={{ password: false, oidc: "pyle" }}
        ssoError="Signing in with pyle did not work."
        onSignedIn={noop}
      />,
    );
    expect(html).toContain('role="alert"');
    expect(html).toContain("Signing in with pyle did not work.");
  });
});