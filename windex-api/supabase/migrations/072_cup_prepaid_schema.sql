-- Migration 072: Windex Cup prepaid entry — schema.
--
-- From the 2027 Cup on, each person pays ONE prepaid entry before the event,
-- itemized by purpose (ATrain Pool, Cup Parimutuel, attending items, opt-ins).
-- After the event there are payouts only. The 2026 Cup stays postpaid and is
-- not touched: every prepaid rule below branches on cup_pools.payment_model.
--
--   cup_pools.payment_model   'postpaid' | 'prepaid'. Added with DEFAULT
--                             'postpaid', so the existing (2026) row takes that
--                             value without an UPDATE or a trigger firing; the
--                             default is then switched to 'prepaid' for every
--                             pool created afterwards. Historical pools are
--                             always postpaid (the guard coerces them).
--   cup_entry_items           per-pool line items. ATrain / Parimutuel rows carry
--                             the label only: their amounts ARE
--                             cup_pools.apool_stake_cents / parimutuel_max_cents
--                             (one source of truth). Attending + optional rows
--                             carry their own amount.
--   cup_entrants              the per-person roster: one collection, one Paid status.
--   cup_entrant_options       opt-ins (desired quantity of each optional item).
--   cup_entry_lines           the itemized breakdown, frozen at Paid.
--   cup_entry_adjustments     changes after Paid (+ needs its own Paid; - is
--                             refunded in the payout pass).
--   cup_payout_sends          the payout pass: one Sent per person, amount frozen.
--   cup_pool_reconciliation   per-year reconciliation snapshot, written at settle.
--
-- Writes: SECURITY DEFINER RPCs only (073-075) behind cup_system_table_guard,
-- plus two definer triggers here (item seeding, attending -> roster/adjustments).
-- Amounts are BIGINT cents.

-- =============================================================================
-- 1. Per-year payment model
-- =============================================================================
ALTER TABLE public.cup_pools
  ADD COLUMN payment_model TEXT NOT NULL DEFAULT 'postpaid'
    CONSTRAINT cup_pools_payment_model CHECK (payment_model IN ('postpaid', 'prepaid'));
ALTER TABLE public.cup_pools ALTER COLUMN payment_model SET DEFAULT 'prepaid';
COMMENT ON COLUMN public.cup_pools.payment_model IS
  'postpaid (2026 and historical): bets committed, settled after the event. prepaid (2027+): one itemized entry collected before the event, payouts only after. Frozen once the pool leaves draft or anyone has paid.';

-- =============================================================================
-- 2. Tables
-- =============================================================================
CREATE TABLE public.cup_entry_items (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id      UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  kind         TEXT NOT NULL CHECK (kind IN ('atrain', 'parimutuel', 'attending', 'optional')),
  label        TEXT NOT NULL CHECK (length(trim(label)) BETWEEN 1 AND 60),
  amount_cents BIGINT NULL,
  applies_to   TEXT GENERATED ALWAYS AS (CASE kind WHEN 'attending' THEN 'attending'
                                                   WHEN 'optional'  THEN 'opt_in'
                                                   ELSE 'bettors' END) STORED,
  sort_order   INT NOT NULL DEFAULT 0,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (pool_id, label),
  -- Betting rows take their amount from cup_pools; the others carry their own.
  CONSTRAINT cup_entry_items_amount CHECK (
    (kind IN ('atrain', 'parimutuel') AND amount_cents IS NULL) OR
    (kind IN ('attending', 'optional') AND amount_cents > 0))
);
CREATE UNIQUE INDEX cup_entry_items_one_betting_kind
  ON public.cup_entry_items (pool_id, kind) WHERE kind IN ('atrain', 'parimutuel');
COMMENT ON TABLE public.cup_entry_items IS
  'Prepaid entry line items per pool. ATrain/Parimutuel amounts are cup_pools.apool_stake_cents / parimutuel_max_cents. Locked at the first Paid or when the pool opens.';

