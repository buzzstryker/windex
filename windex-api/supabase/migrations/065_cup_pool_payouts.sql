-- Migration 065: Windex Cup betting — payout computation, resolve, settlement, posterity.
--
-- Payouts are computed EXCLUSIVELY from the closing snapshot (cup_close_*),
-- plus two resolution inputs read at resolve time:
--   * finishing places: championship_results.place for the pool's finalists
--   * subject GROSS:    championship_results.gross_score for
--                       (season_id, subject_player_id); fallback
--                       cup_pools.subject_gross_override. If BOTH are set and
--                       differ, preview and resolve RAISE (treasurer reconciles).
--
-- A-Pool:  pot = apool_stake_cents x entrants-with-a-pick. Winners = minimum
--          |predicted_gross - actual_gross|. Equal split; leftover cents (pot % n)
--          go one each to winners in player_id order.
-- Parimutuel (P = total staked at close, no takeout):
--   * finisher f at place p tied with m finishers (standard competition ranking,
--     so the tie occupies places p..p+m-1) gets
--         share_f = (place_shares[p] + ... + place_shares[p+m-1]) / m
--     (dead-heat rule; places beyond the array pay nothing)
--   * share_f is split among f's backers pro-rata to their stake on f
--   * any share not claimed by a BACKED finisher (unbacked finisher, or a paid
--     place nobody finished in) is redistributed to every bettor pro-rata to
--     total placed stake
--   * largest-remainder rounding to integer cents so payouts sum exactly to P
--     (ties in the fractional part broken by player_id)
-- Net = A-Pool payout + parimutuel payout - owed. Resolve refuses unless
-- sum(net) = 0 exactly, sum(parimutuel payouts) = P and sum(A-Pool payouts) = pot.

