-- Windex Cup betting tests (migrations 063-065). Run by run.sh; any FAIL aborts.
\set QUIET on
SET client_min_messages = notice;

-- ---------------------------------------------------------------------------
-- Test helpers
-- ---------------------------------------------------------------------------
CREATE FUNCTION t_as(p_uid UUID) RETURNS VOID LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims',
                    json_build_object('sub', p_uid, 'role', 'authenticated')::text, false);
$$;
CREATE FUNCTION t_system() RETURNS VOID LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', '', false);
$$;
CREATE FUNCTION t_eq(p_label TEXT, p_actual TEXT, p_expected TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN
    RAISE EXCEPTION 'FAIL %: expected [%] got [%]', p_label, p_expected, p_actual;
  END IF;
  RAISE NOTICE 'PASS %', p_label;
END $$;
CREATE FUNCTION t_err(p_label TEXT, p_sql TEXT, p_pattern TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
  v_ok  BOOLEAN := false;
  v_msg TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
    v_ok := true;
  EXCEPTION WHEN OTHERS THEN
    v_msg := SQLERRM;
  END;
  IF v_ok THEN RAISE EXCEPTION 'FAIL %: expected an error, statement succeeded', p_label; END IF;
  IF v_msg !~* p_pattern THEN RAISE EXCEPTION 'FAIL %: wrong error [%]', p_label, v_msg; END IF;
  RAISE NOTICE 'PASS % -> %', p_label, v_msg;
END $$;

-- ---------------------------------------------------------------------------
-- Fixture: groups, players, memberships, seasons
-- ---------------------------------------------------------------------------
-- uuids: ...0001 buzz (treasurer / super admin), others follow.
INSERT INTO auth.users (id) SELECT ('00000000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid
  FROM generate_series(1, 20) n;

INSERT INTO public.groups (id, name, season_start_month) VALUES
  ('4kKh0sk1QpSvjPE6p8VNKA', 'Windex Cup', 12),
  ('a-f-NDMUNTtGA6JxDT8S9CQ', 'YC Windex', 9);

-- Display names only (no real names). Real player ids where the repo already
-- records them (migration 025): Buzz, Atrain, Chris, Rosie, FJ. Test-only ids
-- (p_*) for everyone else.
INSERT INTO public.players (id, user_id, display_name, venmo_handle, is_super_admin, is_heckler, retired_at) VALUES
  ('rkzvcxQz6y4cbEG9Ja88', '00000000-0000-0000-0000-000000000001', 'Buzz',   'buzz-v',   1, false, NULL),
  ('bqlxMT63OrpmLySa7nix', '00000000-0000-0000-0000-000000000002', 'Atrain', 'atrain-v', 0, false, NULL),
  ('p_bk',                 '00000000-0000-0000-0000-000000000003', 'BK',     'bk-v',     0, false, NULL),
  ('p_colm',               '00000000-0000-0000-0000-000000000004', 'Colm',   NULL,       0, false, NULL),
  ('a4SKiEpE8tWxPptWvXNU', '00000000-0000-0000-0000-000000000005', 'Chris',  NULL,       0, false, NULL),
  ('mGOrrykGEwNu44EBsj0z', '00000000-0000-0000-0000-000000000006', 'Rosie',  NULL,       0, false, NULL),
  ('qMStshNBGyuEfGxDTzHD', '00000000-0000-0000-0000-000000000007', 'FJ',     NULL,       0, false, NULL),
  ('p_cal',                '00000000-0000-0000-0000-000000000008', 'Cal',    NULL,       0, false, NULL),
  ('p_dietz',              '00000000-0000-0000-0000-000000000009', 'Dietz',  NULL,       0, false, NULL),
  ('p_nf1',    '00000000-0000-0000-0000-000000000010', 'NF1',   'nf1-v', 0, false, NULL),
  ('p_nf2',    '00000000-0000-0000-0000-000000000011', 'NF2',   'nf2-v', 0, false, NULL),
  ('p_nf3',    '00000000-0000-0000-0000-000000000012', 'NF3',   NULL,    0, false, NULL),
  ('p_gallery','00000000-0000-0000-0000-000000000013', 'Gal',   NULL,    0, true,  NULL),
  ('p_retired','00000000-0000-0000-0000-000000000014', 'Ret',   NULL,    0, false, now()),
  ('p_inact',  '00000000-0000-0000-0000-000000000015', 'Inact', NULL,    0, false, NULL),
  ('p_yc',     '00000000-0000-0000-0000-000000000016', 'YC',    NULL,    0, false, NULL);

INSERT INTO public.group_members (id, group_id, player_id, is_active)
SELECT 'gm_' || p.id, '4kKh0sk1QpSvjPE6p8VNKA', p.id, CASE WHEN p.id = 'p_inact' THEN 0 ELSE 1 END
  FROM public.players p WHERE p.id NOT IN ('p_gallery', 'p_yc');
INSERT INTO public.group_members (id, group_id, player_id) VALUES ('gm_yc', 'a-f-NDMUNTtGA6JxDT8S9CQ', 'p_yc');

INSERT INTO public.seasons (id, group_id, start_date, end_date) VALUES
  ('AUE4-xpZRyeLb8zGE6vRcA', '4kKh0sk1QpSvjPE6p8VNKA', '2022-12-01', '2023-11-30'),  -- real 2023 id
  ('test-2026',  '4kKh0sk1QpSvjPE6p8VNKA', '2025-12-01', '2026-11-30'),
  ('test-dh',    '4kKh0sk1QpSvjPE6p8VNKA', '2019-12-01', '2020-11-30'),
  ('test-ub',    '4kKh0sk1QpSvjPE6p8VNKA', '2020-12-01', '2021-11-30'),
  ('test-ap',    '4kKh0sk1QpSvjPE6p8VNKA', '2021-12-01', '2022-11-30'),
  ('yc-2026',    'a-f-NDMUNTtGA6JxDT8S9CQ', '2025-09-01', '2026-08-31');

\echo
\echo '############ 0. Isolation: no cup migration references the points ledger ############'
SELECT t_eq('063-065 never reference league_scores / season_standings(_final)',
  (SELECT count(*)::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND (p.proname LIKE '%cup%')
      AND p.prosrc ~* '(league_scores|season_standings)'), '0');

\echo
\echo '############ 1. 2023 historical fixture (real sheet grid; $50 / $5 units / 9 = 9 / WTA; Buzz won) ############'
INSERT INTO public.cup_pools (id, group_id, season_id, subject_player_id, status, is_historical,
                              apool_stake_cents, parimutuel_max_cents, unit_cents, min_self_stake_cents)
VALUES ('2023aaaa-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'AUE4-xpZRyeLb8zGE6vRcA',
        'bqlxMT63OrpmLySa7nix', 'open', true, 0, 5000, 500, 0);

-- 2023 Windex Cup sheet. Rows = bettor, columns = finalist, dollars. Display names only.
CREATE TEMP TABLE grid_2023 (bettor TEXT, finalist TEXT, dollars INT);
INSERT INTO grid_2023 VALUES
  ('BK','BK',10), ('BK','Colm',5), ('BK','Buzz',5), ('BK','Chris',10), ('BK','Dietz',5), ('BK','FJ',5), ('BK','Rosie',10),
  ('Atrain','BK',5), ('Atrain','Atrain',10), ('Atrain','Colm',5), ('Atrain','Buzz',5), ('Atrain','Cal',5),
    ('Atrain','Chris',5), ('Atrain','Dietz',5), ('Atrain','FJ',5), ('Atrain','Rosie',5),
  ('Colm','BK',20), ('Colm','Colm',10), ('Colm','FJ',20),
  ('Buzz','BK',10), ('Buzz','Colm',5), ('Buzz','Buzz',25), ('Buzz','FJ',5), ('Buzz','Rosie',5),
  ('Cal','BK',20), ('Cal','Cal',10), ('Cal','Chris',10), ('Cal','FJ',10),
  ('Chris','BK',5), ('Chris','Colm',5), ('Chris','Buzz',10), ('Chris','Chris',10), ('Chris','FJ',10), ('Chris','Rosie',10),
  ('Dietz','BK',10), ('Dietz','Dietz',20), ('Dietz','FJ',10), ('Dietz','Rosie',10),
  ('FJ','BK',5), ('FJ','Atrain',5), ('FJ','Colm',5), ('FJ','Buzz',10), ('FJ','FJ',15), ('FJ','Rosie',10),
  ('Rosie','BK',25), ('Rosie','Rosie',25);
GRANT SELECT ON grid_2023 TO authenticated;

INSERT INTO public.cup_pool_finalists (pool_id, player_id, is_attending)
SELECT '2023aaaa-0000-0000-0000-000000000000', p.id, true FROM public.players p
 WHERE p.display_name IN (SELECT DISTINCT finalist FROM grid_2023);
INSERT INTO public.cup_entries (pool_id, player_id)
SELECT '2023aaaa-0000-0000-0000-000000000000', p.id FROM public.players p WHERE p.display_name IN (SELECT DISTINCT bettor FROM grid_2023);
INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents)
SELECT '2023aaaa-0000-0000-0000-000000000000', b.id, f.id, g.dollars * 100
  FROM grid_2023 g JOIN public.players b ON b.display_name = g.bettor JOIN public.players f ON f.display_name = g.finalist;

SELECT t_eq('2023: 9 bettors = 9 finalists, every bettor $50, $5 units',
  (SELECT count(DISTINCT bettor_player_id) || '/' || count(DISTINCT finalist_player_id) || '/' ||
          bool_and(amount_cents % 500 = 0)
     FROM cup_tickets WHERE pool_id = '2023aaaa-0000-0000-0000-000000000000') || '/' ||
  (SELECT bool_and(s = 5000)::text FROM (SELECT sum(amount_cents) s FROM cup_tickets WHERE pool_id = '2023aaaa-0000-0000-0000-000000000000'
                                          GROUP BY bettor_player_id) x), '9/9/true/true');
SELECT t_err('2023: $5 unit enforced',
  $$INSERT INTO cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents)
    VALUES ('2023aaaa-0000-0000-0000-000000000000','p_dietz','p_dietz',100)$$, 'multiple of the 500');
SELECT t_err('2023: $50 max enforced',
  $$INSERT INTO cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents)
    VALUES ('2023aaaa-0000-0000-0000-000000000000','p_dietz','p_dietz',500)$$, 'exceeds the 5000');

