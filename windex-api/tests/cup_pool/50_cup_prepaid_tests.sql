-- Windex Cup prepaid entry tests (migrations 072-075). Run after 40 (reuses the
-- 10/20 fixture players and t_* helpers). Any FAIL aborts.
\set QUIET on
SET client_min_messages = notice;
RESET ROLE; SELECT t_system();
ALTER TABLE public.cup_pools ALTER COLUMN payment_model SET DEFAULT 'prepaid';   -- undo 09 (the shipped default)

INSERT INTO public.seasons (id, group_id, start_date, end_date) VALUES
  ('test-2027', '4kKh0sk1QpSvjPE6p8VNKA', '2026-12-01', '2027-11-30'),
  ('test-2028', '4kKh0sk1QpSvjPE6p8VNKA', '2027-12-01', '2028-11-30');

-- uuids: 01 Buzz (treasurer), 02 Atrain (subject), 03 BK, 04 Colm, 05 Chris, 10 NF1, 11 NF2.
\echo '############ P1. Setup: default model, seeded items, attending -> roster, collection list ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id)
VALUES ('2027aaaa-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-2027', 'bqlxMT63OrpmLySa7nix');
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('2027aaaa-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', true),
  ('2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', true),
  ('2027aaaa-0000-0000-0000-000000000000', 'p_bk', true),
  ('2027aaaa-0000-0000-0000-000000000000', 'p_colm', true),
  ('2027aaaa-0000-0000-0000-000000000000', 'a4SKiEpE8tWxPptWvXNU', true);
SELECT cup_entrant_add('2027aaaa-0000-0000-0000-000000000000', 'p_nf1');
SELECT cup_entrant_add('2027aaaa-0000-0000-0000-000000000000', 'p_nf2');
SELECT cup_entrant_set_option('2027aaaa-0000-0000-0000-000000000000', 'p_bk',
  (SELECT id FROM cup_entry_items WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND label = 'Club head cover'), 1);
SELECT t_eq('P1 new pool defaults to prepaid',
  (SELECT payment_model FROM cup_pools WHERE id = '2027aaaa-0000-0000-0000-000000000000'), 'prepaid');
SELECT t_eq('P1 seeded items (label:amount)',
  (SELECT string_agg(label || ':' || amount_cents, ', ' ORDER BY sort_order) FROM get_cup_entry_items('2027aaaa-0000-0000-0000-000000000000')),
  'ATrain Pool:1000, Cup Parimutuel:5000, Hat + pizza/beer:4000, Club head cover:10000');
SELECT t_eq('P1 roster = 5 attending + 2 added', (SELECT count(*)::text FROM get_cup_collection('2027aaaa-0000-0000-0000-000000000000')), '7');
SELECT t_eq('P1 BK memo (attending + opt-in)',
  (SELECT memo FROM get_cup_collection('2027aaaa-0000-0000-0000-000000000000') WHERE player_id = 'p_bk'),
  'Windex Cup 2027 entry: ATrain Pool $10 + Cup Parimutuel $50 + Hat + pizza/beer $40 + Club head cover $100 = $200');
SELECT t_eq('P1 NF1 (not attending) total', (SELECT total_cents::text FROM get_cup_collection('2027aaaa-0000-0000-0000-000000000000') WHERE player_id = 'p_nf1'), '6000');
SELECT t_err('P1 Paid with a stale amount is refused',
  $$SELECT cup_entrant_mark_paid('2027aaaa-0000-0000-0000-000000000000', 'p_nf1', 5000, '2026-12-05')$$, 'is now');

\echo '############ P2. Item lock at first Paid; payment model frozen ############'
SELECT cup_entrant_mark_paid('2027aaaa-0000-0000-0000-000000000000', 'p_bk', 20000, '2026-12-05');
SELECT t_err('P2 items locked after first Paid',
  $$SELECT cup_entry_item_upsert('2027aaaa-0000-0000-0000-000000000000', NULL, 'optional', 'Towel', 2000)$$, 'locked');
SELECT t_err('P2 stake columns locked after first Paid',
  $$UPDATE cup_pools SET parimutuel_max_cents = 6000 WHERE id = '2027aaaa-0000-0000-0000-000000000000'$$, 'locked once anyone has paid');
SELECT t_err('P2 payment model frozen after Paid',
  $$UPDATE cup_pools SET payment_model = 'postpaid' WHERE id = '2027aaaa-0000-0000-0000-000000000000'$$, 'payment_model is frozen');
