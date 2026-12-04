// Liveness only. Deliberately touches no secrets and no database.
export const dynamic = "force-dynamic";

export function GET() {
  return Response.json({ ok: true, service: "wizple", time: new Date().toISOString() });
}
