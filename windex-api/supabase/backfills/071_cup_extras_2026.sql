-- Backfill for migration 071: Windex Cup 2026 extras (first data set).
-- Run ONCE, after 071 is applied, as the database owner (not through the app):
--   npx supabase db query --remote -f supabase/backfills/071_cup_extras_2026.sql
-- One transaction (DO block): any failed assertion rolls the whole thing back.
-- Refuses to run if the pool already has any extras rows.
--
-- Attendees (11) = every 2026 betting participant except Bübes, resolved by
-- display name among the pool's cup_payouts rows (each must match exactly one).
-- Buzz is charged like everyone else, then credited by a $40 self-payment
-- ("treasurer self") so his balance is 0 and Outstanding counts only others.
-- Alan Miller = ATrain (bqlxMT63OrpmLySa7nix): the $160 pizza/beer expense is
-- linked to him; his own $140 extras balance is NOT offset.
-- Venmo requests already sent 2026-12-10 are recorded so the app never prompts
-- a duplicate: X 140, ATrain 140, Colm / Rosie / Dietz / Pat 40.
--
-- Expected after: charged 74000 · collected 30000 · outstanding 44000
--   (X 14000, ATrain 14000, Colm / Rosie / Dietz / Pat 4000 each) · spent 86000
--   · treasurer out of pocket 56000 now, 12000 once all paid · 6 open requests
--   dated 2026-12-10, each equal to that player's open balance.

DO $$
DECLARE
  v_pool   CONSTANT UUID := 'a802b5a6-30f5-4487-8e81-6bc3815a130e';
  v_names  CONSTANT TEXT[] := ARRAY['X','Colm','Cal','Pat','ATrain','FJ','Dietz','Dr.','BK','Rosie','Buzz'];
  v_ids    TEXT[];
  v_left   TEXT[];
  v_kit    UUID;
  v_hc     UUID;
  v_charged BIGINT; v_collected BIGINT; v_spent BIGINT; v_out BIGINT;
  n        INT;
  bad      TEXT;