CREATE TABLE public.cup_entrants (
  pool_id          UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id        TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by       UUID NULL,
  paid_cents       BIGINT NULL CHECK (paid_cents >= 0),
  paid_on          DATE NULL,
  paid_at          TIMESTAMPTZ NULL,
  paid_by          UUID NULL,
  auto_paid        BOOLEAN NOT NULL DEFAULT false,   -- the treasurer's own row: no money moves
  excluded_at      TIMESTAMPTZ NULL,                 -- removed from betting for the year (unpaid only)
  excluded_by      UUID NULL,
  excluded_reason  TEXT NULL,
  attending_refund BOOLEAN NOT NULL DEFAULT false,   -- treasurer override: refund the attending items
  PRIMARY KEY (pool_id, player_id),
  CONSTRAINT cup_entrants_paid_set CHECK (
    (paid_at IS NULL AND paid_on IS NULL AND paid_cents IS NULL AND NOT auto_paid) OR
    (paid_at IS NOT NULL AND paid_on IS NOT NULL AND paid_cents IS NOT NULL)),
  CONSTRAINT cup_entrants_excluded_unpaid CHECK (excluded_at IS NULL OR paid_at IS NULL),
  CONSTRAINT cup_entrants_excluded_reason CHECK ((excluded_at IS NULL) = (excluded_reason IS NULL))
);
COMMENT ON TABLE public.cup_entrants IS
  'Prepaid roster: everyone in the year''s betting. Attending implies entrant. One collection and one Paid status per person.';

CREATE TABLE public.cup_entrant_options (
  pool_id    UUID NOT NULL,
  player_id  TEXT NOT NULL,
  item_id    UUID NOT NULL REFERENCES public.cup_entry_items(id) ON DELETE RESTRICT,
  qty        INT NOT NULL CHECK (qty > 0),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (pool_id, player_id, item_id),
  FOREIGN KEY (pool_id, player_id) REFERENCES public.cup_entrants(pool_id, player_id) ON DELETE CASCADE
);

CREATE TABLE public.cup_entry_lines (
  pool_id      UUID NOT NULL,
  player_id    TEXT NOT NULL,
  item_id      UUID NOT NULL REFERENCES public.cup_entry_items(id) ON DELETE RESTRICT,
  kind         TEXT NOT NULL CHECK (kind IN ('atrain', 'parimutuel', 'attending', 'optional')),
  label        TEXT NOT NULL,
  qty          INT NOT NULL CHECK (qty > 0),
  amount_cents BIGINT NOT NULL CHECK (amount_cents > 0),   -- qty x unit, frozen
  sort_order   INT NOT NULL DEFAULT 0,
  PRIMARY KEY (pool_id, player_id, item_id),
  FOREIGN KEY (pool_id, player_id) REFERENCES public.cup_entrants(pool_id, player_id) ON DELETE CASCADE
);
COMMENT ON TABLE public.cup_entry_lines IS 'Itemized breakdown of a Paid entry, frozen at Paid. Sum = cup_entrants.paid_cents.';

CREATE TABLE public.cup_entry_adjustments (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id      UUID NOT NULL,
  player_id    TEXT NOT NULL,
  item_id      UUID NOT NULL REFERENCES public.cup_entry_items(id) ON DELETE RESTRICT,
  kind         TEXT NOT NULL CHECK (kind IN ('attending', 'optional')),
  label        TEXT NOT NULL,
  qty          INT NOT NULL CHECK (qty <> 0),
  amount_cents BIGINT NOT NULL CHECK (amount_cents <> 0),
  reason       TEXT NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by   UUID NULL,
  paid_on      DATE NULL,
  paid_at      TIMESTAMPTZ NULL,
  paid_by      UUID NULL,
  auto_paid    BOOLEAN NOT NULL DEFAULT false,
  FOREIGN KEY (pool_id, player_id) REFERENCES public.cup_entrants(pool_id, player_id) ON DELETE RESTRICT,
  CONSTRAINT cup_entry_adjustments_sign CHECK ((qty > 0) = (amount_cents > 0)),
  -- Only an increase is collected (its own request + Paid). A decrease is refunded in the payout pass.
  CONSTRAINT cup_entry_adjustments_paid CHECK (
    (paid_at IS NULL AND paid_on IS NULL AND NOT auto_paid) OR (amount_cents > 0 AND paid_at IS NOT NULL AND paid_on IS NOT NULL))
);
CREATE INDEX idx_cup_entry_adjustments_pool ON public.cup_entry_adjustments (pool_id, player_id);
COMMENT ON TABLE public.cup_entry_adjustments IS
  'A change after Paid. Increase: its own Venmo request + Paid status; unpaid at payout time it is deducted from that person''s payout (shortfall = open receivable). Decrease: refunded in the payout pass.';

