-- Migration 066: Windex Cup betting — finalist scratch.
--
-- A finalist who will not play (illness, travel) is SCRATCHED by the treasurer:
--   * cup_pool_finalists.scratched_at / scratched_by record it. Allowed only while
--     the pool is open or closed (in draft, untick Attending instead; never after
--     resolve). A finalist who tees off and then withdraws is NOT scratched: they
--     simply finish without a place.
--   * Every ticket on the scratched player is voided (a compensating row per
--     original, auto tickets included) and nobody can back them again.
--   * The scratched player stops being a finalist: no self-stake minimum, no
--     auto-placement, not in the tote / closing odds / finishing order. Their own
--     tickets on other finalists stand, and so does their A-Pool pick.
--   * Pool OPEN: freed balances can be re-placed by their bettors until the bell.
--   * Pool CLOSED: one transaction reopens (snapshot dropped, auto tickets
--     reversed), scratches, and re-closes. Bettors stay blocked throughout (the
--     pool row is locked FOR UPDATE; every bettor write takes FOR SHARE), and the
--     re-close increments times_closed so the treasurer lock still holds. The
--     re-close auto-places each remaining finalist-bettor's freed balance on self;
--     a non-finalist's freed balance is simply not owed. The snapshot is rebuilt
--     and verified by _cup_close_core exactly as on a normal close.
--   * If the scratched player is the A-Pool subject, the A-Pool is void: no
--     further picks, and at close every entry has no A-Pool stake (owed 0, pot 0).
--   * Treasurer-only and audited (reason sealed until close). Deliberately NOT
--     subject to the self-dealing block: the treasurer may scratch themself.
--
-- Functions replaced here (bodies otherwise identical to 063/064/065):
--   cup_pool_finalists_guard, cup_tickets_guard, cup_apool_picks_guard,
--   _cup_close_warnings, get_cup_tote, _cup_close_core, cup_reopen_pool
--   (now a wrapper over _cup_reopen_core), _cup_finishing_order.
-- Resolve ignores scratched finalists in the finishing order (their place, if
-- any was ever entered, is skipped; places are not renumbered).

-- =============================================================================
-- 1. Columns
-- =============================================================================
ALTER TABLE public.cup_pool_finalists
  ADD COLUMN scratched_at TIMESTAMPTZ NULL,
  ADD COLUMN scratched_by UUID NULL,
  ADD CONSTRAINT cup_pool_finalists_scratch_pair CHECK (scratched_by IS NULL OR scratched_at IS NOT NULL);

COMMENT ON COLUMN public.cup_pool_finalists.scratched_at IS
  'Set only by cup_scratch_finalist(). A scratched finalist is no longer a finalist: bets on them were voided, they get no auto-placement and no finishing place.';

-- =============================================================================
-- 2. Helpers
-- =============================================================================

-- A-Pool void = the pool's subject is a scratched finalist.
CREATE OR REPLACE FUNCTION public._cup_apool_void(p_pool_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.cup_pools p
      JOIN public.cup_pool_finalists f ON f.pool_id = p.id AND f.player_id = p.subject_player_id
     WHERE p.id = p_pool_id AND f.scratched_at IS NOT NULL);
$$;

-- =============================================================================
-- 3. Guards
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_pool_finalists_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = COALESCE(NEW.pool_id, OLD.pool_id);

  IF TG_OP IN ('INSERT', 'DELETE') THEN
    IF v_pool.status <> 'draft' AND NOT (v_pool.is_historical AND NOT public._cup_is_client()) THEN
      RAISE EXCEPTION 'cup_pool_finalists: finalists can only be added/removed while the pool is draft'
        USING ERRCODE = '55000';
    END IF;
    IF TG_OP = 'INSERT' AND (NEW.scratched_at IS NOT NULL OR NEW.scratched_by IS NOT NULL) THEN
      RAISE EXCEPTION 'cup_pool_finalists: a finalist is scratched only through cup_scratch_finalist'
        USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF NEW.pool_id IS DISTINCT FROM OLD.pool_id OR NEW.player_id IS DISTINCT FROM OLD.player_id THEN
    RAISE EXCEPTION 'cup_pool_finalists: only is_attending may change' USING ERRCODE = '42501';
  END IF;
  IF (NEW.scratched_at IS DISTINCT FROM OLD.scratched_at OR NEW.scratched_by IS DISTINCT FROM OLD.scratched_by)
     AND NOT public._cup_flag('windex.cup_rpc') THEN
    RAISE EXCEPTION 'cup_pool_finalists: a finalist is scratched only through cup_scratch_finalist'
      USING ERRCODE = '42501';
  END IF;
  IF v_pool.status NOT IN ('draft', 'open') AND NEW.is_attending IS DISTINCT FROM OLD.is_attending THEN
    RAISE EXCEPTION 'cup_pool_finalists: attendance is frozen after close' USING ERRCODE = '55000';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- Same as 063 plus: no new ticket on a scratched finalist; a scratched bettor is