INSERT INTO public.championship_results (season_id, group_id, player_id, place)
VALUES ('AUE4-xpZRyeLb8zGE6vRcA', '4kKh0sk1QpSvjPE6p8VNKA', 'rkzvcxQz6y4cbEG9Ja88', 1);   -- Buzz (confirmed)

SELECT public._cup_close_core('2023aaaa-0000-0000-0000-000000000000', NULL) ->> 'pool_total_cents' AS pool_2023_total;
SELECT t_eq('2023: no auto-placement on a historical pool',
  (SELECT count(*)::text FROM cup_tickets WHERE pool_id = '2023aaaa-0000-0000-0000-000000000000' AND is_auto), '0');
\echo '2023 closing tote (column totals):'
SELECT p.display_name AS finalist, o.total_cents / 100 AS dollars, o.implied_pct, o.odds_to_one
  FROM cup_close_odds o JOIN players p ON p.id = o.finalist_player_id
 WHERE o.pool_id = '2023aaaa-0000-0000-0000-000000000000' ORDER BY o.total_cents DESC, p.display_name;
SELECT t_eq('2023: column totals BK 110, FJ 80, Rosie 75, Buzz 55, Colm 35, Chris 35, Dietz 30, Atrain 15, Cal 15',
  (SELECT string_agg(p.display_name || ' ' || (o.total_cents / 100), ', ' ORDER BY o.total_cents DESC, p.display_name)
     FROM cup_close_odds o JOIN players p ON p.id = o.finalist_player_id WHERE o.pool_id = '2023aaaa-0000-0000-0000-000000000000'),
  'BK 110, FJ 80, Rosie 75, Buzz 55, Chris 35, Colm 35, Dietz 30, Atrain 15, Cal 15');
SELECT t_eq('2023: pool $450', (SELECT max(pool_total_cents)::text FROM cup_close_odds WHERE pool_id = '2023aaaa-0000-0000-0000-000000000000'), '45000');

-- Every finalist as hypothetical winner: largest-remainder payouts sum to 45000, nets zero-sum,
-- and only that finalist's backers are paid.
DO $$
DECLARE
  f RECORD;
  v_paid BIGINT; v_net BIGINT; v_wrong INT;
