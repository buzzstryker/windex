# Windex Cup prepaid entry: handoff (backend deployed and verified)

Status as of 2026-12-14. **Migrations 072–075 are applied to production and verified** (see "Deployed and verified" below). The Phase 3 dry run passed in production on a synthetic pool and was cleaned up. **No app screens are built yet.** No 2027 pool exists; the backend only acts on prepaid pools, so it is invisible to users until one is created.

## Deployed and verified (2026-12-14)

Order used (changed from the original plan: backend first, dry run second):

1. **Postpaid-is-unchanged proof, before the push.** For all 11 existing functions that 072–075 replace, the production `pg_get_functiondef` was diffed against the migration:
   - 10 of 11: the production body is kept verbatim. Every addition is one prepaid-only `IF`, and no production line is removed or changed. `_cup_close_warnings` is not replaced at all, and the `cup_close_warnings` RPC (a 12th function, now replaced) follows the same pattern.
   - `cup_pools_guard`: differs only by the signed-off rules (a)–(c) plus the prepaid-only item lock.
   - After the push, all 12 deployed bodies were pulled back and match the repo.
2. **Baseline.** The 2026 `cup_preview_payouts`, `get_cup_settlement`, extras ledger (items, charges, payments, expenses, requests) and pool row were captured before the push. Read-only transaction; saved outside the repo.
3. **`npx supabase db push --remote`**: 072, 073, 074, 075 applied.
4. **After the push:**
   - Preview, settlement, ledger and pool row are an exact match with the baseline. The only change is the new `payment_model` column.
   - 2026 `payment_model = 'postpaid'`; the column default is `'prepaid'`.
   - A change of 2026's `payment_model` to `'prepaid'` is refused: `55000 payment_model is frozen…` (run in a transaction that rolled back).
   - The 2026 reconciliation view returns inside a READ ONLY transaction, and `cup_pool_reconciliation` stays at 0 rows. It reads:
     - betting: collected $300 / paid out $300 / balance $0;
     - extras: collected $740, spent $860, residual **−$120**.
   - No expense was added to or deleted from 2026.

## Phase 3 dry run (production, 2026-12-14)

**Setup.** A synthetic group, season (2098-12 → 2099-11, so the memos read "Windex Cup 2099"), pool and 11 synthetic players (`zzdry-*`). The treasurer was the real Buzz player: the only real row used, a membership of the synthetic group.

**Field.** 2026 replayed under prepaid rules:
- 11 attending players and Bübes (not attending).
- The same 12 picks and 75 tickets ($590), Colm 1st, Alan's gross 87 (override).
- A $160 host reimbursement to Alan.
- Synthetic bettors cannot sign in, so their tickets were written as `cup_place_ticket` writes them, with every guard trigger firing (pay to play included), and their picks went through `cup_proxy_pick`. Buzz's own tickets and pick went through `cup_place_ticket` / `cup_submit_pick`.

**Flow.** Items seeded → attending → roster, plus Bübes added. All marked Paid (Buzz auto-paid at open) → open → bets/picks → close (no warnings; nobody auto-placed) → resolve.

**Collection list.**
- 11 × $100: ATrain $10 + Parimutuel $50 + Hat + pizza/beer $40.
- Bübes $60.
- Total $1,160.

**Payout list (7 people, $880):**

| Person | Lines | Total |
|---|---|---|
| ATrain (host) | parimutuel $64.13 + reimbursement $160 | $224.13 |
| Bübes | parimutuel $64.13 + unplaced refund $10 | $74.13 |
| Cal | parimutuel $128.26 | $128.26 |
| Colm | parimutuel $128.26 | $128.26 |
| FJ | parimutuel $64.13 | $64.13 |
| Pat | parimutuel $76.96 | $76.96 |
| X | parimutuel $64.13 + ATrain $120 | $184.13 |

**Reconciliation.**
- Betting: collected $720 = paid out $720 (parimutuel $590 + ATrain $120 + unplaced refund $10). **Balance $0.**
- Extras: collected $440, reimbursed in payouts $160. **Residual $280** (the hats were not bought in the dry run).
- Receivables $0.