-- not a finalist for the self-stake rule.
CREATE OR REPLACE FUNCTION public.cup_tickets_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool        public.cup_pools%ROWTYPE;
  v_orig        public.cup_tickets%ROWTYPE;
  v_total       BIGINT;
  v_on_others   BIGINT;
  v_is_finalist BOOLEAN;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'cup_tickets are append-only; corrections are compensating rows'
      USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_pool FROM public.cup_pools WHERE id = NEW.pool_id;
  PERFORM public._cup_assert_window(v_pool);

  IF NEW.amount_cents % v_pool.unit_cents <> 0 THEN
    RAISE EXCEPTION 'cup_tickets: amount % is not a multiple of the % cent unit', NEW.amount_cents, v_pool.unit_cents
      USING ERRCODE = '23514';
  END IF;

  -- Serialise all ticket writes for one bettor so the limit check below is exact.
  PERFORM 1 FROM public.cup_entries
   WHERE pool_id = NEW.pool_id AND player_id = NEW.bettor_player_id
   FOR UPDATE;

  IF NEW.correction_of IS NOT NULL THEN
    IF NOT public._cup_flag('windex.cup_rpc') THEN
      RAISE EXCEPTION 'cup_tickets: corrections only through the treasurer correction path' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_orig FROM public.cup_tickets WHERE id = NEW.correction_of;
    IF NOT FOUND OR v_orig.correction_of IS NOT NULL
       OR v_orig.pool_id <> NEW.pool_id
       OR v_orig.bettor_player_id <> NEW.bettor_player_id
       OR v_orig.finalist_player_id <> NEW.finalist_player_id
       OR NEW.amount_cents <> -v_orig.amount_cents THEN
      RAISE EXCEPTION 'cup_tickets: a correction must exactly reverse one original ticket' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF EXISTS (SELECT 1 FROM public.cup_pool_finalists
              WHERE pool_id = NEW.pool_id AND player_id = NEW.finalist_player_id AND scratched_at IS NOT NULL) THEN
    RAISE EXCEPTION 'cup_tickets: % is scratched; bets on a scratched finalist are not accepted', NEW.finalist_player_id
      USING ERRCODE = '55000';
  END IF;

  IF NEW.is_auto THEN
    IF NOT public._cup_flag('windex.cup_close') THEN
      RAISE EXCEPTION 'cup_tickets: auto tickets are written only by close' USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT COALESCE(sum(amount_cents), 0),
         COALESCE(sum(amount_cents) FILTER (WHERE finalist_player_id <> NEW.bettor_player_id), 0)
    INTO v_total, v_on_others
    FROM public.cup_tickets
   WHERE pool_id = NEW.pool_id AND bettor_player_id = NEW.bettor_player_id;

  IF v_total + NEW.amount_cents > v_pool.parimutuel_max_cents THEN
    RAISE EXCEPTION 'cup_tickets: % + % exceeds the % cent parimutuel maximum',
      v_total, NEW.amount_cents, v_pool.parimutuel_max_cents USING ERRCODE = '23514';
  END IF;

  v_is_finalist := EXISTS (SELECT 1 FROM public.cup_pool_finalists
                            WHERE pool_id = NEW.pool_id AND player_id = NEW.bettor_player_id
                              AND scratched_at IS NULL);
  IF v_is_finalist AND NEW.finalist_player_id <> NEW.bettor_player_id
     AND v_on_others + NEW.amount_cents > v_pool.parimutuel_max_cents - v_pool.min_self_stake_cents THEN
    RAISE EXCEPTION 'cup_tickets: a finalist may stake at most % cents on other finalists (% already)',
      v_pool.parimutuel_max_cents - v_pool.min_self_stake_cents, v_on_others USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

