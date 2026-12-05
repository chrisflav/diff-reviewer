import { describe, expect, it } from "vitest";
import { labelColor, labelStyle, labelTextColor, pullUrl } from "./pull";

describe("pullUrl", () => {
  it("is the pull request on github.com", () => {
    expect(pullUrl("leanprover-community", "mathlib4", 45399)).toBe(
      "https://github.com/leanprover-community/mathlib4/pull/45399",
    );
  });

  it("is none for a name that is not GitHub's, or a number that is not one", () => {
    expect(pullUrl("acme", "../x", 1)).toBeNull();
    expect(pullUrl("ac/me", "widgets", 1)).toBeNull();
    expect(pullUrl("acme", "javascript:alert(1)", 1)).toBeNull();
    expect(pullUrl("acme", "widgets", 0)).toBeNull();
    expect(pullUrl("acme", "widgets", 1.5)).toBeNull();
  });
});

describe("label colours", () => {
  it("takes six hexadecimal digits and nothing else", () => {
    expect(labelColor("D4C5F9")).toBe("d4c5f9");
    expect(labelColor("#d4c5f9")).toBeNull();
    expect(labelColor("fff")).toBeNull();
    expect(labelColor("red")).toBeNull();
    expect(labelColor("ff0000; background: url(x)")).toBeNull();
    expect(labelColor(null)).toBeNull();
  });

  it("writes black on a light label and white on a dark one", () => {
    expect(labelTextColor("ffffff")).toBe("#000000");
    expect(labelTextColor("d4c5f9")).toBe("#000000");
    expect(labelTextColor("fbca04")).toBe("#000000");
    expect(labelTextColor("000000")).toBe("#ffffff");
    expect(labelTextColor("0e8a16")).toBe("#ffffff");
    expect(labelTextColor("b60205")).toBe("#ffffff");
  });

  it("styles a label with a colour, and leaves one without unstyled", () => {
    expect(labelStyle({ color: "0e8a16" })).toEqual({
      backgroundColor: "#0e8a16",
      color: "#ffffff",
    });
    expect(labelStyle({ color: null })).toBeUndefined();
    expect(labelStyle({ color: "url(x)" })).toBeUndefined();
  });
});