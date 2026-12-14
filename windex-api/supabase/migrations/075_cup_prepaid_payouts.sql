-- Migration 075: Windex Cup prepaid entry — payouts only, one pass; reconciliation.
--
-- After resolve, a prepaid pool has ONE consolidated payout list, hub-and-spoke
-- through the treasurer, exact amounts, no netting between people. Each person's
-- line (computed live until marked Sent, then frozen in cup_payout_sends):
--   + parimutuel winnings + ATrain winnings           (cup_payouts, from resolve)
--   + scratch refund    = min(R, S)                     R = parimutuel paid - placed at close
--   + unplaced refund   = R - scratch refund            S = money voided by scratches
--   + ATrain refund     = the ATrain stake when there was no pick at close (or the ATrain Pool was void)
--   + adjustment refunds (decreases after Paid)
--   + attending refund  (treasurer override, rule 6)
--   + reimbursements    (cup_extra_expenses with this person as payee)
--   - unpaid increases  (deducted from this person's own payout; any shortfall
--                        stays an open receivable in reconciliation)
-- People owed $0 are not listed. The treasurer's own row is never sent (no money
-- moves) but counts in reconciliation. The pool settles when every listed line
-- is Sent; the reconciliation snapshot is frozen then (cup_pool_reconciliation).
--
-- Reconciliation (get_cup_reconciliation): collected by line item, paid out,
-- extras pot spent vs collected, remaining. Betting money reconciles to exactly
-- $0; any extras residual is stated. Postpaid pools (2026) get a read-only view
-- computed from cup_payouts + the 071 ledger; nothing is written for them.

