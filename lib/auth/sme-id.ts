// SME ID: a short, non-secret account identifier shown in the workspace and accepted at login.
// It is NOT a credential: a password (or one-time code) is always still required.
// Alphabet omits 0/O/1/I/L to avoid read-out and typing errors. Must match the SQL generator.
export const SME_ID_ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ";
export const SME_ID_PATTERN = /^WZ-[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{6}$/;

/** Normalise user input ("wz 4k7m2p", "WZ4K7M2P") to canonical form, or null if it is not an SME ID. */
export function normaliseSmeId(input: string): string | null {
  const compact = input.trim().toUpperCase().replace(/[\s-]+/g, "");
  if (!compact.startsWith("WZ") || compact.length !== 8) return null;
  const candidate = `WZ-${compact.slice(2)}`;
  return SME_ID_PATTERN.test(candidate) ? candidate : null;
}

export function looksLikeEmail(input: string): boolean {
  return input.includes("@");
}
