# Wizple

AI-powered conversational bookkeeping for MSMEs. Channels: Telegram, WhatsApp, web (one accounting engine).

## Status
Phase 1 foundation, batch 1. Nothing here has been run against a live Supabase project or deployed.

## First-time setup
```bash
# 1. Install dependencies (versions resolve to current releases; the lockfile pins them)
npm install next react react-dom @supabase/supabase-js @supabase/ssr zod server-only
npm install -D typescript @types/node @types/react @types/react-dom vitest tailwindcss @tailwindcss/postcss eslint eslint-config-next

# 2. UI components (interactive; run once)
npx shadcn@latest init

# 3. Supabase (new project, not the legacy one)
supabase init            # creates supabase/config.toml; keeps existing migrations
supabase start
supabase db reset        # applies supabase/migrations
npm run test:db          # pgTAP: tenant isolation, SME ID, write restrictions

# 4. App
cp .env.example .env.local   # fill from the Supabase dashboard; never commit
npm run typecheck && npm test && npm run dev
```

## Rules
- Secrets only in Vercel/Supabase secret managers and `.env.local`.
- Schema changes only via `supabase/migrations`.
- AI proposes; deterministic code posts. See `docs/decisions`.
