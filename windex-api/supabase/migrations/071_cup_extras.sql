-- Migration 071: Windex Cup Extras ledger — merch / pizza / beer.
--
-- Additive. Separate from cup betting settlement: nothing here reads or writes
-- cup_payouts / cup_tickets, and resolve / unresolve never touch extras. Never
-- combined into betting nets; its own Venmo note in the app.
--
--   cup_extra_items     per-pool price list (name, price, required_for_attending)
--   cup_extra_charges   player × item × qty, unit price frozen at charge time
--   cup_extra_payments  money received from a player (> 0) or refunded (< 0)
--   cup_extra_expenses  money the treasurer paid out (payee, amount, date, purpose)
--   cup_extra_requests  Venmo requests the treasurer has sent (so the app never
--                       prompts a duplicate request while one is awaiting payment)
--
-- Balance per player = Σ charges − Σ payments. No stored status: a balance of 0
-- is "done", and the only way to get there is recording a payment — so done
-- always means money actually moved.
--
-- Writes: RPC only (cup_system_table_guard), treasurer only (_cup_require_treasurer),
-- every write audited to cup_pool_audit (amounts sealed). The treasurer may act on
-- their own player row (e.g. a self-payment for their own share).
-- Reads: items → the pool's group; charges / payments → own rows or treasurer;
-- expenses / requests → treasurer only.

-- =============================================================================
-- 1. Tables
-- =============================================================================

CREATE TABLE public.cup_extra_items (
  id                      UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id                 UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE RESTRICT,
  name                    TEXT NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 60),
  price_cents             BIGINT NOT NULL CHECK (price_cents > 0),
  required_for_attending  BOOLEAN NOT NULL DEFAULT false,
  sort_order              INT NOT NULL DEFAULT 0,
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (pool_id, name)
);

CREATE TABLE public.cup_extra_charges (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id           UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE RESTRICT,
  player_id         TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  item_id           UUID NOT NULL REFERENCES public.cup_extra_items(id) ON DELETE RESTRICT,
  qty               INT NOT NULL CHECK (qty > 0),
  unit_price_cents  BIGINT NOT NULL CHECK (unit_price_cents > 0),
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by        UUID NULL,
  UNIQUE (pool_id, player_id, item_id)
);

CREATE TABLE public.cup_extra_payments (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id       UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE RESTRICT,
  player_id     TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  amount_cents  BIGINT NOT NULL CHECK (amount_cents <> 0),
  paid_on       DATE NOT NULL,
  note          TEXT NULL CHECK (note IS NULL OR length(note) <= 200),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by    UUID NULL
);

CREATE TABLE public.cup_extra_expenses (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id          UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE RESTRICT,
  payee            TEXT NOT NULL CHECK (length(trim(payee)) BETWEEN 1 AND 80),
  payee_player_id  TEXT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  amount_cents     BIGINT NOT NULL CHECK (amount_cents > 0),
  paid_on          DATE NOT NULL,
  purpose          TEXT NOT NULL CHECK (length(trim(purpose)) BETWEEN 1 AND 200),
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by       UUID NULL
);

CREATE TABLE public.cup_extra_requests (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id       UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE RESTRICT,
  player_id     TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  amount_cents  BIGINT NOT NULL CHECK (amount_cents > 0),
  requested_on  DATE NOT NULL,
  note          TEXT NULL CHECK (note IS NULL OR length(note) <= 200),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by    UUID NULL
);

CREATE INDEX idx_cup_extra_charges_pool  ON public.cup_extra_charges  (pool_id, player_id);
CREATE INDEX idx_cup_extra_charges_item  ON public.cup_extra_charges  (item_id);
CREATE INDEX idx_cup_extra_payments_pool ON public.cup_extra_payments (pool_id, player_id);
CREATE INDEX idx_cup_extra_expenses_pool ON public.cup_extra_expenses (pool_id, paid_on);
CREATE INDEX idx_cup_extra_requests_pool ON public.cup_extra_requests (pool_id, player_id);

-- A charge's item must belong to the charge's pool.
CREATE OR REPLACE FUNCTION public.cup_extra_charges_item_pool()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.cup_extra_items i WHERE i.id = NEW.item_id AND i.pool_id = NEW.pool_id) THEN
    RAISE EXCEPTION 'cup extra item % is not in pool %', NEW.item_id, NEW.pool_id USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER cup_extra_charges_item_pool_trg BEFORE INSERT OR UPDATE ON public.cup_extra_charges
  FOR EACH ROW EXECUTE FUNCTION public.cup_extra_charges_item_pool();

