-- Migration 064: Windex Cup betting — bettor functions, treasurer functions, close / reopen.
--
-- Pattern (047 / 060): plpgsql SECURITY DEFINER, search_path pinned, caller
-- identity from auth.uid() via the 014 helpers, REVOKE from PUBLIC + anon,
-- GRANT EXECUTE to authenticated, internal _core functions revoked from every
-- client role. "Treasurer" = super admin (am_i_super_admin()); there is no
-- separate treasurer role in the schema.
--
-- Visibility: RLS gives nobody (super admins included) another bettor's tickets
-- or pick before close. The treasurer's only pre-close view is the audited
-- cup_treasurer_view_bettor(pool, player, reason).
-- A bettor may change their own A-Pool pick until close (cup_submit_pick upserts).
-- Treasurer corrections (proxy pick, pick correction, ticket void) skip the
-- closes_at time check via windex.cup_treasurer, but still require status 'open'.
--
-- Treasurer integrity:
--   * every treasurer action is audited; the audit trail is visible live to the
--     pool's group (allocation specifics sealed until close — get_cup_audit)
--   * self-dealing block: void / proxy pick / correct pick / view bettor refuse
--     a target player the caller owns
--   * reopen lock: once times_closed > 0, a super admin cannot place a ticket or
--     submit/change a pick in that pool
--
-- Every bettor write takes FOR SHARE on the pool row and close takes FOR UPDATE,
-- so a ticket can never commit after the closing snapshot was read.
--
-- Close (one transaction):
--   1. finalist-bettors: unplaced parimutuel balance -> one is_auto ticket on self
--      (skipped for historical pools)
--   2. freeze cup_close_stakes / cup_close_entries / cup_close_odds from live rows
--   3. verify snapshot == live totals, set status = 'closed'
-- Owed (frozen in cup_close_entries) = A-Pool stake if a pick exists
--   + all placed parimutuel tickets (auto tickets included). Unplaced balance of a
--   non-finalist is not owed. An entrant with no pick is excluded from the A-Pool.

-- =============================================================================
-- 0. Internal helpers
-- =============================================================================

-- Public details hold only a ticket id (the action and target_player_id are
-- their own columns). Everything else, including the treasurer's free-text
-- reason and any amounts or pick values, goes in p_sealed, revealed only after
-- close via get_cup_audit().
CREATE OR REPLACE FUNCTION public._cup_audit(p_pool_id UUID, p_action TEXT, p_target TEXT, p_details JSONB,
                                             p_sealed JSONB DEFAULT '{}'::jsonb)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.cup_pool_audit (pool_id, actor, action, target_player_id, details, sealed_details)
  VALUES (p_pool_id, auth.uid(), p_action, p_target, COALESCE(p_details, '{}'::jsonb), COALESCE(p_sealed, '{}'::jsonb));
$$;

-- Treasurer self-dealing block: no treasurer correction / view may target a
-- player row the caller owns.
CREATE OR REPLACE FUNCTION public._cup_forbid_self(p_player_id TEXT, p_fn TEXT)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_player_id IN (SELECT public.get_my_player_ids()) THEN
    RAISE EXCEPTION 'not authorized: % cannot target your own entry (treasurer self-dealing block)', p_fn
      USING ERRCODE = '42501';
  END IF;
END;
$$;

