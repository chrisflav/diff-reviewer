/**
 * What the sign-in screen offers, from `GET /api/session`, and what it says after a single
 * sign-on that came back refused (`/?sign_in=…`).
 */

export type Session = {
  authenticated: boolean;
  /** Whether there is a password to sign in with; absent from a server older than API 1.4.0. */
  password?: boolean;
  /** The OpenID provider, when single sign-on is configured. */
  oidc?: { name: string } | null;
};

export type SignInOptions = {
  password: boolean;
  /** The provider's display name, or `null` without single sign-on. */
  oidc: string | null;
};

export function signInOptions(s: Session): SignInOptions {
  return {
    password: s.password ?? true,
    oidc: s.oidc != null && typeof s.oidc.name === "string" ? s.oidc.name : null,
  };
}

/** Where the sign-in button sends the browser: the server, which sends it on to the provider. */
export const oidcLoginPath = "/api/oidc/login";

/**
 * The message for the `sign_in` parameter a refused single sign-on comes back with. The server
 * only ever sends two values and the text is fixed here: nothing of the URL is shown.
 */
export function signInError(search: string, provider: string): string | null {
  switch (new URLSearchParams(search).get("sign_in")) {
    case "failed":
      return `Signing in with ${provider} did not work. Try again; the server log says why.`;
    case "busy":
      return (
        "Too many sign-ins were started from here. " +
        "Wait a few minutes, or sign in with the API token."
      );
    default:
      return null;
  }
}