CREATE TRIGGER cup_extra_items_guard_trg    BEFORE INSERT OR UPDATE OR DELETE ON public.cup_extra_items    FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_extra_charges_guard_trg  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_extra_charges  FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_extra_payments_guard_trg BEFORE INSERT OR UPDATE OR DELETE ON public.cup_extra_payments FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_extra_expenses_guard_trg BEFORE INSERT OR UPDATE OR DELETE ON public.cup_extra_expenses FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_extra_requests_guard_trg BEFORE INSERT OR UPDATE OR DELETE ON public.cup_extra_requests FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();

-- =============================================================================
-- 2. RLS + grants
-- =============================================================================

ALTER TABLE public.cup_extra_items    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_extra_charges  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_extra_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_extra_expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_extra_requests ENABLE ROW LEVEL SECURITY;

CREATE POLICY cup_extra_items_select ON public.cup_extra_items FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_extra_charges_select ON public.cup_extra_charges FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_extra_payments_select ON public.cup_extra_payments FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_extra_expenses_select ON public.cup_extra_expenses FOR SELECT TO authenticated
  USING (public.am_i_super_admin());
CREATE POLICY cup_extra_requests_select ON public.cup_extra_requests FOR SELECT TO authenticated
  USING (public.am_i_super_admin());

DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cup_extra_items','cup_extra_charges','cup_extra_payments','cup_extra_expenses',
                           'cup_extra_requests'] LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
  END LOOP;
END $$;

-- =============================================================================
-- 3. Treasurer RPCs
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_extras_require_pool(p_pool_id UUID)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.cup_pools WHERE id = p_pool_id) THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
END;
$$;

