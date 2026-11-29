-- Windex Cup betting — finalist scratch tests (migration 066). Run by run.sh after
-- 10_cup_pool_tests.sql (reuses its fixture players/groups and t_* helpers).
\set QUIET on
SET client_min_messages = notice;

RESET ROLE; SELECT t_system();
INSERT INTO public.seasons (id, group_id, start_date, end_date) VALUES
  ('test-s1', '4kKh0sk1QpSvjPE6p8VNKA', '2016-12-01', '2017-11-30'),
  ('test-s2', '4kKh0sk1QpSvjPE6p8VNKA', '2017-12-01', '2018-11-30'),
  ('test-s3', '4kKh0sk1QpSvjPE6p8VNKA', '2018-12-01', '2019-11-30');

-- uuids: 01 Buzz (treasurer), 02 Atrain (subject), 03 BK, 04 Colm, 05 Chris, 10 NF1, 11 NF2.
CREATE FUNCTION t_bet(p_uid TEXT, p_pool TEXT, p_bettor TEXT, p_fin TEXT, p_cents INT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM t_as(('00000000-0000-0000-0000-0000000000' || p_uid)::uuid);
  SET LOCAL ROLE authenticated;
  PERFORM cup_place_ticket(p_pool::uuid, p_bettor, p_fin, p_cents);
END $$;
CREATE FUNCTION t_pick(p_uid TEXT, p_pool TEXT, p_player TEXT, p_gross INT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM t_as(('00000000-0000-0000-0000-0000000000' || p_uid)::uuid);
  SET LOCAL ROLE authenticated;
  PERFORM cup_submit_pick(p_pool::uuid, p_player, p_gross);
END $$;
GRANT EXECUTE ON FUNCTION t_bet(TEXT, TEXT, TEXT, TEXT, INT), t_pick(TEXT, TEXT, TEXT, INT) TO authenticated;

\echo
\echo '############ S1. Scratch BEFORE the bell: refund + re-bet, scratched bettor freed, resolve ignores ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;   -- Buzz (treasurer)
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, closes_at)
VALUES ('5c000001-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-s1', 'bqlxMT63OrpmLySa7nix',
        now() + interval '7 days');
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('5c000001-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', true),
  ('5c000001-0000-0000-0000-000000000000', 'p_bk', true),
  ('5c000001-0000-0000-0000-000000000000', 'p_colm', true),
  ('5c000001-0000-0000-0000-000000000000', 'a4SKiEpE8tWxPptWvXNU', true);   -- Chris
SELECT t_err('scratch refused while draft (untick Attending instead)',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_colm', 'sick')$$, 'draft');
SELECT t_err('scratched_at cannot be inserted directly',
  $$UPDATE cup_pool_finalists SET scratched_at = now()
     WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND player_id = 'p_colm'$$, 'only through cup_scratch_finalist');
SELECT cup_open_pool('5c000001-0000-0000-0000-000000000000');
RESET ROLE;

SELECT t_bet('10', '5c000001-0000-0000-0000-000000000000', 'p_nf1', 'p_colm', 3000);
SELECT t_bet('10', '5c000001-0000-0000-0000-000000000000', 'p_nf1', 'p_bk',   2000);
SELECT t_bet('03', '5c000001-0000-0000-0000-000000000000', 'p_bk',  'p_bk',   1000);
SELECT t_bet('03', '5c000001-0000-0000-0000-000000000000', 'p_bk',  'p_colm', 3000);
SELECT t_bet('04', '5c000001-0000-0000-0000-000000000000', 'p_colm','p_colm', 1000);
SELECT t_bet('04', '5c000001-0000-0000-0000-000000000000', 'p_colm','p_bk',   1000);
RESET ROLE;
SELECT t_eq('S1 tote before scratch: Colm 7000, BK 4000',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ',' ORDER BY finalist_player_id) FROM cup_tote_totals
    WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND finalist_player_id IN ('p_bk','p_colm')),
  'p_bk=4000,p_colm=7000');

SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;   -- NF2, not treasurer
SELECT t_err('non-treasurer cannot scratch',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_colm', 'x')$$, 'requires the treasurer');
RESET ROLE; SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_err('scratch needs a reason',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_colm', ' ')$$, 'reason is required');
SELECT t_err('cannot scratch a non-finalist',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_nf1', 'x')$$, 'not a finalist');
SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_colm', 'Colm has the flu') AS s1_scratch;
SELECT t_err('cannot scratch twice',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_colm', 'again')$$, 'already scratched');
SELECT t_err('scratch cannot be undone by PATCH',
  $$UPDATE cup_pool_finalists SET scratched_at = NULL
     WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND player_id = 'p_colm'$$, 'only through cup_scratch_finalist');
-- Treasurer scratching themself is allowed (no self-dealing block).
SELECT (cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 'Buzz travelling')
        ->> 'tickets_voided') AS buzz_self_scratch_voided;
RESET ROLE;

SELECT t_eq('S1 every ticket on Colm voided (3 reversals, 7000)',
  (SELECT count(*) || '/' || -sum(amount_cents) FROM cup_tickets
    WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND finalist_player_id = 'p_colm' AND correction_of IS NOT NULL),
  '3/7000');
SELECT t_eq('S1 tote: Colm 0; get_cup_tote drops scratched (BK, Chris only)',
  (SELECT total_cents::text FROM cup_tote_totals WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND finalist_player_id = 'p_colm')
  || ' ' || (SELECT string_agg(finalist_player_id, ',' ORDER BY finalist_player_id) FROM get_cup_tote('5c000001-0000-0000-0000-000000000000')),
  '0 a4SKiEpE8tWxPptWvXNU,p_bk');

-- Freed balances are re-placeable before the bell.
SELECT t_bet('10', '5c000001-0000-0000-0000-000000000000', 'p_nf1', 'a4SKiEpE8tWxPptWvXNU', 3000);
RESET ROLE;
SELECT t_err('S1 nobody can back a scratched finalist',
  $$SELECT t_bet('11', '5c000001-0000-0000-0000-000000000000', 'p_nf2', 'p_colm', 100)$$, 'scratched');
RESET ROLE;
SELECT t_bet('03', '5c000001-0000-0000-0000-000000000000', 'p_bk', 'a4SKiEpE8tWxPptWvXNU', 3000);
RESET ROLE;
-- Colm is no longer a finalist: the on-others cap (4000) no longer applies to him; his 1000 on BK stands.
SELECT t_bet('04', '5c000001-0000-0000-0000-000000000000', 'p_colm', 'p_bk', 4000);
RESET ROLE;
SELECT t_eq('S1 BK tote 8000 (NF1 2000 + BK 1000 + Colm 1000 + Colm 4000): Colm''s tickets on others stand',
  (SELECT total_cents::text FROM cup_tote_totals WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND finalist_player_id = 'p_bk'),
  '8000');

SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;   -- plain member
SELECT t_eq('S1 audit: scratch rows public (target only), reason sealed while open',
  (SELECT string_agg(action || ':' || target_player_id || ':' || details::text || ':' || COALESCE(sealed_details::text, 'sealed'), ','
                     ORDER BY id)
     FROM get_cup_audit('5c000001-0000-0000-0000-000000000000') WHERE action = 'scratch'),
  'scratch:p_colm:{}:sealed,scratch:rkzvcxQz6y4cbEG9Ja88:{}:sealed');
SELECT t_eq('S1 members can see who is scratched',
  (SELECT string_agg(player_id, ',' ORDER BY player_id) FROM cup_pool_finalists
    WHERE pool_id = '5c000001-0000-0000-0000-000000000000' AND scratched_at IS NOT NULL),
  'p_colm,rkzvcxQz6y4cbEG9Ja88');
RESET ROLE;

-- Bell + close.
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '5c000001-0000-0000-0000-000000000000';
SELECT (cup_close_pool('5c000001-0000-0000-0000-000000000000') ->> 'auto_tickets') AS s1_auto;
RESET ROLE;
SELECT t_eq('S1 close: BK auto 1000; Colm (scratched) gets no auto and is not a finalist',
  (SELECT string_agg(player_id || '=' || is_finalist || '/' || parimutuel_cents || '/' || auto_placed_cents, ',' ORDER BY player_id)
     FROM cup_close_entries WHERE pool_id = '5c000001-0000-0000-0000-000000000000'),
  'p_bk=true/5000/1000,p_colm=false/5000/0,p_nf1=false/5000/0');
SELECT t_eq('S1 closing odds exclude scratched finalists',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ',' ORDER BY finalist_player_id) || ' P=' || max(pool_total_cents)
     FROM cup_close_odds WHERE pool_id = '5c000001-0000-0000-0000-000000000000'),
  'a4SKiEpE8tWxPptWvXNU=6000,p_bk=9000 P=15000');

SELECT t_system();
INSERT INTO championship_results (season_id, group_id, player_id, place) VALUES
  ('test-s1', '4kKh0sk1QpSvjPE6p8VNKA', 'a4SKiEpE8tWxPptWvXNU', 1),
  ('test-s1', '4kKh0sk1QpSvjPE6p8VNKA', 'p_bk', 2),
  ('test-s1', '4kKh0sk1QpSvjPE6p8VNKA', 'p_colm', 3);   -- stray row for a scratched player: ignored
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT (cup_resolve_pool('5c000001-0000-0000-0000-000000000000') ->> 'status') AS s1_resolved;
SELECT t_eq('S1 payouts: Chris backers NF1 3000 + BK 3000 split 15000; nets NF1 +2500, BK +2500, Colm -5000; sum 0',
  (SELECT string_agg(player_id || '=' || parimutuel_payout_cents || '/' || net_cents, ',' ORDER BY player_id)
          || ' sum=' || sum(net_cents)
     FROM cup_payouts WHERE pool_id = '5c000001-0000-0000-0000-000000000000'),
  'p_bk=7500/2500,p_colm=0/-5000,p_nf1=7500/2500 sum=0');
SELECT t_eq('S1 finishing order ignores the scratched player',
  (SELECT finishing_order::text FROM cup_pool_results WHERE pool_id = '5c000001-0000-0000-0000-000000000000'),
  '[{"place": 1, "player_id": "a4SKiEpE8tWxPptWvXNU"}, {"place": 2, "player_id": "p_bk"}]');
SELECT t_err('scratch refused once resolved',
  $$SELECT cup_scratch_finalist('5c000001-0000-0000-0000-000000000000', 'p_bk', 'late')$$, 'unresolve first');
RESET ROLE;

\echo
\echo '############ S2. Scratch AFTER the bell (closed pool): reopen -> scratch -> re-close ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, closes_at)
VALUES ('5c000002-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-s2', 'bqlxMT63OrpmLySa7nix',
        now() + interval '7 days');
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('5c000002-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', true),
  ('5c000002-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', true),
  ('5c000002-0000-0000-0000-000000000000', 'p_bk', true),
  ('5c000002-0000-0000-0000-000000000000', 'p_colm', true);
SELECT cup_open_pool('5c000002-0000-0000-0000-000000000000');
RESET ROLE;
SELECT t_bet('03', '5c000002-0000-0000-0000-000000000000', 'p_bk',  'p_bk',   1000);
SELECT t_bet('03', '5c000002-0000-0000-0000-000000000000', 'p_bk',  'p_colm', 2000);
SELECT t_pick('03', '5c000002-0000-0000-0000-000000000000', 'p_bk', 85);
SELECT t_bet('04', '5c000002-0000-0000-0000-000000000000', 'p_colm','p_colm', 2000);
SELECT t_bet('04', '5c000002-0000-0000-0000-000000000000', 'p_colm','p_bk',   2000);
SELECT t_pick('04', '5c000002-0000-0000-0000-000000000000', 'p_colm', 88);
SELECT t_bet('10', '5c000002-0000-0000-0000-000000000000', 'p_nf1', 'p_colm', 2000);
SELECT t_bet('10', '5c000002-0000-0000-0000-000000000000', 'p_nf1', 'p_bk',   1000);
SELECT t_pick('10', '5c000002-0000-0000-0000-000000000000', 'p_nf1', 90);
SELECT t_bet('11', '5c000002-0000-0000-0000-000000000000', 'p_nf2', 'p_bk',   3000);
RESET ROLE;

SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '5c000002-0000-0000-0000-000000000000';
SELECT (cup_close_pool('5c000002-0000-0000-0000-000000000000') ->> 'pool_total_cents') AS s2_first_close_total;
RESET ROLE;
SELECT t_eq('S2 first close: odds Colm 7000, BK 9000, pool 16000',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ',' ORDER BY finalist_player_id) || ' P=' || max(pool_total_cents)
     FROM cup_close_odds WHERE pool_id = '5c000002-0000-0000-0000-000000000000' AND total_cents > 0),
  'p_bk=9000,p_colm=7000 P=16000');

SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT cup_scratch_finalist('5c000002-0000-0000-0000-000000000000', 'p_colm', 'Colm withdrew before tee time') AS s2_scratch;
RESET ROLE;
SELECT t_eq('S2 back to closed in one call; times_closed 2',
  (SELECT status || '/' || times_closed FROM cup_pools WHERE id = '5c000002-0000-0000-0000-000000000000'), 'closed/2');
SELECT t_eq('S2 snapshot rebuilt: BK finalist auto 4000 (freed refund -> self), Colm & NF1 freed balance not owed',
  (SELECT string_agg(player_id || '=' || is_finalist || '/' || parimutuel_cents || '/' || auto_placed_cents || '/' || owed_cents,
                     ',' ORDER BY player_id)
     FROM cup_close_entries WHERE pool_id = '5c000002-0000-0000-0000-000000000000'),
  'p_bk=true/5000/4000/6000,p_colm=false/2000/0/3000,p_nf1=false/1000/0/2000,p_nf2=false/3000/0/3000');
SELECT t_eq('S2 odds recomputed without Colm (Buzz 0, Atrain 0, BK 11000; pool 11000)',
  (SELECT string_agg(finalist_player_id || '=' || total_cents, ',' ORDER BY finalist_player_id) || ' P=' || max(pool_total_cents)
          || ' n=' || count(*)
     FROM cup_close_odds WHERE pool_id = '5c000002-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=0,p_bk=11000,rkzvcxQz6y4cbEG9Ja88=0 P=11000 n=3');
SELECT t_eq('S2 snapshot equals live tickets',
  (SELECT (SELECT sum(amount_cents) FROM cup_tickets WHERE pool_id = '5c000002-0000-0000-0000-000000000000')::text || '/' ||
          (SELECT sum(amount_cents) FROM cup_close_stakes WHERE pool_id = '5c000002-0000-0000-0000-000000000000')::text),
  '11000/11000');
SELECT t_eq('S2 scratched player''s ticket on BK stands in the snapshot',
  (SELECT amount_cents::text FROM cup_close_stakes WHERE pool_id = '5c000002-0000-0000-0000-000000000000'
      AND bettor_player_id = 'p_colm' AND finalist_player_id = 'p_bk'), '2000');
SELECT t_err('S2 bettors still blocked after the re-close',
  $$SELECT t_bet('10', '5c000002-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 100)$$, 'not open');
RESET ROLE;
SELECT t_as('00000000-0000-0000-0000-000000000011'); SET ROLE authenticated;
SELECT t_eq('S2 sealed scratch reason revealed once closed',
  (SELECT sealed_details->>'reason' FROM get_cup_audit('5c000002-0000-0000-0000-000000000000') WHERE action = 'scratch'),
  'Colm withdrew before tee time');
RESET ROLE;

SELECT t_system();
INSERT INTO championship_results (season_id, group_id, player_id, place, gross_score) VALUES
  ('test-s2', '4kKh0sk1QpSvjPE6p8VNKA', 'p_bk', 1, 84),
  ('test-s2', '4kKh0sk1QpSvjPE6p8VNKA', 'bqlxMT63OrpmLySa7nix', 2, 87),
  ('test-s2', '4kKh0sk1QpSvjPE6p8VNKA', 'rkzvcxQz6y4cbEG9Ja88', 3, 90);
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT (cup_resolve_pool('5c000002-0000-0000-0000-000000000000') ->> 'status') AS s2_resolved;
SELECT t_eq('S2 payouts: Colm''s A-Pool pick stands and wins (88 vs 87, pot 3000); BK backers paid 1:1; zero-sum',
  (SELECT string_agg(player_id || '=' || apool_payout_cents || '/' || parimutuel_payout_cents || '/' || net_cents, ',' ORDER BY player_id)
          || ' sum=' || sum(net_cents)
     FROM cup_payouts WHERE pool_id = '5c000002-0000-0000-0000-000000000000'),
  'p_bk=0/5000/-1000,p_colm=3000/2000/2000,p_nf1=0/1000/-1000,p_nf2=0/3000/0 sum=0');
RESET ROLE;

\echo
\echo '############ S3. Subject scratch: A-Pool void ############'
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, closes_at)
VALUES ('5c000003-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-s3', 'bqlxMT63OrpmLySa7nix',
        now() + interval '7 days');
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('5c000003-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', true),
  ('5c000003-0000-0000-0000-000000000000', 'p_bk', true),
  ('5c000003-0000-0000-0000-000000000000', 'p_colm', true);
SELECT cup_open_pool('5c000003-0000-0000-0000-000000000000');
RESET ROLE;
SELECT t_pick('03', '5c000003-0000-0000-0000-000000000000', 'p_bk', 85);
SELECT t_pick('04', '5c000003-0000-0000-0000-000000000000', 'p_colm', 90);
SELECT t_pick('10', '5c000003-0000-0000-0000-000000000000', 'p_nf1', 88);
SELECT t_bet('10', '5c000003-0000-0000-0000-000000000000', 'p_nf1', 'bqlxMT63OrpmLySa7nix', 2000);
SELECT t_bet('10', '5c000003-0000-0000-0000-000000000000', 'p_nf1', 'p_bk', 1000);
SELECT t_bet('02', '5c000003-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 'bqlxMT63OrpmLySa7nix', 1000);
SELECT t_bet('02', '5c000003-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 'p_bk', 1000);
SELECT t_pick('02', '5c000003-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 84);
SELECT t_bet('11', '5c000003-0000-0000-0000-000000000000', 'p_nf2', 'p_bk', 500);   -- NF2 enters without a pick
RESET ROLE;

SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT (cup_scratch_finalist('5c000003-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', 'Alan out')
        ->> 'apool_void') AS s3_apool_void;
SELECT t_eq('S3 no "missing A-Pool pick" warning once the A-Pool is void',
  (SELECT count(*)::text FROM cup_close_warnings('5c000003-0000-0000-0000-000000000000')
    WHERE kind = 'entrant_without_apool_pick'), '0');
RESET ROLE;
SELECT t_err('S3 picks refused once the A-Pool is void',
  $$SELECT t_pick('11', '5c000003-0000-0000-0000-000000000000', 'p_nf2', 86)$$, 'A-Pool is void');
RESET ROLE;
SELECT t_err('S3 pick changes refused too',
  $$SELECT t_pick('03', '5c000003-0000-0000-0000-000000000000', 'p_bk', 86)$$, 'A-Pool is void');
RESET ROLE;

SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '5c000003-0000-0000-0000-000000000000';
SELECT (cup_close_pool('5c000003-0000-0000-0000-000000000000') ->> 'apool_void') AS s3_close_void;
RESET ROLE;
SELECT t_eq('S3 close: no A-Pool stake owed by anyone; Atrain''s ticket on BK stands',
  (SELECT string_agg(player_id || '=' || has_apool_pick || '/' || apool_owed_cents || '/' || owed_cents, ',' ORDER BY player_id)
     FROM cup_close_entries WHERE pool_id = '5c000003-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=false/0/1000,p_bk=false/0/5000,p_colm=false/0/5000,p_nf1=false/0/1000,p_nf2=false/0/500');

SELECT t_system();
INSERT INTO championship_results (season_id, group_id, player_id, place) VALUES
  ('test-s3', '4kKh0sk1QpSvjPE6p8VNKA', 'p_bk', 1),
  ('test-s3', '4kKh0sk1QpSvjPE6p8VNKA', 'p_colm', 2);
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
-- No subject gross anywhere: resolve still succeeds because the pot is 0.
SELECT (cup_resolve_pool('5c000003-0000-0000-0000-000000000000') ->> 'status') AS s3_resolved;
SELECT t_eq('S3 results: pot 0, no gross, no A-Pool winners',
  (SELECT apool_pot_cents || '/' || COALESCE(actual_gross::text, 'null') || '/' || cardinality(apool_winner_ids)
     FROM cup_pool_results WHERE pool_id = '5c000003-0000-0000-0000-000000000000'), '0/null/0');
SELECT t_eq('S3 parimutuel 12500 to BK backers (Atrain 1000, NF1 1000, NF2 500, BK 5000 of 7500); zero-sum',
  (SELECT string_agg(player_id || '=' || apool_payout_cents || '/' || parimutuel_payout_cents || '/' || net_cents, ',' ORDER BY player_id)
          || ' sum=' || sum(net_cents)
     FROM cup_payouts WHERE pool_id = '5c000003-0000-0000-0000-000000000000'),
  'bqlxMT63OrpmLySa7nix=0/1667/667,p_bk=0/8333/3333,p_colm=0/0/-5000,p_nf1=0/1667/667,p_nf2=0/833/333 sum=0');
RESET ROLE;

\echo
\echo '############ S4. Privileges ############'
SELECT t_eq('066 internals not client-callable; scratch callable by authenticated only',
  (has_function_privilege('authenticated', 'public._cup_reopen_core(uuid, uuid)', 'EXECUTE')::text || '/' ||
   has_function_privilege('authenticated', 'public._cup_apool_void(uuid)', 'EXECUTE')::text || '/' ||
   has_function_privilege('anon', 'public.cup_scratch_finalist(uuid, text, text)', 'EXECUTE')::text || '/' ||
   has_function_privilege('authenticated', 'public.cup_scratch_finalist(uuid, text, text)', 'EXECUTE')::text),
  'false/false/false/true');
