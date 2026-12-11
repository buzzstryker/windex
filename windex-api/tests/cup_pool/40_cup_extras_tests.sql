-- Windex Cup Extras ledger tests (migration 071). Run by run.sh after
-- 30_cup_pick_lock_tests.sql (uses only 10_'s fixtures and t_as / t_eq / t_err).
\set QUIET on
SET client_min_messages = notice;

\echo
\echo '############ E0. Isolation: extras never reference betting settlement or the points ledger ############'
SELECT t_eq('extras functions never reference cup_payouts / cup_tickets / league_scores / season_standings',
  (SELECT count(*)::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname ~ '(cup_extra|cup_extras)'
      AND p.prosrc ~* '(cup_payouts|cup_tickets|league_scores|season_standings)'), '0');

\echo
\echo '############ E1. Items, charges, attendees ############'
RESET ROLE; SELECT t_system();
INSERT INTO public.seasons (id, group_id, start_date, end_date) VALUES
  ('test-s5', '4kKh0sk1QpSvjPE6p8VNKA', '2017-12-01', '2018-11-30');
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;   -- Buzz (treasurer)
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id)
VALUES ('e0000005-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-s5', 'bqlxMT63OrpmLySa7nix');

CREATE TEMP TABLE e_ids (k TEXT PRIMARY KEY, id UUID);
GRANT ALL ON e_ids TO authenticated;
INSERT INTO e_ids SELECT 'kit', cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', NULL, 'Hat + pizza + beer', 4000, true, 1);
INSERT INTO e_ids SELECT 'hc',  cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', NULL, 'Head cover', 10000, false, 2);
SELECT t_err('duplicate item name refused',
  $q$SELECT cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', NULL, 'Head cover', 1, false, 3)$q$, 'duplicate key|unique');
SELECT t_err('zero price refused',
  $q$SELECT cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', NULL, 'Free', 0, false, 3)$q$, 'check constraint');

SELECT t_eq('charge attendees: required items only, 4 players',
  cup_extra_charge_attendees('e0000005-0000-0000-0000-000000000000',
    ARRAY['rkzvcxQz6y4cbEG9Ja88', 'bqlxMT63OrpmLySa7nix', 'p_bk', 'p_colm'])::text, '4');
SELECT t_eq('charge attendees again: existing charges skipped',
  cup_extra_charge_attendees('e0000005-0000-0000-0000-000000000000', ARRAY['p_bk', 'qMStshNBGyuEfGxDTzHD'])::text, '1');
SELECT cup_extra_charge_set('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', (SELECT id FROM e_ids WHERE k = 'hc'), 1);
SELECT cup_extra_charge_set('e0000005-0000-0000-0000-000000000000', 'qMStshNBGyuEfGxDTzHD', (SELECT id FROM e_ids WHERE k = 'hc'), 2);
SELECT cup_extra_charge_set('e0000005-0000-0000-0000-000000000000', 'qMStshNBGyuEfGxDTzHD', (SELECT id FROM e_ids WHERE k = 'hc'), 1);
SELECT t_eq('charge_set updates qty in place',
  (SELECT count(*)::text || '/' || max(qty)::text FROM cup_extra_charges
    WHERE pool_id = 'e0000005-0000-0000-0000-000000000000' AND player_id = 'qMStshNBGyuEfGxDTzHD'
      AND item_id = (SELECT id FROM e_ids WHERE k = 'hc')), '1/1');

-- Price change does not reprice existing charges.
SELECT cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', (SELECT id FROM e_ids WHERE k = 'hc'), 'Head cover', 12000, false, 2);
SELECT t_eq('existing charge keeps frozen unit price',
  (SELECT unit_price_cents::text FROM cup_extra_charges
    WHERE player_id = 'bqlxMT63OrpmLySa7nix' AND item_id = (SELECT id FROM e_ids WHERE k = 'hc')), '10000');
SELECT cup_extra_item_upsert('e0000005-0000-0000-0000-000000000000', (SELECT id FROM e_ids WHERE k = 'hc'), 'Head cover', 10000, false, 2);
SELECT t_err('qty below 0 refused',
  $q$SELECT cup_extra_charge_set('e0000005-0000-0000-0000-000000000000', 'p_bk', (SELECT id FROM e_ids WHERE k = 'kit'), -1)$q$, 'qty');
SELECT t_err('item with charges cannot be deleted',
  $q$SELECT cup_extra_item_delete((SELECT id FROM e_ids WHERE k = 'kit'))$q$, 'has charges');

-- A charge's item must be in the same pool.
RESET ROLE; SELECT t_system();
SELECT t_err('charge with another pool''s item refused',
  $q$INSERT INTO cup_extra_charges (pool_id, player_id, item_id, qty, unit_price_cents)
     VALUES ('2023aaaa-0000-0000-0000-000000000000', 'p_bk', (SELECT id FROM e_ids WHERE k = 'kit'), 1, 4000)$q$,
  'is not in pool');
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;

\echo
\echo '############ E2. Payments, balances, refunds ############'
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'qMStshNBGyuEfGxDTzHD', 14000, '2026-12-05', 'Venmo');
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'p_bk', 5000, '2026-12-06', 'overpaid');
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 4000, '2026-12-06', 'treasurer self');
SELECT t_err('zero payment refused',
  $q$SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'p_bk', 0, '2026-12-06', NULL)$q$, 'check constraint');
