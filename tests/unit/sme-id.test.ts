import { describe, expect, it } from "vitest";
import { normaliseSmeId, SME_ID_PATTERN } from "@/lib/auth/sme-id";

describe("normaliseSmeId", () => {
  it("accepts canonical and loosely typed forms", () => {
    expect(normaliseSmeId("WZ-4K7M2P")).toBe("WZ-4K7M2P");
    expect(normaliseSmeId(" wz 4k7m2p ")).toBe("WZ-4K7M2P");
    expect(normaliseSmeId("WZ4K7M2P")).toBe("WZ-4K7M2P");
  });
  it("rejects wrong length, prefix and ambiguous characters", () => {
    expect(normaliseSmeId("WZ-4K7M2")).toBeNull();
    expect(normaliseSmeId("AB-4K7M2P")).toBeNull();
    expect(normaliseSmeId("WZ-0K7M2P")).toBeNull();
    expect(normaliseSmeId("WZ-1K7M2P")).toBeNull();
    expect(normaliseSmeId("")).toBeNull();
  });
  it("pattern matches canonical form only", () => {
    expect(SME_ID_PATTERN.test("WZ-4K7M2P")).toBe(true);
    expect(SME_ID_PATTERN.test("wz-4k7m2p")).toBe(false);
  });
});