CREATE TABLE public.cup_payout_sends (
  pool_id          UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id        TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  amount_cents     BIGINT NOT NULL CHECK (amount_cents >= 0),
  deduction_cents  BIGINT NOT NULL DEFAULT 0 CHECK (deduction_cents >= 0),
  receivable_cents BIGINT NOT NULL DEFAULT 0 CHECK (receivable_cents >= 0),
  lines            JSONB NOT NULL,            -- the exact lines as sent
  sent_on          DATE NOT NULL,
  sent_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  sent_by          UUID NULL,
  PRIMARY KEY (pool_id, player_id)
);
COMMENT ON TABLE public.cup_payout_sends IS 'Prepaid payout pass: one Sent per person, amount and lines frozen when marked.';

CREATE TABLE public.cup_pool_reconciliation (
  pool_id    UUID PRIMARY KEY REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  snapshot   JSONB NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.cup_pool_reconciliation IS
  'Per-year reconciliation (collected by line item, paid out, extras pot, remaining), frozen when a prepaid pool settles. Kept for posterity next to cup_pool_results.';

-- =============================================================================
-- 3. Guards
-- =============================================================================
CREATE TRIGGER cup_entry_items_guard_trg         BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entry_items         FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_entrants_guard_trg            BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entrants            FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_entrant_options_guard_trg     BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entrant_options     FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_entry_lines_guard_trg         BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entry_lines         FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_entry_adjustments_guard_trg   BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entry_adjustments   FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_payout_sends_guard_trg        BEFORE INSERT OR UPDATE OR DELETE ON public.cup_payout_sends        FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_pool_reconciliation_guard_trg BEFORE INSERT OR UPDATE OR DELETE ON public.cup_pool_reconciliation FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();

-- Every prepaid row must belong to a prepaid pool.
CREATE OR REPLACE FUNCTION public.cup_prepaid_rows_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.cup_pools WHERE id = NEW.pool_id AND payment_model = 'prepaid') THEN
    RAISE EXCEPTION '%: pool % is not a prepaid pool', TG_TABLE_NAME, NEW.pool_id USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER cup_entry_items_prepaid_trg  BEFORE INSERT ON public.cup_entry_items  FOR EACH ROW EXECUTE FUNCTION public.cup_prepaid_rows_guard();
CREATE TRIGGER cup_entrants_prepaid_trg     BEFORE INSERT ON public.cup_entrants     FOR EACH ROW EXECUTE FUNCTION public.cup_prepaid_rows_guard();
CREATE TRIGGER cup_payout_sends_prepaid_trg BEFORE INSERT ON public.cup_payout_sends FOR EACH ROW EXECUTE FUNCTION public.cup_prepaid_rows_guard();

-- A line / option / adjustment item must belong to the row's pool.
CREATE OR REPLACE FUNCTION public.cup_entry_item_pool_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.cup_entry_items i WHERE i.id = NEW.item_id AND i.pool_id = NEW.pool_id) THEN
    RAISE EXCEPTION 'cup entry item % is not in pool %', NEW.item_id, NEW.pool_id USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER cup_entrant_options_item_trg   BEFORE INSERT OR UPDATE ON public.cup_entrant_options   FOR EACH ROW EXECUTE FUNCTION public.cup_entry_item_pool_guard();
CREATE TRIGGER cup_entry_lines_item_trg       BEFORE INSERT OR UPDATE ON public.cup_entry_lines       FOR EACH ROW EXECUTE FUNCTION public.cup_entry_item_pool_guard();
CREATE TRIGGER cup_entry_adjustments_item_trg BEFORE INSERT OR UPDATE ON public.cup_entry_adjustments FOR EACH ROW EXECUTE FUNCTION public.cup_entry_item_pool_guard();

-- The 2026 extras ledger (071) stays postpaid-only: a prepaid pool collects
-- extras through its entry items, so ledger charges/payments/requests/items
-- would double count. Expenses (cup_extra_expenses) are shared: in a prepaid
-- pool they are the reimbursement source for the payout pass.
CREATE OR REPLACE FUNCTION public.cup_extras_postpaid_only()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.cup_pools WHERE id = NEW.pool_id AND payment_model = 'prepaid') THEN
    RAISE EXCEPTION '%: a prepaid pool collects extras through its entry items', TG_TABLE_NAME USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER cup_extra_items_postpaid_trg    BEFORE INSERT ON public.cup_extra_items    FOR EACH ROW EXECUTE FUNCTION public.cup_extras_postpaid_only();