SELECT t_eq('ledger balances (ordered: open balances first)',
  (SELECT string_agg(player_id || '=' || balance_cents, ' ' ORDER BY ord) FROM (
     SELECT player_id, balance_cents, row_number() OVER () ord
       FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000')) x),
  'bqlxMT63OrpmLySa7nix=14000 p_colm=4000 p_bk=-1000 rkzvcxQz6y4cbEG9Ja88=0 qMStshNBGyuEfGxDTzHD=0');
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'p_bk', -1000, '2026-12-07', 'refund');
SELECT t_eq('refund clears the credit',
  (SELECT balance_cents::text FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'p_bk'), '0');
SELECT t_eq('ledger line items',
  (SELECT jsonb_array_length(charges)::text || '/' || jsonb_array_length(payments)::text
     FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'qMStshNBGyuEfGxDTzHD'), '2/1');

\echo
\echo '############ E3. Request tracking ############'
SELECT t_eq('no request yet',
  (SELECT COALESCE(request_open::text, 'null') || '/' || COALESCE(last_request_cents::text, 'null')
     FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'p_colm'), 'false/null');
SELECT cup_extra_request_record('e0000005-0000-0000-0000-000000000000', 'p_colm', 4000, '2026-12-10', 'Venmo request');
SELECT cup_extra_request_record('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 14000, '2026-12-10', NULL);
SELECT t_eq('request recorded and open',
  (SELECT request_open::text || '/' || last_request_cents::text || '/' || last_request_on::text
     FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'p_colm'), 'true/4000/2026-12-10');
SELECT t_err('zero request refused',
  $q$SELECT cup_extra_request_record('e0000005-0000-0000-0000-000000000000', 'p_colm', 0, '2026-12-10', NULL)$q$, 'check constraint');
-- Payment the same day as the request, entered after it: closes the request.
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'p_colm', 4000, '2026-12-10', 'Venmo');
SELECT t_eq('payment after the request closes it',
  (SELECT request_open::text || '/' || balance_cents::text
     FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'p_colm'), 'false/0');
-- Payment dated before the request (an earlier partial) does not close a later request.
SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 4000, '2026-12-09', 'partial');
SELECT t_eq('earlier-dated payment leaves a later request open',
  (SELECT request_open::text FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000')
    WHERE player_id = 'bqlxMT63OrpmLySa7nix'), 'true');
-- Re-send: the latest request is reported.
SELECT cup_extra_request_record('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 10000, '2026-12-12', 're-send');
SELECT t_eq('re-send: latest request reported',
  (SELECT request_open::text || '/' || last_request_cents::text || '/' || last_request_on::text
     FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000') WHERE player_id = 'bqlxMT63OrpmLySa7nix'),
  'true/10000/2026-12-12');

\echo
\echo '############ E4. Expenses and summary ############'
SELECT cup_extra_expense_add('e0000005-0000-0000-0000-000000000000', 'Super Photo Gear', NULL, 70000, '2026-12-04', 'Hats');
SELECT cup_extra_expense_add('e0000005-0000-0000-0000-000000000000', 'Alan Miller', 'bqlxMT63OrpmLySa7nix', 16000, '2026-12-06', 'Pizza + beer');
INSERT INTO e_ids SELECT 'tmp', cup_extra_expense_add('e0000005-0000-0000-0000-000000000000', 'Oops', NULL, 100, '2026-12-06', 'mistake');
SELECT cup_extra_expense_delete((SELECT id FROM e_ids WHERE k = 'tmp'));
-- charged: kit 5×4000 + hc 2×10000 = 40000; collected: 14000+5000+4000-1000+4000+4000 = 30000
SELECT t_eq('summary charged/collected/spent/outstanding/out-of-pocket/projected',
  (SELECT concat_ws('/', charged_cents, collected_cents, spent_cents, outstanding_cents,
                    treasurer_out_of_pocket_cents, projected_out_of_pocket_cents)
     FROM get_cup_extras_summary('e0000005-0000-0000-0000-000000000000')),
  '40000/30000/86000/10000/56000/46000');
SELECT t_eq('every write audited',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'
      AND action IN ('extras_item_upsert', 'extras_charge_set', 'extras_charge_attendees', 'extras_payment_add',
                     'extras_request', 'extras_expense_add', 'extras_expense_delete')), '22');
SELECT t_eq('audit public details stay empty',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'
      AND action LIKE 'extras%' AND details <> '{}'::jsonb), '0');

