-- Migration 073: Windex Cup prepaid entry — collection.
--
-- Treasurer (super admin) RPCs, all audited, all refused on a postpaid pool:
--   items     cup_entry_item_upsert / cup_entry_item_delete. Locked at the first
--             Paid or when the pool opens, whichever comes first. The ATrain /
--             Parimutuel rows edit cup_pools.apool_stake_cents / parimutuel_max_cents.
--   roster    cup_entrant_add / cup_entrant_remove (attending adds itself, 072).
--   opt-ins   cup_entrant_set_option. After Paid a change is a +/- adjustment.
--   Paid      cup_entrant_mark_paid (amount must equal what the list showed;
--             freezes the itemized lines) / cup_entrant_unmark_paid (mistake fix,
--             only before any bet). The treasurer's own row is paid automatically
--             (no money moves) when the pool opens, or on joining an open pool.
--   adjust.   cup_entry_adjustment_set_paid: an increase has its own Paid status.
--   override  cup_entrant_exclude / cup_entrant_unexclude: removes an UNPAID person
--             from betting for the year (the only way past the close block for an
--             attending player who has not paid). cup_entrant_set_attending_refund:
--             refund the attending items in the payout pass (e.g. a scratched player).
-- Reads: get_cup_entry_items (the pool's group), get_cup_collection (treasurer).

-- =============================================================================
-- 1. Internal helpers
-- =============================================================================
CREATE OR REPLACE FUNCTION public._cup_require_prepaid(p_pool_id UUID)
RETURNS public.cup_pools
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.cup_pools%ROWTYPE;
BEGIN
  SELECT * INTO v FROM public.cup_pools WHERE id = p_pool_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup pool % not found', p_pool_id USING ERRCODE = 'P0002';
  END IF;
  IF v.payment_model <> 'prepaid' THEN
    RAISE EXCEPTION 'cup pool % is postpaid; prepaid entry does not apply', p_pool_id USING ERRCODE = '55000';
  END IF;
  RETURN v;
END;
$$;

-- What each entrant owes right now (live): ATrain + Parimutuel for everyone,
-- attending items for an unscratched attending player, opt-ins by quantity.
CREATE OR REPLACE FUNCTION public._cup_entry_live_lines(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, item_id UUID, kind TEXT, label TEXT, qty INT, amount_cents BIGINT, sort_order INT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT e.player_id, i.id, i.kind, i.label, 1,
         CASE i.kind WHEN 'atrain' THEN p.apool_stake_cents ELSE p.parimutuel_max_cents END::BIGINT, i.sort_order
    FROM public.cup_entrants e
    JOIN public.cup_pools p ON p.id = e.pool_id
    JOIN public.cup_entry_items i ON i.pool_id = e.pool_id AND i.kind IN ('atrain', 'parimutuel')
   WHERE e.pool_id = p_pool_id
     AND CASE i.kind WHEN 'atrain' THEN p.apool_stake_cents ELSE p.parimutuel_max_cents END > 0
  UNION ALL
  SELECT e.player_id, i.id, i.kind, i.label, 1, i.amount_cents, i.sort_order
    FROM public.cup_entrants e
    JOIN public.cup_entry_items i ON i.pool_id = e.pool_id AND i.kind = 'attending'
   WHERE e.pool_id = p_pool_id AND public._cup_is_attending(e.pool_id, e.player_id)
  UNION ALL
  SELECT o.player_id, i.id, i.kind, i.label, o.qty, o.qty * i.amount_cents, i.sort_order
    FROM public.cup_entrant_options o
    JOIN public.cup_entry_items i ON i.id = o.item_id
   WHERE o.pool_id = p_pool_id;
$$;

-- The entry as it stands: frozen lines once Paid, live lines before.
CREATE OR REPLACE FUNCTION public._cup_entry_lines_eff(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, item_id UUID, kind TEXT, label TEXT, qty INT, amount_cents BIGINT, sort_order INT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT l.player_id, l.item_id, l.kind, l.label, l.qty, l.amount_cents, l.sort_order
    FROM public.cup_entry_lines l
    JOIN public.cup_entrants e ON e.pool_id = l.pool_id AND e.player_id = l.player_id AND e.paid_at IS NOT NULL
   WHERE l.pool_id = p_pool_id
  UNION ALL
  SELECT ll.* FROM public._cup_entry_live_lines(p_pool_id) ll
    JOIN public.cup_entrants e ON e.pool_id = p_pool_id AND e.player_id = ll.player_id AND e.paid_at IS NULL;
$$;

-- 'Windex Cup 2027 entry: ATrain Pool $10 + Cup Parimutuel $50 + Hat + pizza/beer $40 = $100'
CREATE OR REPLACE FUNCTION public._cup_entry_memo(p_pool_id UUID, p_player_id TEXT)
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT 'Windex Cup ' || public._cup_pool_year(p_pool_id) || ' entry: ' ||
         string_agg(l.label || CASE WHEN l.qty > 1 THEN ' x' || l.qty ELSE '' END || ' ' || public._cup_money(l.amount_cents),
                    ' + ' ORDER BY l.sort_order, l.label) ||
         ' = ' || public._cup_money(sum(l.amount_cents)::BIGINT)
    FROM public._cup_entry_lines_eff(p_pool_id) l
   WHERE l.player_id = p_player_id;
$$;

-- Freeze the live lines and mark Paid. p_expected_cents NULL = trust the live total (auto-pay only).
CREATE OR REPLACE FUNCTION public._cup_entrant_pay(p_pool_id UUID, p_player_id TEXT, p_expected_cents BIGINT,
                                                  p_paid_on DATE, p_auto BOOLEAN)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_total BIGINT;
BEGIN
  SELECT COALESCE(sum(amount_cents), 0) INTO v_total
    FROM public._cup_entry_live_lines(p_pool_id) WHERE player_id = p_player_id;
  IF v_total = 0 THEN
    RAISE EXCEPTION 'cup entry: % owes nothing yet (no line items)', p_player_id USING ERRCODE = '55000';
  END IF;
  IF p_expected_cents IS NOT NULL AND p_expected_cents <> v_total THEN
    RAISE EXCEPTION 'cup entry: the total for % is now % (you marked %); refresh and check the request',
      p_player_id, public._cup_money(v_total), public._cup_money(p_expected_cents) USING ERRCODE = '40001';
  END IF;
  INSERT INTO public.cup_entry_lines (pool_id, player_id, item_id, kind, label, qty, amount_cents, sort_order)
  SELECT p_pool_id, player_id, item_id, kind, label, qty, amount_cents, sort_order
    FROM public._cup_entry_live_lines(p_pool_id) WHERE player_id = p_player_id;
  UPDATE public.cup_entrants
     SET paid_cents = v_total, paid_on = COALESCE(p_paid_on, current_date), paid_at = now(), paid_by = auth.uid(),
         auto_paid = p_auto
   WHERE pool_id = p_pool_id AND player_id = p_player_id;
  PERFORM public._cup_audit(p_pool_id, CASE WHEN p_auto THEN 'entry_paid_auto' ELSE 'entry_paid' END, p_player_id, '{}'::jsonb,
    jsonb_build_object('paid_cents', v_total, 'paid_on', COALESCE(p_paid_on, current_date)));
  RETURN v_total;
END;
$$;

-- Auto-pay the caller's own unpaid rows (the treasurer collects from himself: no money moves).
CREATE OR REPLACE FUNCTION public._cup_entrant_autopay_self(p_pool_id UUID)
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r   RECORD;
  v_n INT := 0;
BEGIN
  FOR r IN SELECT e.player_id FROM public.cup_entrants e
            WHERE e.pool_id = p_pool_id AND e.paid_at IS NULL AND e.excluded_at IS NULL
              AND e.player_id IN (SELECT public.get_my_player_ids()) LOOP
    PERFORM public._cup_entrant_pay(p_pool_id, r.player_id, NULL, current_date, true);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END;
$$;

CREATE OR REPLACE FUNCTION public._cup_items_unlocked(p_pool public.cup_pools)
RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_pool.status <> 'draft' OR public._cup_any_paid(p_pool.id) THEN
    RAISE EXCEPTION 'cup entry items are locked (the pool is open or someone has paid)' USING ERRCODE = '55000';
  END IF;
END;
$$;

-- =============================================================================
-- 2. Items
-- =============================================================================
-- p_item_id NULL adds an attending / optional item. On an ATrain / Parimutuel row,
-- p_amount_cents sets the pool's stake column (one source of truth).
CREATE OR REPLACE FUNCTION public.cup_entry_item_upsert(p_pool_id UUID, p_item_id UUID, p_kind TEXT, p_label TEXT,
                                                       p_amount_cents BIGINT, p_sort INT DEFAULT NULL)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_item public.cup_entry_items%ROWTYPE;
  v_id   UUID;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entry_item_upsert');
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  PERFORM public._cup_items_unlocked(v_pool);

  IF p_item_id IS NULL THEN
    IF p_kind NOT IN ('attending', 'optional') THEN
      RAISE EXCEPTION 'cup_entry_item_upsert: only attending or optional items can be added' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.cup_entry_items (pool_id, kind, label, amount_cents, sort_order)
    VALUES (p_pool_id, p_kind, trim(p_label), p_amount_cents,
            COALESCE(p_sort, (SELECT COALESCE(max(sort_order), 0) + 1 FROM public.cup_entry_items WHERE pool_id = p_pool_id)))
    RETURNING id INTO v_id;
  ELSE
    SELECT * INTO v_item FROM public.cup_entry_items WHERE id = p_item_id AND pool_id = p_pool_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'cup entry item % not found in pool %', p_item_id, p_pool_id USING ERRCODE = 'P0002';
    END IF;
    IF p_kind IS NOT NULL AND p_kind <> v_item.kind THEN
      RAISE EXCEPTION 'cup_entry_item_upsert: an item''s kind cannot change' USING ERRCODE = '22023';
    END IF;
    IF v_item.kind IN ('atrain', 'parimutuel') THEN
      UPDATE public.cup_entry_items SET label = trim(p_label), sort_order = COALESCE(p_sort, sort_order), updated_at = now()
       WHERE id = p_item_id;
      IF p_amount_cents IS NOT NULL THEN
        IF v_item.kind = 'atrain' THEN
          UPDATE public.cup_pools SET apool_stake_cents = p_amount_cents WHERE id = p_pool_id;
        ELSE
          UPDATE public.cup_pools SET parimutuel_max_cents = p_amount_cents WHERE id = p_pool_id;
        END IF;
      END IF;
    ELSE
      UPDATE public.cup_entry_items
         SET label = trim(p_label), amount_cents = p_amount_cents, sort_order = COALESCE(p_sort, sort_order), updated_at = now()
       WHERE id = p_item_id;
    END IF;
    v_id := p_item_id;
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'entry_item_upsert', NULL, '{}'::jsonb,
    jsonb_build_object('item_id', v_id, 'label', trim(p_label), 'amount_cents', p_amount_cents));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_entry_item_delete(p_item_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_item public.cup_entry_items%ROWTYPE;
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entry_item_delete');
  SELECT * INTO v_item FROM public.cup_entry_items WHERE id = p_item_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup entry item % not found', p_item_id USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = v_item.pool_id FOR UPDATE;
  PERFORM public._cup_items_unlocked(v_pool);
  IF v_item.kind IN ('atrain', 'parimutuel') THEN
    RAISE EXCEPTION 'cup_entry_item_delete: the ATrain Pool and Cup Parimutuel rows cannot be removed (set the amount instead)'
      USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_entrant_options WHERE item_id = p_item_id) THEN
    RAISE EXCEPTION 'cup_entry_item_delete: % has opt-ins — remove them first', v_item.label USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.cup_entry_items WHERE id = p_item_id;
  PERFORM public._cup_audit(v_item.pool_id, 'entry_item_delete', NULL, '{}'::jsonb,
    jsonb_build_object('item_id', p_item_id, 'label', v_item.label));
END;
$$;

-- Items with their effective amount (ATrain / Parimutuel from the pool). Group-visible.
CREATE OR REPLACE FUNCTION public.get_cup_entry_items(p_pool_id UUID)
RETURNS TABLE (id UUID, kind TEXT, label TEXT, amount_cents BIGINT, applies_to TEXT, sort_order INT, locked BOOLEAN)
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
  SELECT i.id, i.kind, i.label,
         CASE i.kind WHEN 'atrain' THEN p.apool_stake_cents::BIGINT
                     WHEN 'parimutuel' THEN p.parimutuel_max_cents::BIGINT
                     ELSE i.amount_cents END,
         i.applies_to, i.sort_order,
         (p.status <> 'draft' OR public._cup_any_paid(p.id))
    FROM public.cup_entry_items i JOIN public.cup_pools p ON p.id = i.pool_id
   WHERE i.pool_id = p_pool_id
   ORDER BY i.sort_order, i.label;
END;
$$;

-- =============================================================================
-- 3. Roster, opt-ins
-- =============================================================================
CREATE OR REPLACE FUNCTION public.cup_entrant_add(p_pool_id UUID, p_player_id TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_add');
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'cup_entrant_add: the pool is %; entries close with betting', v_pool.status USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.group_members gm JOIN public.players p ON p.id = gm.player_id
                  WHERE gm.group_id = v_pool.group_id AND gm.player_id = p_player_id
                    AND gm.is_active = 1 AND p.retired_at IS NULL) THEN
    RAISE EXCEPTION 'cup_entrant_add: player % is not a current member of group %', p_player_id, v_pool.group_id
      USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.cup_entrants (pool_id, player_id, created_by) VALUES (p_pool_id, p_player_id, auth.uid())
  ON CONFLICT (pool_id, player_id) DO NOTHING;
  PERFORM public._cup_audit(p_pool_id, 'entrant_add', p_player_id, '{}'::jsonb);
  IF v_pool.status = 'open' THEN
    PERFORM public._cup_entrant_autopay_self(p_pool_id);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_entrant_remove(p_pool_id UUID, p_player_id TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_e public.cup_entrants%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_remove');
  PERFORM public._cup_require_prepaid(p_pool_id);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  SELECT * INTO v_e FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_remove: % is not in this year''s entry list', p_player_id USING ERRCODE = 'P0002';
  END IF;
  IF v_e.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'cup_entrant_remove: % has paid; mark them unpaid first', p_player_id USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_pool_finalists WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_entrant_remove: % is attending; untick attending first', p_player_id USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id;
  PERFORM public._cup_audit(p_pool_id, 'entrant_remove', p_player_id, '{}'::jsonb);
END;
$$;

-- Set the quantity of one optional item (0 = none). After Paid the difference
-- becomes an adjustment; the option row always holds the current choice.
CREATE OR REPLACE FUNCTION public.cup_entrant_set_option(p_pool_id UUID, p_player_id TEXT, p_item_id UUID, p_qty INT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_e    public.cup_entrants%ROWTYPE;
  v_old  INT;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_set_option');
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open', 'closed') THEN
    RAISE EXCEPTION 'cup_entrant_set_option: the pool is %; opt-ins are final', v_pool.status USING ERRCODE = '55000';
  END IF;
  IF p_qty IS NULL OR p_qty < 0 THEN
    RAISE EXCEPTION 'cup_entrant_set_option: quantity must be 0 or more' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cup_entry_items WHERE id = p_item_id AND pool_id = p_pool_id AND kind = 'optional') THEN
    RAISE EXCEPTION 'cup_entrant_set_option: % is not an optional item of this pool', p_item_id USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_e FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_set_option: % is not in this year''s entry list', p_player_id USING ERRCODE = 'P0002';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_payout_sends WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_entrant_set_option: %''s payout was already sent', p_player_id USING ERRCODE = '55000';
  END IF;
  SELECT qty INTO v_old FROM public.cup_entrant_options
   WHERE pool_id = p_pool_id AND player_id = p_player_id AND item_id = p_item_id;
  v_old := COALESCE(v_old, 0);
  IF v_old = p_qty THEN
    RETURN;
  END IF;
  IF p_qty = 0 THEN
    DELETE FROM public.cup_entrant_options WHERE pool_id = p_pool_id AND player_id = p_player_id AND item_id = p_item_id;
  ELSE
    INSERT INTO public.cup_entrant_options (pool_id, player_id, item_id, qty) VALUES (p_pool_id, p_player_id, p_item_id, p_qty)
    ON CONFLICT (pool_id, player_id, item_id) DO UPDATE SET qty = EXCLUDED.qty, updated_at = now();
  END IF;
  IF v_e.paid_at IS NOT NULL THEN
    PERFORM public._cup_entry_adjust(p_pool_id, p_player_id, p_item_id, p_qty - v_old,
      CASE WHEN p_qty > v_old THEN 'Opt-in added after Paid' ELSE 'Opt-in removed after Paid' END);
  ELSE
    PERFORM public._cup_audit(p_pool_id, 'entrant_option', p_player_id, '{}'::jsonb,
      jsonb_build_object('item_id', p_item_id, 'qty', p_qty));
  END IF;
END;
$$;

-- =============================================================================
-- 4. Paid
-- =============================================================================
CREATE OR REPLACE FUNCTION public.cup_entrant_mark_paid(p_pool_id UUID, p_player_id TEXT, p_expected_cents BIGINT,
                                                       p_paid_on DATE DEFAULT NULL)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_e    public.cup_entrants%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_mark_paid');
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'cup_entrant_mark_paid: the pool is %; entries close with betting', v_pool.status USING ERRCODE = '55000';
  END IF;
  IF p_expected_cents IS NULL THEN
    RAISE EXCEPTION 'cup_entrant_mark_paid: the amount received is required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_e FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_mark_paid: % is not in this year''s entry list', p_player_id USING ERRCODE = 'P0002';
  END IF;
  IF v_e.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'cup_entrant_mark_paid: % is already paid', p_player_id USING ERRCODE = '55000';
  END IF;
  IF v_e.excluded_at IS NOT NULL THEN
    RAISE EXCEPTION 'cup_entrant_mark_paid: % was removed from betting this year; restore them first', p_player_id
      USING ERRCODE = '55000';
  END IF;
  RETURN public._cup_entrant_pay(p_pool_id, p_player_id, p_expected_cents, p_paid_on,
                                 p_player_id IN (SELECT public.get_my_player_ids()));
END;
$$;

-- Undo a Paid mark entered by mistake: only before the person has bet or been adjusted.
CREATE OR REPLACE FUNCTION public.cup_entrant_unmark_paid(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_e    public.cup_entrants%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_unmark_paid');
  PERFORM public._cup_require_reason(p_reason);
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'cup_entrant_unmark_paid: the pool is %', v_pool.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO v_e FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND OR v_e.paid_at IS NULL THEN
    RAISE EXCEPTION 'cup_entrant_unmark_paid: % is not marked paid', p_player_id USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_entries WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_entrant_unmark_paid: % has already bet', p_player_id USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_entry_adjustments WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_entrant_unmark_paid: % has adjustments', p_player_id USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.cup_entry_lines WHERE pool_id = p_pool_id AND player_id = p_player_id;
  UPDATE public.cup_entrants
     SET paid_cents = NULL, paid_on = NULL, paid_at = NULL, paid_by = NULL, auto_paid = false
   WHERE pool_id = p_pool_id AND player_id = p_player_id;
  PERFORM public._cup_audit(p_pool_id, 'entry_unpaid', p_player_id, '{}'::jsonb,
    jsonb_build_object('was_cents', v_e.paid_cents, 'reason', p_reason));
END;
$$;

-- An increase adjustment has its own Paid status (decreases are refunded in the payout pass).
CREATE OR REPLACE FUNCTION public.cup_entry_adjustment_set_paid(p_adjustment_id UUID, p_paid BOOLEAN,
                                                               p_paid_on DATE DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.cup_entry_adjustments%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entry_adjustment_set_paid');
  SELECT * INTO v FROM public.cup_entry_adjustments WHERE id = p_adjustment_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup entry adjustment % not found', p_adjustment_id USING ERRCODE = 'P0002';
  END IF;
  IF v.amount_cents < 0 THEN
    RAISE EXCEPTION 'cup_entry_adjustment_set_paid: a decrease is refunded in the payout pass' USING ERRCODE = '55000';
  END IF;
  IF v.auto_paid THEN
    RAISE EXCEPTION 'cup_entry_adjustment_set_paid: your own adjustment is settled automatically' USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cup_payout_sends WHERE pool_id = v.pool_id AND player_id = v.player_id) THEN
    RAISE EXCEPTION 'cup_entry_adjustment_set_paid: %''s payout was already sent (the adjustment was settled there)', v.player_id
      USING ERRCODE = '55000';
  END IF;
  UPDATE public.cup_entry_adjustments
     SET paid_on = CASE WHEN p_paid THEN COALESCE(p_paid_on, current_date) END,
         paid_at = CASE WHEN p_paid THEN now() END,
         paid_by = CASE WHEN p_paid THEN auth.uid() END
   WHERE id = p_adjustment_id;
  PERFORM public._cup_audit(v.pool_id, CASE WHEN p_paid THEN 'adjustment_paid' ELSE 'adjustment_unpaid' END,
    v.player_id, '{}'::jsonb, jsonb_build_object('adjustment_id', v.id, 'amount_cents', v.amount_cents));
END;
$$;

-- =============================================================================
-- 5. Overrides
-- =============================================================================
-- Remove an UNPAID person from betting for the year (the only way past the
-- "attending but unpaid" close block). Audited with the reason.
CREATE OR REPLACE FUNCTION public.cup_entrant_exclude(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v_e    public.cup_entrants%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_exclude');
  PERFORM public._cup_require_reason(p_reason);
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'cup_entrant_exclude: the pool is %', v_pool.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO v_e FROM public.cup_entrants WHERE pool_id = p_pool_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_exclude: % is not in this year''s entry list', p_player_id USING ERRCODE = 'P0002';
  END IF;
  IF v_e.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'cup_entrant_exclude: % has paid; only an unpaid person can be removed from betting', p_player_id
      USING ERRCODE = '55000';
  END IF;
  UPDATE public.cup_entrants SET excluded_at = now(), excluded_by = auth.uid(), excluded_reason = btrim(p_reason)
   WHERE pool_id = p_pool_id AND player_id = p_player_id;
  PERFORM public._cup_audit(p_pool_id, 'entrant_excluded', p_player_id, '{}'::jsonb,
    jsonb_build_object('reason', p_reason, 'attending', public._cup_is_attending(p_pool_id, p_player_id)));
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_entrant_unexclude(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_unexclude');
  PERFORM public._cup_require_reason(p_reason);
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('draft', 'open') THEN
    RAISE EXCEPTION 'cup_entrant_unexclude: the pool is %', v_pool.status USING ERRCODE = '55000';
  END IF;
  UPDATE public.cup_entrants SET excluded_at = NULL, excluded_by = NULL, excluded_reason = NULL
   WHERE pool_id = p_pool_id AND player_id = p_player_id AND excluded_at IS NOT NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_unexclude: % is not removed from betting', p_player_id USING ERRCODE = '55000';
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'entrant_unexcluded', p_player_id, '{}'::jsonb, jsonb_build_object('reason', p_reason));
END;
$$;

-- Rule 6 override: refund this person's attending items in the payout pass.
CREATE OR REPLACE FUNCTION public.cup_entrant_set_attending_refund(p_pool_id UUID, p_player_id TEXT, p_on BOOLEAN,
                                                                  p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public._cup_require_treasurer('cup_entrant_set_attending_refund');
  PERFORM public._cup_require_reason(p_reason);
  PERFORM public._cup_require_prepaid(p_pool_id);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.cup_payout_sends WHERE pool_id = p_pool_id AND player_id = p_player_id) THEN
    RAISE EXCEPTION 'cup_entrant_set_attending_refund: %''s payout was already sent', p_player_id USING ERRCODE = '55000';
  END IF;
  UPDATE public.cup_entrants SET attending_refund = COALESCE(p_on, false)
   WHERE pool_id = p_pool_id AND player_id = p_player_id AND paid_at IS NOT NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cup_entrant_set_attending_refund: % has no paid entry', p_player_id USING ERRCODE = '55000';
  END IF;
  PERFORM public._cup_audit(p_pool_id, CASE WHEN p_on THEN 'attending_refund_on' ELSE 'attending_refund_off' END,
    p_player_id, '{}'::jsonb, jsonb_build_object('reason', p_reason));
END;
$$;

-- =============================================================================
-- 6. Collection list (treasurer): one row per entrant, unpaid first.
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_cup_collection(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, display_name TEXT, venmo_handle TEXT, is_self BOOLEAN, attending BOOLEAN,
               scratched BOOLEAN, excluded BOOLEAN, excluded_reason TEXT, has_bet BOOLEAN,
               total_cents BIGINT, lines JSONB, memo TEXT,
               paid_cents BIGINT, paid_on DATE, auto_paid BOOLEAN, attending_refund BOOLEAN,
               adjustments JSONB)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_year INT;
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_collection');
  PERFORM public._cup_require_prepaid(p_pool_id);
  v_year := public._cup_pool_year(p_pool_id);
  RETURN QUERY
  WITH l AS (
    SELECT x.player_id, sum(x.amount_cents)::BIGINT AS total,
           jsonb_agg(jsonb_build_object('item_id', x.item_id, 'kind', x.kind, 'label', x.label, 'qty', x.qty,
                                        'amount_cents', x.amount_cents) ORDER BY x.sort_order, x.label) AS lines
      FROM public._cup_entry_lines_eff(p_pool_id) x GROUP BY x.player_id
  ), a AS (
    SELECT j.player_id,
           jsonb_agg(jsonb_build_object('id', j.id, 'label', j.label, 'qty', j.qty, 'amount_cents', j.amount_cents,
                                        'reason', j.reason, 'created_at', j.created_at, 'paid_on', j.paid_on,
                                        'auto_paid', j.auto_paid,
                                        'memo', 'Windex Cup ' || v_year || ' adjustment: ' || j.label ||
                                                CASE WHEN abs(j.qty) > 1 THEN ' x' || abs(j.qty) ELSE '' END || ' ' ||
                                                public._cup_money(abs(j.amount_cents)))
                     ORDER BY j.created_at) AS adj
      FROM public.cup_entry_adjustments j WHERE j.pool_id = p_pool_id GROUP BY j.player_id
  )
  SELECT e.player_id, pl.display_name, pl.venmo_handle,
         (e.auto_paid OR e.player_id IN (SELECT public.get_my_player_ids())),
         public._cup_is_attending(p_pool_id, e.player_id),
         EXISTS (SELECT 1 FROM public.cup_pool_finalists f WHERE f.pool_id = p_pool_id AND f.player_id = e.player_id
                   AND f.scratched_at IS NOT NULL),
         e.excluded_at IS NOT NULL, e.excluded_reason,
         EXISTS (SELECT 1 FROM public.cup_entries ce WHERE ce.pool_id = p_pool_id AND ce.player_id = e.player_id),
         COALESCE(l.total, 0), COALESCE(l.lines, '[]'::jsonb),
         public._cup_entry_memo(p_pool_id, e.player_id),
         e.paid_cents, e.paid_on, e.auto_paid, e.attending_refund,
         COALESCE(a.adj, '[]'::jsonb)
    FROM public.cup_entrants e
    LEFT JOIN l ON l.player_id = e.player_id
    LEFT JOIN a ON a.player_id = e.player_id
    LEFT JOIN public.players pl ON pl.id = e.player_id
   WHERE e.pool_id = p_pool_id
   ORDER BY (e.paid_at IS NOT NULL OR e.excluded_at IS NOT NULL), pl.display_name, e.player_id;
END;
$$;

-- =============================================================================
-- 7. Privileges
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_require_prepaid(UUID)                         FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entry_live_lines(UUID)                        FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entry_lines_eff(UUID)                         FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entry_memo(UUID, TEXT)                        FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entrant_pay(UUID, TEXT, BIGINT, DATE, BOOLEAN) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_entrant_autopay_self(UUID)                    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_items_unlocked(public.cup_pools)              FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.cup_entry_item_upsert(uuid, uuid, text, text, bigint, integer)',
    'public.cup_entry_item_delete(uuid)',
    'public.get_cup_entry_items(uuid)',
    'public.cup_entrant_add(uuid, text)',
    'public.cup_entrant_remove(uuid, text)',
    'public.cup_entrant_set_option(uuid, text, uuid, integer)',
    'public.cup_entrant_mark_paid(uuid, text, bigint, date)',
    'public.cup_entrant_unmark_paid(uuid, text, text)',
    'public.cup_entry_adjustment_set_paid(uuid, boolean, date)',
    'public.cup_entrant_exclude(uuid, text, text)',
    'public.cup_entrant_unexclude(uuid, text, text)',
    'public.cup_entrant_set_attending_refund(uuid, text, boolean, text)',
    'public.get_cup_collection(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
  IF has_function_privilege('authenticated', 'public._cup_entrant_pay(uuid, text, bigint, date, boolean)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_entry_live_lines(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '073: an internal cup prepaid function is client-executable';
  END IF;
END $$;
