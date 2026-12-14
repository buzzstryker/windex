# windex-api

Backend/API for Late Add Golf: groups, seasons, league rounds, scores, standings. Supabase (Postgres, Auth, Edge Functions). Consumed by scorekeeper-app; types shared with shared-golf-types where possible.

## Repo structure

```
windex-api/
├── docs/
├── supabase/
│   ├── migrations/
│   └── functions/
├── src/
│   ├── services/
│   ├── lib/
│   └── types/
├── README.md
└── CLAUDE.md
```

- **docs/** — API spec, runbooks.
- **supabase/migrations/** — SQL migrations; one logical change per file.
- **supabase/functions/** — Edge Functions; thin handler, logic in src/services.
- **src/services/** — Business logic; call Supabase.
- **src/lib/** — Supabase client, env, helpers.
- **src/types/** — Request/response and DB types until moved to shared-golf-types.

## Rules

- Edge Functions stay thin: parse request, call service, return response.
- Business logic and validation live in **src/services/**.
- No domain logic in function bodies or in migrations beyond DDL.
- Prefer shared-golf-types for types used by app and API.
- Migrations: clear names; RLS in dedicated migration or with schema.
- **Exception — Windex Cup betting payout logic lives in SQL by design** (migrations 063–067: `_cup_close_core`, `cup_scratch_finalist`, `_cup_compute_payouts`, `_cup_resolve_core`). Auto-placement, the closing snapshot and payout resolution must each run in one database transaction with the guard triggers and zero-sum checks, so they are SECURITY DEFINER plpgsql functions rather than `src/services` code. Same precedent as 047 / 050 / 060. The Cup Extras ledger (migration 071: merch / pizza / beer charges, payments, Venmo requests, expenses; `cup_extra_*` RPCs) follows the same pattern — treasurer-only SECURITY DEFINER RPCs behind the cup guard triggers — and is kept separate from betting settlement (never reads or writes `cup_payouts`). Its one-time 2026 data load is `supabase/backfills/071_cup_extras_2026.sql` (run once by hand, never by `db push`). Tests: `tests/cup_pool/run.sh`.

## Testing

- There is no Docker Desktop, local Supabase stack, Supabase branch or staging project for this repo. Integration testing runs directly against production.
- Production tests use synthetic data only, and that data is cleaned up afterwards by its identifying attributes (ids, names or tags chosen to be unmistakable). Never touch real rows.
- The SQL suites in `tests/cup_pool/` run locally on PGlite (Postgres 17 build). Any file under `tests/` that alters schema defaults or other database state, e.g. `09_legacy_postpaid_default.sql`, runs on PGlite only and never against production.

## Supabase CLI

- The CLI is pinned as an exact devDependency in `package.json` (`supabase` 3.4.0). Run `npm install`, then always use `npx supabase …` from this folder, never a global `supabase`, whose version drifts.
- v3 targets the **local** stack by default. `db push`, `migration list` and the other db commands need `--remote` to reach production (`--linked` is deprecated).
- After any CLI version bump, run `npx supabase config validate` before relying on the CLI.
- **NEVER run `supabase config push` without first reviewing `npx supabase config diff`.** `config.toml` feeds production auth settings and email templates through `config push`, and `[functions.*] verify_jwt` through `functions deploy`.

## References

- Schema and API: **docs/** in this folder; product docs and data model in the parent Windex directory (../*.md).