\echo
\echo '############ E5. Access ############'
SELECT t_err('direct insert blocked (treasurer too)',
  $q$INSERT INTO cup_extra_payments (pool_id, player_id, amount_cents, paid_on)
     VALUES ('e0000005-0000-0000-0000-000000000000', 'p_bk', 1, '2026-12-10')$q$, 'permission denied|written only');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000002'); SET ROLE authenticated;   -- Atrain, plain member
SELECT t_err('member: payment_add refused',
  $q$SELECT cup_extra_payment_add('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', -99999, '2026-12-10', NULL)$q$, 'requires the treasurer');
SELECT t_err('member: request_record refused',
  $q$SELECT cup_extra_request_record('e0000005-0000-0000-0000-000000000000', 'p_bk', 100, '2026-12-10', NULL)$q$, 'requires the treasurer');
SELECT t_err('member: charge_set refused',
  $q$SELECT cup_extra_charge_set('e0000005-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', (SELECT id FROM cup_extra_items WHERE name = 'Head cover' AND pool_id = 'e0000005-0000-0000-0000-000000000000'), 0)$q$, 'requires the treasurer');
SELECT t_err('member: ledger refused',
  $q$SELECT * FROM get_cup_extras_ledger('e0000005-0000-0000-0000-000000000000')$q$, 'requires the treasurer');
SELECT t_err('member: summary refused',
  $q$SELECT * FROM get_cup_extras_summary('e0000005-0000-0000-0000-000000000000')$q$, 'requires the treasurer');
SELECT t_err('member: internal ledger helper not executable',
  $q$SELECT * FROM _cup_extras_ledger_rows('e0000005-0000-0000-0000-000000000000')$q$, 'permission denied');
SELECT t_eq('member sees own charges/payments only; no expenses/requests; items visible',
  (SELECT concat_ws('/',
     (SELECT count(*) FROM cup_extra_charges  WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'),
     (SELECT count(DISTINCT player_id) FROM cup_extra_charges WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'),
     (SELECT count(*) FROM cup_extra_payments WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'),
     (SELECT count(*) FROM cup_extra_expenses),
     (SELECT count(*) FROM cup_extra_requests),
     (SELECT count(*) FROM cup_extra_items    WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'))),
  '2/1/1/0/0/2');
SELECT t_eq('get_my_cup_extras: own rows',
  (SELECT string_agg(kind || ':' || label || ':' || amount_cents, ' ' ORDER BY kind, label)
     FROM get_my_cup_extras('e0000005-0000-0000-0000-000000000000')),
  'charge:Hat + pizza + beer:4000 charge:Head cover:10000 payment:partial:4000');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000016'); SET ROLE authenticated;   -- YC-only member
SELECT t_eq('non-member sees no items and no own extras',
  (SELECT count(*)::text FROM cup_extra_items WHERE pool_id = 'e0000005-0000-0000-0000-000000000000') || '/' ||
  (SELECT count(*)::text FROM get_my_cup_extras('e0000005-0000-0000-0000-000000000000')), '0/0');

RESET ROLE; SELECT t_system();
SELECT t_eq('privileges: RPCs authenticated-only, internals closed',
  concat_ws('/',
    has_function_privilege('authenticated', 'public.cup_extra_request_record(uuid, text, bigint, date, text)', 'EXECUTE'),
    has_function_privilege('anon',          'public.cup_extra_request_record(uuid, text, bigint, date, text)', 'EXECUTE'),
    has_function_privilege('anon',          'public.get_my_cup_extras(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public._cup_extras_ledger_rows(uuid)', 'EXECUTE'),
    has_function_privilege('authenticated', 'public._cup_extras_require_pool(uuid)', 'EXECUTE'),
    has_table_privilege('authenticated', 'public.cup_extra_requests', 'INSERT'),
    has_table_privilege('anon', 'public.cup_extra_requests', 'SELECT')),
  't/f/f/f/f/f/f');

\echo
\echo '############ E6. Betting settlement untouched ############'
SELECT t_eq('no cup_payouts rows for the extras pool',
  (SELECT count(*)::text FROM cup_payouts WHERE pool_id = 'e0000005-0000-0000-0000-000000000000'), '0');
