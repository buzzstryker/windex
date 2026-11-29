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
- **Exception — Windex Cup betting payout logic lives in SQL by design** (migrations 063–065: `_cup_close_core`, `_cup_compute_payouts`, `_cup_resolve_core`). Auto-placement, the closing snapshot and payout resolution must each run in one database transaction with the guard triggers and zero-sum checks, so they are SECURITY DEFINER plpgsql functions rather than `src/services` code. Same precedent as 047 / 050 / 060. Tests: `tests/cup_pool/run.sh`.

## References

- Schema and API: **docs/** in this folder; product docs and data model in the parent Windex directory (../*.md).
