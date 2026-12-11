-- Windex Cup betting — ATrain Pool pick lock tests (migration 067). Run by run.sh
-- after 20_cup_scratch_tests.sql (reuses its fixtures and t_pick/t_* helpers).
\set QUIET on
SET client_min_messages = notice;

\echo
\echo '############ L1. Pick is final on first submit; treasurer correction is the only change path ############'
RESET ROLE; SELECT t_system();
INSERT INTO public.seasons (id, group_id, start_date, end_date) VALUES
  ('test-s4', '4kKh0sk1QpSvjPE6p8VNKA', '2019-12-01', '2020-11-30');

SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;   -- Buzz (treasurer)
INSERT INTO cup_pools (id, group_id, season_id, subject_player_id, closes_at)
VALUES ('5c000004-0000-0000-0000-000000000000', '4kKh0sk1QpSvjPE6p8VNKA', 'test-s4', 'bqlxMT63OrpmLySa7nix',
        now() + interval '7 days');
INSERT INTO cup_pool_finalists (pool_id, player_id, is_attending) VALUES
  ('5c000004-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', true),
  ('5c000004-0000-0000-0000-000000000000', 'bqlxMT63OrpmLySa7nix', true),
  ('5c000004-0000-0000-0000-000000000000', 'p_bk', true);
SELECT cup_open_pool('5c000004-0000-0000-0000-000000000000');
RESET ROLE;

-- Bettor: first submit accepted; a second (different or same value) is refused; row unchanged.
SELECT t_pick('03', '5c000004-0000-0000-0000-000000000000', 'p_bk', 85);
RESET ROLE;
SELECT t_err('L1 bettor second submit refused (different value)',
  $$SELECT t_pick('03', '5c000004-0000-0000-0000-000000000000', 'p_bk', 90)$$, 'Your ATrain Pool pick is locked');
RESET ROLE;
SELECT t_err('L1 bettor second submit refused (same value)',
  $$SELECT t_pick('03', '5c000004-0000-0000-0000-000000000000', 'p_bk', 85)$$, 'Your ATrain Pool pick is locked');
RESET ROLE;
SELECT t_eq('L1 locked pick unchanged, one row, not proxy',
  (SELECT count(*) || '/' || max(predicted_gross) || '/' || bool_or(is_proxy)
     FROM cup_apool_picks WHERE pool_id = '5c000004-0000-0000-0000-000000000000' AND player_id = 'p_bk'),
  '1/85/false');

-- The treasurer's own pick locks too.
SELECT t_pick('01', '5c000004-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 88);
RESET ROLE;
SELECT t_err('L1 treasurer own second submit refused',
  $$SELECT t_pick('01', '5c000004-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 80)$$, 'Your ATrain Pool pick is locked');
RESET ROLE;

-- Treasurer correction still works (reason required, audited, self-dealing block) and stays the only path.
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
SELECT t_err('L1 correction still requires a reason',
  $$SELECT cup_correct_pick('5c000004-0000-0000-0000-000000000000', 'p_bk', 90, ' ')$$, 'reason is required');
SELECT t_err('L1 correction still blocked on own pick (self-dealing)',
  $$SELECT cup_correct_pick('5c000004-0000-0000-0000-000000000000', 'rkzvcxQz6y4cbEG9Ja88', 80, 'mine')$$, 'self-dealing');
SELECT cup_correct_pick('5c000004-0000-0000-0000-000000000000', 'p_bk', 90, 'BK texted: meant 90');
RESET ROLE;
SELECT t_eq('L1 correction changed the pick (one row, new value)',
  (SELECT count(*) || '/' || max(predicted_gross)
     FROM cup_apool_picks WHERE pool_id = '5c000004-0000-0000-0000-000000000000' AND player_id = 'p_bk'),
  '1/90');
SELECT t_eq('L1 correction audited (old 85 -> new 90)',
  (SELECT action || ':' || target_player_id || ':' || (sealed_details ->> 'old') || '->' || (sealed_details ->> 'new')
     FROM cup_pool_audit WHERE pool_id = '5c000004-0000-0000-0000-000000000000' AND action = 'correct_pick'),
  'correct_pick:p_bk:85->90');
SELECT t_err('L1 bettor still locked after a correction',
  $$SELECT t_pick('03', '5c000004-0000-0000-0000-000000000000', 'p_bk', 85)$$, 'Your ATrain Pool pick is locked');
RESET ROLE;

-- Error precedence kept: after the bell a resubmit reports the closed window, not the lock.
SELECT t_as('00000000-0000-0000-0000-000000000001'); SET ROLE authenticated;
UPDATE cup_pools SET closes_at = now() - interval '1 second' WHERE id = '5c000004-0000-0000-0000-000000000000';
RESET ROLE;
SELECT t_err('L1 after the bell: window error wins over the lock',
  $$SELECT t_pick('03', '5c000004-0000-0000-0000-000000000000', 'p_bk', 70)$$, 'closed at');
RESET ROLE;

\echo
\echo '############ L2. Privileges unchanged ############'
SELECT t_eq('cup_submit_pick: authenticated yes, anon no',
  (has_function_privilege('authenticated', 'public.cup_submit_pick(uuid, text, integer)', 'EXECUTE')::text || '/' ||
   has_function_privilege('anon', 'public.cup_submit_pick(uuid, text, integer)', 'EXECUTE')::text),
  'true/false');