-- =============================================================================
-- 1. Per-person payout lines (live)
-- =============================================================================
CREATE OR REPLACE FUNCTION public._cup_prepaid_payout_rows(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, is_self BOOLEAN, lines JSONB, gross_cents BIGINT, deduction_cents BIGINT,
               receivable_cents BIGINT, total_cents BIGINT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_resolved BOOLEAN;
BEGIN
  SELECT status IN ('resolved', 'settled') INTO v_resolved FROM public.cup_pools WHERE id = p_pool_id;
  RETURN QUERY
  WITH people AS (
    SELECT e.player_id FROM public.cup_entrants e WHERE e.pool_id = p_pool_id AND e.paid_at IS NOT NULL
    UNION
    SELECT x.payee_player_id FROM public.cup_extra_expenses x WHERE x.pool_id = p_pool_id AND x.payee_player_id IS NOT NULL
  ), paid AS (
    SELECT l.player_id,
           sum(l.amount_cents) FILTER (WHERE l.kind = 'parimutuel') AS pari,
           sum(l.amount_cents) FILTER (WHERE l.kind = 'atrain')     AS atrain,
           sum(l.amount_cents) FILTER (WHERE l.kind = 'attending')  AS attending
      FROM public.cup_entry_lines l WHERE l.pool_id = p_pool_id GROUP BY l.player_id
  ), adj AS (
    SELECT a.player_id,
           sum(-a.amount_cents) FILTER (WHERE a.amount_cents < 0)                        AS decreases,
           sum(a.amount_cents)  FILTER (WHERE a.amount_cents > 0 AND a.paid_at IS NULL)  AS unpaid_increases,
           sum(a.amount_cents)  FILTER (WHERE a.kind = 'attending' AND (a.amount_cents < 0 OR a.paid_at IS NOT NULL)) AS attending
      FROM public.cup_entry_adjustments a WHERE a.pool_id = p_pool_id GROUP BY a.player_id
  ), reimb AS (
    SELECT x.payee_player_id AS player_id, sum(x.amount_cents) AS cents
      FROM public.cup_extra_expenses x WHERE x.pool_id = p_pool_id AND x.payee_player_id IS NOT NULL
     GROUP BY x.payee_player_id
  ), c AS (
    SELECT pp.player_id,
           (COALESCE(e.auto_paid, false) OR pp.player_id IN (SELECT public.get_my_player_ids())) AS is_self,
           CASE WHEN v_resolved THEN COALESCE(po.parimutuel_payout_cents, 0) ELSE 0 END AS pari_win,
           CASE WHEN v_resolved THEN COALESCE(po.apool_payout_cents, 0) ELSE 0 END      AS atrain_win,
           GREATEST(COALESCE(pd.pari, 0) - COALESCE(ce.parimutuel_cents, 0), 0)         AS r,
           COALESCE(sv.voided_cents, 0)                                                 AS s,
           CASE WHEN e.paid_at IS NOT NULL AND NOT COALESCE(ce.has_apool_pick, false)
                THEN COALESCE(pd.atrain, 0) ELSE 0 END                                  AS atrain_refund,
           COALESCE(ad.decreases, 0)                                                    AS adj_refund,
           CASE WHEN e.attending_refund
                THEN GREATEST(COALESCE(pd.attending, 0) + COALESCE(ad.attending, 0), 0) ELSE 0 END AS attending_refund,
           COALESCE(rb.cents, 0)                                                        AS reimb,
           COALESCE(ad.unpaid_increases, 0)                                             AS unpaid_inc
      FROM people pp
      LEFT JOIN public.cup_entrants e       ON e.pool_id = p_pool_id AND e.player_id = pp.player_id
      LEFT JOIN paid pd                     ON pd.player_id = pp.player_id
      LEFT JOIN adj ad                      ON ad.player_id = pp.player_id
      LEFT JOIN reimb rb                    ON rb.player_id = pp.player_id
      LEFT JOIN public.cup_close_entries ce ON ce.pool_id = p_pool_id AND ce.player_id = pp.player_id
      LEFT JOIN public.cup_payouts po       ON po.pool_id = p_pool_id AND po.player_id = pp.player_id
      LEFT JOIN public._cup_scratch_voided(p_pool_id) sv ON sv.player_id = pp.player_id
  ), g AS (
    SELECT c.*, LEAST(c.r, c.s) AS scratch_refund, c.r - LEAST(c.r, c.s) AS unplaced_refund,
           c.pari_win + c.atrain_win + c.r + c.atrain_refund + c.adj_refund + c.attending_refund + c.reimb AS gross
      FROM c
  )
  SELECT g.player_id, g.is_self,
         (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', k, 'label', lbl, 'amount_cents', amt) ORDER BY ord), '[]'::jsonb)
            FROM (VALUES (1, 'parimutuel',        'Parimutuel winnings',           g.pari_win),
                         (2, 'atrain',            'ATrain Pool winnings',          g.atrain_win),
                         (3, 'refund_scratch',    'Refund: bets on a scratched player', g.scratch_refund),
                         (4, 'refund_unplaced',   'Refund: unplaced parimutuel',   g.unplaced_refund),
                         (5, 'refund_atrain',     'Refund: ATrain Pool (no pick)', g.atrain_refund),
                         (6, 'refund_adjustment', 'Refund: changes after Paid',    g.adj_refund),
                         (7, 'refund_attending',  'Refund: attending items',       g.attending_refund),
                         (8, 'reimbursement',     'Reimbursement',                 g.reimb),
                         (9, 'deduction',         'Less: unpaid adjustment',       -LEAST(g.unpaid_inc, g.gross))
                 ) v(ord, k, lbl, amt)
           WHERE amt <> 0),
         g.gross::BIGINT,
         LEAST(g.unpaid_inc, g.gross)::BIGINT,
         (g.unpaid_inc - LEAST(g.unpaid_inc, g.gross))::BIGINT,
         (g.gross - LEAST(g.unpaid_inc, g.gross))::BIGINT
    FROM g;
END;
$$;

-- 'Windex Cup 2027 payout: Parimutuel winnings $120 + Refund: unplaced parimutuel $10 = $130'
CREATE OR REPLACE FUNCTION public._cup_payout_memo(p_pool_id UUID, p_lines JSONB, p_total BIGINT)
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT 'Windex Cup ' || public._cup_pool_year(p_pool_id) || ' payout: ' ||
         COALESCE((SELECT string_agg(l ->> 'label' || ' ' || public._cup_money((l ->> 'amount_cents')::BIGINT), ' + ')
                     FROM jsonb_array_elements(p_lines) l), '') ||
         ' = ' || public._cup_money(p_total);
$$;

-- =============================================================================
-- 2. Payout list + Mark Sent (treasurer)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_cup_payout_list(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, display_name TEXT, venmo_handle TEXT, is_self BOOLEAN, lines JSONB,
               total_cents BIGINT, deduction_cents BIGINT, receivable_cents BIGINT, memo TEXT,
               sent_cents BIGINT, sent_on DATE, stale BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_pool public.cup_pools%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_payout_list');
  v_pool := public._cup_require_prepaid(p_pool_id);
  IF v_pool.status NOT IN ('resolved', 'settled') THEN
    RAISE EXCEPTION 'get_cup_payout_list: resolve the pool first (it is %)', v_pool.status USING ERRCODE = '55000';
  END IF;
  RETURN QUERY
  SELECT r.player_id, pl.display_name, pl.venmo_handle, r.is_self,
         COALESCE(s.lines, r.lines), COALESCE(s.amount_cents, r.total_cents),
         COALESCE(s.deduction_cents, r.deduction_cents), COALESCE(s.receivable_cents, r.receivable_cents),
         public._cup_payout_memo(p_pool_id, COALESCE(s.lines, r.lines), COALESCE(s.amount_cents, r.total_cents)),
         s.amount_cents, s.sent_on,
         (s.player_id IS NOT NULL AND s.amount_cents <> r.total_cents)
    FROM public._cup_prepaid_payout_rows(p_pool_id) r
    LEFT JOIN public.cup_payout_sends s ON s.pool_id = p_pool_id AND s.player_id = r.player_id
    LEFT JOIN public.players pl ON pl.id = r.player_id
   WHERE r.total_cents > 0 OR s.player_id IS NOT NULL   -- rule 7: people owed $0 are not listed (receivables show in reconciliation)
   ORDER BY (s.player_id IS NOT NULL), r.is_self, COALESCE(s.amount_cents, r.total_cents) DESC, pl.display_name;
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_payout_mark_sent(p_pool_id UUID, p_player_id TEXT, p_expected_cents BIGINT,
                                                      p_sent_on DATE DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  r      RECORD;
BEGIN
  PERFORM public._cup_require_treasurer('cup_payout_mark_sent');
  v_pool := public._cup_require_prepaid(p_pool_id);
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  IF v_pool.status NOT IN ('resolved', 'settled') THEN
    RAISE EXCEPTION 'cup_payout_mark_sent: the pool is %, not resolved', v_pool.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO r FROM public._cup_prepaid_payout_rows(p_pool_id) x WHERE x.player_id = p_player_id;
  IF NOT FOUND OR r.total_cents <= 0 THEN
    RAISE EXCEPTION 'cup_payout_mark_sent: % is owed nothing', p_player_id USING ERRCODE = '55000';
  END IF;
  IF r.is_self THEN
    RAISE EXCEPTION 'cup_payout_mark_sent: your own row is not sent (no money moves)' USING ERRCODE = '55000';
  END IF;
  IF p_expected_cents IS DISTINCT FROM r.total_cents THEN
    RAISE EXCEPTION 'cup_payout_mark_sent: the payout for % is now % (you marked %); refresh and check',
      p_player_id, public._cup_money(r.total_cents), public._cup_money(p_expected_cents) USING ERRCODE = '40001';
  END IF;
  INSERT INTO public.cup_payout_sends (pool_id, player_id, amount_cents, deduction_cents, receivable_cents, lines, sent_on, sent_by)
  VALUES (p_pool_id, p_player_id, r.total_cents, r.deduction_cents, r.receivable_cents, r.lines,
          COALESCE(p_sent_on, current_date), auth.uid());
  PERFORM public._cup_audit(p_pool_id, 'payout_sent', p_player_id, '{}'::jsonb,
    jsonb_build_object('amount_cents', r.total_cents, 'deduction_cents', r.deduction_cents, 'sent_on', COALESCE(p_sent_on, current_date)));
  RETURN public._cup_refresh_settled(p_pool_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.cup_payout_unmark_sent(p_pool_id UUID, p_player_id TEXT, p_reason TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.cup_payout_sends%ROWTYPE;
BEGIN
  PERFORM public._cup_require_treasurer('cup_payout_unmark_sent');
  PERFORM public._cup_require_reason(p_reason);
  PERFORM public._cup_require_prepaid(p_pool_id);
  PERFORM 1 FROM public.cup_pools WHERE id = p_pool_id FOR UPDATE;
  DELETE FROM public.cup_payout_sends WHERE pool_id = p_pool_id AND player_id = p_player_id RETURNING * INTO v;
  IF v.player_id IS NULL THEN
    RAISE EXCEPTION 'cup_payout_unmark_sent: % is not marked sent', p_player_id USING ERRCODE = '55000';
  END IF;
  PERFORM public._cup_audit(p_pool_id, 'payout_unsent', p_player_id, '{}'::jsonb,
    jsonb_build_object('amount_cents', v.amount_cents, 'reason', p_reason));
  RETURN public._cup_refresh_settled(p_pool_id);
END;
$$;

-- =============================================================================
-- 3. Reconciliation
-- =============================================================================
CREATE OR REPLACE FUNCTION public._cup_reconciliation(p_pool_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pool public.cup_pools%ROWTYPE;
  v      JSONB;
BEGIN
  SELECT * INTO v_pool FROM public.cup_pools WHERE id = p_pool_id;
  IF v_pool.payment_model = 'postpaid' THEN
    -- Read-only view of a postpaid year: betting nets + the 071 extras ledger.
    WITH b AS (
      SELECT COALESCE(sum(-net_cents) FILTER (WHERE net_cents < 0), 0) AS requested,
             COALESCE(sum(net_cents)  FILTER (WHERE net_cents > 0), 0) AS paid_out,
             COALESCE(sum(net_cents), 0) AS balance
        FROM public.cup_payouts WHERE pool_id = p_pool_id
    ), x AS (
      SELECT (SELECT COALESCE(sum(qty * unit_price_cents), 0) FROM public.cup_extra_charges  WHERE pool_id = p_pool_id) AS charged,
             (SELECT COALESCE(sum(amount_cents), 0)           FROM public.cup_extra_payments WHERE pool_id = p_pool_id) AS collected,
             (SELECT COALESCE(sum(amount_cents), 0)           FROM public.cup_extra_expenses WHERE pool_id = p_pool_id) AS spent
    )
    SELECT jsonb_build_object(
             'model', 'postpaid', 'year', public._cup_pool_year(p_pool_id), 'status', v_pool.status,
             'betting', jsonb_build_object('collected_cents', b.requested, 'paid_out_cents', b.paid_out,
                                           'balance_cents', b.requested - b.paid_out),
             'extras', jsonb_build_object('charged_cents', x.charged, 'collected_cents', x.collected,
                                          'spent_cents', x.spent, 'residual_cents', x.collected - x.spent,
                                          'outstanding_cents', x.charged - x.collected),
             'remaining_cents', (b.requested - b.paid_out) + (x.collected - x.spent))
      INTO v FROM b, x;
    RETURN v;
  END IF;

  WITH items AS (
    SELECT l.kind, l.label, sum(l.amount_cents) AS cents
      FROM public.cup_entry_lines l JOIN public.cup_entrants e ON e.pool_id = l.pool_id AND e.player_id = l.player_id
     WHERE l.pool_id = p_pool_id AND e.paid_at IS NOT NULL
     GROUP BY l.kind, l.label
  ), adjp AS (
    SELECT a.label, sum(a.amount_cents) AS cents FROM public.cup_entry_adjustments a
     WHERE a.pool_id = p_pool_id AND a.amount_cents > 0 AND a.paid_at IS NOT NULL GROUP BY a.label
  ), pr AS (
    SELECT r.*, s.amount_cents AS sent_cents, s.deduction_cents AS sent_deduction, s.receivable_cents AS sent_receivable,
           COALESCE(s.lines, r.lines) AS eff_lines
      FROM public._cup_prepaid_payout_rows(p_pool_id) r
      LEFT JOIN public.cup_payout_sends s ON s.pool_id = p_pool_id AND s.player_id = r.player_id
  ), pl AS (
    SELECT l ->> 'kind' AS kind, sum((l ->> 'amount_cents')::BIGINT) AS cents
      FROM pr, jsonb_array_elements(pr.eff_lines) l GROUP BY 1
  ), t AS (
    SELECT
      (SELECT COALESCE(sum(cents), 0) FROM items WHERE kind IN ('atrain', 'parimutuel'))  AS bet_in,
      (SELECT COALESCE(sum(cents), 0) FROM items WHERE kind IN ('attending', 'optional')) AS extras_lines,
      (SELECT COALESCE(sum(cents), 0) FROM adjp)                                           AS adj_paid,
      (SELECT COALESCE(sum(cents), 0) FROM pl WHERE kind IN ('parimutuel', 'atrain', 'refund_scratch', 'refund_unplaced', 'refund_atrain')) AS bet_out,
      (SELECT COALESCE(sum(cents), 0) FROM pl WHERE kind IN ('refund_adjustment', 'refund_attending')) AS extras_refunds,
      (SELECT COALESCE(-sum(cents), 0) FROM pl WHERE kind = 'deduction')                   AS deductions,
      (SELECT COALESCE(sum(cents), 0) FROM pl WHERE kind = 'reimbursement')                AS reimbursed,
      (SELECT COALESCE(sum(amount_cents), 0) FROM public.cup_extra_expenses WHERE pool_id = p_pool_id) AS spent,
      (SELECT COALESCE(sum(COALESCE(sent_cents, total_cents)), 0) FROM pr)                 AS paid_out,
      (SELECT COALESCE(sum(sent_cents), 0) FROM pr)                                        AS sent,
      (SELECT COALESCE(sum(COALESCE(sent_receivable, receivable_cents)), 0) FROM pr)       AS receivable
  )
  SELECT jsonb_build_object(
           'model', 'prepaid', 'year', public._cup_pool_year(p_pool_id), 'status', v_pool.status,
           'collected', jsonb_build_object(
              'by_item', COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', kind, 'label', label, 'cents', cents)
                                                    ORDER BY CASE kind WHEN 'atrain' THEN 1 WHEN 'parimutuel' THEN 2
                                                                       WHEN 'attending' THEN 3 ELSE 4 END, label)
                                     FROM items), '[]'::jsonb),
              'adjustments_paid', COALESCE((SELECT jsonb_agg(jsonb_build_object('label', label, 'cents', cents) ORDER BY label) FROM adjp), '[]'::jsonb),
              'deducted_from_payouts_cents', t.deductions,   -- settled inside payouts (paid_out is already net of it)
              'total_cents', t.bet_in + t.extras_lines + t.adj_paid),   -- cash in
           'betting', jsonb_build_object(
              'collected_cents', t.bet_in,
              'paid_out', COALESCE((SELECT jsonb_object_agg(kind, cents) FROM pl
                                     WHERE kind IN ('parimutuel', 'atrain', 'refund_scratch', 'refund_unplaced', 'refund_atrain')), '{}'::jsonb),
              'paid_out_cents', t.bet_out,
              'balance_cents', t.bet_in - t.bet_out),
           'extras', jsonb_build_object(
              'collected_cents', t.extras_lines + t.adj_paid + t.deductions,
              'refunded_cents', t.extras_refunds,
              'spent_cents', t.spent,
              'reimbursed_in_payouts_cents', t.reimbursed,
              'paid_directly_cents', t.spent - t.reimbursed,
              'residual_cents', t.extras_lines + t.adj_paid + t.deductions - t.extras_refunds - t.spent),
           'paid_out', jsonb_build_object('total_cents', t.paid_out, 'sent_cents', t.sent, 'pending_cents', t.paid_out - t.sent),
           'receivables_open_cents', t.receivable,
           'remaining_cents', (t.bet_in + t.extras_lines + t.adj_paid) - t.paid_out - (t.spent - t.reimbursed))
    INTO v FROM t;
  RETURN v;
END;
$$;

-- Group-visible: the frozen snapshot once a prepaid pool settles, otherwise live.
CREATE OR REPLACE FUNCTION public.get_cup_reconciliation(p_pool_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._cup_can_view_pool(p_pool_id) THEN
    RAISE EXCEPTION 'not authorized to view cup pool %', p_pool_id USING ERRCODE = '42501';
  END IF;
  RETURN COALESCE((SELECT snapshot || jsonb_build_object('frozen_at', created_at)
                     FROM public.cup_pool_reconciliation WHERE pool_id = p_pool_id),
                  public._cup_reconciliation(p_pool_id));
END;
$$;

-- Settled = every listed (owed > 0, not self) payout is sent at its current amount.
CREATE OR REPLACE FUNCTION public._cup_prepaid_refresh_settled(p_pool_id UUID)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status TEXT;
  v_done   BOOLEAN;
BEGIN
  SELECT status INTO v_status FROM public.cup_pools WHERE id = p_pool_id;
  SELECT COALESCE(bool_and(s.player_id IS NOT NULL AND s.amount_cents = r.total_cents), true) INTO v_done
    FROM public._cup_prepaid_payout_rows(p_pool_id) r
    LEFT JOIN public.cup_payout_sends s ON s.pool_id = p_pool_id AND s.player_id = r.player_id
   WHERE r.total_cents > 0 AND NOT r.is_self;
  PERFORM set_config('windex.cup_rpc', 'on', true);
  IF v_done AND v_status = 'resolved' THEN
    UPDATE public.cup_pools SET status = 'settled', settled_at = now() WHERE id = p_pool_id;
    v_status := 'settled';
    INSERT INTO public.cup_pool_reconciliation (pool_id, snapshot)
    VALUES (p_pool_id, public._cup_reconciliation(p_pool_id))
    ON CONFLICT (pool_id) DO UPDATE SET snapshot = EXCLUDED.snapshot, created_at = now();
  ELSIF NOT v_done AND v_status = 'settled' THEN
    UPDATE public.cup_pools SET status = 'resolved', settled_at = NULL WHERE id = p_pool_id;
    v_status := 'resolved';
    DELETE FROM public.cup_pool_reconciliation WHERE pool_id = p_pool_id;
  END IF;
  PERFORM set_config('windex.cup_rpc', '', true);
  RETURN v_status;
END;
$$;

-- =============================================================================
-- 4. The player's own entry: total + breakdown + Paid, adjustments, payout.
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_my_cup_entry(p_pool_id UUID)
RETURNS TABLE (player_id TEXT, total_cents BIGINT, lines JSONB, paid_cents BIGINT, paid_on DATE, excluded BOOLEAN,
               adjustments JSONB, payout_lines JSONB, payout_cents BIGINT, payout_sent_on DATE)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_resolved BOOLEAN;
BEGIN
  IF NOT public._cup_is_prepaid(p_pool_id) OR NOT public._cup_can_view_pool(p_pool_id) THEN
    RETURN;
  END IF;
  SELECT status IN ('resolved', 'settled') INTO v_resolved FROM public.cup_pools WHERE id = p_pool_id;
  RETURN QUERY
  SELECT e.player_id,
         (SELECT COALESCE(sum(l.amount_cents), 0)::BIGINT FROM public._cup_entry_lines_eff(p_pool_id) l WHERE l.player_id = e.player_id),
         (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', l.label, 'qty', l.qty, 'amount_cents', l.amount_cents, 'kind', l.kind)
                                    ORDER BY l.sort_order, l.label), '[]'::jsonb)
            FROM public._cup_entry_lines_eff(p_pool_id) l WHERE l.player_id = e.player_id),
         e.paid_cents, e.paid_on, e.excluded_at IS NOT NULL,
         (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', a.label, 'qty', a.qty, 'amount_cents', a.amount_cents,
                                                       'paid_on', a.paid_on) ORDER BY a.created_at), '[]'::jsonb)
            FROM public.cup_entry_adjustments a WHERE a.pool_id = p_pool_id AND a.player_id = e.player_id),
         CASE WHEN v_resolved THEN COALESCE(s.lines, r.lines) END,
         CASE WHEN v_resolved THEN COALESCE(s.amount_cents, r.total_cents) END,
         s.sent_on
    FROM public.cup_entrants e
    LEFT JOIN public._cup_prepaid_payout_rows(p_pool_id) r ON r.player_id = e.player_id
    LEFT JOIN public.cup_payout_sends s ON s.pool_id = p_pool_id AND s.player_id = e.player_id
   WHERE e.pool_id = p_pool_id AND e.player_id IN (SELECT public.get_my_player_ids());