**Against 2026.**
- Every person's parimutuel and ATrain payout matches 2026's `cup_payouts` to the cent.
- Every person's betting net (payout − $60 stake) equals their 2026 net.
- The resolve result (odds 11.8261, X wins the ATrain at margin 0, pot $120, favorite, longest shot, best bettor) is identical.
- Bübes (not attending) gets his unplaced $10 refunded.

**Cleanup.**
- 345 rows in 22 tables were deleted by their identifiers (`zzdry-*` ids, synthetic group, season and pool). This was one transaction with `SET LOCAL session_replication_role = replica`, because the cup guards make tickets, entries and audit rows append-only and refuse to delete a pool with paid entries.
- A fresh-session scan of 42 tables (every pool, group, season and player column, plus `messages.author_player_id`) shows 0 rows.
- All 41 cup triggers are enabled.
- 2026 still matches the baseline exactly.

## Built

| File | What it does |
|---|---|
| `supabase/migrations/072_cup_prepaid_schema.sql` | `cup_pools.payment_model` (added with default `'postpaid'` so the 2026 row takes that value with no UPDATE; the default then switches to `'prepaid'`; historical pools are forced to postpaid). New tables: `cup_entry_items`, `cup_entrants`, `cup_entrant_options`, `cup_entry_lines`, `cup_entry_adjustments`, `cup_payout_sends`, `cup_pool_reconciliation`. Guards, RLS, item seeding, attending → roster sync, and a block on 071 ledger writes for prepaid pools. |
| `073_cup_prepaid_collection.sql` | Items, roster, opt-ins, Paid, adjustments, overrides, collection list. |
| `074_cup_prepaid_betting.sql` | Pay to play, open (treasurer auto-paid), close warnings, prepaid close, prepaid post-close scratch. |
| `075_cup_prepaid_payouts.sql` | Payout lines and list, Mark Sent, prepaid settle, reconciliation, player view, expenses list. |
| `tests/cup_pool/50_cup_prepaid_tests.sql` | Prepaid suite P1–P9. |
| `tests/cup_pool/09_legacy_postpaid_default.sql` | Harness: sets the default back to postpaid for tests 10–40. **PGlite only, never production.** |
| `tests/cup_pool/30_cup_pick_lock_tests.sql` | Fixed: reads `sealed_details` (it was a test bug, not a PGlite limitation). |