BEGIN
  IF EXISTS (SELECT 1 FROM public.cup_extra_items    WHERE pool_id = v_pool)
  OR EXISTS (SELECT 1 FROM public.cup_extra_charges  WHERE pool_id = v_pool)
  OR EXISTS (SELECT 1 FROM public.cup_extra_payments WHERE pool_id = v_pool)
  OR EXISTS (SELECT 1 FROM public.cup_extra_expenses WHERE pool_id = v_pool)
  OR EXISTS (SELECT 1 FROM public.cup_extra_requests WHERE pool_id = v_pool) THEN
    RAISE EXCEPTION 'backfill 071: pool already has extras rows — not re-running';
  END IF;

  -- Resolve the 11 attendees.
  SELECT string_agg(nm || ' (' || cnt || ' matches)', ', ') INTO bad
    FROM (SELECT nm, count(c.player_id) cnt
            FROM unnest(v_names) nm
            LEFT JOIN public.players p ON p.display_name = nm
            LEFT JOIN public.cup_payouts c ON c.player_id = p.id AND c.pool_id = v_pool
           GROUP BY nm) s
   WHERE cnt <> 1;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'backfill 071: attendee names not matched exactly once: %', bad;
  END IF;
  SELECT array_agg(c.player_id ORDER BY p.display_name) INTO v_ids
    FROM public.cup_payouts c JOIN public.players p ON p.id = c.player_id
   WHERE c.pool_id = v_pool AND p.display_name = ANY(v_names);
  IF cardinality(v_ids) <> 11 THEN
    RAISE EXCEPTION 'backfill 071: expected 11 attendees, got %', cardinality(v_ids);
  END IF;
  -- The only bettor left out must be Bübes.
  SELECT array_agg(p.display_name) INTO v_left
    FROM public.cup_payouts c JOIN public.players p ON p.id = c.player_id
   WHERE c.pool_id = v_pool AND NOT (c.player_id = ANY(v_ids));
  IF v_left IS DISTINCT FROM ARRAY['Bübes'] THEN
    RAISE EXCEPTION 'backfill 071: expected only Bübes absent, got %', v_left;
  END IF;

  -- Items.
  INSERT INTO public.cup_extra_items (pool_id, name, price_cents, required_for_attending, sort_order)
  VALUES (v_pool, 'Hat + pizza + beer', 4000, true, 1) RETURNING id INTO v_kit;
  INSERT INTO public.cup_extra_items (pool_id, name, price_cents, required_for_attending, sort_order)
  VALUES (v_pool, 'Head cover', 10000, false, 2) RETURNING id INTO v_hc;

  -- Charges: the bundle for all 11; head covers for FJ, X, ATrain.
  INSERT INTO public.cup_extra_charges (pool_id, player_id, item_id, qty, unit_price_cents)
  SELECT v_pool, pid, v_kit, 1, 4000 FROM unnest(v_ids) pid;
  INSERT INTO public.cup_extra_charges (pool_id, player_id, item_id, qty, unit_price_cents)
  SELECT v_pool, c.player_id, v_hc, 1, 10000
    FROM public.cup_payouts c JOIN public.players p ON p.id = c.player_id
   WHERE c.pool_id = v_pool AND p.display_name IN ('FJ', 'X', 'ATrain');
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 3 THEN RAISE EXCEPTION 'backfill 071: expected 3 head covers, got %', n; END IF;

  -- Payments received.
  INSERT INTO public.cup_extra_payments (pool_id, player_id, amount_cents, paid_on, note)
  SELECT v_pool, c.player_id, x.amt, x.d, x.note
    FROM (VALUES ('FJ',    14000, DATE '2026-12-05', 'Venmo'),
                 ('Cal',    4000, DATE '2026-12-05', 'Venmo'),
                 ('Dr.',    4000, DATE '2026-12-06', 'Venmo'),
                 ('BK',     4000, DATE '2026-12-06', 'Venmo'),
                 ('Buzz',   4000, DATE '2026-12-06', 'treasurer self')) AS x(nm, amt, d, note)
    JOIN public.players p ON p.display_name = x.nm
    JOIN public.cup_payouts c ON c.player_id = p.id AND c.pool_id = v_pool;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 5 THEN RAISE EXCEPTION 'backfill 071: expected 5 payments, got %', n; END IF;

  -- Expenses paid out.
  INSERT INTO public.cup_extra_expenses (pool_id, payee, payee_player_id, amount_cents, paid_on, purpose) VALUES
    (v_pool, 'Super Photo Gear', NULL,                   70000, DATE '2026-12-04', 'Hats + head covers'),
    (v_pool, 'Alan Miller',      'bqlxMT63OrpmLySa7nix', 16000, DATE '2026-12-06', 'Pizza + beer');

  -- Venmo requests already sent.
  INSERT INTO public.cup_extra_requests (pool_id, player_id, amount_cents, requested_on, note)
  SELECT v_pool, c.player_id, x.amt, DATE '2026-12-10', 'Venmo request'
    FROM (VALUES ('X', 14000), ('ATrain', 14000), ('Colm', 4000),
                 ('Rosie', 4000), ('Dietz', 4000), ('Pat', 4000)) AS x(nm, amt)
    JOIN public.players p ON p.display_name = x.nm
    JOIN public.cup_payouts c ON c.player_id = p.id AND c.pool_id = v_pool;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 6 THEN RAISE EXCEPTION 'backfill 071: expected 6 requests, got %', n; END IF;

  -- Assert the expected totals.
  SELECT COALESCE(sum(qty * unit_price_cents), 0) INTO v_charged   FROM public.cup_extra_charges  WHERE pool_id = v_pool;
  SELECT COALESCE(sum(amount_cents), 0)           INTO v_collected FROM public.cup_extra_payments WHERE pool_id = v_pool;
  SELECT COALESCE(sum(amount_cents), 0)           INTO v_spent     FROM public.cup_extra_expenses WHERE pool_id = v_pool;
  v_out := v_charged - v_collected;
  IF (v_charged, v_collected, v_spent, v_out) IS DISTINCT FROM (74000::BIGINT, 30000::BIGINT, 86000::BIGINT, 44000::BIGINT) THEN
    RAISE EXCEPTION 'backfill 071: totals off — charged % collected % spent % outstanding %',
      v_charged, v_collected, v_spent, v_out;
  END IF;

  -- Per-player open balances must be exactly X 140, ATrain 140, Colm/Rosie/Dietz/Pat 40.
  SELECT string_agg(nm || '=' || bal, ', ' ORDER BY nm) INTO bad FROM (
    SELECT p.display_name nm,
           COALESCE((SELECT sum(qty * unit_price_cents) FROM public.cup_extra_charges  WHERE pool_id = v_pool AND player_id = p.id), 0)
         - COALESCE((SELECT sum(amount_cents)           FROM public.cup_extra_payments WHERE pool_id = v_pool AND player_id = p.id), 0) bal
      FROM public.players p WHERE p.id = ANY(v_ids)) b
   WHERE bal <> 0;
  IF bad IS DISTINCT FROM 'ATrain=14000, Colm=4000, Dietz=4000, Pat=4000, Rosie=4000, X=14000' THEN
    RAISE EXCEPTION 'backfill 071: open balances off — %', bad;
  END IF;

  -- Exactly 6 open requests (after the last payment), each equal to its open balance,
  -- and every open balance has one.
  SELECT string_agg(COALESCE(display_name, player_id) || ': balance ' || balance_cents
                    || ' request ' || COALESCE(last_request_cents::TEXT, '-')
                    || ' open ' || COALESCE(request_open::TEXT, '-'), '; ') INTO bad
    FROM public._cup_extras_ledger_rows(v_pool)
   WHERE (balance_cents <> 0) IS DISTINCT FROM COALESCE(request_open, false)
      OR (request_open AND (last_request_cents <> balance_cents OR last_request_on <> DATE '2026-12-10'));
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'backfill 071: requests do not match open balances — %', bad;
  END IF;
  SELECT count(*) INTO n FROM public._cup_extras_ledger_rows(v_pool) WHERE request_open;
  IF n <> 6 THEN RAISE EXCEPTION 'backfill 071: expected 6 open requests, got %', n; END IF;

  INSERT INTO public.cup_pool_audit (pool_id, actor, action, target_player_id, details, sealed_details)
  VALUES (v_pool, NULL, 'extras_backfill', NULL, '{}',
          jsonb_build_object('charged_cents', v_charged, 'collected_cents', v_collected, 'spent_cents', v_spent,
                             'requests', 6));

  RAISE NOTICE 'backfill 071 OK: charged % · collected % · outstanding % · spent % · out of pocket % now / % when all paid',
    v_charged, v_collected, v_out, v_spent, v_spent - v_collected, v_spent - v_charged;
END $$;