END;
$$;

-- =============================================================================
-- 5. Expenses for a prepaid pool (reimbursement source): list for the treasurer.
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_cup_expenses(p_pool_id UUID)
RETURNS TABLE (id UUID, payee TEXT, payee_player_id TEXT, amount_cents BIGINT, paid_on DATE, purpose TEXT, payout_sent BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  PERFORM public._cup_require_treasurer('get_cup_expenses');
  RETURN QUERY
  SELECT x.id, x.payee, x.payee_player_id, x.amount_cents, x.paid_on, x.purpose,
         EXISTS (SELECT 1 FROM public.cup_payout_sends s WHERE s.pool_id = x.pool_id AND s.player_id = x.payee_player_id)
    FROM public.cup_extra_expenses x WHERE x.pool_id = p_pool_id ORDER BY x.paid_on, x.created_at;
END;
$$;

-- 6. Replaced functions (postpaid bodies verbatim; '075' branches marked)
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
  -- 075: a prepaid pool settles when its payout pass is complete.
  IF public._cup_is_prepaid(p_pool_id) THEN
    RETURN public._cup_prepaid_refresh_settled(p_pool_id);
  END IF;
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
  -- 075: prepaid pools settle through the payout pass (cup_payout_mark_sent).
  IF public._cup_is_prepaid(p_pool_id) THEN
    RAISE EXCEPTION 'cup_set_settlement: a prepaid pool settles through the payout list' USING ERRCODE = '55000';
  END IF;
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
  -- 075: prepaid — refused once any payout has been sent; drops the reconciliation snapshot.
  IF v_pool.payment_model = 'prepaid' THEN
    IF EXISTS (SELECT 1 FROM public.cup_payout_sends WHERE pool_id = p_pool_id) THEN
      RAISE EXCEPTION 'cup_unresolve: payouts already marked sent; unmark them first' USING ERRCODE = '55000';
    END IF;
    DELETE FROM public.cup_pool_reconciliation WHERE pool_id = p_pool_id;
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
  -- 075: prepaid — a reimbursement cannot change a payout that was already sent.
  IF public._cup_is_prepaid(p_pool_id) THEN
    IF EXISTS (SELECT 1 FROM public.cup_payout_sends WHERE pool_id = p_pool_id AND player_id = nullif(p_payee_player_id, '')) THEN
      RAISE EXCEPTION 'cup_extra_expense_add: %''s payout was already sent; unmark it first', p_payee_player_id USING ERRCODE = '55000';
    END IF;
  END IF;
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
  -- 075: prepaid — a reimbursement cannot change a payout that was already sent.
  IF public._cup_is_prepaid((SELECT x.pool_id FROM public.cup_extra_expenses x WHERE x.id = p_expense_id)) THEN
    IF EXISTS (SELECT 1 FROM public.cup_extra_expenses x JOIN public.cup_payout_sends s
                  ON s.pool_id = x.pool_id AND s.player_id = x.payee_player_id WHERE x.id = p_expense_id) THEN
      RAISE EXCEPTION 'cup_extra_expense_delete: the payee''s payout was already sent; unmark it first' USING ERRCODE = '55000';
    END IF;
  END IF;
  DELETE FROM public.cup_extra_expenses WHERE id = p_expense_id RETURNING * INTO v;
  IF v.id IS NULL THEN
    RAISE EXCEPTION 'cup extra expense % not found', p_expense_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM public._cup_audit(v.pool_id, 'extras_expense_delete', v.payee_player_id, '{}',
    jsonb_build_object('expense_id', v.id, 'payee', v.payee, 'amount_cents', v.amount_cents,
                       'paid_on', v.paid_on, 'purpose', v.purpose));
END;
$$;

-- =============================================================================
-- 7. Privileges
-- =============================================================================
REVOKE ALL ON FUNCTION public._cup_prepaid_payout_rows(UUID)        FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_payout_memo(UUID, JSONB, BIGINT) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_reconciliation(UUID)             FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public._cup_prepaid_refresh_settled(UUID)    FROM PUBLIC, anon, authenticated, service_role;
DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.get_cup_payout_list(uuid)',
    'public.cup_payout_mark_sent(uuid, text, bigint, date)',
    'public.cup_payout_unmark_sent(uuid, text, text)',
    'public.get_cup_reconciliation(uuid)',
    'public.get_my_cup_entry(uuid)',
    'public.get_cup_expenses(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
  IF has_function_privilege('authenticated', 'public._cup_prepaid_payout_rows(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cup_reconciliation(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '075: an internal cup function is client-executable';
  END IF;
END $$;
