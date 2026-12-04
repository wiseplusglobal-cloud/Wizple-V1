# Decision log

Format: ID, date, decision, reason, status. Add rows; do not rewrite history.

| ID | Date | Decision | Reason | Status |
|---|---|---|---|---|
| D-001 | 2026-12-04 | Greenfield rebuild; legacy Make/OpenAI/Supabase work is reference only | Owner reports the earlier attempt did not work out; no legacy source recovered | Approved by owner |
| D-002 | 2026-12-04 | Launch on Telegram, web and WhatsApp together, behind a per-channel enable flag | Owner requirement; WhatsApp/Meta approval timing is outside our control | Approved (flag is a proposal) |
| D-003 | 2026-12-04 | Login by email or SME ID. SME ID is a non-secret identifier on the person (`profiles.sme_id`, format `WZ-XXXXXX`); a password/OTP is always required | Owner requirement; Supabase Auth is email-based | ASSUMPTION: person-level, pending owner confirmation |
| D-004 | 2026-12-04 | Money stored as bigint minor units (kobo) | Avoid floating point | Proposed |
| D-005 | 2026-12-04 | Posting/confirming/settling implemented as single Postgres functions | Atomicity and idempotency | Proposed (Phase 2) |
| D-006 | 2026-12-04 | Dependency versions are resolved at install time and pinned by the lockfile | Avoid stale pins written from memory | Proposed |
| D-007 | 2026-12-04 | Env names use publishable/secret key naming (`NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SECRET_KEY`) | Current Supabase naming; confirm in project dashboard | Proposed |

## Open items
- SME ID scope (person vs business) confirmation.
- Role capability matrix (owner/admin/accountant/staff).
- Background job mechanism (default: Supabase + Vercel, no extra vendor).
- Teammate visibility: members currently see only their own profile; a safe member-directory view comes with the team feature.