-- Same as 063 plus: no pick (new or changed) once the A-Pool is void.
CREATE OR REPLACE FUNCTION public.cup_apool_picks_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'cup_apool_picks are append-only' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NOT public._cup_flag('windex.cup_rpc') THEN
      RAISE EXCEPTION 'cup_apool_picks: a pick can only be changed through the treasurer correction path'
        USING ERRCODE = '42501';
    END IF;
    IF NEW.pool_id IS DISTINCT FROM OLD.pool_id OR NEW.player_id IS DISTINCT FROM OLD.player_id THEN
      RAISE EXCEPTION 'cup_apool_picks: only predicted_gross may be corrected' USING ERRCODE = '42501';
    END IF;
    NEW.updated_at := now();
  END IF;

  SELECT * INTO v_pool FROM public.cup_pools WHERE id = NEW.pool_id;
  IF v_pool.apool_stake_cents = 0 THEN
    RAISE EXCEPTION 'cup pool % has no A-Pool', NEW.pool_id USING ERRCODE = '55000';
  END IF;
  IF public._cup_apool_void(NEW.pool_id) THEN
    RAISE EXCEPTION 'cup pool %: the A-Pool is void (the subject was scratched)', NEW.pool_id USING ERRCODE = '55000';
  END IF;
  PERFORM public._cup_assert_window(v_pool);
  RETURN NEW;
END;
$$;

-- =============================================================================
-- 4. Warnings, tote, finishing order: scratched finalists drop out
-- =============================================================================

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
   WHERE f.pool_id = p_pool_id AND f.is_attending AND f.scratched_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.cup_entries e WHERE e.pool_id = f.pool_id AND e.player_id = f.player_id)
  UNION ALL
  -- Entrant without an A-Pool pick (excluded from the A-Pool if still missing at close).
  SELECT 'entrant_without_apool_pick', e.player_id
    FROM public.cup_entries e
    JOIN public.cup_pools p ON p.id = e.pool_id
   WHERE e.pool_id = p_pool_id AND p.apool_stake_cents > 0 AND NOT public._cup_apool_void(p_pool_id)
     AND NOT EXISTS (SELECT 1 FROM public.cup_apool_picks k WHERE k.pool_id = e.pool_id AND k.player_id = e.player_id)
  ORDER BY 1, 2;
$$;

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
     WHERE f.pool_id = p_pool_id AND f.scratched_at IS NULL),
  p AS (SELECT COALESCE(sum(tot), 0)::BIGINT AS pool FROM t)
  SELECT t.fid, t.tot::BIGINT, p.pool,
         CASE WHEN p.pool > 0 THEN round(t.tot * 100.0 / p.pool, 2) END,
         CASE WHEN t.tot > 0 THEN round((p.pool - t.tot)::NUMERIC / t.tot, 2) END
    FROM t, p
   ORDER BY t.tot DESC, t.fid;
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
   WHERE f.pool_id = p_pool_id AND cr.place IS NOT NULL AND f.scratched_at IS NULL;
$$;