-- =============================================================================
-- 1. Resolution inputs
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_subject_gross(p_pool_id UUID, OUT gross NUMERIC, OUT source TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id;
  SELECT cr.gross_score INTO gross
    FROM public.championship_results cr
   WHERE cr.season_id = v_pool.season_id AND cr.player_id = v_pool.subject_player_id;
  IF gross IS NOT NULL AND v_pool.subject_gross_override IS NOT NULL
     AND gross <> v_pool.subject_gross_override THEN
    RAISE EXCEPTION 'cup: subject gross mismatch — championship_results.gross_score % vs subject_gross_override %; reconcile before resolving',
      gross, v_pool.subject_gross_override USING ERRCODE = '22000';
  END IF;
  IF gross IS NOT NULL THEN
    source := 'championship_results';
  ELSIF v_pool.subject_gross_override IS NOT NULL THEN
    gross := v_pool.subject_gross_override;
    source := 'override';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_finishing_order(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, place INT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT f.player_id, cr.place
    FROM public.cup_pool_finalists f
    JOIN public.cup_pools p ON p.id = f.pool_id
    JOIN public.championship_results cr ON cr.season_id = p.season_id AND cr.player_id = f.player_id
   WHERE f.pool_id = p_pool_id AND cr.place IS NOT NULL;
$$;

-- =============================================================================
-- 2. The payout function (pure: reads, never writes)
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_compute_payouts(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, apool_payout_cents BIGINT, parimutuel_payout_cents BIGINT,
               owed_cents BIGINT, net_cents BIGINT, is_apool_winner BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_pool   public.cup_pools%ROWTYPE;
  v_gross  NUMERIC;
  v_source TEXT;
  v_P      BIGINT;
  v_pot    BIGINT;
  v_placed INT;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup payouts: pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.status NOT IN ('closed', 'resolved', 'settled') THEN
    RAISE EXCEPTION 'cup payouts: pool % is %; payouts need the closing snapshot', p_pool_id, v_pool.status
      USING ERRCODE = '55000';
  END IF;

  SELECT COALESCE(sum(s.amount_cents), 0) INTO v_P FROM public.cup_close_stakes s WHERE s.pool_id = p_pool_id;
  SELECT v_pool.apool_stake_cents::BIGINT * count(*) INTO v_pot
    FROM public.cup_close_entries e WHERE e.pool_id = p_pool_id AND e.has_apool_pick;

  SELECT g.gross, g.source INTO v_gross, v_source FROM public._cup_subject_gross(p_pool_id) g;
  IF v_pot > 0 AND v_gross IS NULL THEN
    RAISE EXCEPTION 'cup payouts: no subject gross yet (championship_results.gross_score or subject_gross_override)'
      USING ERRCODE = '55000';
  END IF;

  SELECT count(*) INTO v_placed FROM public._cup_finishing_order(p_pool_id);
  IF v_P > 0 AND v_placed = 0 THEN
    RAISE EXCEPTION 'cup payouts: no finishing places recorded for this pool''s finalists' USING ERRCODE = '55000';
  END IF;

  RETURN QUERY
  WITH
  fin AS (SELECT fo.player_id AS fid, fo.place FROM public._cup_finishing_order(p_pool_id) fo),
  tied AS (SELECT fid, place, count(*) OVER (PARTITION BY place) AS m FROM fin),
  fshare AS (
    SELECT t.fid, t.m,
           COALESCE((SELECT sum(u.s) FROM unnest(v_pool.place_shares) WITH ORDINALITY AS u(s, k)
                      WHERE u.k BETWEEN t.place AND t.place + t.m - 1), 0) AS share_num
      FROM tied t),
  backing AS (
    SELECT s.finalist_player_id AS fid, sum(s.amount_cents) AS stake
      FROM public.cup_close_stakes s WHERE s.pool_id = p_pool_id GROUP BY 1),
  backed AS (
    SELECT fs.fid, fs.m, fs.share_num, b.stake
      FROM fshare fs JOIN backing b ON b.fid = fs.fid
     WHERE fs.share_num > 0 AND b.stake > 0),
  redistribute AS (SELECT 1 - COALESCE(sum(share_num / m), 0) AS r FROM backed),
  exact AS (
    SELECT s.bettor_player_id AS pid,
           (bk.share_num * v_P * s.amount_cents) / (bk.m * bk.stake) AS x
      FROM public.cup_close_stakes s JOIN backed bk ON bk.fid = s.finalist_player_id
     WHERE s.pool_id = p_pool_id
    UNION ALL
    SELECT s.bettor_player_id, (SELECT r FROM redistribute) * s.amount_cents
      FROM public.cup_close_stakes s WHERE s.pool_id = p_pool_id),
  pari_exact AS (SELECT pid, round(sum(x), 9) AS x FROM exact GROUP BY pid),
  pari_floor AS (SELECT pid, floor(x)::BIGINT AS base, x - floor(x) AS frac FROM pari_exact),
  pari_left AS (SELECT v_P - COALESCE(sum(base), 0) AS n FROM pari_floor),
  pari AS (
    SELECT pf.pid,
           pf.base + CASE WHEN row_number() OVER (ORDER BY pf.frac DESC, pf.pid) <= (SELECT n FROM pari_left)
                          THEN 1 ELSE 0 END AS amt
      FROM pari_floor pf),
  picks AS (
    SELECT e.player_id AS pid, abs(e.predicted_gross - v_gross) AS d
      FROM public.cup_close_entries e WHERE e.pool_id = p_pool_id AND e.has_apool_pick),
  winners AS (SELECT pid, row_number() OVER (ORDER BY pid) AS rn FROM picks WHERE d = (SELECT min(d) FROM picks)),
  wn AS (SELECT count(*) AS n FROM winners),
  ap AS (
    SELECT w.pid, (v_pot / wn.n) + CASE WHEN w.rn <= v_pot % wn.n THEN 1 ELSE 0 END AS amt
      FROM winners w, wn)
  SELECT e.player_id,
         COALESCE(ap.amt, 0)::BIGINT,
         COALESCE(pari.amt, 0)::BIGINT,
         e.owed_cents,
         (COALESCE(ap.amt, 0) + COALESCE(pari.amt, 0) - e.owed_cents)::BIGINT,
         (ap.pid IS NOT NULL)
    FROM public.cup_close_entries e
    LEFT JOIN ap   ON ap.pid   = e.player_id
    LEFT JOIN pari ON pari.pid = e.player_id
   WHERE e.pool_id = p_pool_id
   ORDER BY e.player_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_preview_payouts(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, apool_payout_cents BIGINT, parimutuel_payout_cents BIGINT,
               owed_cents BIGINT, net_cents BIGINT, is_apool_winner BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_preview_payouts');
  RETURN QUERY SELECT * FROM public._cup_compute_payouts(p_pool_id);
END;
$$;

-- =============================================================================
-- 3. Resolve / unresolve
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_refresh_settled(p_pool_id UUID)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_all_done BOOLEAN;
  v_status   TEXT;
BEGIN
  SELECT bool_and(settlement_status = 'done') INTO v_all_done FROM public.cup_payouts WHERE pool_id = p_pool_id;
  SELECT status INTO v_status FROM public.cup_pools WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', 'on', true);
  IF COALESCE(v_all_done, true) AND v_status = 'resolved' THEN
    UPDATE public.cup_pools SET status = 'settled', settled_at = now() WHERE id = p_pool_id;
    v_status := 'settled';
  ELSIF NOT COALESCE(v_all_done, true) AND v_status = 'settled' THEN
    UPDATE public.cup_pools SET status = 'resolved', settled_at = NULL WHERE id = p_pool_id;
    v_status := 'resolved';
  END IF;
  PERFORM set_config('windex.cup_rpc', '', true);
  RETURN v_status;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_resolve_core(p_pool_id UUID, p_actor UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool   public.cup_pools%ROWTYPE;
  v_P      BIGINT;
  v_pot    BIGINT;
  v_net    BIGINT;
  v_pari   BIGINT;
  v_apool  BIGINT;
  v_gross  NUMERIC;
  v_source TEXT;
  v_margin NUMERIC;
  v_status TEXT;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_resolve: pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.status <> 'closed' THEN
    RAISE EXCEPTION 'cup_resolve: pool % is %, not closed', p_pool_id, v_pool.status USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_payouts WHERE pool_id = p_pool_id)
     OR EXISTS (SELECT 1 FROM public.cup_pool_results WHERE pool_id = p_pool_id) THEN
    RAISE EXCEPTION 'cup_resolve: pool % already has payout rows; inspect first', p_pool_id USING ERRCODE = '55000';
  END IF;

  INSERT INTO public.cup_payouts
    (pool_id, player_id, apool_payout_cents, parimutuel_payout_cents, owed_cents, net_cents, is_apool_winner)
  SELECT p_pool_id, c.player_id, c.apool_payout_cents, c.parimutuel_payout_cents, c.owed_cents, c.net_cents, c.is_apool_winner
    FROM public._cup_compute_payouts(p_pool_id) c;

  SELECT COALESCE(sum(amount_cents), 0) INTO v_P FROM public.cup_close_stakes WHERE pool_id = p_pool_id;
  SELECT v_pool.apool_stake_cents::BIGINT * count(*) INTO v_pot
    FROM public.cup_close_entries WHERE pool_id = p_pool_id AND has_apool_pick;
  SELECT COALESCE(sum(net_cents), 0), COALESCE(sum(parimutuel_payout_cents), 0), COALESCE(sum(apool_payout_cents), 0)
    INTO v_net, v_pari, v_apool FROM public.cup_payouts WHERE pool_id = p_pool_id;

  IF v_net <> 0 OR v_pari <> v_P OR v_apool <> v_pot THEN
    RAISE EXCEPTION 'cup_resolve: not zero-sum (sum net %, parimutuel paid % of %, A-Pool paid % of %)',
      v_net, v_pari, v_P, v_apool, v_pot USING ERRCODE = 'P0001';
  END IF;

  -- Nothing to move for a zero net, and the treasurer does not Venmo themself:
  -- mark both done up front (done_auto, so they never block unresolve).
  UPDATE public.cup_payouts
     SET settlement_status = 'done', done_at = now(), done_by = p_actor, done_auto = true
   WHERE pool_id = p_pool_id
     AND (net_cents = 0
          OR (p_actor IS NOT NULL AND player_id IN (SELECT id FROM public.players WHERE user_id = p_actor)));

  SELECT g.gross, g.source INTO v_gross, v_source FROM public._cup_subject_gross(p_pool_id) g;
  SELECT min(abs(predicted_gross - v_gross)) INTO v_margin
    FROM public.cup_close_entries WHERE pool_id = p_pool_id AND has_apool_pick;

  INSERT INTO public.cup_pool_results
    (pool_id, pool_total_cents, apool_pot_cents, actual_gross, gross_source, apool_margin, apool_winner_ids,
     cup_winners, favorite_ids, longest_shot_ids, best_bettor_ids, best_bettor_net_cents, finishing_order)
  SELECT p_pool_id, v_P, v_pot,
         CASE WHEN v_pot > 0 THEN v_gross END,
         CASE WHEN v_pot > 0 THEN v_source END,
         v_margin,
         COALESCE((SELECT array_agg(player_id ORDER BY player_id) FROM public.cup_payouts
                    WHERE pool_id = p_pool_id AND is_apool_winner), '{}'),
         COALESCE((SELECT jsonb_agg(jsonb_build_object('player_id', fo.player_id,
                                                       'total_cents', o.total_cents,
                                                       'odds_to_one', o.odds_to_one) ORDER BY fo.player_id)
                     FROM public._cup_finishing_order(p_pool_id) fo
                     JOIN public.cup_close_odds o ON o.pool_id = p_pool_id AND o.finalist_player_id = fo.player_id
                    WHERE fo.place = 1), '[]'),
         COALESCE((SELECT array_agg(finalist_player_id ORDER BY finalist_player_id) FROM public.cup_close_odds
                    WHERE pool_id = p_pool_id AND total_cents > 0
                      AND total_cents = (SELECT max(total_cents) FROM public.cup_close_odds WHERE pool_id = p_pool_id)), '{}'),
         COALESCE((SELECT array_agg(finalist_player_id ORDER BY finalist_player_id) FROM public.cup_close_odds
                    WHERE pool_id = p_pool_id AND total_cents > 0
                      AND total_cents = (SELECT min(total_cents) FROM public.cup_close_odds
                                          WHERE pool_id = p_pool_id AND total_cents > 0)), '{}'),
         COALESCE((SELECT array_agg(player_id ORDER BY player_id) FROM public.cup_payouts
                    WHERE pool_id = p_pool_id
                      AND net_cents = (SELECT max(net_cents) FROM public.cup_payouts WHERE pool_id = p_pool_id)), '{}'),
         (SELECT max(net_cents) FROM public.cup_payouts WHERE pool_id = p_pool_id),
         COALESCE((SELECT jsonb_agg(jsonb_build_object('player_id', fo.player_id, 'place', fo.place)
                                    ORDER BY fo.place, fo.player_id)
                     FROM public._cup_finishing_order(p_pool_id) fo), '[]');

  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pools SET status = 'resolved', resolved_at = now(), resolved_by = p_actor WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);
  v_status := public._cup_refresh_settled(p_pool_id);

  INSERT INTO public.cup_pool_audit (pool_id, actor, action, sealed_details)
  VALUES (p_pool_id, p_actor, 'resolve',
          jsonb_build_object('pool_total_cents', v_P, 'apool_pot_cents', v_pot,
                             'actual_gross', v_gross, 'gross_source', v_source));

  RETURN jsonb_build_object('pool_id', p_pool_id, 'status', v_status, 'pool_total_cents', v_P,
                            'apool_pot_cents', v_pot, 'actual_gross', v_gross, 'gross_source', v_source);
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_resolve_pool(p_pool_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_resolve_pool');
  RETURN public._cup_resolve_core(p_pool_id, auth.uid());
END;
$$;

-- Undo a resolve (e.g. wrong gross or finishing order) before any money moved.
CREATE OR REPLACE FUNCTION public.cup_unresolve_pool(p_pool_id UUID, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_unresolve_pool');
  PERFORM public._cup_require_reason(p_reason);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('resolved', 'settled') THEN
    RAISE EXCEPTION 'cup_unresolve: pool is %, not resolved', v_pool.status USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_payouts
              WHERE pool_id = p_pool_id AND settlement_status = 'done' AND NOT done_auto) THEN
    RAISE EXCEPTION 'cup_unresolve: settlements already marked done; mark them pending first' USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.cup_payouts      WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_pool_results WHERE pool_id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pools SET status = 'closed', resolved_at = NULL, resolved_by = NULL, settled_at = NULL
   WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);
  PERFORM public._cup_audit(p_pool_id, 'unresolve', NULL, '{}'::jsonb, jsonb_build_object('reason', p_reason));
END;
$$;

-- =============================================================================
-- 4. Settlement (manual treasurer entry only; a Venmo link tap changes nothing)
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_set_settlement(p_pool_id UUID, p_player_id TEXT, p_done BOOLEAN)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status TEXT;
BEGIN
  PERFORM public._cup_require_treasurer('cup_set_settlement');
  SELECT status INTO v_status FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_status NOT IN ('resolved', 'settled') THEN
    RAISE EXCEPTION 'cup_set_settlement: pool is %, not resolved', v_status USING ERRCODE = '55000';
  END IF;
  UPDATE public.cup_payouts
     SET settlement_status = CASE WHEN p_done THEN 'done' ELSE 'pending' END,
         done_at = CASE WHEN p_done THEN now() END,
         done_by = CASE WHEN p_done THEN auth.uid() END,
         done_auto = false
   WHERE pool_id = p_pool_id AND player_id = p_player_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_set_settlement: % has no payout row', p_player_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_audit(p_pool_id, CASE WHEN p_done THEN 'settlement_done' ELSE 'settlement_pending' END,
                            p_player_id, '{}'::jsonb);
  RETURN public._cup_refresh_settled(p_pool_id);
END;
$$;

-- Treasurer settlement view: one net per person + Venmo handle for link building.
CREATE OR REPLACE FUNCTION public.get_cup_settlement(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, display_name TEXT, venmo_handle TEXT, apool_payout_cents BIGINT,
               parimutuel_payout_cents BIGINT, owed_cents BIGINT, net_cents BIGINT,
               settlement_status TEXT, done_at TIMESTAMPTZ)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_settlement');
  RETURN QUERY
  SELECT c.player_id, p.display_name, p.venmo_handle, c.apool_payout_cents, c.parimutuel_payout_cents,
         c.owed_cents, c.net_cents, c.settlement_status, c.done_at
    FROM public.cup_payouts c LEFT JOIN public.players p ON p.id = c.player_id
   WHERE c.pool_id = p_pool_id
   ORDER BY c.net_cents DESC, c.player_id;
END;
$$;

-- =============================================================================
-- 5. Career posterity (per group)
-- =============================================================================

CREATE OR REPLACE FUNCTION public.get_cup_career(p_group_id TEXT)
RETURNS TABLE (player_id TEXT, pools INT, total_wagered_cents BIGINT, total_won_cents BIGINT,
               net_cents BIGINT, roi NUMERIC, apool_wins INT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  IF NOT (public.am_i_super_admin() OR public.am_i_group_member(p_group_id)) THEN
    RAISE EXCEPTION 'not authorized to view cup history for group %', p_group_id USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT c.player_id,
         count(*)::INT,
         sum(c.owed_cents)::BIGINT,
         sum(c.apool_payout_cents + c.parimutuel_payout_cents)::BIGINT,
         sum(c.net_cents)::BIGINT,
         CASE WHEN sum(c.owed_cents) > 0 THEN round(sum(c.net_cents)::NUMERIC / sum(c.owed_cents), 4) END,
         count(*) FILTER (WHERE c.is_apool_winner)::INT
    FROM public.cup_payouts c
    JOIN public.cup_pools p ON p.id = c.pool_id
   WHERE p.group_id = p_group_id AND p.status IN ('resolved', 'settled')
   GROUP BY c.player_id
   ORDER BY sum(c.net_cents) DESC, c.player_id;
END;
$$;

-- =============================================================================
-- 6. Privileges
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_subject_gross(UUID)     FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_finishing_order(UUID)   FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_compute_payouts(UUID)   FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_refresh_settled(UUID)   FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_resolve_core(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.cup_preview_payouts(uuid)',
    'public.cup_resolve_pool(uuid)',
    'public.cup_unresolve_pool(uuid, text)',
    'public.cup_set_settlement(uuid, text, boolean)',
    'public.get_cup_settlement(uuid)',
    'public.get_cup_career(text)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
  IF has_function_privilege('authenticated', 'public._cup_compute_payouts(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_resolve_core(uuid, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '065: an internal cup function is client-executable';
  END IF;
END $$;
