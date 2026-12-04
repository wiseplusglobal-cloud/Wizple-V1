import { z } from "zod";
import { looksLikeEmail, normaliseSmeId } from "@/lib/auth/sme-id";

// Login identifier is either an email address or an SME ID.
export const loginIdentifierSchema = z
  .string()
  .trim()
  .min(3)
  .max(254)
  .transform((value, ctx) => {
    if (looksLikeEmail(value)) {
      const email = z.string().email().safeParse(value);
      if (!email.success) {
        ctx.addIssue({ code: "custom", message: "Invalid identifier" });
        return z.NEVER;
      }
      return { kind: "email" as const, value: email.data.toLowerCase() };
    }
    const smeId = normaliseSmeId(value);
    if (!smeId) {
      ctx.addIssue({ code: "custom", message: "Invalid identifier" });
      return z.NEVER;
    }
    return { kind: "sme_id" as const, value: smeId };
  });
