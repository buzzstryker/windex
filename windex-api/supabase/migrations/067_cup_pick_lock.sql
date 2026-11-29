-- Migration 067: Windex Cup betting — ATrain Pool (A-Pool) picks are final on
-- first submit.
--
-- cup_submit_pick becomes insert-only. A bettor's second submit is refused with
-- 'Your ATrain Pool pick is locked.' The only way to change a pick is the
-- treasurer correction path, cup_correct_pick (reason required, audited,
-- self-dealing block), which is unchanged.
--
-- Ordering: the INSERT runs first with ON CONFLICT DO NOTHING, so the BEFORE
-- INSERT guard (cup_apool_picks_guard: no A-Pool / A-Pool void / closed window)
-- still fires and keeps its error precedence; only a pick that would otherwise
-- have been accepted is reported as locked. CREATE OR REPLACE keeps the 064
-- grants (authenticated EXECUTE).

CREATE OR REPLACE FUNCTION public.cup_submit_pick(p_pool_id UUID, p_player_id TEXT, p_predicted_gross INT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rows INT;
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

  -- Insert-only: one pick per entrant, final once submitted.
  PERFORM set_config('windex.cup_rpc', 'on', true);
  INSERT INTO public.cup_apool_picks (pool_id, player_id, predicted_gross, created_by)
  VALUES (p_pool_id, p_player_id, p_predicted_gross, auth.uid())
  ON CONFLICT (pool_id, player_id) DO NOTHING;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  PERFORM set_config('windex.cup_rpc', '', true);

  IF v_rows = 0 THEN
    RAISE EXCEPTION 'Your ATrain Pool pick is locked.' USING ERRCODE = '55000';
  END IF;
END;
$$;