-- Add (p_item_id NULL) or edit an item. A price change does not reprice existing charges.
CREATE OR REPLACE FUNCTION public.cup_extra_item_upsert(p_pool_id UUID, p_item_id UUID, p_name TEXT,
                                                       p_price_cents BIGINT, p_required BOOLEAN, p_sort INT DEFAULT 0)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_item_upsert');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  IF p_item_id IS NULL THEN
    INSERT INTO public.cup_extra_items (pool_id, name, price_cents, required_for_attending, sort_order)
    VALUES (p_pool_id, trim(p_name), p_price_cents, COALESCE(p_required, false), COALESCE(p_sort, 0))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.cup_extra_items
       SET name = trim(p_name), price_cents = p_price_cents,
           required_for_attending = COALESCE(p_required, false), sort_order = COALESCE(p_sort, 0)
     WHERE id = p_item_id AND pool_id = p_pool_id
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'cup extra item % not found in pool %', p_item_id, p_pool_id USING ERRCODE = 'P0002';
    END IF;
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'extras_item_upsert', NULL, '{}',
    jsonb_build_object('item_id', v_id, 'name', trim(p_name), 'price_cents', p_price_cents, 'required', p_required));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_extra_item_delete(p_item_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_item public.cup_extra_items;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_item_delete');
  SELECT * INTO v_item FROM public.cup_extra_items WHERE id = p_item_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup extra item % not found', p_item_id USING ERRCODE = 'P0002';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_extra_charges WHERE item_id = p_item_id) THEN
    RAISE EXCEPTION 'cup_extra_item_delete: % has charges — remove them first', v_item.name USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.cup_extra_items WHERE id = p_item_id;
  PERFORM public._cup_audit(v_item.pool_id, 'extras_item_delete', NULL, '{}',
    jsonb_build_object('item_id', p_item_id, 'name', v_item.name));
END;
$$;

-- Set a player's quantity of an item. qty 0 removes the charge. New charges take
-- the item's current price; an existing charge keeps its frozen unit price.
CREATE OR REPLACE FUNCTION public.cup_extra_charge_set(p_pool_id UUID, p_player_id TEXT, p_item_id UUID, p_qty INT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_price BIGINT;
  v_id    UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_charge_set');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  IF p_qty IS NULL OR p_qty < 0 THEN
    RAISE EXCEPTION 'cup_extra_charge_set: qty must be 0 or more' USING ERRCODE = '22023';
  END IF;
  SELECT price_cents INTO v_price FROM public.cup_extra_items WHERE id = p_item_id AND pool_id = p_pool_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup extra item % not found in pool %', p_item_id, p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF p_qty = 0 THEN
    DELETE FROM public.cup_extra_charges WHERE pool_id = p_pool_id AND player_id = p_player_id AND item_id = p_item_id;
  ELSE
    INSERT INTO public.cup_extra_charges (pool_id, player_id, item_id, qty, unit_price_cents, created_by)
    VALUES (p_pool_id, p_player_id, p_item_id, p_qty, v_price, auth.uid())
    ON CONFLICT (pool_id, player_id, item_id) DO UPDATE SET qty = EXCLUDED.qty
    RETURNING id INTO v_id;
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'extras_charge_set', p_player_id, '{}',
    jsonb_build_object('item_id', p_item_id, 'qty', p_qty));
  RETURN v_id;
END;
$$;

-- Charge 1 of every required_for_attending item to each listed player; existing charges are kept.
CREATE OR REPLACE FUNCTION public.cup_extra_charge_attendees(p_pool_id UUID, p_player_ids TEXT[])
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n INT;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_charge_attendees');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  INSERT INTO public.cup_extra_charges (pool_id, player_id, item_id, qty, unit_price_cents, created_by)
  SELECT p_pool_id, pid, i.id, 1, i.price_cents, auth.uid()
    FROM unnest(COALESCE(p_player_ids, '{}')) AS pid
    CROSS JOIN public.cup_extra_items i
   WHERE i.pool_id = p_pool_id AND i.required_for_attending
  ON CONFLICT (pool_id, player_id, item_id) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM public._cup_audit(p_pool_id, 'extras_charge_attendees', NULL, '{}',
    jsonb_build_object('player_ids', to_jsonb(p_player_ids), 'charges_added', v_n));
  RETURN v_n;
END;
$$;

-- Record money moved. > 0 received from the player; < 0 refunded to the player.
CREATE OR REPLACE FUNCTION public.cup_extra_payment_add(p_pool_id UUID, p_player_id TEXT, p_amount_cents BIGINT,
                                                       p_paid_on DATE, p_note TEXT DEFAULT NULL)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_payment_add');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  INSERT INTO public.cup_extra_payments (pool_id, player_id, amount_cents, paid_on, note, created_by)
  VALUES (p_pool_id, p_player_id, p_amount_cents, COALESCE(p_paid_on, current_date), nullif(trim(p_note), ''), auth.uid())
  RETURNING id INTO v_id;
  PERFORM public._cup_audit(p_pool_id, 'extras_payment_add', p_player_id, '{}',
    jsonb_build_object('payment_id', v_id, 'amount_cents', p_amount_cents, 'paid_on', p_paid_on, 'note', p_note));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_extra_payment_delete(p_payment_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.cup_extra_payments;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_payment_delete');
  DELETE FROM public.cup_extra_payments WHERE id = p_payment_id RETURNING * INTO v;
  IF v.id IS NULL THEN
    RAISE EXCEPTION 'cup extra payment % not found', p_payment_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_audit(v.pool_id, 'extras_payment_delete', v.player_id, '{}',
    jsonb_build_object('payment_id', v.id, 'amount_cents', v.amount_cents, 'paid_on', v.paid_on, 'note', v.note));
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_extra_expense_add(p_pool_id UUID, p_payee TEXT, p_payee_player_id TEXT,
                                                       p_amount_cents BIGINT, p_paid_on DATE, p_purpose TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_expense_add');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  INSERT INTO public.cup_extra_expenses (pool_id, payee, payee_player_id, amount_cents, paid_on, purpose, created_by)
  VALUES (p_pool_id, trim(p_payee), nullif(p_payee_player_id, ''), p_amount_cents, COALESCE(p_paid_on, current_date),
          trim(p_purpose), auth.uid())
  RETURNING id INTO v_id;
  PERFORM public._cup_audit(p_pool_id, 'extras_expense_add', nullif(p_payee_player_id, ''), '{}',
    jsonb_build_object('expense_id', v_id, 'payee', p_payee, 'amount_cents', p_amount_cents,
                       'paid_on', p_paid_on, 'purpose', p_purpose));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_extra_expense_delete(p_expense_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.cup_extra_expenses;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_expense_delete');
  DELETE FROM public.cup_extra_expenses WHERE id = p_expense_id RETURNING * INTO v;
  IF v.id IS NULL THEN
    RAISE EXCEPTION 'cup extra expense % not found', p_expense_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_audit(v.pool_id, 'extras_expense_delete', v.payee_player_id, '{}',
    jsonb_build_object('expense_id', v.id, 'payee', v.payee, 'amount_cents', v.amount_cents,
                       'paid_on', v.paid_on, 'purpose', v.purpose));
END;
$$;

-- Record a Venmo request the treasurer has sent (the app asks after opening Venmo).
CREATE OR REPLACE FUNCTION public.cup_extra_request_record(p_pool_id UUID, p_player_id TEXT, p_amount_cents BIGINT,
                                                          p_requested_on DATE, p_note TEXT DEFAULT NULL)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_extra_request_record');
  PERFORM public._cup_extras_require_pool(p_pool_id);
  INSERT INTO public.cup_extra_requests (pool_id, player_id, amount_cents, requested_on, note, created_by)
  VALUES (p_pool_id, p_player_id, p_amount_cents, COALESCE(p_requested_on, current_date), nullif(trim(p_note), ''), auth.uid())
  RETURNING id INTO v_id;
  PERFORM public._cup_audit(p_pool_id, 'extras_request', p_player_id, '{}',
    jsonb_build_object('request_id', v_id, 'amount_cents', p_amount_cents, 'requested_on', p_requested_on, 'note', p_note));
  RETURN v_id;
END;
$$;

-- =============================================================================
-- 4. Read RPCs
-- =============================================================================

-- One row per player with any charge or payment in the pool. Open balances first.
-- last_request_*: the most recent recorded Venmo request. request_open: it was
-- recorded after the last payment (ordered by date, then by when it was entered),
-- i.e. it is still awaiting payment.
-- Internal (no auth check; not client-executable): also used by the backfill's checks.
CREATE OR REPLACE FUNCTION public._cup_extras_ledger_rows(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, display_name TEXT, venmo_handle TEXT, charges_cents BIGINT,
               payments_cents BIGINT, balance_cents BIGINT, charges JSONB, payments JSONB,
               last_request_cents BIGINT, last_request_on DATE, request_open BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  RETURN QUERY
  WITH ch AS (
    SELECT c.player_id,
           sum(c.qty * c.unit_price_cents)::BIGINT AS cents,
           jsonb_agg(jsonb_build_object('item_id', c.item_id, 'name', i.name, 'qty', c.qty,
                                        'unit_price_cents', c.unit_price_cents,
                                        'amount_cents', c.qty * c.unit_price_cents)
                     ORDER BY i.sort_order, i.name) AS lines
      FROM public.cup_extra_charges c JOIN public.cup_extra_items i ON i.id = c.item_id
     WHERE c.pool_id = p_pool_id
     GROUP BY c.player_id
  ), pm AS (
    SELECT p.player_id,
           sum(p.amount_cents)::BIGINT AS cents,
           jsonb_agg(jsonb_build_object('id', p.id, 'amount_cents', p.amount_cents,
                                        'paid_on', p.paid_on, 'note', p.note)
                     ORDER BY p.paid_on, p.created_at) AS lines
      FROM public.cup_extra_payments p
     WHERE p.pool_id = p_pool_id
     GROUP BY p.player_id
  ), lastpay AS (
    SELECT DISTINCT ON (p.player_id) p.player_id, p.paid_on, p.created_at
      FROM public.cup_extra_payments p
     WHERE p.pool_id = p_pool_id
     ORDER BY p.player_id, p.paid_on DESC, p.created_at DESC
  ), lastreq AS (
    SELECT DISTINCT ON (r.player_id) r.player_id, r.amount_cents, r.requested_on, r.created_at
      FROM public.cup_extra_requests r
     WHERE r.pool_id = p_pool_id
     ORDER BY r.player_id, r.requested_on DESC, r.created_at DESC
  ), ids AS (
    SELECT player_id FROM ch UNION SELECT player_id FROM pm
  )
  SELECT ids.player_id, pl.display_name, pl.venmo_handle,
         COALESCE(ch.cents, 0), COALESCE(pm.cents, 0), COALESCE(ch.cents, 0) - COALESCE(pm.cents, 0),
         COALESCE(ch.lines, '[]'::jsonb), COALESCE(pm.lines, '[]'::jsonb),
         lr.amount_cents, lr.requested_on,
         (lr.player_id IS NOT NULL
          AND (lp.player_id IS NULL OR (lr.requested_on, lr.created_at) > (lp.paid_on, lp.created_at)))
    FROM ids
    LEFT JOIN ch ON ch.player_id = ids.player_id
    LEFT JOIN pm ON pm.player_id = ids.player_id
    LEFT JOIN lastpay lp ON lp.player_id = ids.player_id
    LEFT JOIN lastreq lr ON lr.player_id = ids.player_id
    LEFT JOIN public.players pl ON pl.id = ids.player_id
   ORDER BY (COALESCE(ch.cents, 0) - COALESCE(pm.cents, 0) = 0),
            COALESCE(ch.cents, 0) - COALESCE(pm.cents, 0) DESC, pl.display_name, ids.player_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_cup_extras_ledger(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, display_name TEXT, venmo_handle TEXT, charges_cents BIGINT,
               payments_cents BIGINT, balance_cents BIGINT, charges JSONB, payments JSONB,
               last_request_cents BIGINT, last_request_on DATE, request_open BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_extras_ledger');
  RETURN QUERY SELECT * FROM public._cup_extras_ledger_rows(p_pool_id);
END;
$$;

-- Year (pool) summary.
--   outstanding     = charged − collected (what players still owe, net of credits)
--   out_of_pocket   = spent − collected   (treasurer's money in it today)
--   projected       = spent − charged     (treasurer's cost once every balance is 0)
CREATE OR REPLACE FUNCTION public.get_cup_extras_summary(p_pool_id UUID)
RETURNS TABLE (charged_cents BIGINT, collected_cents BIGINT, spent_cents BIGINT, outstanding_cents BIGINT,
               treasurer_out_of_pocket_cents BIGINT, projected_out_of_pocket_cents BIGINT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c BIGINT;
  p BIGINT;
  e BIGINT;
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_extras_summary');
  SELECT COALESCE(sum(x.qty * x.unit_price_cents), 0) INTO c FROM public.cup_extra_charges  x WHERE x.pool_id = p_pool_id;
  SELECT COALESCE(sum(x.amount_cents), 0)             INTO p FROM public.cup_extra_payments x WHERE x.pool_id = p_pool_id;
  SELECT COALESCE(sum(x.amount_cents), 0)             INTO e FROM public.cup_extra_expenses x WHERE x.pool_id = p_pool_id;
  RETURN QUERY SELECT c, p, e, c - p, e - p, e - c;
END;
$$;

-- Player view: the caller's own charges and payments (kind 'charge' | 'payment').
CREATE OR REPLACE FUNCTION public.get_my_cup_extras(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, kind TEXT, label TEXT, qty INT, amount_cents BIGINT, on_date DATE)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.player_id, 'charge', i.name, c.qty, (c.qty * c.unit_price_cents)::BIGINT, c.created_at::DATE
    FROM public.cup_extra_charges c JOIN public.cup_extra_items i ON i.id = c.item_id
   WHERE c.pool_id = p_pool_id AND c.player_id IN (SELECT public.get_my_player_ids())
  UNION ALL
  SELECT p.player_id, 'payment', COALESCE(p.note, CASE WHEN p.amount_cents > 0 THEN 'Paid' ELSE 'Refund' END),
         NULL, p.amount_cents, p.paid_on
    FROM public.cup_extra_payments p
   WHERE p.pool_id = p_pool_id AND p.player_id IN (SELECT public.get_my_player_ids())
  ORDER BY 2, 6, 3;
$$;

-- =============================================================================
-- 5. Privileges
-- =============================================================================

REVOKE ALL ON FUNCTION public._cup_extras_require_pool(UUID) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_extras_ledger_rows(UUID)  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cup_extra_charges_item_pool()  FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.cup_extra_item_upsert(uuid, uuid, text, bigint, boolean, integer)',
    'public.cup_extra_item_delete(uuid)',
    'public.cup_extra_charge_set(uuid, text, uuid, integer)',
    'public.cup_extra_charge_attendees(uuid, text[])',
    'public.cup_extra_payment_add(uuid, text, bigint, date, text)',
    'public.cup_extra_payment_delete(uuid)',
    'public.cup_extra_expense_add(uuid, text, text, bigint, date, text)',
    'public.cup_extra_expense_delete(uuid)',
    'public.cup_extra_request_record(uuid, text, bigint, date, text)',
    'public.get_cup_extras_ledger(uuid)',
    'public.get_cup_extras_summary(uuid)',
    'public.get_my_cup_extras(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
  IF has_function_privilege('authenticated', 'public._cup_extras_require_pool(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_extras_ledger_rows(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._cup_extras_ledger_rows(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '071: an internal cup extras function is client-executable';
  END IF;
END $$;