BEGIN
  FOR f IN SELECT p.id, p.display_name FROM cup_pool_finalists cf JOIN players p ON p.id = cf.player_id
            WHERE cf.pool_id = '2023aaaa-0000-0000-0000-000000000000' ORDER BY p.display_name LOOP
    DELETE FROM championship_results WHERE season_id = 'AUE4-xpZRyeLb8zGE6vRcA';
    INSERT INTO championship_results (season_id, group_id, player_id, place)
    VALUES ('AUE4-xpZRyeLb8zGE6vRcA', '4kKh0sk1QpSvjPE6p8VNKA', f.id, 1);
    SELECT sum(parimutuel_payout_cents), sum(net_cents),
           count(*) FILTER (WHERE parimutuel_payout_cents > 0 AND NOT EXISTS (
             SELECT 1 FROM cup_close_stakes s WHERE s.pool_id = '2023aaaa-0000-0000-0000-000000000000'
               AND s.bettor_player_id = c.player_id AND s.finalist_player_id = f.id))
      INTO v_paid, v_net, v_wrong
      FROM _cup_compute_payouts('2023aaaa-0000-0000-0000-000000000000') c;
    IF v_paid <> 45000 OR v_net <> 0 OR v_wrong <> 0 THEN
      RAISE EXCEPTION 'FAIL 2023 hypothetical winner %: paid % net % non-backers paid %', f.display_name, v_paid, v_net, v_wrong;
    END IF;
    RAISE NOTICE 'PASS 2023 hypothetical winner %: payouts sum 45000, nets 0, only backers paid', f.display_name;
  END LOOP;
  DELETE FROM championship_results WHERE season_id = 'AUE4-xpZRyeLb8zGE6vRcA';
  INSERT INTO championship_results (season_id, group_id, player_id, place)
  VALUES ('AUE4-xpZRyeLb8zGE6vRcA', '4kKh0sk1QpSvjPE6p8VNKA', 'rkzvcxQz6y4cbEG9Ja88', 1);   -- back to Buzz
END $$;

SELECT public._cup_resolve_core('2023aaaa-0000-0000-0000-000000000000', NULL) ->> 'status' AS pool_2023_status;
\echo '2023 actual payouts (Buzz wins; Buzz backed $55 of $450):'
SELECT p.display_name, c.parimutuel_payout_cents AS pari, c.owed_cents AS owed, c.net_cents AS net
  FROM cup_payouts c JOIN players p ON p.id = c.player_id
 WHERE c.pool_id = '2023aaaa-0000-0000-0000-000000000000' ORDER BY c.net_cents DESC, p.display_name;
SELECT t_eq('2023 actual: Buzz 20454, Chris 8182, FJ 8182, BK 4091, Atrain 4091',
  (SELECT string_agg(p.display_name || ' ' || c.parimutuel_payout_cents, ', '
                     ORDER BY c.parimutuel_payout_cents DESC, p.display_name)
     FROM cup_payouts c JOIN players p ON p.id = c.player_id
    WHERE c.pool_id = '2023aaaa-0000-0000-0000-000000000000' AND c.parimutuel_payout_cents > 0),
  'Buzz 20454, Chris 8182, FJ 8182, Atrain 4091, BK 4091');
SELECT t_eq('2023 actual: payouts sum 45000, nets zero-sum',
  (SELECT sum(parimutuel_payout_cents) || '/' || sum(net_cents) FROM cup_payouts WHERE pool_id = '2023aaaa-0000-0000-0000-000000000000'), '45000/0');
SELECT t_eq('2023 posterity: winner Buzz at 7.1818-1, favorite BK, longest shots Atrain + Cal, best bettor Buzz +15454',
  (SELECT p.display_name || ' ' || (r.cup_winners->0->>'odds_to_one')
          || ' fav=' || (SELECT string_agg(display_name, ',' ORDER BY display_name) FROM players WHERE id = ANY (r.favorite_ids))
          || ' long=' || (SELECT string_agg(display_name, ',' ORDER BY display_name) FROM players WHERE id = ANY (r.longest_shot_ids))
          || ' best=' || (SELECT string_agg(display_name, ',' ORDER BY display_name) FROM players WHERE id = ANY (r.best_bettor_ids))
          || ' ' || r.best_bettor_net_cents
     FROM cup_pool_results r JOIN players p ON p.id = (r.cup_winners->0->>'player_id') WHERE r.pool_id = '2023aaaa-0000-0000-0000-000000000000'),
  'Buzz 7.1818 fav=BK long=Atrain,Cal best=Buzz 15454');

\echo
\echo '############ 2. Live pool: setup, eligibility, limits, append-only, visibility ############'
SELECT t_as('00000000-0000-0000-0000-000000000001');   -- Buzz (treasurer)
SET ROLE authenticated;
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, closes_at, soft_deadline_at, soft_deadline_cents)
VALUES ('2026bbbb-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-2026',
        'bqlxMT63OrpmLySa7nix', now() + interval '7 days', now() + interval '3 days', 2000);
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', true),
  ('2026bbbb-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', true),
  ('2026bbbb-0000-0000-0000-000000000000', 'p_bk', true),
  ('2026bbbb-0000-0000-0000-000000000000', 'p_colm', true);
SELECT t_eq('defaults: A-Pool 1000, parimutuel max 5000, unit 100, min self 1000, place_shares {1.0}',
  (SELECT apool_stake_cents || '/' || parimutuel_max_cents || '/' || unit_cents || '/' || min_self_stake_cents
          || '/' || place_shares::text FROM cup_pools WHERE id = '2026bbbb-0000-0000-0000-000000000000'),
  '1000/5000/100/1000/{1.0}');
SELECT t_err('treasurer cannot create a historical pool from the app',
  $$INSERT INTO cup_pools (group_id, season_id, subject_player_id, is_historical)
    VALUES ('4kKh0sk1QpSvjPE6p8VNKA', 'test-ap', 'bqlxMT63OrpmLySa7nix', true)$$, 'backfill migration');
SELECT t_err('pool group must match season group',
  $$INSERT INTO cup_pools (group_id, season_id, subject_player_id)
    VALUES ('4kKh0sk1QpSvjPE6p8VNKA', 'yc-2026', 'bqlxMT63OrpmLySa7nix')$$, 'does not belong');
SELECT t_err('place_shares must sum to 1',
  $$UPDATE cup_pools SET place_shares = '{0.6,0.3}' WHERE id = '2026bbbb-0000-0000-0000-000000000000'$$, 'cup_pools_place_shares');
SELECT t_err('status cannot be PATCHed directly',
  $$UPDATE cup_pools SET status = 'open' WHERE id = '2026bbbb-0000-0000-0000-000000000000'$$, 'lifecycle columns');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000010'); SET ROLE authenticated;  -- NF1
