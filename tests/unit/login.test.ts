import { describe, expect, it } from "vitest";
import { loginIdentifierSchema } from "@/lib/validation/login";

describe("loginIdentifierSchema", () => {
  it("parses email and lowercases it", () => {
    expect(loginIdentifierSchema.parse("Ada@Example.com")).toEqual({ kind: "email", value: "ada@example.com" });
  });
  it("parses SME ID", () => {
    expect(loginIdentifierSchema.parse("wz 4k7m2p")).toEqual({ kind: "sme_id", value: "WZ-4K7M2P" });
  });
  it("rejects junk", () => {
    expect(loginIdentifierSchema.safeParse("hello").success).toBe(false);
    expect(loginIdentifierSchema.safeParse("a@b").success).toBe(false);
  });
});
