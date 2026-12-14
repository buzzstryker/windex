-- Migration 074: Windex Cup prepaid entry — pay to play, open, close, scratch.
--
-- Every change below applies only to payment_model = 'prepaid'; each replaced
-- function keeps its postpaid body verbatim (063/064/066) and adds a marked
-- '074' branch.
--   cup_entries_guard     pay to play: no pick or bet until marked Paid (covers
--                         cup_submit_pick, cup_place_ticket, cup_proxy_pick).
--   cup_open_pool         the treasurer's own entry is paid automatically.
--   cup_close_warnings    (RPC) a prepaid pool reads the new
--                         _cup_close_warnings_prepaid kinds: attending_unpaid
--                         (BLOCKING), entrant_unpaid, paid_without_apool_pick.
--                         _cup_close_warnings itself is not replaced.
--   _cup_close_core       dispatches a prepaid pool to _cup_close_prepaid.
--   cup_scratch_finalist  a closed prepaid pool is not reopened and re-closed:
--                         the tickets are voided in place, the snapshot rebuilt,
--                         and backers refunded in the payout pass (075).

-- 1. Pay to play
CREATE OR REPLACE FUNCTION public.cup_entries_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'cup_entries are append-only' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_pool FROM public.cup_pools WHERE id = NEW.pool_id;
  PERFORM public._cup_assert_window(v_pool);

  IF NOT v_pool.is_historical THEN
    -- Current member = active membership row in the pool's group AND player not
    -- retired. Gallery users hold zero group_members rows (055), so they fail
    -- here structurally; no is_heckler predicate (per 055's instruction).
    IF NOT EXISTS (
      SELECT 1
        FROM public.group_members gm
        JOIN public.players p ON p.id = gm.player_id
       WHERE gm.group_id  = v_pool.group_id
         AND gm.player_id = NEW.player_id
         AND gm.is_active = 1
         AND p.retired_at IS NULL
    ) THEN
      RAISE EXCEPTION 'cup_entries: player % is not a current member of group %', NEW.player_id, v_pool.group_id
        USING ERRCODE = '42501';
    END IF;
    -- 074: pay to play. In a prepaid pool nobody bets or picks until marked Paid.
    IF v_pool.payment_model = 'prepaid' AND NOT EXISTS (
      SELECT 1 FROM public.cup_entrants ce
       WHERE ce.pool_id = NEW.pool_id AND ce.player_id = NEW.player_id
         AND ce.paid_at IS NOT NULL AND ce.excluded_at IS NULL
    ) THEN
      RAISE EXCEPTION 'cup_entries: % has not paid this year''s entry (pending payment)', NEW.player_id
        USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- 2. Open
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

  -- 074: prepaid — the treasurer's own entry is paid automatically (no money moves).
  IF v_pool.payment_model = 'prepaid' THEN
    PERFORM public._cup_entrant_autopay_self(p_pool_id);
  END IF;
END;
$$;

-- 3. Close warnings
-- _cup_close_warnings (the postpaid kinds) is NOT replaced: it stays exactly as
-- 066 left it. Prepaid pools get their own kinds here, reached through the
-- cup_close_warnings RPC's prepaid branch and directly from _cup_close_prepaid.
CREATE OR REPLACE FUNCTION public._cup_close_warnings_prepaid(p_pool_id UUID)
RETURNS TABLE (kind TEXT, player_id TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  -- BLOCKING: attending, not paid, not removed from betting.
  SELECT 'attending_unpaid', f.player_id
    FROM public.cup_pool_finalists f
    JOIN public.cup_pools p ON p.id = f.pool_id AND p.payment_model = 'prepaid'
    LEFT JOIN public.cup_entrants e ON e.pool_id = f.pool_id AND e.player_id = f.player_id
   WHERE f.pool_id = p_pool_id AND f.scratched_at IS NULL
     AND (e.player_id IS NULL OR (e.paid_at IS NULL AND e.excluded_at IS NULL))
  UNION ALL
  -- Not attending and not paid: simply not betting this year.
  SELECT 'entrant_unpaid', e.player_id
    FROM public.cup_entrants e
    JOIN public.cup_pools p ON p.id = e.pool_id AND p.payment_model = 'prepaid'
   WHERE e.pool_id = p_pool_id AND e.paid_at IS NULL AND e.excluded_at IS NULL
     AND NOT public._cup_is_attending(e.pool_id, e.player_id)
  UNION ALL
  -- Paid but no ATrain pick: the stake is refunded in the payout pass.
  SELECT 'paid_without_apool_pick', e.player_id
    FROM public.cup_entrants e
    JOIN public.cup_pools p ON p.id = e.pool_id AND p.payment_model = 'prepaid'
   WHERE e.pool_id = p_pool_id AND e.paid_at IS NOT NULL AND p.apool_stake_cents > 0
     AND NOT public._cup_apool_void(p_pool_id)
     AND NOT EXISTS (SELECT 1 FROM public.cup_apool_picks k WHERE k.pool_id = e.pool_id AND k.player_id = e.player_id)
  ORDER BY 1, 2;
$$;

-- The treasurer's close-warnings RPC: 064 body + a prepaid branch.
CREATE OR REPLACE FUNCTION public.cup_close_warnings(p_pool_id UUID)
RETURNS TABLE (kind TEXT, player_id TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_close_warnings');
  -- 074: a prepaid pool has its own warning kinds.
  IF public._cup_is_prepaid(p_pool_id) THEN
    RETURN QUERY SELECT * FROM public._cup_close_warnings_prepaid(p_pool_id);
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM public._cup_close_warnings(p_pool_id);
END;
$$;

-- 4. Prepaid close
-- Per bettor: money voided because the backed player was scratched (rule 6).
-- Counts reversals of the bettor's own (not auto) tickets written at or after the scratch.
CREATE OR REPLACE FUNCTION public._cup_scratch_voided(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, voided_cents BIGINT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.bettor_player_id, sum(-c.amount_cents)::BIGINT
    FROM public.cup_tickets c
    JOIN public.cup_tickets o ON o.id = c.correction_of AND NOT o.is_auto
    JOIN public.cup_pool_finalists f ON f.pool_id = c.pool_id AND f.player_id = c.finalist_player_id
                                    AND f.scratched_at IS NOT NULL AND c.created_at >= f.scratched_at
   WHERE c.pool_id = p_pool_id AND c.correction_of IS NOT NULL
   GROUP BY c.bettor_player_id;
$$;

CREATE OR REPLACE FUNCTION public._cup_prepaid_snapshot(p_pool_id UUID, v_void BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_live BIGINT;
  v_snap BIGINT;
  v_bad  INT;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id;
  DELETE FROM public.cup_close_stakes  WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_entries WHERE pool_id = p_pool_id;
  DELETE FROM public.cup_close_odds    WHERE pool_id = p_pool_id;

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
  -- Prepaid: nobody holds more than the parimutuel maximum, and every bettor paid.
  SELECT count(*) INTO v_bad FROM public.cup_close_entries ce
   WHERE ce.pool_id = p_pool_id
     AND (ce.parimutuel_cents > v_pool.parimutuel_max_cents
          OR NOT EXISTS (SELECT 1 FROM public.cup_entrants e WHERE e.pool_id = p_pool_id
                            AND e.player_id = ce.player_id AND e.paid_at IS NOT NULL));
  IF v_bad <> 0 THEN
    RAISE EXCEPTION 'cup_close: % entr(ies) over the maximum or without a paid entry', v_bad USING ERRCODE = 'P0001';
  END IF;
  RETURN jsonb_build_object('pool_total_cents', v_snap, 'apool_void', v_void);
END;
$$;

-- The prepaid close.
--   1. BLOCK: an unscratched attending player who has not paid (and was not removed
--      from betting by the treasurer override) stops the close.
--   2. Every paid attending player gets an entry (even with no bets yet).
--   3. Auto-placement (rule 5 + rule 6): with U = unplaced balance and S = money
--      voided by scratches, min(U, S) is refunded in the payout pass and the rest
--      of U goes on himself. Not attending: nothing is placed; U is refunded.
--   4. Snapshot + verification (_cup_prepaid_snapshot).
CREATE OR REPLACE FUNCTION public._cup_close_prepaid(p_pool_id UUID, p_actor UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool     public.cup_pools%ROWTYPE;
  v_blocked  TEXT;
  v_entries  INT := 0;
  v_auto     INT := 0;
  v_warnings JSONB;
  v_void     BOOLEAN;
  v_snap     JSONB;
  v_now      TIMESTAMPTZ := now();
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status <> 'open' THEN
    RAISE EXCEPTION 'cup_close: pool % is %, not open', p_pool_id, v_pool.status USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_close_entries WHERE pool_id = p_pool_id)
     OR EXISTS (SELECT 1 FROM public.cup_close_stakes WHERE pool_id = p_pool_id)
     OR EXISTS (SELECT 1 FROM public.cup_close_odds WHERE pool_id = p_pool_id) THEN
    RAISE EXCEPTION 'cup_close: pool % is open but already has snapshot rows; inspect first', p_pool_id
      USING ERRCODE = '55000';
  END IF;

  SELECT string_agg(COALESCE(pl.display_name, w.player_id), ', ' ORDER BY pl.display_name, w.player_id) INTO v_blocked
    FROM public._cup_close_warnings_prepaid(p_pool_id) w LEFT JOIN public.players pl ON pl.id = w.player_id
   WHERE w.kind = 'attending_unpaid';
  IF v_blocked IS NOT NULL THEN
    RAISE EXCEPTION 'cup_close: attending but unpaid: %. Mark them Paid, or remove them from betting for the year.', v_blocked
      USING ERRCODE = '55000';
  END IF;

  v_void := public._cup_apool_void(p_pool_id);
  SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', w.kind, 'player_id', w.player_id)), '[]'::jsonb)
    INTO v_warnings FROM public._cup_close_warnings_prepaid(p_pool_id) w;

  PERFORM set_config('windex.cup_close', 'on', true);
  INSERT INTO public.cup_entries (pool_id, player_id, created_by, created_at)
  SELECT e.pool_id, e.player_id, p_actor, v_now
    FROM public.cup_entrants e
    JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id AND f.scratched_at IS NULL
   WHERE e.pool_id = p_pool_id AND e.paid_at IS NOT NULL AND e.excluded_at IS NULL
  ON CONFLICT (pool_id, player_id) DO NOTHING;
  GET DIAGNOSTICS v_entries = ROW_COUNT;

  INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, is_auto, created_by, created_at)
  SELECT x.pool_id, x.player_id, x.player_id, x.u - LEAST(x.u, x.s), true, p_actor, v_now
    FROM (
      SELECT e.pool_id, e.player_id,
             v_pool.parimutuel_max_cents - COALESCE((SELECT sum(t.amount_cents) FROM public.cup_tickets t
                                                      WHERE t.pool_id = e.pool_id AND t.bettor_player_id = e.player_id), 0) AS u,
             COALESCE((SELECT sv.voided_cents FROM public._cup_scratch_voided(p_pool_id) sv
                        WHERE sv.player_id = e.player_id), 0) AS s
        FROM public.cup_entries e
        JOIN public.cup_pool_finalists f ON f.pool_id = e.pool_id AND f.player_id = e.player_id AND f.scratched_at IS NULL
       WHERE e.pool_id = p_pool_id
    ) x
   WHERE x.u - LEAST(x.u, x.s) > 0;
  GET DIAGNOSTICS v_auto = ROW_COUNT;
  PERFORM set_config('windex.cup_close', '', true);

  v_snap := public._cup_prepaid_snapshot(p_pool_id, v_void);

  PERFORM set_config('windex.cup_rpc', 'on', true);
  UPDATE public.cup_pools SET status = 'closed', closed_at = v_now, closed_by = p_actor,
                              times_closed = times_closed + 1
   WHERE id = p_pool_id;
  PERFORM set_config('windex.cup_rpc', '', true);

  INSERT INTO public.cup_pool_audit (pool_id, actor, action, sealed_details)
  VALUES (p_pool_id, p_actor, 'close',
          jsonb_build_object('auto_tickets', v_auto, 'auto_entries', v_entries, 'pool_total_cents', v_snap -> 'pool_total_cents',
                             'warnings', v_warnings, 'apool_void', v_void, 'payment_model', 'prepaid'));

  RETURN jsonb_build_object('pool_id', p_pool_id, 'closed_at', v_now, 'pool_total_cents', v_snap -> 'pool_total_cents',
                            'auto_tickets', v_auto, 'auto_entries', v_entries, 'warnings', v_warnings, 'apool_void', v_void);
END;
$$;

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
  -- 074: a prepaid pool closes by its own rules; everything below is the postpaid close, unchanged.
  IF v_pool.payment_model = 'prepaid' THEN
    RETURN public._cup_close_prepaid(p_pool_id, p_actor);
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

-- 5. Scratch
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
  -- 074: prepaid. A closed prepaid pool is not reopened: its tickets on the scratched
  -- player are voided in place and the snapshot rebuilt; backers are refunded in the
  -- payout pass. Everything after this block is the postpaid scratch, unchanged.
  IF v_pool.payment_model = 'prepaid' THEN
    PERFORM set_config('windex.cup_rpc', 'on', true);
    UPDATE public.cup_pool_finalists SET scratched_at = now(), scratched_by = auth.uid()
     WHERE pool_id = p_pool_id AND player_id = p_player_id;
    PERFORM set_config('windex.cup_treasurer', 'on', true);
    IF v_was = 'closed' THEN
      PERFORM set_config('windex.cup_close', 'on', true);   -- the pool stays closed: bypass the window check
    END IF;
    WITH ins AS (
      INSERT INTO public.cup_tickets (pool_id, bettor_player_id, finalist_player_id, amount_cents, correction_of, created_by)
      SELECT t.pool_id, t.bettor_player_id, t.finalist_player_id, -t.amount_cents, t.id, auth.uid()
        FROM public.cup_tickets t
       WHERE t.pool_id = p_pool_id AND t.finalist_player_id = p_player_id AND t.correction_of IS NULL
         AND NOT EXISTS (SELECT 1 FROM public.cup_tickets c WHERE c.correction_of = t.id)
      RETURNING amount_cents)
    SELECT count(*), COALESCE(-sum(amount_cents), 0) INTO v_voided, v_cents FROM ins;
    PERFORM set_config('windex.cup_close', '', true);
    PERFORM set_config('windex.cup_treasurer', '', true);
    PERFORM set_config('windex.cup_rpc', '', true);

    v_void := public._cup_apool_void(p_pool_id);

    PERFORM public._cup_audit(p_pool_id, 'scratch', p_player_id, '{}'::jsonb,
      jsonb_build_object('reason', p_reason, 'pool_status', v_was, 'tickets_voided', v_voided,
                         'voided_cents', v_cents, 'auto_tickets_reversed', v_reversed, 'apool_void', v_void));

    IF v_was = 'closed' THEN
      v_close := public._cup_prepaid_snapshot(p_pool_id, v_void);
    END IF;

    RETURN jsonb_build_object('pool_id', p_pool_id, 'player_id', p_player_id, 'pool_status_before', v_was,
                              'tickets_voided', v_voided, 'voided_cents', v_cents, 'apool_void', v_void,
                              'reclosed', false, 'close', v_close);
  END IF;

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
-- Privileges (replaced functions keep their grants; new ones are internal)
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_scratch_voided(UUID)            FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_prepaid_snapshot(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_close_prepaid(UUID, UUID)       FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_close_warnings_prepaid(UUID)    FROM PUBLIC, anon, authenticated, service_role;
DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public._cup_close_prepaid(uuid, uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_prepaid_snapshot(uuid, boolean)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_close_warnings_prepaid(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '074: an internal cup function is client-executable';
  END IF;
END $$;