-- =============================================================================
-- 5. Close / reopen with scratch awareness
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
  v_void     BOOLEAN;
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
  v_void := public._cup_apool_void(p_pool_id);

  SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', w.kind, 'player_id', w.player_id)), '[]'::jsonb)
    INTO v_warnings FROM public._cup_close_warnings(p_pool_id) w;

  -- 1. Auto-place each (unscratched) finalist-bettor's unplaced balance on self.
  IF NOT v_pool.is_historical THEN
    PERFORM set_config('windex.cup_close', 'on', true);
    INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, is_auto, created_by, created_at)
    SELECT e.pool_id, e.player_id, e.player_id,
           v_pool.parimutuel_max_cents - COALESCE(sum(t.amount_cents), 0), true, p_actor, v_now
      FROM public.cup_entries e
      JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id
                                      AND f.scratched_at IS NULL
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

  -- A void A-Pool: every entry counts as having no pick (owed 0, pot 0).
  INSERT INTO public.cup_close_entries
    (pool_id, player_id, is_finalist, has_apool_pick, predicted_gross,
     parimutuel_cents, auto_placed_cents, apool_owed_cents, owed_cents)
  SELECT e.pool_id, e.player_id,
         (f.player_id IS NOT NULL),
         (k.player_id IS NOT NULL AND NOT v_void),
         CASE WHEN NOT v_void THEN k.predicted_gross END,
         COALESCE(tk.placed, 0),
         COALESCE(tk.auto, 0),
         CASE WHEN k.player_id IS NOT NULL AND NOT v_void THEN v_pool.apool_stake_cents ELSE 0 END,
         CASE WHEN k.player_id IS NOT NULL AND NOT v_void THEN v_pool.apool_stake_cents ELSE 0 END + COALESCE(tk.placed, 0)
    FROM public.cup_entries e
    LEFT JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id
                                         AND f.scratched_at IS NULL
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
      FROM public.cup_pool_finalists f WHERE f.pool_id = p_pool_id AND f.scratched_at IS NULL),
  p AS (SELECT COALESCE(sum(tot), 0) AS pool FROM t)
  SELECT p_pool_id, t.fid, t.tot, p.pool,
         CASE WHEN p.pool > 0 THEN round(t.tot * 100.0 / p.pool, 4) END,
         CASE WHEN t.tot > 0 THEN round((p.pool - t.tot)::NUMERIC / t.tot, 4) END
    FROM t, p;

  -- 3. Verify snapshot against live, in this transaction. (A scratched finalist
  --    holds no live stake, so excluding them from the odds keeps these equal.)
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
          jsonb_build_object('auto_tickets', v_auto, 'pool_total_cents', v_snap, 'warnings', v_warnings,
                             'apool_void', v_void));

  RETURN jsonb_build_object('pool_id', p_pool_id, 'closed_at', v_now, 'pool_total_cents', v_snap,
                            'auto_tickets', v_auto, 'warnings', v_warnings, 'apool_void', v_void);
END;
$$;

-- Reopen mechanics shared by cup_reopen_pool and the closed-pool scratch path.
-- Caller holds the pool row FOR UPDATE and has checked status = 'closed'.
CREATE OR REPLACE FUNCTION public._cup_reopen_core(p_pool_id UUID, p_actor UUID)
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_reversed INT;
BEGIN
  DELETE FROM public.cup_close_stakes  WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_entries WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_odds    WHERE pool_id = p_pool_id;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  PERFORM set_config('windex.cup_close', 'on', true);
  INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, correction_of, created_by)
  SELECT t.pool_id, t.bettor_player_id, t.finalist_player_id, -t.amount_cents, t.id, p_actor
    FROM public.cup_tickets t
   WHERE t.pool_id = p_pool_id AND t.is_auto
     AND NOT EXISTS (SELECT 1 FROM public.cup_tickets c WHERE c.correction_of = t.id);
  GET DIAGNOSTICS v_reversed = ROW_COUNT;
  PERFORM set_config('windex.cup_close', '', true);

  UPDATE public.cup_pools SET status = 'open', closed_at = NULL, closed_by = NULL WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);
  RETURN v_reversed;
END;
$$;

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

  v_reversed := public._cup_reopen_core(p_pool_id, auth.uid());

  PERFORM public._cup_audit(p_pool_id, 'reopen', NULL, '{}'::jsonb,
    jsonb_build_object('auto_tickets_reversed', v_reversed, 'reason', p_reason));
  RETURN jsonb_build_object('pool_id', p_pool_id, 'auto_tickets_reversed', v_reversed);
END;
$$;