SELECT t_err('betting before open is refused',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 'rkzvcxQz6y4cbEG9Ja88', 1000)$$, 'not open');
SELECT t_err('non-treasurer cannot open',
  $$SELECT cup_open_pool('2026bbbb-0000-0000-0000-000000000000')$$, 'requires the treasurer');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;  -- Buzz
SELECT cup_open_pool('2026bbbb-0000-0000-0000-000000000000');
SELECT t_err('config frozen once open',
  $$UPDATE cup_pools SET parimutuel_max_cents = 6000 WHERE id = '2026bbbb-0000-0000-0000-000000000000'$$, 'frozen');
SELECT t_err('finalists frozen once open',
  $$INSERT INTO cup_pool_finalists (pool_id, player_id) VALUES ('2026bbbb-0000-0000-0000-000000000000','mGOrrykGEwNu44EBsj0z')$$, 'draft');

-- Eligibility
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000013'); SET ROLE authenticated;
SELECT t_err('Gallery user cannot bet',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_gallery', 'p_bk', 100)$$, 'not a current member');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000014'); SET ROLE authenticated;
SELECT t_err('retired member cannot bet',
  $$SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'p_retired', 80)$$, 'not a current member');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000015'); SET ROLE authenticated;
SELECT t_err('inactive membership cannot bet',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_inact', 'p_bk', 100)$$, 'not a current member');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000016'); SET ROLE authenticated;
SELECT t_err('YC Windex member cannot bet (and cannot see the pool)',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_yc', 'p_bk', 100)$$, 'not a current member');
SELECT t_eq('YC Windex member sees no cup pool', (SELECT count(*)::text FROM cup_pools), '0');

-- Bets. Buzz (finalist): 1000 self + 2000 on ATrain, pick 88.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_err('cannot bet as someone else',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 100)$$, 'is not you');
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'rkzvcxQz6y4cbEG9Ja88', 1000);
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'bqlxMT63OrpmLySa7nix', 2000);
SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 88);

-- ATrain (finalist, subject): pick only, 84.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000002'); SET ROLE authenticated;
SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 84);
-- 067: a pick is final on first submit; a second submit is refused (still one row, first value).
SELECT t_err('second pick submit refused (locked)',
  $$SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 83)$$,
  'Your ATrain Pool pick is locked');
SELECT t_eq('locked pick unchanged (one row, first value)',
  (SELECT count(*) || '/' || max(predicted_gross) FROM cup_apool_picks WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '1/84');
SELECT t_eq('predicted_gross is an integer column (whole strokes)',
  (SELECT data_type FROM information_schema.columns WHERE table_name = 'cup_apool_picks' AND column_name = 'predicted_gross'),
  'integer');

-- BK (finalist): 4000 on Buzz (the cap on others), pick 90.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000003'); SET ROLE authenticated;
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 'rkzvcxQz6y4cbEG9Ja88', 4000);
SELECT t_err('finalist: at most 4000 on others',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 'bqlxMT63OrpmLySa7nix', 100)$$, 'at most 4000');
SELECT t_err('unit is $1',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 'p_bk', 150)$$, 'multiple of the 100');
SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 90);

-- NF1: full 5000 (3000 Buzz, 2000 BK), pick 86.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000010'); SET ROLE authenticated;
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 'rkzvcxQz6y4cbEG9Ja88', 3000);
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 2000);
SELECT t_err('non-finalist: 5000 max',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 100)$$, 'exceeds the 5000');
SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'p_nf1', 86);
SELECT t_err('bettor cannot UPDATE a ticket',
  $$UPDATE cup_tickets SET amount_cents = 100 WHERE bettor_player_id = 'p_nf1'$$, 'permission denied');
SELECT t_err('bettor cannot DELETE a ticket',
  $$DELETE FROM cup_tickets WHERE bettor_player_id = 'p_nf1'$$, 'permission denied');
SELECT t_err('bettor cannot INSERT a ticket directly',
  $$INSERT INTO cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents)
    VALUES ('2026bbbb-0000-0000-0000-000000000000','p_nf1','p_bk',100)$$, 'permission denied');
SELECT t_err('bettor cannot UPDATE a pick',
  $$UPDATE cup_apool_picks SET predicted_gross = 70 WHERE player_id = 'p_nf1'$$, 'permission denied');

-- NF2: 2000 on ATrain, never picks.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf2', 'bqlxMT63OrpmLySa7nix', 2000);
SELECT t_eq('during window: NF2 sees only own tickets', (SELECT count(*)::text FROM cup_tickets WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '1');
SELECT t_eq('during window: NF2 sees only own pick (none)', (SELECT count(*)::text FROM cup_apool_picks WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '0');
SELECT t_eq('during window: tote board visible (Buzz 8000, ATrain 4000, BK 2000, Colm 0)',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ',' ORDER BY finalist_player_id) FROM cup_tote_totals WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=4000,p_bk=2000,p_colm=0,rkzvcxQz6y4cbEG9Ja88=8000');

-- NF3: 1000 on Colm + 500 on ATrain (voided later), no own pick.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000012'); SET ROLE authenticated;
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'p_colm', 1000);
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'bqlxMT63OrpmLySa7nix', 500);

\echo 'Live tote board during the window (get_cup_tote):'
SELECT * FROM get_cup_tote('2026bbbb-0000-0000-0000-000000000000');
\echo 'Coarse progress during the window (no exact or unplaced amounts):'
SELECT player_id, milestone, has_apool_pick FROM cup_entry_progress WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' ORDER BY player_id;
SELECT t_eq('milestones (soft deadline 2000 / max 5000): Buzz 3000 met, ATrain 0 not_started, BK 4000 met, NF1 complete, NF2 2000 met, NF3 1500 not_started',
  (SELECT string_agg(player_id || '=' || milestone, ',' ORDER BY player_id) FROM cup_entry_progress WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=not_started,p_bk=deadline_met,p_nf1=complete,p_nf2=deadline_met,p_nf3=not_started,rkzvcxQz6y4cbEG9Ja88=deadline_met');
SELECT t_eq('progress table carries no amount columns',
  (SELECT count(*)::text FROM information_schema.columns
    WHERE table_name = 'cup_entry_progress' AND column_name ~ 'cents|amount|balance'), '0');

\echo
\echo '############ 3. Hard close, treasurer visibility + corrections after closes_at, warnings ############'
-- Hard close: move closes_at into the past (allowed while open), then try to bet / re-pick.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '2026bbbb-0000-0000-0000-000000000000';
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000012'); SET ROLE authenticated;
SELECT t_err('hard close: ticket after closes_at refused',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'p_colm', 100)$$, 'closed at');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000002'); SET ROLE authenticated;
SELECT t_err('hard close: bettor pick change after closes_at refused',
  $$SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 70)$$, 'closed at');