-- Reopen lock: once a pool has been closed (times_closed > 0) a super admin can
-- no longer bet or pick in it, even after a reopen.
CREATE OR REPLACE FUNCTION public._cup_forbid_treasurer_after_close(p_pool_id UUID)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.am_i_super_admin()
     AND COALESCE((SELECT times_closed FROM public.cup_pools WHERE id = p_pool_id), 0) > 0 THEN
    RAISE EXCEPTION 'not authorized: the treasurer cannot bet or pick in a pool that has been closed and reopened'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_require_treasurer(p_fn TEXT)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.am_i_super_admin() THEN
    RAISE EXCEPTION 'not authorized: % requires the treasurer (super admin)', p_fn USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_require_self(p_player_id TEXT)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_player_id IS NULL OR p_player_id NOT IN (SELECT public.get_my_player_ids()) THEN
    RAISE EXCEPTION 'not authorized: player % is not you', p_player_id USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_require_reason(p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'a reason is required for treasurer corrections' USING ERRCODE = '22023';
  END IF;
END;
$$;

-- Pre-close warnings. Close is never blocked by these.
CREATE OR REPLACE FUNCTION public._cup_close_warnings(p_pool_id UUID)
RETURNS TABLE (kind TEXT, player_id TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  -- Attending finalist who has not entered at all (gets no auto-placement, owes $0).
  SELECT 'attendee_not_entered', f.player_id
    FROM public.cup_pool_finalists f
   WHERE f.pool_id = p_pool_id AND f.is_attending
     AND NOT EXISTS (SELECT 1 FROM public.cup_entries e WHERE e.pool_id = f.pool_id AND e.player_id = f.player_id)
  UNION ALL
  -- Entrant without an A-Pool pick (excluded from the A-Pool if still missing at close).
  SELECT 'entrant_without_apool_pick', e.player_id
    FROM public.cup_entries e
    JOIN public.cup_pools p ON p.id = e.pool_id
   WHERE e.pool_id = p_pool_id AND p.apool_stake_cents > 0
     AND NOT EXISTS (SELECT 1 FROM public.cup_apool_picks k WHERE k.pool_id = e.pool_id AND k.player_id = e.player_id)
  ORDER BY 1, 2;
$$;

-- =============================================================================
-- 1. Bettor functions
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_submit_pick(p_pool_id UUID, p_player_id TEXT, p_predicted_gross INT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_self(p_player_id);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_forbid_treasurer_after_close(p_pool_id);

  INSERT INTO public.cup_entries (pool_id, player_id, created_by)
  VALUES (p_pool_id, p_player_id, auth.uid())
  ON CONFLICT (pool_id, player_id) DO NOTHING;

  -- One pick per entrant, changeable by the bettor until close (upsert). The
  -- UPDATE still passes the picks guard + hard-close window check.
  PERFORM set_config('windex.cup_rpc', 'on', true);
  INSERT INTO public.cup_apool_picks (pool_id, player_id, predicted_gross, created_by)
  VALUES (p_pool_id, p_player_id, p_predicted_gross, auth.uid())
  ON CONFLICT (pool_id, player_id)
  DO UPDATE SET predicted_gross = EXCLUDED.predicted_gross, is_proxy = false;
  PERFORM set_config('windex.cup_rpc', '', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_place_ticket(p_pool_id UUID, p_player_id TEXT,
                                                   p_finalist_player_id TEXT, p_amount_cents INT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public._cup_require_self(p_player_id);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF p_amount_cents IS NULL OR p_amount_cents <= 0 THEN
    RAISE EXCEPTION 'ticket amount must be positive' USING ERRCODE = '22023';
  END IF;
  PERFORM public._cup_forbid_treasurer_after_close(p_pool_id);

  INSERT INTO public.cup_entries (pool_id, player_id, created_by)
  VALUES (p_pool_id, p_player_id, auth.uid())
  ON CONFLICT (pool_id, player_id) DO NOTHING;

  INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, created_by)
  VALUES (p_pool_id, p_player_id, p_finalist_player_id, p_amount_cents, auth.uid())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Live tote board (same numbers the Realtime tables carry, with odds computed).
CREATE OR REPLACE FUNCTION public.get_cup_tote(p_pool_id UUID)
RETURNS TABLE (finalist_player_id TEXT, total_cents BIGINT, pool_total_cents BIGINT,
               implied_pct NUMERIC, odds_to_one NUMERIC)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  IF NOT public._cup_can_view_pool(p_pool_id) THEN
    RAISE EXCEPTION 'not authorized to view cup pool %', p_pool_id USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  WITH t AS (
    SELECT f.player_id AS fid, COALESCE(tt.total_cents, 0) AS tot
      FROM public.cup_pool_finalists f
      LEFT JOIN public.cup_tote_totals tt ON tt.pool_id = f.pool_id AND tt.finalist_player_id = f.player_id
     WHERE f.pool_id = p_pool_id),
  p AS (SELECT COALESCE(sum(tot), 0)::BIGINT AS pool FROM t)
  SELECT t.fid, t.tot::BIGINT, p.pool,
         CASE WHEN p.pool > 0 THEN round(t.tot * 100.0 / p.pool, 2) END,
         CASE WHEN t.tot > 0 THEN round((p.pool - t.tot)::NUMERIC / t.tot, 2) END
    FROM t, p
   ORDER BY t.tot DESC, t.fid;
END;
$$;

-- =============================================================================
-- 2. Treasurer functions (all audited)
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_open_pool(p_pool_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_open_pool');
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.status <> 'draft' THEN
    RAISE EXCEPTION 'cup_open_pool: pool is %, not draft', v_pool.status USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cup_pool_finalists WHERE pool_id = p_pool_id) THEN
    RAISE EXCEPTION 'cup_open_pool: add finalists first' USING ERRCODE = '55000';
  END IF;
  IF v_pool.closes_at IS NOT NULL AND v_pool.closes_at <= now() THEN
    RAISE EXCEPTION 'cup_open_pool: closes_at % is in the past', v_pool.closes_at USING ERRCODE = '55000';
  END IF;

  INSERT INTO public.cup_tote_totals (pool_id, finalist_player_id, total_cents)
  SELECT pool_id, player_id, 0 FROM public.cup_pool_finalists WHERE pool_id = p_pool_id
  ON CONFLICT DO NOTHING;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pools SET status = 'open', opened_at = now(), opened_by = auth.uid() WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);

  PERFORM public._cup_audit(p_pool_id, 'open', NULL, '{}'::jsonb);
END;
$$;

-- Treasurer submits an A-Pool pick for an existing entrant who has none (before close).
CREATE OR REPLACE FUNCTION public.cup_proxy_pick(p_pool_id UUID, p_player_id TEXT,
                                                 p_predicted_gross INT, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_proxy_pick');
  PERFORM public._cup_forbid_self(p_player_id, 'cup_proxy_pick');
  PERFORM public._cup_require_reason(p_reason);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR SHARE;
  IF NOT EXISTS (SELECT 1 FROM public.cup_entries WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_proxy_pick: % has no entry in this pool', p_player_id USING ERRCODE = '55000';
  END IF;
  PERFORM set_config('windex.cup_treasurer', 'on', true);
  BEGIN
    INSERT INTO public.cup_apool_picks (pool_id, player_id, predicted_gross, is_proxy, created_by)
    VALUES (p_pool_id, p_player_id, p_predicted_gross, true, auth.uid());
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'cup_proxy_pick: % already has a pick; use cup_correct_pick', p_player_id USING ERRCODE = '23505';
  END;
  PERFORM set_config('windex.cup_treasurer', '', true);
  PERFORM public._cup_audit(p_pool_id, 'proxy_pick', p_player_id,
    '{}'::jsonb,
    jsonb_build_object('predicted_gross', p_predicted_gross, 'reason', p_reason));
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_correct_pick(p_pool_id UUID, p_player_id TEXT,
                                                   p_predicted_gross INT, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_old INT;
BEGIN
  PERFORM public._cup_require_treasurer('cup_correct_pick');
  PERFORM public._cup_forbid_self(p_player_id, 'cup_correct_pick');
  PERFORM public._cup_require_reason(p_reason);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR SHARE;
  SELECT predicted_gross INTO v_old FROM public.cup_apool_picks
   WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_correct_pick: % has no pick', p_player_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM set_config('windex.cup_rpc', 'on', true);
  PERFORM set_config('windex.cup_treasurer', 'on', true);
  UPDATE public.cup_apool_picks SET predicted_gross = p_predicted_gross
   WHERE pool_id = p_pool_id AND player_id = p_player_id;
  PERFORM set_config('windex.cup_treasurer', '', true);
  PERFORM set_config('windex.cup_rpc', '', true);
  PERFORM public._cup_audit(p_pool_id, 'correct_pick', p_player_id,
    '{}'::jsonb,
    jsonb_build_object('old', v_old, 'new', p_predicted_gross, 'reason', p_reason));
END;
$$;

-- Void one ticket by writing its exact reversal (tickets are never updated/deleted).
CREATE OR REPLACE FUNCTION public.cup_void_ticket(p_ticket_id UUID, p_reason TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_t  public.cup_tickets%ROWTYPE;
  v_id UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_void_ticket');
  PERFORM public._cup_require_reason(p_reason);
  SELECT * INTO v_t FROM public.cup_tickets WHERE id = p_ticket_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_void_ticket: ticket % not found', p_ticket_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_forbid_self(v_t.bettor_player_id, 'cup_void_ticket');
  IF v_t.is_auto THEN
    RAISE EXCEPTION 'cup_void_ticket: auto tickets are reversed only by cup_reopen_pool' USING ERRCODE = '55000';
  END IF;
  PERFORM 1 FROM public.cup_pools WHERE id = v_t.pool_id FOR SHARE;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  PERFORM set_config('windex.cup_treasurer', 'on', true);
  BEGIN
    INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, correction_of, created_by)
    VALUES (v_t.pool_id, v_t.bettor_player_id, v_t.finalist_player_id, -v_t.amount_cents, v_t.id, auth.uid())
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'cup_void_ticket: ticket % is already voided', p_ticket_id USING ERRCODE = '23505';
  END;
  PERFORM set_config('windex.cup_treasurer', '', true);
  PERFORM set_config('windex.cup_rpc', '', true);

  PERFORM public._cup_audit(v_t.pool_id, 'void_ticket', v_t.bettor_player_id,
    jsonb_build_object('ticket_id', v_t.id),
    jsonb_build_object('finalist_player_id', v_t.finalist_player_id, 'amount_cents', v_t.amount_cents,
                       'reason', p_reason));
  RETURN v_id;
END;
$$;

-- The ONLY way the treasurer sees a bettor's tickets / pick before close (RLS
-- has no super-admin carve-out). Every call is audited with its reason.
-- Rows: one per ticket (kind 'ticket', incl. voids) plus the pick (kind 'pick').
CREATE OR REPLACE FUNCTION public.cup_treasurer_view_bettor(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS TABLE (kind TEXT, ticket_id UUID, finalist_player_id TEXT, amount_cents INT,
               is_auto BOOLEAN, correction_of UUID, predicted_gross INT, is_proxy BOOLEAN,
               created_at TIMESTAMPTZ)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  PERFORM public._cup_require_treasurer('cup_treasurer_view_bettor');
  PERFORM public._cup_forbid_self(p_player_id, 'cup_treasurer_view_bettor');
  PERFORM public._cup_require_reason(p_reason);
  IF NOT EXISTS (SELECT 1 FROM public.cup_pools WHERE id = p_pool_id) THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'view_bettor', p_player_id, '{}'::jsonb,
                            jsonb_build_object('reason', p_reason));
  RETURN QUERY
  SELECT 'ticket'::TEXT, t.id, t.finalist_player_id, t.amount_cents, t.is_auto, t.correction_of,
         NULL::INT, NULL::BOOLEAN, t.created_at
    FROM public.cup_tickets t
   WHERE t.pool_id = p_pool_id AND t.bettor_player_id = p_player_id
  UNION ALL
  SELECT 'pick', NULL, NULL, NULL, NULL, NULL, k.predicted_gross, k.is_proxy, k.created_at
    FROM public.cup_apool_picks k
   WHERE k.pool_id = p_pool_id AND k.player_id = p_player_id
  ORDER BY 1 DESC, 9;
END;
$$;

-- Full audit trail for the group. sealed_details is NULL until the pool is
-- closed (then it shows the allocation specifics of each correction).
CREATE OR REPLACE FUNCTION public.get_cup_audit(p_pool_id UUID)
RETURNS TABLE (id BIGINT, actor UUID, action TEXT, target_player_id TEXT, details JSONB,
               sealed_details JSONB, created_at TIMESTAMPTZ)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_revealed BOOLEAN;
BEGIN
  IF NOT public._cup_can_view_pool(p_pool_id) THEN
    RAISE EXCEPTION 'not authorized to view cup pool %', p_pool_id USING ERRCODE = '42501';
  END IF;
  v_revealed := public._cup_pool_revealed(p_pool_id);
  RETURN QUERY
  SELECT a.id, a.actor, a.action, a.target_player_id, a.details,
         CASE WHEN v_revealed THEN a.sealed_details END, a.created_at
    FROM public.cup_pool_audit a WHERE a.pool_id = p_pool_id ORDER BY a.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_close_warnings(p_pool_id UUID)
RETURNS TABLE (kind TEXT, player_id TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_close_warnings');
  RETURN QUERY SELECT * FROM public._cup_close_warnings(p_pool_id);
END;
$$;

-- =============================================================================
-- 3. Close / reopen
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_close_core(p_pool_id UUID, p_actor UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool     public.cup_pools%ROWTYPE;
  v_auto     INT := 0;
  v_live     BIGINT;
  v_snap     BIGINT;
  v_bad      INT;
  v_warnings JSONB;
  v_now      TIMESTAMPTZ := now();
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_close: pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.status <> 'open' THEN
    RAISE EXCEPTION 'cup_close: pool % is %, not open', p_pool_id, v_pool.status USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_close_entries WHERE pool_id = p_pool_id)
     OR EXISTS (SELECT 1 FROM public.cup_close_stakes WHERE pool_id = p_pool_id)
     OR EXISTS (SELECT 1 FROM public.cup_close_odds WHERE pool_id = p_pool_id) THEN
    RAISE EXCEPTION 'cup_close: pool % is open but already has snapshot rows; inspect first', p_pool_id
      USING ERRCODE = '55000';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', w.kind, 'player_id', w.player_id)), '[]'::jsonb)
    INTO v_warnings FROM public._cup_close_warnings(p_pool_id) w;

  -- 1. Auto-place each finalist-bettor's unplaced balance on self.
  IF NOT v_pool.is_historical THEN
    PERFORM set_config('windex.cup_close', 'on', true);
    INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, is_auto, created_by, created_at)
    SELECT e.pool_id, e.player_id, e.player_id,
           v_pool.parimutuel_max_cents - COALESCE(sum(t.amount_cents), 0), true, p_actor, v_now
      FROM public.cup_entries e
      JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id
      LEFT JOIN public.cup_tickets t ON t.pool_id = e.pool_id AND t.bettor_player_id = e.player_id
     WHERE e.pool_id = p_pool_id
     GROUP BY e.pool_id, e.player_id
    HAVING v_pool.parimutuel_max_cents - COALESCE(sum(t.amount_cents), 0) > 0;
    GET DIAGNOSTICS v_auto = ROW_COUNT;
    PERFORM set_config('windex.cup_close', '', true);
  END IF;

  -- 2. Freeze.
  INSERT INTO public.cup_close_stakes (pool_id, bettor_player_id, finalist_player_id, amount_cents)
  SELECT pool_id, bettor_player_id, finalist_player_id, sum(amount_cents)
    FROM public.cup_tickets WHERE pool_id = p_pool_id
   GROUP BY pool_id, bettor_player_id, finalist_player_id
  HAVING sum(amount_cents) > 0;

  INSERT INTO public.cup_close_entries
    (pool_id, player_id, is_finalist, has_apool_pick, predicted_gross,
     parimutuel_cents, auto_placed_cents, apool_owed_cents, owed_cents)
  SELECT e.pool_id, e.player_id,
         (f.player_id IS NOT NULL),
         (k.player_id IS NOT NULL),
         k.predicted_gross,
         COALESCE(tk.placed, 0),
         COALESCE(tk.auto, 0),
         CASE WHEN k.player_id IS NOT NULL THEN v_pool.apool_stake_cents ELSE 0 END,
         CASE WHEN k.player_id IS NOT NULL THEN v_pool.apool_stake_cents ELSE 0 END + COALESCE(tk.placed, 0)
    FROM public.cup_entries e
    LEFT JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id
    LEFT JOIN public.cup_apool_picks k ON k.pool_id = e.pool_id AND k.player_id = e.player_id
    LEFT JOIN LATERAL (
      SELECT sum(t.amount_cents) AS placed,
             sum(t.amount_cents) FILTER (WHERE t.is_auto AND NOT EXISTS
               (SELECT 1 FROM public.cup_tickets c WHERE c.correction_of = t.id)) AS auto
        FROM public.cup_tickets t
       WHERE t.pool_id = e.pool_id AND t.bettor_player_id = e.player_id
    ) tk ON true
   WHERE e.pool_id = p_pool_id;

  INSERT INTO public.cup_close_odds (pool_id, finalist_player_id, total_cents, pool_total_cents, implied_pct, odds_to_one)
  WITH t AS (
    SELECT f.player_id AS fid,
           COALESCE((SELECT sum(s.amount_cents) FROM public.cup_close_stakes s
                      WHERE s.pool_id = f.pool_id AND s.finalist_player_id = f.player_id), 0) AS tot
      FROM public.cup_pool_finalists f WHERE f.pool_id = p_pool_id),
  p AS (SELECT COALESCE(sum(tot), 0) AS pool FROM t)
  SELECT p_pool_id, t.fid, t.tot, p.pool,
         CASE WHEN p.pool > 0 THEN round(t.tot * 100.0 / p.pool, 4) END,
         CASE WHEN t.tot > 0 THEN round((p.pool - t.tot)::NUMERIC / t.tot, 4) END
    FROM t, p;

  -- 3. Verify snapshot against live, in this transaction.
  SELECT COALESCE(sum(amount_cents), 0) INTO v_live FROM public.cup_tickets WHERE pool_id = p_pool_id;
  SELECT COALESCE(sum(amount_cents), 0) INTO v_snap FROM public.cup_close_stakes WHERE pool_id = p_pool_id;
  IF v_live <> v_snap
     OR v_snap <> (SELECT COALESCE(sum(parimutuel_cents), 0) FROM public.cup_close_entries WHERE pool_id = p_pool_id)
     OR v_snap <> COALESCE((SELECT max(pool_total_cents) FROM public.cup_close_odds WHERE pool_id = p_pool_id), 0) THEN
    RAISE EXCEPTION 'cup_close: snapshot (%), live (%) and per-entry totals disagree', v_snap, v_live USING ERRCODE = 'P0001';
  END IF;
  IF NOT v_pool.is_historical THEN
    SELECT count(*) INTO v_bad FROM public.cup_close_entries
     WHERE pool_id = p_pool_id AND is_finalist AND parimutuel_cents <> v_pool.parimutuel_max_cents;
    IF v_bad <> 0 THEN
      RAISE EXCEPTION 'cup_close: % finalist-bettor(s) not at the parimutuel maximum after auto-placement', v_bad
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pools SET status = 'closed', closed_at = v_now, closed_by = p_actor,
                              times_closed = times_closed + 1
   WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);

  INSERT INTO public.cup_pool_audit (pool_id, actor, action, sealed_details)
  VALUES (p_pool_id, p_actor, 'close',
          jsonb_build_object('auto_tickets', v_auto, 'pool_total_cents', v_snap, 'warnings', v_warnings));

  RETURN jsonb_build_object('pool_id', p_pool_id, 'closed_at', v_now, 'pool_total_cents', v_snap,
                            'auto_tickets', v_auto, 'warnings', v_warnings);
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_close_pool(p_pool_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_close_pool');
  RETURN public._cup_close_core(p_pool_id, auth.uid());
END;
$$;

-- Reopen a closed (not yet resolved) pool: drop the snapshot and reverse the
-- auto tickets so they are recomputed at the next close. Live tickets stay.
CREATE OR REPLACE FUNCTION public.cup_reopen_pool(p_pool_id UUID, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool     public.cup_pools%ROWTYPE;
  v_reversed INT;
BEGIN
  PERFORM public._cup_require_treasurer('cup_reopen_pool');
  PERFORM public._cup_require_reason(p_reason);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_reopen: pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.status <> 'closed' THEN
    RAISE EXCEPTION 'cup_reopen: pool is %; only a closed, unresolved pool can be reopened', v_pool.status
      USING ERRCODE = '55000';
  END IF;

  DELETE FROM public.cup_close_stakes  WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_entries WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_odds    WHERE pool_id = p_pool_id;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  PERFORM set_config('windex.cup_close', 'on', true);
  INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, correction_of, created_by)
  SELECT t.pool_id, t.bettor_player_id, t.finalist_player_id, -t.amount_cents, t.id, auth.uid()
    FROM public.cup_tickets t
   WHERE t.pool_id = p_pool_id AND t.is_auto
     AND NOT EXISTS (SELECT 1 FROM public.cup_tickets c WHERE c.correction_of = t.id);
  GET DIAGNOSTICS v_reversed = ROW_COUNT;
  PERFORM set_config('windex.cup_close', '', true);

  UPDATE public.cup_pools SET status = 'open', closed_at = NULL, closed_by = NULL WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);

  PERFORM public._cup_audit(p_pool_id, 'reopen', NULL, '{}'::jsonb,
    jsonb_build_object('auto_tickets_reversed', v_reversed, 'reason', p_reason));
  RETURN jsonb_build_object('pool_id', p_pool_id, 'auto_tickets_reversed', v_reversed);
END;
$$;

-- =============================================================================
-- 4. Privileges
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_audit(UUID, TEXT, TEXT, JSONB, JSONB) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_forbid_self(TEXT, TEXT)                FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_forbid_treasurer_after_close(UUID)     FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_require_treasurer(TEXT)         FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_require_self(TEXT)              FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_require_reason(TEXT)            FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_close_warnings(UUID)            FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_close_core(UUID, UUID)          FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.cup_submit_pick(uuid, text, integer)',
    'public.cup_place_ticket(uuid, text, text, integer)',
    'public.get_cup_tote(uuid)',
    'public.cup_open_pool(uuid)',
    'public.cup_proxy_pick(uuid, text, integer, text)',
    'public.cup_correct_pick(uuid, text, integer, text)',
    'public.cup_void_ticket(uuid, text)',
    'public.cup_treasurer_view_bettor(uuid, text, text)',
    'public.get_cup_audit(uuid)',
    'public.cup_close_warnings(uuid)',
    'public.cup_close_pool(uuid)',
    'public.cup_reopen_pool(uuid, text)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;

  IF has_function_privilege('authenticated', 'public._cup_close_core(uuid, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.cup_place_ticket(uuid, text, text, integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.cup_close_pool(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '064: a cup function is executable by the wrong role';
  END IF;
END $$;