SELECT cup_entrant_mark_paid('2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 10000, '2026-12-05');
SELECT cup_entrant_mark_paid('2027aaaa-0000-0000-0000-000000000000', 'p_colm', 10000, '2026-12-06');
SELECT cup_entrant_mark_paid('2027aaaa-0000-0000-0000-000000000000', 'p_nf1', 6000, '2026-12-06');
SELECT cup_open_pool('2027aaaa-0000-0000-0000-000000000000');
RESET ROLE;
SELECT t_eq('P2 treasurer auto-paid at open', (SELECT auto_paid::text || ':' || paid_cents FROM cup_entrants
  WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND player_id = 'rkzvcxQz6y4cbEG9Ja88'), 'true:10000');

\echo '############ P3. Pay to play; adjustments after Paid ############'
SELECT t_err('P3 unpaid cannot bet', $$SELECT t_bet('11', '2027aaaa-0000-0000-0000-000000000000', 'p_nf2', 'p_bk', 1000)$$, 'pending payment');
RESET ROLE;
SELECT t_err('P3 unpaid cannot pick', $$SELECT t_pick('11', '2027aaaa-0000-0000-0000-000000000000', 'p_nf2', 80)$$, 'pending payment');
RESET ROLE;
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_entrant_set_option('2027aaaa-0000-0000-0000-000000000000', 'p_bk',
  (SELECT id FROM cup_entry_items WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND label = 'Club head cover'), 2);
SELECT cup_entrant_set_option('2027aaaa-0000-0000-0000-000000000000', 'p_nf1',
  (SELECT id FROM cup_entry_items WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND label = 'Club head cover'), 1);
SELECT cup_entrant_set_option('2027aaaa-0000-0000-0000-000000000000', 'p_colm',
  (SELECT id FROM cup_entry_items WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND label = 'Club head cover'), 1);
SELECT cup_entry_adjustment_set_paid((SELECT id FROM cup_entry_adjustments WHERE player_id = 'p_bk'), true, '2026-12-08');
RESET ROLE;
SELECT t_eq('P3 three +$100 adjustments, BK''s paid; paid entry unchanged',
  (SELECT count(*) || ':' || count(paid_at) || ':' || sum(amount_cents) FROM cup_entry_adjustments WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000')
  || '/' || (SELECT paid_cents FROM cup_entrants WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND player_id = 'p_bk'),
  '3:1:30000/20000');

-- Bets + picks.
SELECT t_bet('03', '2027aaaa-0000-0000-0000-000000000000', 'p_bk', 'p_bk', 2000);        RESET ROLE;
SELECT t_bet('03', '2027aaaa-0000-0000-0000-000000000000', 'p_bk', 'bqlxMT63OrpmLySa7nix', 3000); RESET ROLE;
SELECT t_bet('02', '2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 'bqlxMT63OrpmLySa7nix', 1000); RESET ROLE;
SELECT t_bet('02', '2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 'p_colm', 1000); RESET ROLE;
SELECT t_bet('04', '2027aaaa-0000-0000-0000-000000000000', 'p_colm', 'p_colm', 1000);    RESET ROLE;
SELECT t_bet('04', '2027aaaa-0000-0000-0000-000000000000', 'p_colm', 'p_bk', 2000);      RESET ROLE;
SELECT t_bet('10', '2027aaaa-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 1000);       RESET ROLE;
SELECT t_bet('10', '2027aaaa-0000-0000-0000-000000000000', 'p_nf1', 'p_colm', 2000);     RESET ROLE;
SELECT t_bet('01', '2027aaaa-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'rkzvcxQz6y4cbEG9Ja88', 1000); RESET ROLE;
SELECT t_pick('03', '2027aaaa-0000-0000-0000-000000000000', 'p_bk', 80);                 RESET ROLE;
SELECT t_pick('02', '2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 85); RESET ROLE;
SELECT t_pick('04', '2027aaaa-0000-0000-0000-000000000000', 'p_colm', 90);               RESET ROLE;
SELECT t_pick('01', '2027aaaa-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 82); RESET ROLE;

\echo '############ P4. Scratch while open; close blocked by attending-but-unpaid; override ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_scratch_finalist('2027aaaa-0000-0000-0000-000000000000', 'p_colm', 'Colm out: back');
SELECT t_eq('P4 cup_close_warnings RPC returns the prepaid kinds only',
  (SELECT string_agg(DISTINCT kind, ',' ORDER BY kind) FROM cup_close_warnings('2027aaaa-0000-0000-0000-000000000000')
    WHERE kind NOT IN ('attending_unpaid', 'entrant_unpaid', 'paid_without_apool_pick')), NULL);
SELECT t_eq('P4 cup_close_warnings RPC flags Chris attending_unpaid',
  (SELECT count(*)::text FROM cup_close_warnings('2027aaaa-0000-0000-0000-000000000000')
    WHERE kind = 'attending_unpaid' AND player_id = 'a4SKiEpE8tWxPptWvXNU'), '1');
SELECT t_err('P4 close blocked: Chris attending, unpaid',
  $$SELECT cup_close_pool('2027aaaa-0000-0000-0000-000000000000')$$, 'attending but unpaid: Chris');
SELECT cup_entrant_exclude('2027aaaa-0000-0000-0000-000000000000', 'a4SKiEpE8tWxPptWvXNU', 'Chris never paid; not betting this year');
SELECT cup_close_pool('2027aaaa-0000-0000-0000-000000000000');
RESET ROLE;
SELECT t_eq('P4 exclusion audited', (SELECT count(*)::text FROM cup_pool_audit
  WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000' AND action = 'entrant_excluded' AND target_player_id = 'a4SKiEpE8tWxPptWvXNU'), '1');
SELECT t_eq('P4 placed at close (rule 5 + min(U,S) for Atrain)',
  (SELECT string_agg(player_id || '=' || parimutuel_cents || '/auto' || auto_placed_cents, ', ' ORDER BY player_id)
     FROM cup_close_entries WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=4000/auto3000, p_bk=5000/auto0, p_colm=2000/auto0, p_nf1=1000/auto0, rkzvcxQz6y4cbEG9Ja88=5000/auto4000');

\echo '############ P5. Resolve; one payout list ############'
INSERT INTO public.championship_results (season_id, group_id, player_id, place) VALUES
  ('test-2027', '4kKh0sk1QpSvjPE6p8VNKA', 'p_bk', 1),
  ('test-2027', '4kKh0sk1QpSvjPE6p8VNKA', 'bqlxMT63OrpmLySa7nix', 2),
  ('test-2027', '4kKh0sk1QpSvjPE6p8VNKA', 'rkzvcxQz6y4cbEG9Ja88', 3);
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET subject_gross_override = 84 WHERE id = '2027aaaa-0000-0000-0000-000000000000';
SELECT cup_entrant_set_attending_refund('2027aaaa-0000-0000-0000-000000000000', 'p_colm', true, 'scratched: back injury');
SELECT cup_extra_expense_add('2027aaaa-0000-0000-0000-000000000000', 'Atrain', 'bqlxMT63OrpmLySa7nix', 30000, '2027-12-12', 'pizza + beer');
SELECT cup_resolve_pool('2027aaaa-0000-0000-0000-000000000000');
SELECT t_eq('P5 payout list (total; deduction; receivable)',
  (SELECT string_agg(player_id || '=' || total_cents || ';' || deduction_cents || ';' || receivable_cents, ', ' ORDER BY player_id)
     FROM get_cup_payout_list('2027aaaa-0000-0000-0000-000000000000')),
  'bqlxMT63OrpmLySa7nix=35000;0;0, p_bk=6800;0;0, p_colm=3800;10000;0');
SELECT t_eq('P5 Colm lines',
  (SELECT string_agg(l ->> 'kind' || ':' || (l ->> 'amount_cents'), ' ') FROM get_cup_payout_list('2027aaaa-0000-0000-0000-000000000000') r,
          jsonb_array_elements(r.lines) l WHERE r.player_id = 'p_colm'),
  'parimutuel:6800 refund_scratch:1000 refund_unplaced:2000 refund_attending:4000 deduction:-10000');
SELECT t_err('P5 Sent with a stale amount refused',
  $$SELECT cup_payout_mark_sent('2027aaaa-0000-0000-0000-000000000000', 'p_bk', 6000)$$, 'is now');
SELECT t_err('P5 postpaid settlement refused', $$SELECT cup_set_settlement('2027aaaa-0000-0000-0000-000000000000', 'p_bk', true)$$, 'payout list');
SELECT cup_payout_mark_sent('2027aaaa-0000-0000-0000-000000000000', 'p_bk', 6800, '2027-12-14');
SELECT cup_payout_mark_sent('2027aaaa-0000-0000-0000-000000000000', 'p_colm', 3800, '2027-12-14');
SELECT t_err('P5 unresolve refused once sent', $$SELECT cup_unresolve_pool('2027aaaa-0000-0000-0000-000000000000', 'x')$$, 'unmark them first');
SELECT t_eq('P5 still resolved with one unsent', (SELECT status FROM cup_pools WHERE id = '2027aaaa-0000-0000-0000-000000000000'), 'resolved');
SELECT cup_payout_mark_sent('2027aaaa-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 35000, '2027-12-14');
SELECT t_err('P5 reimbursement change after sent refused',
  $$SELECT cup_extra_expense_add('2027aaaa-0000-0000-0000-000000000000', 'Atrain', 'bqlxMT63OrpmLySa7nix', 100, '2027-12-15', 'ice')$$, 'already sent');
RESET ROLE;
SELECT t_eq('P5 settled + reconciliation frozen', (SELECT status FROM cup_pools WHERE id = '2027aaaa-0000-0000-0000-000000000000')
  || '/' || (SELECT count(*) FROM cup_pool_reconciliation WHERE pool_id = '2027aaaa-0000-0000-0000-000000000000'), 'settled/1');

\echo '############ P6. Reconciliation ############'
SELECT t_eq('P6 betting reconciles to $0 (in/out/balance)',
  (SELECT (r -> 'betting' ->> 'collected_cents') || '/' || (r -> 'betting' ->> 'paid_out_cents') || '/' || (r -> 'betting' ->> 'balance_cents')
     FROM (SELECT _cup_reconciliation('2027aaaa-0000-0000-0000-000000000000') r) x), '30000/30000/0');
SELECT t_eq('P6 extras collected/refunded/spent/residual; receivable; remaining',
  (SELECT (r -> 'extras' ->> 'collected_cents') || '/' || (r -> 'extras' ->> 'refunded_cents') || '/' || (r -> 'extras' ->> 'spent_cents')
          || '/' || (r -> 'extras' ->> 'residual_cents') || '; ' || (r ->> 'receivables_open_cents') || '; ' || (r ->> 'remaining_cents')
     FROM (SELECT _cup_reconciliation('2027aaaa-0000-0000-0000-000000000000') r) x), '54400/4000/30000/20400; 1600; 20400');
SELECT t_eq('P6 collected by line item',
  (SELECT string_agg((i ->> 'label') || '=' || (i ->> 'cents'), ', ')
     FROM jsonb_array_elements(_cup_reconciliation('2027aaaa-0000-0000-0000-000000000000') -> 'collected' -> 'by_item') i),
  'ATrain Pool=5000, Cup Parimutuel=25000, Hat + pizza/beer=16000, Club head cover=10000');

\echo '############ P7. Scratch AFTER close in a prepaid pool: no reopen, refund in payout pass ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id)
VALUES ('2028aaaa-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-2028', 'bqlxMT63OrpmLySa7nix');
SELECT t_eq('P7 items copied from last prepaid year', (SELECT count(*)::text FROM cup_entry_items WHERE pool_id = '2028aaaa-0000-0000-0000-000000000000'), '4');
SELECT cup_entry_item_upsert('2028aaaa-0000-0000-0000-000000000000',
  (SELECT id FROM cup_entry_items WHERE pool_id = '2028aaaa-0000-0000-0000-000000000000' AND kind = 'atrain'), NULL, 'ATrain Pool', 0);
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('2028aaaa-0000-0000-0000-000000000000', 'p_bk', true),
  ('2028aaaa-0000-0000-0000-000000000000', 'p_colm', true),
  ('2028aaaa-0000-0000-0000-000000000000', 'a4SKiEpE8tWxPptWvXNU', true);
SELECT cup_entrant_mark_paid('2028aaaa-0000-0000-0000-000000000000', 'p_bk', 9000);
SELECT cup_entrant_mark_paid('2028aaaa-0000-0000-0000-000000000000', 'p_colm', 9000);
SELECT cup_entrant_mark_paid('2028aaaa-0000-0000-0000-000000000000', 'a4SKiEpE8tWxPptWvXNU', 9000);
SELECT cup_open_pool('2028aaaa-0000-0000-0000-000000000000');
RESET ROLE;
SELECT t_bet('03', '2028aaaa-0000-0000-0000-000000000000', 'p_bk', 'p_colm', 4000); RESET ROLE;   -- BK keeps the $10 minimum: auto $10 on self
SELECT t_bet('04', '2028aaaa-0000-0000-0000-000000000000', 'p_colm', 'p_colm', 1000); RESET ROLE;
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_close_pool('2028aaaa-0000-0000-0000-000000000000');
SELECT cup_scratch_finalist('2028aaaa-0000-0000-0000-000000000000', 'p_colm', 'Colm withdrew after the bell');
RESET ROLE;
SELECT t_eq('P7 still closed, closed once, never reopened',
  (SELECT status || '/' || times_closed FROM cup_pools WHERE id = '2028aaaa-0000-0000-0000-000000000000') || '/' ||
  (SELECT count(*) FROM cup_pool_audit WHERE pool_id = '2028aaaa-0000-0000-0000-000000000000' AND action = 'reopen'), 'closed/1/0');
SELECT t_eq('P7 snapshot rebuilt without Colm',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ', ' ORDER BY finalist_player_id) FROM cup_close_odds
    WHERE pool_id = '2028aaaa-0000-0000-0000-000000000000'), 'a4SKiEpE8tWxPptWvXNU=5000, p_bk=1000');
INSERT INTO public.championship_results (season_id, group_id, player_id, place) VALUES
  ('test-2028', '4kKh0sk1QpSvjPE6p8VNKA', 'a4SKiEpE8tWxPptWvXNU', 1);
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_resolve_pool('2028aaaa-0000-0000-0000-000000000000');
SELECT t_eq('P7 payouts: BK scratch refund, Colm refunds, Chris wins',
  (SELECT string_agg(player_id || '=' || total_cents, ', ' ORDER BY player_id) FROM get_cup_payout_list('2028aaaa-0000-0000-0000-000000000000')),
  'a4SKiEpE8tWxPptWvXNU=6000, p_bk=4000, p_colm=5000');
RESET ROLE;
SELECT t_eq('P7 betting reconciles to $0',
  (SELECT _cup_reconciliation('2028aaaa-0000-0000-0000-000000000000') -> 'betting' ->> 'balance_cents'), '0');

\echo '############ P8. Postpaid untouched ############'
SELECT t_eq('P8 legacy pools stay postpaid', (SELECT count(*)::text FROM cup_pools WHERE payment_model = 'postpaid'
  AND id NOT IN ('2027aaaa-0000-0000-0000-000000000000', '2028aaaa-0000-0000-0000-000000000000')),
  (SELECT count(*)::text FROM cup_pools WHERE id NOT IN ('2027aaaa-0000-0000-0000-000000000000', '2028aaaa-0000-0000-0000-000000000000')));
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_err('P8 prepaid RPCs refuse a postpaid pool', $$SELECT cup_entrant_add('2026bbbb-0000-0000-0000-000000000000', 'p_bk')$$, 'postpaid');
SELECT t_err('P8 071 extras ledger refuses a prepaid pool',
  $$SELECT cup_extra_item_upsert('2027aaaa-0000-0000-0000-000000000000', NULL, 'Hat', 4000, true)$$, 'prepaid pool collects extras');
SELECT t_eq('P8 2026-style reconciliation (read-only) balances',
  (SELECT get_cup_reconciliation('2026bbbb-0000-0000-0000-000000000000') -> 'betting' ->> 'balance_cents'), '0');
RESET ROLE;

\echo '############ P9. Privileges ############'
SELECT t_eq('P9 internals not client-executable',
  (has_function_privilege('authenticated', 'public._cup_prepaid_payout_rows(uuid)', 'EXECUTE') OR
   has_function_privilege('authenticated', 'public._cup_entrant_pay(uuid, text, bigint, date, boolean)', 'EXECUTE') OR
   has_function_privilege('anon', 'public.get_cup_collection(uuid)', 'EXECUTE'))::text, 'false');
SELECT t_err('P9 non-treasurer cannot read the collection list',
  $$SELECT t_as('00000000-0000-0000-0000-000000000003'); SET LOCAL ROLE authenticated; SELECT * FROM get_cup_collection('2027aaaa-0000-0000-0000-000000000000')$$,
  'requires the treasurer');
RESET ROLE;