CREATE TRIGGER cup_extra_charges_postpaid_trg  BEFORE INSERT ON public.cup_extra_charges  FOR EACH ROW EXECUTE FUNCTION public.cup_extras_postpaid_only();
CREATE TRIGGER cup_extra_payments_postpaid_trg BEFORE INSERT ON public.cup_extra_payments FOR EACH ROW EXECUTE FUNCTION public.cup_extras_postpaid_only();
CREATE TRIGGER cup_extra_requests_postpaid_trg BEFORE INSERT ON public.cup_extra_requests FOR EACH ROW EXECUTE FUNCTION public.cup_extras_postpaid_only();

-- =============================================================================
-- 4. Helpers
-- =============================================================================
CREATE OR REPLACE FUNCTION public._cup_is_prepaid(p_pool_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE((SELECT payment_model = 'prepaid' FROM public.cup_pools WHERE id = p_pool_id), false);
$$;

-- Someone other than the treasurer (auto_paid) has paid: the item amounts are locked.
CREATE OR REPLACE FUNCTION public._cup_any_paid(p_pool_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.cup_entrants
                  WHERE pool_id = p_pool_id AND paid_at IS NOT NULL AND NOT auto_paid);
$$;

-- The Cup year: the year the pool's season ends (the 2026 Cup = season ending 2026-11-30).
CREATE OR REPLACE FUNCTION public._cup_pool_year(p_pool_id UUID)
RETURNS INT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT left(s.end_date::TEXT, 4)::INT
    FROM public.cup_pools p JOIN public.seasons s ON s.id = p.season_id
   WHERE p.id = p_pool_id;
$$;

-- '$40' or '$40.50'.
CREATE OR REPLACE FUNCTION public._cup_money(p_cents BIGINT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN p_cents < 0 THEN '-' ELSE '' END || '$' ||
         CASE WHEN abs(p_cents) % 100 = 0 THEN (abs(p_cents) / 100)::TEXT
              ELSE to_char(abs(p_cents) / 100.0, 'FM999999990.00') END;
$$;

-- Attending in a prepaid pool = an unscratched attending row (the UI's one checkbox).
CREATE OR REPLACE FUNCTION public._cup_is_attending(p_pool_id UUID, p_player_id TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.cup_pool_finalists
                  WHERE pool_id = p_pool_id AND player_id = p_player_id AND scratched_at IS NULL);
$$;

-- Record an adjustment (no-op for 0). The treasurer's own increase is paid at once.
CREATE OR REPLACE FUNCTION public._cup_entry_adjust(p_pool_id UUID, p_player_id TEXT, p_item_id UUID,
                                                   p_qty INT, p_reason TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_item public.cup_entry_items%ROWTYPE;
  v_auto BOOLEAN;
  v_id   UUID;
BEGIN
  IF p_qty IS NULL OR p_qty = 0 THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_item FROM public.cup_entry_items WHERE id = p_item_id AND pool_id = p_pool_id;
  IF NOT FOUND OR v_item.kind NOT IN ('attending', 'optional') THEN
    RAISE EXCEPTION 'cup entry adjustment: item % is not an attending or optional item of pool %', p_item_id, p_pool_id
      USING ERRCODE = '23514';
  END IF;
  SELECT auto_paid INTO v_auto FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id;
  INSERT INTO public.cup_entry_adjustments
    (pool_id, player_id, item_id, kind, label, qty, amount_cents, reason, created_by,
     paid_on, paid_at, paid_by, auto_paid)
  VALUES (p_pool_id, p_player_id, p_item_id, v_item.kind, v_item.label, p_qty, p_qty * v_item.amount_cents,
          p_reason, auth.uid(),
          CASE WHEN v_auto AND p_qty > 0 THEN current_date END,
          CASE WHEN v_auto AND p_qty > 0 THEN now() END,
          CASE WHEN v_auto AND p_qty > 0 THEN auth.uid() END,
          COALESCE(v_auto, false) AND p_qty > 0)
  RETURNING id INTO v_id;
  PERFORM public._cup_audit(p_pool_id, 'entry_adjustment', p_player_id, '{}'::jsonb,
    jsonb_build_object('adjustment_id', v_id, 'item_id', p_item_id, 'label', v_item.label, 'qty', p_qty,
                       'amount_cents', p_qty * v_item.amount_cents, 'reason', p_reason));
  RETURN v_id;
END;
$$;

-- =============================================================================
-- 5. cup_pools guard: 063 body + payment_model rules + prepaid item lock
-- =============================================================================
CREATE OR REPLACE FUNCTION public.cup_pools_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_season_group TEXT;
  v_rpc BOOLEAN := public._cup_flag('windex.cup_rpc');
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'cup_pools: only a draft pool can be deleted (pool % is %)', OLD.id, OLD.status
        USING ERRCODE = '55000';
    END IF;
    -- 072: never delete a pool that has collected money.
    IF EXISTS (SELECT 1 FROM public.cup_entrants WHERE pool_id = OLD.id AND paid_at IS NOT NULL) THEN
      RAISE EXCEPTION 'cup_pools: pool % has paid entries and cannot be deleted', OLD.id USING ERRCODE = '55000';
    END IF;
    RETURN OLD;
  END IF;

  SELECT group_id INTO v_season_group FROM public.seasons WHERE id = NEW.season_id;
  IF v_season_group IS DISTINCT FROM NEW.group_id THEN
    RAISE EXCEPTION 'cup_pools: season % does not belong to group %', NEW.season_id, NEW.group_id
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.is_historical AND public._cup_is_client() THEN
      RAISE EXCEPTION 'cup_pools: historical pools can only be created by a backfill migration'
        USING ERRCODE = '42501';
    END IF;
    IF NOT NEW.is_historical AND (NEW.status <> 'draft' OR NEW.times_closed <> 0 OR NEW.opened_at IS NOT NULL
        OR NEW.closed_at IS NOT NULL OR NEW.resolved_at IS NOT NULL OR NEW.settled_at IS NOT NULL) THEN
      RAISE EXCEPTION 'cup_pools: a new pool must start in draft' USING ERRCODE = '42501';
    END IF;
    -- 072: a historical pool records bets that were settled after the event; it is postpaid by definition.
    IF NEW.is_historical THEN
      NEW.payment_model := 'postpaid';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NOT v_rpc AND (
       NEW.status      IS DISTINCT FROM OLD.status
    OR NEW.opened_at   IS DISTINCT FROM OLD.opened_at   OR NEW.opened_by   IS DISTINCT FROM OLD.opened_by
    OR NEW.closed_at   IS DISTINCT FROM OLD.closed_at   OR NEW.closed_by   IS DISTINCT FROM OLD.closed_by
    OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at OR NEW.resolved_by IS DISTINCT FROM OLD.resolved_by
    OR NEW.settled_at  IS DISTINCT FROM OLD.settled_at
    OR NEW.times_closed IS DISTINCT FROM OLD.times_closed) THEN
    RAISE EXCEPTION 'cup_pools: lifecycle columns change only through the cup pool functions'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.is_historical IS DISTINCT FROM OLD.is_historical THEN
    RAISE EXCEPTION 'cup_pools: is_historical is immutable' USING ERRCODE = '42501';
  END IF;

  -- 072: the payment model is fixed once the pool leaves draft or anyone has paid.
  IF NEW.payment_model IS DISTINCT FROM OLD.payment_model THEN
    IF OLD.status <> 'draft' OR OLD.is_historical OR public._cup_any_paid(OLD.id) THEN
      RAISE EXCEPTION 'cup_pools: payment_model is frozen once the pool is opened or anyone has paid'
        USING ERRCODE = '55000';
    END IF;
  END IF;

  -- 072: prepaid entry amounts lock at the first Paid (the open freeze below covers the rest).
  IF OLD.status = 'draft' AND OLD.payment_model = 'prepaid' AND public._cup_any_paid(OLD.id) AND (
       NEW.apool_stake_cents    IS DISTINCT FROM OLD.apool_stake_cents
    OR NEW.parimutuel_max_cents IS DISTINCT FROM OLD.parimutuel_max_cents) THEN
    RAISE EXCEPTION 'cup_pools: entry amounts are locked once anyone has paid' USING ERRCODE = '55000';
  END IF;

  IF OLD.status <> 'draft' AND (
       NEW.group_id             IS DISTINCT FROM OLD.group_id
    OR NEW.season_id            IS DISTINCT FROM OLD.season_id
    OR NEW.subject_player_id    IS DISTINCT FROM OLD.subject_player_id
    OR NEW.apool_stake_cents    IS DISTINCT FROM OLD.apool_stake_cents
    OR NEW.parimutuel_max_cents IS DISTINCT FROM OLD.parimutuel_max_cents
    OR NEW.unit_cents           IS DISTINCT FROM OLD.unit_cents
    OR NEW.min_self_stake_cents IS DISTINCT FROM OLD.min_self_stake_cents
    OR NEW.soft_deadline_cents  IS DISTINCT FROM OLD.soft_deadline_cents   -- milestones derive from it
    OR NEW.place_shares         IS DISTINCT FROM OLD.place_shares) THEN
    RAISE EXCEPTION 'cup_pools: stake / payout configuration is frozen once the pool is opened'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.status IN ('closed', 'resolved', 'settled') AND NOT v_rpc AND (
       NEW.closes_at           IS DISTINCT FROM OLD.closes_at
    OR NEW.soft_deadline_at    IS DISTINCT FROM OLD.soft_deadline_at
    OR NEW.soft_deadline_cents IS DISTINCT FROM OLD.soft_deadline_cents) THEN
    RAISE EXCEPTION 'cup_pools: deadlines cannot change after close' USING ERRCODE = '55000';
  END IF;

  IF OLD.status IN ('resolved', 'settled')
     AND NEW.subject_gross_override IS DISTINCT FROM OLD.subject_gross_override THEN
    RAISE EXCEPTION 'cup_pools: subject_gross_override is frozen once resolved; unresolve first'
      USING ERRCODE = '55000';
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- =============================================================================
-- 6. Item seeding: a prepaid pool starts with the betting rows plus last
--    prepaid year's attending / optional items (or the 2027 defaults).
-- =============================================================================
CREATE OR REPLACE FUNCTION public.cup_pools_seed_entry_items()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev UUID;
BEGIN
  IF NEW.payment_model <> 'prepaid' OR EXISTS (SELECT 1 FROM public.cup_entry_items WHERE pool_id = NEW.id) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.cup_entry_items (pool_id, kind, label, amount_cents, sort_order) VALUES
    (NEW.id, 'atrain',     'ATrain Pool',    NULL, 1),
    (NEW.id, 'parimutuel', 'Cup Parimutuel', NULL, 2);

  SELECT p.id INTO v_prev
    FROM public.cup_pools p JOIN public.seasons s ON s.id = p.season_id
   WHERE p.group_id = NEW.group_id AND p.id <> NEW.id AND p.payment_model = 'prepaid'
     AND EXISTS (SELECT 1 FROM public.cup_entry_items i WHERE i.pool_id = p.id AND i.kind IN ('attending', 'optional'))
   ORDER BY s.end_date DESC
   LIMIT 1;

  IF v_prev IS NOT NULL THEN
    INSERT INTO public.cup_entry_items (pool_id, kind, label, amount_cents, sort_order)
    SELECT NEW.id, kind, label, amount_cents, sort_order
      FROM public.cup_entry_items WHERE pool_id = v_prev AND kind IN ('attending', 'optional');
  ELSE
    INSERT INTO public.cup_entry_items (pool_id, kind, label, amount_cents, sort_order) VALUES
      (NEW.id, 'attending', 'Hat + pizza/beer', 4000,  3),
      (NEW.id, 'optional',  'Club head cover',  10000, 4);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cup_pools_seed_entry_items_trg
  AFTER INSERT OR UPDATE OF payment_model ON public.cup_pools
  FOR EACH ROW EXECUTE FUNCTION public.cup_pools_seed_entry_items();

-- =============================================================================
-- 7. Attending -> roster. Ticking attending in a prepaid pool puts the player on
--    the roster (attending means betting). After Paid, ticking / unticking adds
--    a +/- adjustment for each attending item instead of changing the paid entry.
--    (The attending list itself is draft-only: cup_pool_finalists_guard.)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.cup_pool_finalists_prepaid_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool_id   UUID := COALESCE(NEW.pool_id, OLD.pool_id);
  v_player_id TEXT := COALESCE(NEW.player_id, OLD.player_id);
  v_paid      BOOLEAN;
  r           RECORD;
BEGIN
  IF NOT public._cup_is_prepaid(v_pool_id) THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.cup_entrants (pool_id, player_id, created_by)
    VALUES (v_pool_id, v_player_id, auth.uid())
    ON CONFLICT (pool_id, player_id) DO NOTHING;
  END IF;
  SELECT paid_at IS NOT NULL INTO v_paid FROM public.cup_entrants
   WHERE pool_id = v_pool_id AND player_id = v_player_id;
  IF COALESCE(v_paid, false) THEN
    FOR r IN SELECT id FROM public.cup_entry_items WHERE pool_id = v_pool_id AND kind = 'attending' ORDER BY sort_order LOOP
      PERFORM public._cup_entry_adjust(v_pool_id, v_player_id, r.id,
        CASE WHEN TG_OP = 'INSERT' THEN 1 ELSE -1 END,
        CASE WHEN TG_OP = 'INSERT' THEN 'Attending added after Paid' ELSE 'Attending removed after Paid' END);
    END LOOP;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cup_pool_finalists_prepaid_sync_trg
  AFTER INSERT OR DELETE ON public.cup_pool_finalists
  FOR EACH ROW EXECUTE FUNCTION public.cup_pool_finalists_prepaid_sync();

-- =============================================================================
-- 8. RLS + grants
-- =============================================================================
ALTER TABLE public.cup_entry_items         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entrants            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entrant_options     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entry_lines         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entry_adjustments   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_payout_sends        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_pool_reconciliation ENABLE ROW LEVEL SECURITY;

CREATE POLICY cup_entry_items_select ON public.cup_entry_items FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_entrants_select ON public.cup_entrants FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_entrant_options_select ON public.cup_entrant_options FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_entry_lines_select ON public.cup_entry_lines FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_entry_adjustments_select ON public.cup_entry_adjustments FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_payout_sends_select ON public.cup_payout_sends FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_pool_reconciliation_select ON public.cup_pool_reconciliation FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));

DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cup_entry_items','cup_entrants','cup_entrant_options','cup_entry_lines',
                           'cup_entry_adjustments','cup_payout_sends','cup_pool_reconciliation'] LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
  END LOOP;
END $$;

-- Trigger / internal functions: not client-callable.
REVOKE ALL ON FUNCTION public.cup_prepaid_rows_guard()           FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_entry_item_pool_guard()        FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_extras_postpaid_only()         FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_pools_seed_entry_items()       FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_pool_finalists_prepaid_sync()  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entry_adjust(UUID, TEXT, UUID, INT, TEXT) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_is_attending(UUID, TEXT)      FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_pool_year(UUID)               FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_money(BIGINT)                 FROM PUBLIC, anon, authenticated, service_role;
-- Read by the invoker-rights cup_pools guard, which the treasurer fires as `authenticated`.
REVOKE ALL ON FUNCTION public._cup_any_paid(UUID)                FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public._cup_is_prepaid(UUID)              FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._cup_any_paid(UUID), public._cup_is_prepaid(UUID) TO authenticated;

-- =============================================================================
-- 9. Verify
-- =============================================================================
DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cup_entry_items','cup_entrants','cup_entrant_options','cup_entry_lines',
                           'cup_entry_adjustments','cup_payout_sends','cup_pool_reconciliation'] LOOP
    IF has_table_privilege('authenticated', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_table_privilege('anon', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION '072: a client role holds a write (or anon any) privilege on %', t;
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION '072: RLS not enabled on %', t;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.cup_pools WHERE payment_model <> 'postpaid') THEN
    RAISE EXCEPTION '072: an existing pool did not come out postpaid';
  END IF;
  IF (SELECT column_default FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'cup_pools' AND column_name = 'payment_model') NOT LIKE '%prepaid%' THEN
    RAISE EXCEPTION '072: payment_model default is not prepaid';
  END IF;
  IF public._cup_money(4000) <> '$40' OR public._cup_money(4050) <> '$40.50' OR public._cup_money(-5) <> '-$0.05' THEN
    RAISE EXCEPTION '072: _cup_money misbehaves';
  END IF;
END $$;