-- =============================================================================
-- 6. cup_scratch_finalist
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_scratch_finalist(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool     public.cup_pools%ROWTYPE;
  v_f        public.cup_pool_finalists%ROWTYPE;
  v_was      TEXT;
  v_reversed INT := 0;
  v_voided   INT;
  v_cents    BIGINT;
  v_close    JSONB;
  v_void     BOOLEAN;
BEGIN
  PERFORM public._cup_require_treasurer('cup_scratch_finalist');
  PERFORM public._cup_require_reason(p_reason);
  -- No _cup_forbid_self: scratching is not a money move in the treasurer's favour.

  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v_pool.is_historical THEN
    RAISE EXCEPTION 'cup_scratch_finalist: historical pools cannot be changed' USING ERRCODE = '55000';
  END IF;
  IF v_pool.status = 'draft' THEN
    RAISE EXCEPTION 'cup_scratch_finalist: pool is draft; untick Attending instead' USING ERRCODE = '55000';
  END IF;
  IF v_pool.status NOT IN ('open', 'closed') THEN
    RAISE EXCEPTION 'cup_scratch_finalist: pool is %; unresolve first', v_pool.status USING ERRCODE = '55000';
  END IF;

  SELECT * INTO v_f FROM public.cup_pool_finalists
   WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_scratch_finalist: % is not a finalist in this pool', p_player_id USING ERRCODE = 'P0002';
  END IF;
  IF v_f.scratched_at IS NOT NULL THEN
    RAISE EXCEPTION 'cup_scratch_finalist: % is already scratched', p_player_id USING ERRCODE = '55000';
  END IF;

  v_was := v_pool.status;
  IF v_was = 'closed' THEN
    v_reversed := public._cup_reopen_core(p_pool_id, auth.uid());   -- status is now 'open'
  END IF;

  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pool_finalists SET scratched_at = now(), scratched_by = auth.uid()
   WHERE pool_id = p_pool_id AND player_id = p_player_id;

  -- Void every still-standing ticket on them (auto tickets included). The
  -- treasurer flag lets the reversal through after closes_at.
  PERFORM set_config('windex.cup_treasurer', 'on', true);
  WITH ins AS (
    INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, correction_of, created_by)
    SELECT t.pool_id, t.bettor_player_id, t.finalist_player_id, -t.amount_cents, t.id, auth.uid()
      FROM public.cup_tickets t
     WHERE t.pool_id = p_pool_id AND t.finalist_player_id = p_player_id AND t.correction_of IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.cup_tickets c WHERE c.correction_of = t.id)
    RETURNING amount_cents)
  SELECT count(*), COALESCE(-sum(amount_cents), 0) INTO v_voided, v_cents FROM ins;
  PERFORM set_config('windex.cup_treasurer', '', true);
  PERFORM set_config('windex.cup_rpc', '', true);

  v_void := public._cup_apool_void(p_pool_id);

  PERFORM public._cup_audit(p_pool_id, 'scratch', p_player_id, '{}'::jsonb,
    jsonb_build_object('reason', p_reason, 'pool_status', v_was, 'tickets_voided', v_voided,
                       'voided_cents', v_cents, 'auto_tickets_reversed', v_reversed, 'apool_void', v_void));

  IF v_was = 'closed' THEN
    v_close := public._cup_close_core(p_pool_id, auth.uid());
  END IF;

  RETURN jsonb_build_object('pool_id', p_pool_id, 'player_id', p_player_id, 'pool_status_before', v_was,
                            'tickets_voided', v_voided, 'voided_cents', v_cents, 'apool_void', v_void,
                            'reclosed', v_was = 'closed', 'close', v_close);
END;
$$;

-- =============================================================================
-- 7. Privileges
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_apool_void(UUID)        FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_reopen_core(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_scratch_finalist(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cup_scratch_finalist(UUID, TEXT, TEXT) TO authenticated;

DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public._cup_reopen_core(uuid, uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_apool_void(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.cup_scratch_finalist(uuid, text, text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.cup_scratch_finalist(uuid, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION '066: a cup function has the wrong EXECUTE privilege';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'cup_pool_finalists' AND column_name = 'scratched_at') THEN
    RAISE EXCEPTION '066: scratched_at missing';
  END IF;
END $$;