-- Fix 1: the treasurer (super admin AND a bettor) sees only own tickets/pick before close.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_eq('pre-close: super admin sees only own tickets', (SELECT string_agg(DISTINCT bettor_player_id, ',')
   FROM cup_tickets WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), 'rkzvcxQz6y4cbEG9Ja88');
SELECT t_eq('pre-close: super admin sees only own pick', (SELECT string_agg(player_id, ',')
   FROM cup_apool_picks WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), 'rkzvcxQz6y4cbEG9Ja88');
SELECT t_err('view_bettor needs a reason',
  $$SELECT * FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', '')$$, 'reason is required');
\echo 'Audited treasurer view of NF3 (only way to see another bettor pre-close):'
SELECT * FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'NF3 asked to move the $5');

-- Fix 3: corrections work after closes_at (status still open).
SELECT cup_void_ticket((SELECT ticket_id FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'find ticket to void')
                         WHERE amount_cents = 500), 'NF3 asked to move the $5 — placed in error');
SELECT t_err('a ticket voids once',
  $$SELECT cup_void_ticket((SELECT ticket_id FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'retry')
                             WHERE amount_cents = 500), 'again')$$, 'already voided');
SELECT t_err('corrections need a reason',
  $$SELECT cup_correct_pick('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 91, ' ')$$, 'reason is required');
SELECT t_eq('void restores ATrain tote total', (SELECT total_cents::text FROM cup_tote_totals
   WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND finalist_player_id = 'bqlxMT63OrpmLySa7nix'), '4000');
\echo 'Close-screen warnings before the proxy pick:'
SELECT * FROM cup_close_warnings('2026bbbb-0000-0000-0000-000000000000');
SELECT cup_proxy_pick('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 80, 'NF3 texted the pick to the treasurer');
SELECT cup_correct_pick('2026bbbb-0000-0000-0000-000000000000', 'p_bk', 90, 'BK confirmed 90 (no change) — exercising the path after closes_at');
SELECT t_eq('warnings after proxy: Colm attending/not entered, NF2 no pick',
  (SELECT string_agg(kind || ':' || player_id, ',' ORDER BY kind, player_id)
     FROM cup_close_warnings('2026bbbb-0000-0000-0000-000000000000')),
  'attendee_not_entered:p_colm,entrant_without_apool_pick:p_nf2');
SELECT t_eq('audit trail', (SELECT string_agg(action, ',' ORDER BY id) FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'open,view_bettor,view_bettor,void_ticket,proxy_pick,correct_pick');  -- the 'retry' view inside the failed void rolled back with it

-- Integrity 2: treasurer self-dealing block (Buzz is the treasurer AND a bettor).
SELECT t_err('self-dealing: cannot void own ticket',
  $$SELECT cup_void_ticket((SELECT id FROM cup_tickets WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'
                              AND bettor_player_id = 'rkzvcxQz6y4cbEG9Ja88' LIMIT 1), 'mine')$$, 'self-dealing');
SELECT t_err('self-dealing: cannot proxy-pick for self',
  $$SELECT cup_proxy_pick('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 85, 'mine')$$, 'self-dealing');
SELECT t_err('self-dealing: cannot correct own pick',
  $$SELECT cup_correct_pick('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 85, 'mine')$$, 'self-dealing');
SELECT t_err('self-dealing: cannot treasurer-view self',
  $$SELECT * FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'mine')$$, 'self-dealing');

-- Integrity 1: audit trail visible LIVE to Windex Cup members; allocation specifics sealed until close.
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;   -- NF2, plain member
SELECT t_eq('audit visible live to a member (6 rows, pre-close)',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '6');
\echo 'Audit trail as a plain member, during the window:'
SELECT id, action, target_player_id, details FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' ORDER BY id;
SELECT t_eq('public audit details hold at most a ticket id (no reason, amounts or picks)',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'
    AND (details - 'ticket_id') <> '{}'::jsonb), '0');
SELECT t_eq('free-text reasons are not in public details',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND details::text ~* 'reason|\$'), '0');
SELECT t_err('sealed_details column not readable directly',
  $$SELECT sealed_details FROM cup_pool_audit$$, 'permission denied');
SELECT t_eq('get_cup_audit: sealed_details NULL before close',
  (SELECT count(*)::text FROM get_cup_audit('2026bbbb-0000-0000-0000-000000000000') WHERE sealed_details IS NOT NULL), '0');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000016'); SET ROLE authenticated;   -- YC-only member
SELECT t_eq('audit not visible outside the Windex Cup group',
  (SELECT count(*)::text FROM cup_pool_audit WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '0');

\echo
\echo '############ 4. Close: auto-placement, snapshot, reopen/re-close ############'
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_close_pool('2026bbbb-0000-0000-0000-000000000000') AS close_result;
SELECT t_eq('auto tickets: Buzz 2000, ATrain 5000, BK 1000 (on self, is_auto); Colm none',
  (SELECT string_agg(bettor_player_id || '=' || amount_cents, ',' ORDER BY bettor_player_id) FROM cup_tickets
    WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND is_auto AND finalist_player_id = bettor_player_id),
  'bqlxMT63OrpmLySa7nix=5000,p_bk=1000,rkzvcxQz6y4cbEG9Ja88=2000');
SELECT cup_reopen_pool('2026bbbb-0000-0000-0000-000000000000', 'test reopen') ->> 'auto_tickets_reversed' AS reversed;
SELECT t_eq('reopen reverses auto tickets (tote back to live)', (SELECT total_cents::text FROM cup_tote_totals
   WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND finalist_player_id = 'bqlxMT63OrpmLySa7nix'), '4000');

-- Integrity 3: reopen lock. times_closed = 1 now; the treasurer may not bet or pick here again.
SELECT t_eq('times_closed incremented by close', (SELECT times_closed::text FROM cup_pools WHERE id = '2026bbbb-0000-0000-0000-000000000000'), '1');
UPDATE cup_pools SET closes_at = now() + interval '1 hour' WHERE id = '2026bbbb-0000-0000-0000-000000000000';   -- reopen the betting window
SELECT t_err('reopen lock: treasurer cannot place a ticket',
  $$SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'rkzvcxQz6y4cbEG9Ja88', 100)$$, 'closed and reopened');
SELECT t_err('reopen lock: treasurer cannot change a pick',
  $$SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 85)$$, 'closed and reopened');
SELECT t_err('times_closed cannot be PATCHed',
  $$UPDATE cup_pools SET times_closed = 0 WHERE id = '2026bbbb-0000-0000-0000-000000000000'$$, 'lifecycle columns');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000012'); SET ROLE authenticated;   -- NF3, not a super admin
SELECT cup_place_ticket('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'p_colm', 100) IS NOT NULL AS regular_bettor_can_still_bet;
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_void_ticket((SELECT ticket_id FROM cup_treasurer_view_bettor('2026bbbb-0000-0000-0000-000000000000', 'p_nf3', 'undo reopen test ticket')
                         WHERE amount_cents = 100), 'undo reopen test ticket');
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '2026bbbb-0000-0000-0000-000000000000';
SELECT cup_close_pool('2026bbbb-0000-0000-0000-000000000000') ->> 'auto_tickets' AS auto_tickets_on_reclose;
SELECT t_eq('times_closed = 2 after re-close', (SELECT times_closed::text FROM cup_pools WHERE id = '2026bbbb-0000-0000-0000-000000000000'), '2');

\echo 'Closing snapshot — entries:'
SELECT player_id, is_finalist, has_apool_pick AS pick, predicted_gross AS gross_pick, parimutuel_cents AS pari,
       auto_placed_cents AS auto, apool_owed_cents AS apool_owed, owed_cents AS owed
  FROM cup_close_entries WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' ORDER BY player_id;
\echo 'Closing snapshot — odds:'
SELECT finalist_player_id, total_cents, pool_total_cents, implied_pct, odds_to_one
  FROM cup_close_odds WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' ORDER BY total_cents DESC;
SELECT t_eq('owed: finalists 6000, NF1 6000, NF2 2000 (no pick -> no A-Pool), NF3 2000; Colm not an entrant',
  (SELECT string_agg(player_id || '=' || owed_cents, ',' ORDER BY player_id) FROM cup_close_entries
    WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=6000,p_bk=6000,p_nf1=6000,p_nf2=2000,p_nf3=2000,rkzvcxQz6y4cbEG9Ja88=6000');
SELECT t_eq('pool total 23000', (SELECT max(pool_total_cents)::text FROM cup_close_odds
   WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '23000');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;
SELECT t_eq('after close: NF2 sees every ticket (incl. auto + void rows)',
  (SELECT count(*)::text FROM cup_tickets WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '20');
SELECT t_eq('after close: NF2 sees every pick', (SELECT count(*)::text FROM cup_apool_picks
   WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'), '5');
SELECT t_eq('after close: sealed audit specifics revealed (first void: ATrain 500)',
  (SELECT (sealed_details->>'finalist_player_id') || ' ' || (sealed_details->>'amount_cents')
     FROM get_cup_audit('2026bbbb-0000-0000-0000-000000000000') WHERE action = 'void_ticket' ORDER BY id LIMIT 1), 'bqlxMT63OrpmLySa7nix 500');
SELECT t_eq('after close: sealed reason revealed',
  (SELECT sealed_details->>'reason' FROM get_cup_audit('2026bbbb-0000-0000-0000-000000000000')
    WHERE action = 'proxy_pick'), 'NF3 texted the pick to the treasurer');
SELECT t_err('closed: picks refused',
  $$SELECT cup_submit_pick('2026bbbb-0000-0000-0000-000000000000', 'p_nf2', 85)$$, 'not open|closed at');
SELECT t_err('player cannot preview payouts',
  $$SELECT * FROM cup_preview_payouts('2026bbbb-0000-0000-0000-000000000000')$$, 'requires the treasurer');

\echo
\echo '############ 5. Resolve: gross source, A-Pool tie, rounding, zero-sum, settlement ############'
RESET ROLE; SELECT t_system();
INSERT INTO championship_results (season_id, group_id, player_id, place, gross_score, net_score) VALUES
  ('test-2026', '4kKh0sk1QpSvjPE6p8VNKA', 'bqlxMT63OrpmLySa7nix', 1, NULL, 71),
  ('test-2026', '4kKh0sk1QpSvjPE6p8VNKA', 'rkzvcxQz6y4cbEG9Ja88', 2, 80, 72),
  ('test-2026', '4kKh0sk1QpSvjPE6p8VNKA', 'p_bk', 3, 90, 75),
  ('test-2026', '4kKh0sk1QpSvjPE6p8VNKA', 'p_colm', 4, 92, 78);
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_err('resolve needs the subject gross',
  $$SELECT cup_resolve_pool('2026bbbb-0000-0000-0000-000000000000')$$, 'no subject gross');
UPDATE cup_pools SET subject_gross_override = 99 WHERE id = '2026bbbb-0000-0000-0000-000000000000';
RESET ROLE;
SELECT t_eq('interim override used when championship gross is NULL',
  (SELECT gross || ' ' || source FROM _cup_subject_gross('2026bbbb-0000-0000-0000-000000000000')), '99 override');
UPDATE championship_results SET gross_score = 85 WHERE season_id = 'test-2026' AND player_id = 'bqlxMT63OrpmLySa7nix';
SET ROLE authenticated;
-- Fix 5: both set and different -> preview and resolve refuse.
SELECT t_err('gross mismatch: preview refuses',
  $$SELECT * FROM cup_preview_payouts('2026bbbb-0000-0000-0000-000000000000')$$, 'mismatch');
SELECT t_err('gross mismatch: resolve refuses',
  $$SELECT cup_resolve_pool('2026bbbb-0000-0000-0000-000000000000')$$, 'mismatch');
UPDATE cup_pools SET subject_gross_override = 85 WHERE id = '2026bbbb-0000-0000-0000-000000000000';
RESET ROLE;
SELECT t_eq('both set and equal -> championship_results is the source',
  (SELECT gross || ' ' || source FROM _cup_subject_gross('2026bbbb-0000-0000-0000-000000000000')), '85.0 championship_results');
SET ROLE authenticated;
SELECT t_err('internal payout function is not client-callable',
  $$SELECT * FROM _cup_compute_payouts('2026bbbb-0000-0000-0000-000000000000')$$, 'permission denied');
SELECT cup_resolve_pool('2026bbbb-0000-0000-0000-000000000000') AS resolve_result;
-- Fix 6: the treasurer's own row (Buzz, net -889) is auto-marked done and does not block unresolve.
SELECT t_eq('treasurer own payout row auto-done', (SELECT settlement_status || '/' || done_auto
   FROM cup_payouts WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND player_id = 'rkzvcxQz6y4cbEG9Ja88'), 'done/true');
SELECT cup_unresolve_pool('2026bbbb-0000-0000-0000-000000000000', 'unresolve allowed: only auto-done rows');
SELECT t_eq('unresolve -> closed, payouts cleared', (SELECT status || '/' || (SELECT count(*) FROM cup_payouts
   WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000') FROM cup_pools WHERE id = '2026bbbb-0000-0000-0000-000000000000'), 'closed/0');
SELECT cup_resolve_pool('2026bbbb-0000-0000-0000-000000000000') ->> 'status' AS re_resolve_status;

\echo 'Payouts (gross 85; picks Buzz 88, ATrain 84, BK 90, NF1 86, NF3 80 -> ATrain & NF1 tie at 1):'
SELECT * FROM get_cup_settlement('2026bbbb-0000-0000-0000-000000000000');
SELECT t_eq('A-Pool tie: pot 5000 split 2500/2500',
  (SELECT string_agg(player_id || '=' || apool_payout_cents, ',' ORDER BY player_id) FROM cup_payouts
    WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND apool_payout_cents > 0),
  'bqlxMT63OrpmLySa7nix=2500,p_nf1=2500');
SELECT t_eq('rounding: 23000 x {2000,5000,2000}/9000 = 5111.11/12777.78/5111.11 -> 5111/12778/5111',
  (SELECT string_agg(player_id || '=' || parimutuel_payout_cents, ',' ORDER BY player_id) FROM cup_payouts
    WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND parimutuel_payout_cents > 0),
  'bqlxMT63OrpmLySa7nix=12778,p_nf2=5111,rkzvcxQz6y4cbEG9Ja88=5111');
SELECT t_eq('nets: ATrain +9278, NF2 +3111, Buzz -889, NF3 -2000, NF1 -3500, BK -6000; sum 0',
  (SELECT string_agg(player_id || '=' || net_cents, ',' ORDER BY player_id) || ' sum=' || sum(net_cents)
     FROM cup_payouts WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=9278,p_bk=-6000,p_nf1=-3500,p_nf2=3111,p_nf3=-2000,rkzvcxQz6y4cbEG9Ja88=-889 sum=0');
SELECT t_eq('no-pick exclusion: NF2 owes only parimutuel and gets no A-Pool',
  (SELECT owed_cents || '/' || apool_payout_cents FROM cup_payouts
    WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000' AND player_id = 'p_nf2'), '2000/0');
\echo 'Posterity:'
SELECT pool_total_cents, apool_pot_cents, actual_gross, gross_source, apool_margin, apool_winner_ids,
       cup_winners, favorite_ids, longest_shot_ids, best_bettor_ids, best_bettor_net_cents
  FROM cup_pool_results WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000';
SELECT t_eq('posterity: winner ATrain at 1.5556-1, favorite Buzz, longest shot Colm, margin 1',
  (SELECT (cup_winners->0->>'player_id') || ' ' || (cup_winners->0->>'odds_to_one') || ' fav='
          || array_to_string(favorite_ids, ',') || ' long=' || array_to_string(longest_shot_ids, ',')
          || ' margin=' || apool_margin FROM cup_pool_results WHERE pool_id = '2026bbbb-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix 1.5556 fav=rkzvcxQz6y4cbEG9Ja88 long=p_colm margin=1.0');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;
SELECT t_eq('player sees only own payout row', (SELECT count(*)::text FROM cup_payouts), '1');
SELECT t_err('player cannot mark settlement',
  $$SELECT cup_set_settlement('2026bbbb-0000-0000-0000-000000000000', 'p_nf2', true)$$, 'requires the treasurer');

RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_set_settlement('2026bbbb-0000-0000-0000-000000000000', 'p_nf2', true);
SELECT t_err('unresolve blocked once money is marked moved',
  $$SELECT cup_unresolve_pool('2026bbbb-0000-0000-0000-000000000000', 'oops')$$, 'already marked done');
SELECT cup_set_settlement('2026bbbb-0000-0000-0000-000000000000', p, true)
  FROM unnest(ARRAY['bqlxMT63OrpmLySa7nix','p_bk','p_nf1','p_nf3','rkzvcxQz6y4cbEG9Ja88']) p;
SELECT t_eq('all done -> pool settled', (SELECT status FROM cup_pools WHERE id = '2026bbbb-0000-0000-0000-000000000000'), 'settled');
\echo 'Career (Windex Cup group):'
SELECT * FROM get_cup_career('4kKh0sk1QpSvjPE6p8VNKA');
SELECT t_eq('career: Atrain 2 pools, wagered 11000, won 19369 (4091 + 15278), net 8369, 1 A-Pool win',
  (SELECT pools || '/' || total_wagered_cents || '/' || total_won_cents || '/' || net_cents || '/' || apool_wins
     FROM get_cup_career('4kKh0sk1QpSvjPE6p8VNKA') WHERE player_id = 'bqlxMT63OrpmLySa7nix'), '2/11000/19369/8369/1');
RESET ROLE; SELECT t_system();

\echo
\echo '############ 6. Dead heat: place_shares {0.6,0.4}, Buzz & BK tie for 1st ############'
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, status, is_historical,
                       apool_stake_cents, min_self_stake_cents, place_shares)
VALUES ('dddddddd-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-dh', 'bqlxMT63OrpmLySa7nix',
        'open', true, 0, 0, '{0.6,0.4}');
INSERT INTO cup_pool_finalists (pool_id, player_id) VALUES
  ('dddddddd-0000-0000-0000-000000000000','rkzvcxQz6y4cbEG9Ja88'),
  ('dddddddd-0000-0000-0000-000000000000','p_bk'), ('dddddddd-0000-0000-0000-000000000000','p_colm');
INSERT INTO cup_entries (pool_id, player_id) VALUES
  ('dddddddd-0000-0000-0000-000000000000','p_nf1'), ('dddddddd-0000-0000-0000-000000000000','p_nf2'),
  ('dddddddd-0000-0000-0000-000000000000','p_nf3');
INSERT INTO cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents) VALUES
  ('dddddddd-0000-0000-0000-000000000000','p_nf1','rkzvcxQz6y4cbEG9Ja88',1000),
  ('dddddddd-0000-0000-0000-000000000000','p_nf2','p_bk',3000),
  ('dddddddd-0000-0000-0000-000000000000','p_nf3','p_bk',1000),
  ('dddddddd-0000-0000-0000-000000000000','p_nf3','p_colm',1000);
INSERT INTO championship_results (season_id, group_id, player_id, place) VALUES
  ('test-dh','4kKh0sk1QpSvjPE6p8VNKA','rkzvcxQz6y4cbEG9Ja88',1),
  ('test-dh','4kKh0sk1QpSvjPE6p8VNKA','p_bk',1),
  ('test-dh','4kKh0sk1QpSvjPE6p8VNKA','p_colm',3);
SELECT _cup_close_core('dddddddd-0000-0000-0000-000000000000', NULL) IS NOT NULL AS closed;
SELECT * FROM _cup_compute_payouts('dddddddd-0000-0000-0000-000000000000');
SELECT t_eq('dead heat: each tied finisher gets (0.6+0.4)/2 of 6000; NF1 3000, NF2 2250, NF3 750',
  (SELECT string_agg(player_id || '=' || parimutuel_payout_cents, ',' ORDER BY player_id)
     FROM _cup_compute_payouts('dddddddd-0000-0000-0000-000000000000')), 'p_nf1=3000,p_nf2=2250,p_nf3=750');

\echo
\echo '############ 7. Unbacked place: {0.7,0.3}, 2nd place (BK) has no stake ############'
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, status, is_historical,
                       apool_stake_cents, min_self_stake_cents, place_shares)
VALUES ('eeeeeeee-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-ub', 'bqlxMT63OrpmLySa7nix',
        'open', true, 0, 0, '{0.7,0.3}');
INSERT INTO cup_pool_finalists (pool_id, player_id) VALUES
  ('eeeeeeee-0000-0000-0000-000000000000','rkzvcxQz6y4cbEG9Ja88'),
  ('eeeeeeee-0000-0000-0000-000000000000','p_bk'), ('eeeeeeee-0000-0000-0000-000000000000','p_colm');
INSERT INTO cup_entries (pool_id, player_id) VALUES
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf1'), ('eeeeeeee-0000-0000-0000-000000000000','p_nf2'),
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf3');
INSERT INTO cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents) VALUES
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf1','rkzvcxQz6y4cbEG9Ja88',3000),
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf2','rkzvcxQz6y4cbEG9Ja88',1000),
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf2','p_colm',1000),
  ('eeeeeeee-0000-0000-0000-000000000000','p_nf3','p_colm',2000);
INSERT INTO championship_results (season_id, group_id, player_id, place) VALUES
  ('test-ub','4kKh0sk1QpSvjPE6p8VNKA','rkzvcxQz6y4cbEG9Ja88',1),
  ('test-ub','4kKh0sk1QpSvjPE6p8VNKA','p_bk',2),
  ('test-ub','4kKh0sk1QpSvjPE6p8VNKA','p_colm',3);
SELECT _cup_close_core('eeeeeeee-0000-0000-0000-000000000000', NULL) IS NOT NULL AS closed;
SELECT * FROM _cup_compute_payouts('eeeeeeee-0000-0000-0000-000000000000');
SELECT t_eq('unbacked: 4900 to Buzz backers 3:1, 2100 to all by stake 3:2:2 -> 4575/1825/600',
  (SELECT string_agg(player_id || '=' || parimutuel_payout_cents, ',' ORDER BY player_id)
     FROM _cup_compute_payouts('eeeeeeee-0000-0000-0000-000000000000')), 'p_nf1=4575,p_nf2=1825,p_nf3=600');

\echo
\echo '############ 8. A-Pool rounding: 3-way tie on a 2000 pot -> 667/667/666 ############'
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, status, is_historical,
                       apool_stake_cents, min_self_stake_cents, subject_gross_override)
VALUES ('ffffffff-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-ap', 'bqlxMT63OrpmLySa7nix',
        'open', true, 500, 0, 90);
INSERT INTO cup_pool_finalists (pool_id, player_id) VALUES ('ffffffff-0000-0000-0000-000000000000','bqlxMT63OrpmLySa7nix');
INSERT INTO cup_entries (pool_id, player_id) VALUES
  ('ffffffff-0000-0000-0000-000000000000','p_nf1'), ('ffffffff-0000-0000-0000-000000000000','p_nf2'),
  ('ffffffff-0000-0000-0000-000000000000','p_nf3'), ('ffffffff-0000-0000-0000-000000000000','p_bk');
INSERT INTO cup_apool_picks (pool_id, player_id, predicted_gross) VALUES
  ('ffffffff-0000-0000-0000-000000000000','p_nf1',88), ('ffffffff-0000-0000-0000-000000000000','p_nf2',92),
  ('ffffffff-0000-0000-0000-000000000000','p_nf3',92), ('ffffffff-0000-0000-0000-000000000000','p_bk',80);
SELECT _cup_close_core('ffffffff-0000-0000-0000-000000000000', NULL) IS NOT NULL AS closed;
SELECT * FROM _cup_compute_payouts('ffffffff-0000-0000-0000-000000000000');
SELECT t_eq('A-Pool 3-way tie: 667/667/666 (extra cent by player_id), BK 0; sum 2000',
  (SELECT string_agg(player_id || '=' || apool_payout_cents, ',' ORDER BY player_id) || ' sum=' || sum(apool_payout_cents)
     FROM _cup_compute_payouts('ffffffff-0000-0000-0000-000000000000')), 'p_bk=0,p_nf1=667,p_nf2=667,p_nf3=666 sum=2000');

\echo
\echo '############ 9. Privilege audit ############'
SELECT t_eq('no client write privilege on system tables',
  (SELECT count(*)::text FROM unnest(ARRAY['cup_entries','cup_apool_picks','cup_tickets','cup_tote_totals',
     'cup_entry_progress','cup_close_stakes','cup_close_entries','cup_close_odds','cup_payouts','cup_pool_results',
     'cup_pool_audit']) t
    WHERE has_table_privilege('authenticated', 'public.' || t, 'INSERT,UPDATE,DELETE')
       OR has_table_privilege('anon', 'public.' || t, 'SELECT')), '0');
SELECT t_eq('anon cannot execute any cup function',
  (SELECT count(*)::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname ~ 'cup' AND p.prokind = 'f'
      AND p.prorettype <> 'trigger'::regtype
      AND has_function_privilege('anon', p.oid, 'EXECUTE')
      AND p.proname NOT IN ('cup_place_shares_valid', 'cup_progress_milestone')), '0');
SELECT t_eq('Realtime publishes aggregates, not tickets/picks',
  (SELECT string_agg(tablename, ',' ORDER BY tablename) FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'), 'cup_entry_progress,cup_pools,cup_tote_totals');