Test results on PGlite 0.3 (Postgres 17.5): 063–075 apply cleanly, and tests 10, 20, 30, 40 and 50 all pass. Runner: a `node` script that executes the files in order and skips psql `\` lines; `run.sh` lists the same order for a real Postgres.

## Existing functions regenerated (postpaid body verbatim + a marked prepaid branch)

Each function below keeps its production body verbatim; every addition sits inside one prepaid-only `IF` (checked line by line against `pg_get_functiondef` on production, 2026-12-14). Production stored most of these bodies with CRLF line endings; the new definitions are LF, the text is otherwise identical.

**The one intentional exception — `cup_pools_guard` (072).** Signed off by Buzz 2026-12-14. Three rules apply to every pool, 2026 included:
  - (a) DELETE is refused when paid `cup_entrants` rows exist.
  - (b) A historical INSERT is forced to `payment_model = 'postpaid'`.
  - (c) `payment_model` is frozen once the pool leaves draft or anyone has paid.
  The prepaid item lock at the first Paid is a prepaid-only branch.

- **074:**
  - `cup_entries_guard` — pay to play.
  - `cup_open_pool` — treasurer's own entry auto-paid.
  - `cup_close_warnings` (RPC) — a prepaid pool returns the new `_cup_close_warnings_prepaid` kinds: `attending_unpaid` (blocking), `entrant_unpaid`, `paid_without_apool_pick`. `_cup_close_warnings` itself is **not** replaced (a `LANGUAGE sql` function cannot hold an `IF`); `_cup_close_prepaid` calls the prepaid kinds directly.
  - `_cup_close_core` — dispatches prepaid pools to `_cup_close_prepaid`.
  - `cup_scratch_finalist` — one prepaid branch: a closed prepaid pool is not reopened (tickets voided in place, snapshot rebuilt).
- **075:**
  - `_cup_refresh_settled` — prepaid branch.
  - `cup_set_settlement` — refuses prepaid pools.
  - `cup_unresolve_pool` — prepaid: refused once anything is sent; drops the snapshot.
  - `cup_extra_expense_add` / `cup_extra_expense_delete` — prepaid: refused once the payee's payout is sent.

New internal functions (not client-callable): `_cup_close_warnings_prepaid`, `_cup_is_prepaid`, `_cup_any_paid`, `_cup_pool_year`, `_cup_money`, `_cup_is_attending`, `_cup_entry_adjust`, `_cup_require_prepaid`, `_cup_entry_live_lines`, `_cup_entry_lines_eff`, `_cup_entry_memo`, `_cup_entrant_pay`, `_cup_entrant_autopay_self`, `_cup_items_unlocked`, `_cup_scratch_voided`, `_cup_prepaid_snapshot`, `_cup_close_prepaid`, `_cup_prepaid_payout_rows`, `_cup_payout_memo`, `_cup_reconciliation`, `_cup_prepaid_refresh_settled`.

## RPCs the screens call (all `authenticated`; treasurer = super admin)

Setup and items (treasurer):
- `cup_entry_item_upsert(p_pool_id uuid, p_item_id uuid|null, p_kind text, p_label text, p_amount_cents bigint, p_sort int default null) → uuid`
  - `p_item_id` null adds an `attending` or `optional` item.
  - On the ATrain / Parimutuel rows, the amount sets `cup_pools.apool_stake_cents` / `parimutuel_max_cents`.
  - Locked once the pool opens or anyone has paid.
- `cup_entry_item_delete(p_item_id uuid)`
- `get_cup_entry_items(p_pool_id uuid) → (id, kind, label, amount_cents, applies_to, sort_order, locked)` — readable by the pool's group.
- Attending stays a direct REST insert/delete on `cup_pool_finalists`, as today. In a prepaid pool that also adds the player to the roster.

Roster and collection (treasurer):
- `cup_entrant_add(p_pool_id uuid, p_player_id text)`
- `cup_entrant_remove(p_pool_id uuid, p_player_id text)`
- `cup_entrant_set_option(p_pool_id uuid, p_player_id text, p_item_id uuid, p_qty int)` — after Paid, the change becomes an adjustment.
- `get_cup_collection(p_pool_id uuid) → (player_id, display_name, venmo_handle, is_self, attending, scratched, excluded, excluded_reason, has_bet, total_cents, lines jsonb, memo, paid_cents, paid_on, auto_paid, attending_refund, adjustments jsonb[{id,label,qty,amount_cents,reason,created_at,paid_on,auto_paid,memo}])`
- `cup_entrant_mark_paid(p_pool_id uuid, p_player_id text, p_expected_cents bigint, p_paid_on date default null) → bigint` — refused if the total changed since the list was loaded.
- `cup_entrant_unmark_paid(p_pool_id uuid, p_player_id text, p_reason text)`
- `cup_entry_adjustment_set_paid(p_adjustment_id uuid, p_paid boolean, p_paid_on date default null)`
- `cup_entrant_exclude(p_pool_id uuid, p_player_id text, p_reason text)` / `cup_entrant_unexclude(...)` — the override past the close block.
- `cup_entrant_set_attending_refund(p_pool_id uuid, p_player_id text, p_on boolean, p_reason text)`

Payouts (treasurer, after resolve):
- `get_cup_payout_list(p_pool_id uuid) → (player_id, display_name, venmo_handle, is_self, lines jsonb[{kind,label,amount_cents}], total_cents, deduction_cents, receivable_cents, memo, sent_cents, sent_on, stale)`
- `cup_payout_mark_sent(p_pool_id uuid, p_player_id text, p_expected_cents bigint, p_sent_on date default null) → text` (pool status)
- `cup_payout_unmark_sent(p_pool_id uuid, p_player_id text, p_reason text) → text`
- Expenses and reimbursements: existing `cup_extra_expense_add(p_pool_id, p_payee, p_payee_player_id, p_amount_cents, p_paid_on, p_purpose)` / `cup_extra_expense_delete(p_expense_id)`, plus new `get_cup_expenses(p_pool_id uuid) → (id, payee, payee_player_id, amount_cents, paid_on, purpose, payout_sent)`

Reconciliation and player:
- `get_cup_reconciliation(p_pool_id uuid) → jsonb` — readable by the group.
  - Prepaid: `{collected{by_item,adjustments_paid,deducted_from_payouts_cents,total_cents}, betting{collected_cents,paid_out,paid_out_cents,balance_cents}, extras{collected_cents,refunded_cents,spent_cents,reimbursed_in_payouts_cents,paid_directly_cents,residual_cents}, paid_out{total_cents,sent_cents,pending_cents}, receivables_open_cents, remaining_cents}`.
  - Postpaid: `{betting, extras, remaining_cents}`.
  - Frozen at settle (`frozen_at`).
- `get_my_cup_entry(p_pool_id uuid) → (player_id, total_cents, lines, paid_cents, paid_on, excluded, adjustments, payout_lines, payout_cents, payout_sent_on)` — returns no rows for postpaid pools.
- Unchanged: close / resolve / scratch / reopen RPCs. `cup_close_warnings` has the new kinds above; map `attending_unpaid` to text that makes clear it blocks the close.

Venmo links are built in the clients from `venmo_handle`, amount and `memo`. Collection uses `txn=charge` (adjustments use their own `memo`); payouts use `txn=pay`. No link on `is_self` rows.

## Remaining screens

- **windex-admin `/cup-betting`, for prepaid pools:**
  - Entry items editor and roster/opt-ins (attending checklist exists).
  - Collection list: total, memo, Request link, Mark Paid with date, adjustments with their own link and Paid, Exclude, attending-refund toggle.
  - Payout list: lines, Pay link, Mark Sent.
  - Expense/reimbursement form.
  - Reconciliation card, also shown read-only for 2026.
  - Hide the postpaid SettlementCard.
- **windex-expo:**
  - `CupPoolView`: prepaid and unpaid → "Your entry" total + breakdown + "Pending payment" in place of the ATrain/Parimutuel cards; after resolve, the payout breakdown. Hide `MyExtrasCard` for prepaid.
  - `TreasurerView`: Collection and Payout lists (admin's sign-in is a one-hour sessionStorage JWT, too short for phone use); hide Settle and Extras for prepaid; keep them for 2026.
  - Map the new error texts in `friendlyCupError` / `cupTerms`.
- **Both:** derive "Windex Cup <year>" in Venmo notes from the season (BACKLOG item), and add `payment_model` to the clients' pool column lists.
- Terminology: "attending", never "finalist", in user-facing text.

## Locked decisions (Buzz, 2026-12-11)

1. Per-year `payment_model`. 2026 = postpaid, untouched, no backfill. 2027+ = prepaid. No pool-creation path hard-codes a model.
2. Itemized entry, one total: ATrain $10 and Parimutuel $50 for every bettor, Hat + pizza/beer $40 for attending players, optional add-ons per person (head cover $100). Attending means betting: $100 plus opt-ins. Amounts lock at the first Paid or when the pool opens, whichever comes first.
3. One Venmo request per person before the event; Mark Paid with a date.
4. Pay to play. Opt-ins are set before the request. A change after Paid is an adjustment line with its own request and Paid status. Still unpaid at payout time → deducted from that person's own payout; any shortfall → open receivable in reconciliation. A decrease is refunded in the payout pass.
5. At close, attending: with U = unplaced and S = money voided by scratches, refund min(U, S) and put the rest of U on himself. Not attending: U is refunded.
6. Scratch: freed money can be re-bet while betting is open. A scratch after close does not reopen; the tickets are voided and backers refunded in the payout pass. The scratched player's own bets on others stand, his unplaced money is refunded, and his hat/pizza/beer is not refunded unless the per-person override is set.
7. Payouts only, one pass, hub-and-spoke through the treasurer, no netting between people. Each line = winnings + refunds + reimbursements. People owed $0 aren't listed.
8. Reconciliation per year, kept for posterity. Betting money must reconcile to exactly $0; any extras residual is stated.
9. "Attending", never "finalist", in user-facing text.

Also decided:
- A paid bettor with no ATrain pick gets the $10 refunded; the ATrain pot is only the people who picked.
- The treasurer's own row is auto-paid, has no links, and counts in reconciliation.
- Attending but unpaid at close is a blocking error. The only way past it is the audited exclude override.

## Steps still pending (in order)

1. Build and type-check the screens listed above.
2. Deploy windex-admin and windex-expo, and verify each by pulling down the live bundle. Commit, push and deploy are one operation.
3. Create the 2027 pool only after the screens are live. Never run `tests/` files against production.
