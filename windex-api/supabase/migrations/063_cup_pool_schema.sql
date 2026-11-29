-- Migration 063: Windex Cup betting (A-Pool + Cup Parimutuel) — schema, guards, RLS.
--
-- One pool per Cup final (one per season). Two products:
--   * A-Pool: each entrant picks the subject player's championship GROSS
--     (whole strokes). Closest absolute difference wins the pot
--     (apool_stake_cents x entrants); ties split equally.
--   * Cup Parimutuel: entrants place unit_cents tickets on finalists; true
--     pari-mutuel payout from the closing snapshot, no takeout.
--
-- ISOLATION: nothing here reads or writes league_scores, season_standings or
-- season_standings_final. The only foreign data read is championship_results
-- (finishing place + gross_score) and, for eligibility, group_members/players.
-- All money is INTEGER cents.
--
-- WRITE PATHS
--   cup_pools, cup_pool_finalists : super admin (treasurer) via RLS; lifecycle
--                                   columns only via the 064/065 functions.
--   everything else               : SECURITY DEFINER functions only (064/065).
--                                   No client role holds INSERT/UPDATE/DELETE.
--
-- GUARD SETTINGS (transaction-local; PostgREST cannot set them — the same
-- assumption migration 058 relies on for windex.season_closure):
--   windex.cup_rpc   = 'on'  lifecycle columns, pick corrections, ticket voids
--   windex.cup_close = 'on'  auto-placed tickets written by close
--   windex.cup_treasurer = 'on'  treasurer corrections: skip the closes_at
--                                time check (status must still be 'open')
-- Never call set_config() on these outside migrations 064/065.
--
-- HISTORICAL POOLS (is_historical = true) may only be created by a
-- non-client session (migration / service role). They skip eligibility, the
-- open-window check and auto-placement. They still obey stake limits.

-- =============================================================================
-- 0. Small helpers
-- =============================================================================

-- Same discriminator as enforce_players_privileged_columns (054/055): the
-- request.jwt.claims role is the only signal that survives SECURITY DEFINER.
CREATE OR REPLACE FUNCTION public._cup_is_client()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '')
         IN ('authenticated', 'anon');
$$;

CREATE OR REPLACE FUNCTION public._cup_flag(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
  SELECT COALESCE(current_setting(p_name, true), '') = 'on';
$$;

-- place_shares: non-empty 1-D array, no NULLs, every share > 0, sum exactly 1.
CREATE OR REPLACE FUNCTION public.cup_place_shares_valid(p NUMERIC[])
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT p IS NOT NULL
     AND array_ndims(p) = 1
     AND cardinality(p) >= 1
     AND NOT (NULL = ANY (p))
     AND (SELECT bool_and(s > 0) AND sum(s) = 1 FROM unnest(p) AS u(s));
$$;

-- Coarse progress state shown to everyone during the window (no amounts):
--   complete      placed >= parimutuel_max_cents
--   deadline_met  placed >= soft_deadline_cents (when one is configured)
--   not_started   otherwise
CREATE OR REPLACE FUNCTION public.cup_progress_milestone(p_placed BIGINT, p_soft INT, p_max INT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
           WHEN p_max IS NOT NULL AND p_placed >= p_max THEN 'complete'
           WHEN p_soft IS NOT NULL AND p_soft > 0 AND p_placed >= p_soft THEN 'deadline_met'
           ELSE 'not_started'
         END;
$$;

-- =============================================================================
-- 1. Tables
-- =============================================================================

CREATE TABLE public.cup_pools (
  id                     UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id               TEXT NOT NULL REFERENCES public.groups(id)  ON DELETE RESTRICT,
  season_id              TEXT NOT NULL UNIQUE REFERENCES public.seasons(id) ON DELETE RESTRICT,
  subject_player_id      TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  status                 TEXT NOT NULL DEFAULT 'draft'
                           CHECK (status IN ('draft', 'open', 'closed', 'resolved', 'settled')),
  is_historical          BOOLEAN NOT NULL DEFAULT false,

  apool_stake_cents      INT NOT NULL DEFAULT 1000 CHECK (apool_stake_cents >= 0),  -- 0 = no A-Pool (e.g. 2023)
  parimutuel_max_cents   INT NOT NULL DEFAULT 5000 CHECK (parimutuel_max_cents > 0),
  unit_cents             INT NOT NULL DEFAULT 100  CHECK (unit_cents > 0),
  min_self_stake_cents   INT NOT NULL DEFAULT 1000 CHECK (min_self_stake_cents >= 0),
  place_shares           NUMERIC[] NOT NULL DEFAULT '{1.0}',

  soft_deadline_at       TIMESTAMPTZ NULL,   -- display only
  soft_deadline_cents    INT NULL,           -- display only
  closes_at              TIMESTAMPTZ NULL,   -- hard close (trigger-enforced); NULL = manual close only

  subject_gross_override INT NULL CHECK (subject_gross_override > 0),
  times_closed           INT NOT NULL DEFAULT 0 CHECK (times_closed >= 0),  -- incremented by close; >0 locks the treasurer out of betting

  opened_at   TIMESTAMPTZ NULL, opened_by   UUID NULL,
  closed_at   TIMESTAMPTZ NULL, closed_by   UUID NULL,
  resolved_at TIMESTAMPTZ NULL, resolved_by UUID NULL,
  settled_at  TIMESTAMPTZ NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),

  CONSTRAINT cup_pools_max_unit      CHECK (parimutuel_max_cents % unit_cents = 0),
  CONSTRAINT cup_pools_min_self      CHECK (min_self_stake_cents % unit_cents = 0
                                            AND min_self_stake_cents <= parimutuel_max_cents),
  CONSTRAINT cup_pools_soft_deadline CHECK (soft_deadline_cents IS NULL
                                            OR soft_deadline_cents BETWEEN 0 AND parimutuel_max_cents),
  CONSTRAINT cup_pools_place_shares  CHECK (public.cup_place_shares_valid(place_shares))
);

COMMENT ON TABLE public.cup_pools IS
  'One Windex Cup betting pool per season (A-Pool + Cup Parimutuel). Integer cents. Never reads/writes the points ledger.';
COMMENT ON COLUMN public.cup_pools.subject_gross_override IS
  'Interim treasurer entry of the subject''s championship GROSS. Used only when championship_results.gross_score for (season_id, subject_player_id) is NULL.';
COMMENT ON COLUMN public.cup_pools.place_shares IS
  'Share of the parimutuel pool paid to each finishing place; sums to exactly 1. Default {1.0} = winner-take-all.';

CREATE TABLE public.cup_pool_finalists (
  pool_id      UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id    TEXT NOT NULL REFERENCES public.players(id)   ON DELETE RESTRICT,
  is_attending BOOLEAN NOT NULL DEFAULT false,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (pool_id, player_id)
);

CREATE TABLE public.cup_entries (
  pool_id    UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id  TEXT NOT NULL REFERENCES public.players(id)   ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by UUID NULL,
  PRIMARY KEY (pool_id, player_id)
);
COMMENT ON TABLE public.cup_entries IS
  'A bettor''s entry; created on their first A-Pool pick or parimutuel ticket. Append-only.';

CREATE TABLE public.cup_apool_picks (
  pool_id         UUID NOT NULL,
  player_id       TEXT NOT NULL,
  predicted_gross INT  NOT NULL CHECK (predicted_gross BETWEEN 1 AND 300),
  is_proxy        BOOLEAN NOT NULL DEFAULT false,   -- submitted by the treasurer on the entrant's behalf
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by      UUID NULL,
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (pool_id, player_id),
  FOREIGN KEY (pool_id, player_id) REFERENCES public.cup_entries(pool_id, player_id) ON DELETE CASCADE
);

CREATE TABLE public.cup_tickets (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id            UUID NOT NULL,
  bettor_player_id   TEXT NOT NULL,
  finalist_player_id TEXT NOT NULL,
  amount_cents       INT  NOT NULL,
  is_auto            BOOLEAN NOT NULL DEFAULT false,  -- system ticket: unplaced finalist balance put on self at close
  correction_of      UUID NULL UNIQUE REFERENCES public.cup_tickets(id) ON DELETE RESTRICT,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by         UUID NULL,
  FOREIGN KEY (pool_id, bettor_player_id)   REFERENCES public.cup_entries(pool_id, player_id)        ON DELETE CASCADE,
  FOREIGN KEY (pool_id, finalist_player_id) REFERENCES public.cup_pool_finalists(pool_id, player_id) ON DELETE RESTRICT,
  CONSTRAINT cup_tickets_sign CHECK (
    (correction_of IS NULL     AND amount_cents > 0) OR
    (correction_of IS NOT NULL AND amount_cents < 0 AND NOT is_auto)
  ),
  CONSTRAINT cup_tickets_auto_self CHECK (NOT is_auto OR finalist_player_id = bettor_player_id)
);
CREATE INDEX idx_cup_tickets_pool_bettor   ON public.cup_tickets (pool_id, bettor_player_id);
CREATE INDEX idx_cup_tickets_pool_finalist ON public.cup_tickets (pool_id, finalist_player_id);
COMMENT ON TABLE public.cup_tickets IS
  'Append-only parimutuel tickets. No odds stored. A correction is a compensating negative row (correction_of) written by the treasurer path; rows are never updated or deleted.';

-- Live, public-to-the-group aggregates (Realtime). Bettors cannot read other
-- bettors'' tickets during the window, so postgres_changes on cup_tickets would
-- deliver nothing to them; these tables are what the tote board subscribes to.
CREATE TABLE public.cup_tote_totals (
  pool_id            UUID NOT NULL,
  finalist_player_id TEXT NOT NULL,
  total_cents        BIGINT NOT NULL DEFAULT 0,
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (pool_id, finalist_player_id),
  FOREIGN KEY (pool_id, finalist_player_id) REFERENCES public.cup_pool_finalists(pool_id, player_id) ON DELETE CASCADE
);

CREATE TABLE public.cup_entry_progress (
  pool_id        UUID NOT NULL,
  player_id      TEXT NOT NULL,
  milestone      TEXT NOT NULL DEFAULT 'not_started'
                   CHECK (milestone IN ('not_started', 'deadline_met', 'complete')),
  has_apool_pick BOOLEAN NOT NULL DEFAULT false,
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (pool_id, player_id),
  FOREIGN KEY (pool_id, player_id) REFERENCES public.cup_entries(pool_id, player_id) ON DELETE CASCADE
);
COMMENT ON TABLE public.cup_entry_progress IS
  'Coarse per-bettor progress state (not_started / deadline_met / complete) + whether an A-Pool pick exists. Never exact amounts, never unplaced balances. Row updated only on a state change.';

-- Closing snapshot (mirrors season_standings_final: written only by close,
-- deleted only by reopen; payouts are computed exclusively from these rows).
CREATE TABLE public.cup_close_stakes (
  pool_id            UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  bettor_player_id   TEXT NOT NULL,
  finalist_player_id TEXT NOT NULL,
  amount_cents       BIGINT NOT NULL CHECK (amount_cents > 0),
  PRIMARY KEY (pool_id, bettor_player_id, finalist_player_id)
);

CREATE TABLE public.cup_close_entries (
  pool_id            UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id          TEXT NOT NULL,
  is_finalist        BOOLEAN NOT NULL,
  has_apool_pick     BOOLEAN NOT NULL,
  predicted_gross    INT NULL,
  parimutuel_cents   BIGINT NOT NULL CHECK (parimutuel_cents >= 0),
  auto_placed_cents  BIGINT NOT NULL DEFAULT 0 CHECK (auto_placed_cents >= 0),
  apool_owed_cents   BIGINT NOT NULL CHECK (apool_owed_cents >= 0),
  owed_cents         BIGINT NOT NULL CHECK (owed_cents >= 0),
  PRIMARY KEY (pool_id, player_id),
  CHECK (has_apool_pick = (predicted_gross IS NOT NULL))
);

CREATE TABLE public.cup_close_odds (
  pool_id            UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  finalist_player_id TEXT NOT NULL,
  total_cents        BIGINT NOT NULL CHECK (total_cents >= 0),
  pool_total_cents   BIGINT NOT NULL CHECK (pool_total_cents >= 0),
  implied_pct        NUMERIC NULL,   -- total / pool * 100; NULL when pool is empty
  odds_to_one        NUMERIC NULL,   -- (pool - total) / total; NULL when unbacked
  PRIMARY KEY (pool_id, finalist_player_id)
);

-- Resolution (written only by resolve, deleted only by unresolve).
CREATE TABLE public.cup_payouts (
  pool_id                 UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  player_id               TEXT NOT NULL,
  apool_payout_cents      BIGINT NOT NULL CHECK (apool_payout_cents >= 0),
  parimutuel_payout_cents BIGINT NOT NULL CHECK (parimutuel_payout_cents >= 0),
  owed_cents              BIGINT NOT NULL CHECK (owed_cents >= 0),
  net_cents               BIGINT NOT NULL,
  is_apool_winner         BOOLEAN NOT NULL DEFAULT false,
  settlement_status       TEXT NOT NULL DEFAULT 'pending' CHECK (settlement_status IN ('pending', 'done')),
  done_at                 TIMESTAMPTZ NULL,
  done_by                 UUID NULL,
  done_auto               BOOLEAN NOT NULL DEFAULT false,  -- marked done by resolve (net 0, or the treasurer's own row)
  PRIMARY KEY (pool_id, player_id),
  CHECK (net_cents = apool_payout_cents + parimutuel_payout_cents - owed_cents),
  CHECK ((settlement_status = 'done') = (done_at IS NOT NULL))
);

CREATE TABLE public.cup_pool_results (
  pool_id               UUID PRIMARY KEY REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  pool_total_cents      BIGINT NOT NULL,
  apool_pot_cents       BIGINT NOT NULL,
  actual_gross          NUMERIC(5,1) NULL,
  gross_source          TEXT NULL CHECK (gross_source IN ('championship_results', 'override')),
  apool_margin          NUMERIC(5,1) NULL,
  apool_winner_ids      TEXT[] NOT NULL DEFAULT '{}',
  cup_winners           JSONB NOT NULL DEFAULT '[]',   -- [{player_id, total_cents, odds_to_one}]
  favorite_ids          TEXT[] NOT NULL DEFAULT '{}',  -- most money at close
  longest_shot_ids      TEXT[] NOT NULL DEFAULT '{}',  -- least money among backed finalists
  best_bettor_ids       TEXT[] NOT NULL DEFAULT '{}',
  best_bettor_net_cents BIGINT NULL,
  finishing_order       JSONB NOT NULL DEFAULT '[]',   -- [{player_id, place}] as used for payout
  resolved_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.cup_pool_audit (
  id               BIGSERIAL PRIMARY KEY,
  pool_id          UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  actor            UUID NULL,
  action           TEXT NOT NULL,
  target_player_id TEXT NULL,
  details          JSONB NOT NULL DEFAULT '{}'    -- public to the pool's group, live: ticket id only
                     CHECK (details - 'ticket_id' = '{}'::jsonb),
  sealed_details   JSONB NOT NULL DEFAULT '{}',   -- reason, amounts, pick values, counts:
                                                  -- no client column grant; get_cup_audit() reveals after close
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.cup_pool_audit IS
  'Every treasurer action on a cup pool. Visible live to the pool''s group (treasurer integrity). Public columns: action, target_player_id, details (ticket id only). sealed_details carries the free-text reason, amounts, pick values and counts, readable only via get_cup_audit() once the pool is closed.';
CREATE INDEX idx_cup_pool_audit_pool ON public.cup_pool_audit (pool_id, created_at);

-- =============================================================================
-- 2. Guard triggers
-- =============================================================================

-- 2a. cup_pools: season/group match, lifecycle columns RPC-only, config frozen
--     once the pool leaves draft, historical flag only from non-client sessions.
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

CREATE TRIGGER cup_pools_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_pools
  FOR EACH ROW EXECUTE FUNCTION public.cup_pools_guard();

-- 2b. cup_pool_finalists: set is fixed once open; only is_attending moves, until close.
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
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF NEW.pool_id IS DISTINCT FROM OLD.pool_id OR NEW.player_id IS DISTINCT FROM OLD.player_id THEN
    RAISE EXCEPTION 'cup_pool_finalists: only is_attending may change' USING ERRCODE = '42501';
  END IF;
  IF v_pool.status NOT IN ('draft', 'open') AND NEW.is_attending IS DISTINCT FROM OLD.is_attending THEN
    RAISE EXCEPTION 'cup_pool_finalists: attendance is frozen after close' USING ERRCODE = '55000';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER cup_pool_finalists_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_pool_finalists
  FOR EACH ROW EXECUTE FUNCTION public.cup_pool_finalists_guard();

-- 2c. Hard-close / open-window check shared by entries, picks and tickets.
CREATE OR REPLACE FUNCTION public._cup_assert_window(p_pool public.cup_pools)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_pool.is_historical AND NOT public._cup_is_client() THEN
    RETURN;                                   -- historical backfill
  END IF;
  IF public._cup_flag('windex.cup_close') THEN
    RETURN;                                   -- close() writing auto tickets
  END IF;
  IF p_pool.status <> 'open' THEN
    RAISE EXCEPTION 'cup pool % is not open (status %)', p_pool.id, p_pool.status
      USING ERRCODE = '55000';
  END IF;
  -- Treasurer corrections skip only the time check; the status check above still applies.
  IF p_pool.closes_at IS NOT NULL AND now() >= p_pool.closes_at
     AND NOT public._cup_flag('windex.cup_treasurer') THEN
    RAISE EXCEPTION 'cup pool % closed at %', p_pool.id, p_pool.closes_at
      USING ERRCODE = '55000';
  END IF;
END;
$$;

-- 2d. cup_entries: eligibility (current group member) + window; append-only.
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
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER cup_entries_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entries
  FOR EACH ROW EXECUTE FUNCTION public.cup_entries_guard();

-- 2e. cup_apool_picks: window on INSERT/UPDATE; UPDATE only via the audited
--     correction path; never DELETE.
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
  PERFORM public._cup_assert_window(v_pool);
  RETURN NEW;
END;
$$;

CREATE TRIGGER cup_apool_picks_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_apool_picks
  FOR EACH ROW EXECUTE FUNCTION public.cup_apool_picks_guard();

-- 2f. cup_tickets: append-only; window; unit multiple; stake limits; auto and
--     correction rows only from their system paths.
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
                            WHERE pool_id = NEW.pool_id AND player_id = NEW.bettor_player_id);
  IF v_is_finalist AND NEW.finalist_player_id <> NEW.bettor_player_id
     AND v_on_others + NEW.amount_cents > v_pool.parimutuel_max_cents - v_pool.min_self_stake_cents THEN
    RAISE EXCEPTION 'cup_tickets: a finalist may stake at most % cents on other finalists (% already)',
      v_pool.parimutuel_max_cents - v_pool.min_self_stake_cents, v_on_others USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER cup_tickets_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_tickets
  FOR EACH ROW EXECUTE FUNCTION public.cup_tickets_guard();

-- 2g. Read-only-to-clients tables: block every client write outright (the
--     REVOKEs below are the primary guard; this fails loudly if a grant ever
--     creeps back via the default ACL).
CREATE OR REPLACE FUNCTION public.cup_system_table_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public._cup_is_client() AND current_user IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION '% is written only by the cup pool functions', TG_TABLE_NAME USING ERRCODE = '42501';
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE TRIGGER cup_close_stakes_guard_trg   BEFORE INSERT OR UPDATE OR DELETE ON public.cup_close_stakes   FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_close_entries_guard_trg  BEFORE INSERT OR UPDATE OR DELETE ON public.cup_close_entries  FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_close_odds_guard_trg     BEFORE INSERT OR UPDATE OR DELETE ON public.cup_close_odds     FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_payouts_guard_trg        BEFORE INSERT OR UPDATE OR DELETE ON public.cup_payouts        FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_pool_results_guard_trg   BEFORE INSERT OR UPDATE OR DELETE ON public.cup_pool_results   FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_tote_totals_guard_trg    BEFORE INSERT OR UPDATE OR DELETE ON public.cup_tote_totals    FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_entry_progress_guard_trg BEFORE INSERT OR UPDATE OR DELETE ON public.cup_entry_progress FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();
CREATE TRIGGER cup_pool_audit_guard_trg     BEFORE INSERT OR UPDATE OR DELETE ON public.cup_pool_audit     FOR EACH ROW EXECUTE FUNCTION public.cup_system_table_guard();

-- =============================================================================
-- 3. Live aggregate maintenance (tote board + progress)
-- =============================================================================

CREATE OR REPLACE FUNCTION public.cup_entries_after_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO public.cup_entry_progress (pool_id, player_id) VALUES (NEW.pool_id, NEW.player_id)
  ON CONFLICT DO NOTHING;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cup_entries_after_insert_trg
  AFTER INSERT ON public.cup_entries FOR EACH ROW EXECUTE FUNCTION public.cup_entries_after_insert();

CREATE OR REPLACE FUNCTION public.cup_apool_picks_after_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.cup_entry_progress
     SET has_apool_pick = true, updated_at = now()
   WHERE pool_id = NEW.pool_id AND player_id = NEW.player_id AND NOT has_apool_pick;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cup_apool_picks_after_insert_trg
  AFTER INSERT ON public.cup_apool_picks FOR EACH ROW EXECUTE FUNCTION public.cup_apool_picks_after_insert();

CREATE OR REPLACE FUNCTION public.cup_tickets_after_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_max    INT;
  v_soft   INT;
  v_placed BIGINT;
  v_state  TEXT;
BEGIN
  INSERT INTO public.cup_tote_totals AS t (pool_id, finalist_player_id, total_cents)
  VALUES (NEW.pool_id, NEW.finalist_player_id, NEW.amount_cents)
  ON CONFLICT (pool_id, finalist_player_id)
  DO UPDATE SET total_cents = t.total_cents + EXCLUDED.total_cents, updated_at = now();

  SELECT parimutuel_max_cents, soft_deadline_cents INTO v_max, v_soft FROM public.cup_pools WHERE id = NEW.pool_id;
  SELECT COALESCE(sum(amount_cents), 0) INTO v_placed
    FROM public.cup_tickets WHERE pool_id = NEW.pool_id AND bettor_player_id = NEW.bettor_player_id;
  v_state := public.cup_progress_milestone(v_placed, v_soft, v_max);

  -- Only touch the row when the state changes, so Realtime emits no event
  -- for moves within a state.
  UPDATE public.cup_entry_progress
     SET milestone = v_state, updated_at = now()
   WHERE pool_id = NEW.pool_id AND player_id = NEW.bettor_player_id
     AND milestone <> v_state;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cup_tickets_after_insert_trg
  AFTER INSERT ON public.cup_tickets FOR EACH ROW EXECUTE FUNCTION public.cup_tickets_after_insert();

-- =============================================================================
-- 4. RLS
-- =============================================================================

CREATE OR REPLACE FUNCTION public._cup_can_view_pool(p_pool_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.am_i_super_admin()
      OR EXISTS (SELECT 1 FROM public.cup_pools cp
                  WHERE cp.id = p_pool_id AND public.am_i_group_member(cp.group_id));
$$;

CREATE OR REPLACE FUNCTION public._cup_pool_revealed(p_pool_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.cup_pools cp
                  WHERE cp.id = p_pool_id AND cp.status IN ('closed', 'resolved', 'settled'));
$$;

ALTER TABLE public.cup_pools          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_pool_finalists ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entries        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_apool_picks    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_tickets        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_tote_totals    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_entry_progress ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_close_stakes   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_close_entries  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_close_odds     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_payouts        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_pool_results   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cup_pool_audit     ENABLE ROW LEVEL SECURITY;

-- Pools / finalists: visible to the pool's group (and super admins); written by super admins.
CREATE POLICY cup_pools_select ON public.cup_pools FOR SELECT TO authenticated
  USING (public.am_i_super_admin() OR public.am_i_group_member(group_id));
CREATE POLICY cup_pools_insert ON public.cup_pools FOR INSERT TO authenticated
  WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pools_update ON public.cup_pools FOR UPDATE TO authenticated
  USING (public.am_i_super_admin()) WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pools_delete ON public.cup_pools FOR DELETE TO authenticated
  USING (public.am_i_super_admin());

CREATE POLICY cup_pool_finalists_select ON public.cup_pool_finalists FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_pool_finalists_insert ON public.cup_pool_finalists FOR INSERT TO authenticated
  WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pool_finalists_update ON public.cup_pool_finalists FOR UPDATE TO authenticated
  USING (public.am_i_super_admin()) WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pool_finalists_delete ON public.cup_pool_finalists FOR DELETE TO authenticated
  USING (public.am_i_super_admin());

-- Who has entered is public to the group; what they picked/placed is not, until close.
CREATE POLICY cup_entries_select ON public.cup_entries FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));

-- No super-admin carve-out: the treasurer reads a bettor's rows before close only
-- through the audited cup_treasurer_view_bettor() (064).
CREATE POLICY cup_apool_picks_select ON public.cup_apool_picks FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids())
         OR (public._cup_pool_revealed(pool_id) AND public._cup_can_view_pool(pool_id)));

CREATE POLICY cup_tickets_select ON public.cup_tickets FOR SELECT TO authenticated
  USING (bettor_player_id IN (SELECT public.get_my_player_ids())
         OR (public._cup_pool_revealed(pool_id) AND public._cup_can_view_pool(pool_id)));

CREATE POLICY cup_tote_totals_select ON public.cup_tote_totals FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_entry_progress_select ON public.cup_entry_progress FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));

CREATE POLICY cup_close_stakes_select ON public.cup_close_stakes FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_close_entries_select ON public.cup_close_entries FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_close_odds_select ON public.cup_close_odds FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));

-- Players see their own results; the treasurer sees everyone's.
CREATE POLICY cup_payouts_select ON public.cup_payouts FOR SELECT TO authenticated
  USING (player_id IN (SELECT public.get_my_player_ids()) OR public.am_i_super_admin());
CREATE POLICY cup_pool_results_select ON public.cup_pool_results FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
-- Treasurer integrity: the audit trail is live and visible to the whole group.
CREATE POLICY cup_pool_audit_select ON public.cup_pool_audit FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));

-- =============================================================================
-- 5. Grants (Supabase's default ACL grants ALL to anon + authenticated; undo it)
-- =============================================================================
DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cup_pools','cup_pool_finalists','cup_entries','cup_apool_picks','cup_tickets',
                           'cup_tote_totals','cup_entry_progress','cup_close_stakes','cup_close_entries',
                           'cup_close_odds','cup_payouts','cup_pool_results','cup_pool_audit'] LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
  END LOOP;
END $$;
GRANT INSERT, UPDATE, DELETE ON public.cup_pools, public.cup_pool_finalists TO authenticated;
-- cup_pool_audit: column grant without sealed_details (clients must name columns; select=* is refused).
REVOKE SELECT ON public.cup_pool_audit FROM authenticated;
GRANT SELECT (id, pool_id, actor, action, target_player_id, details, created_at)
  ON public.cup_pool_audit TO authenticated;
REVOKE ALL ON SEQUENCE public.cup_pool_audit_id_seq FROM PUBLIC, anon, authenticated, service_role;

-- Helper / trigger functions are not client-callable.
-- These three are called from invoker-rights guard triggers on cup_pools /
-- cup_pool_finalists, which the treasurer writes directly as `authenticated`,
-- so authenticated keeps EXECUTE. They only read settings / raise.
REVOKE ALL ON FUNCTION public._cup_is_client()                         FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public._cup_flag(TEXT)                          FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public._cup_assert_window(public.cup_pools)     FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._cup_is_client(), public._cup_flag(TEXT),
                          public._cup_assert_window(public.cup_pools) TO authenticated;
REVOKE ALL ON FUNCTION public.cup_pools_guard()                        FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_pool_finalists_guard()               FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_entries_guard()                      FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_apool_picks_guard()                  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_tickets_guard()                      FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_system_table_guard()                 FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_entries_after_insert()               FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_apool_picks_after_insert()           FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cup_tickets_after_insert()               FROM PUBLIC, anon, authenticated;
-- RLS helpers must stay executable by authenticated (policies call them as the caller).
REVOKE ALL ON FUNCTION public._cup_can_view_pool(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public._cup_pool_revealed(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._cup_can_view_pool(UUID), public._cup_pool_revealed(UUID) TO authenticated;

-- =============================================================================
-- 6. Realtime: the tote board subscribes to the aggregates, never to tickets.
-- =============================================================================
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'cup_tote_totals') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.cup_tote_totals;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'cup_entry_progress') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.cup_entry_progress;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'cup_pools') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.cup_pools;
  END IF;
END $$;

-- =============================================================================
-- 7. Verify
-- =============================================================================
DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cup_entries','cup_apool_picks','cup_tickets','cup_tote_totals','cup_entry_progress',
                           'cup_close_stakes','cup_close_entries','cup_close_odds','cup_payouts',
                           'cup_pool_results','cup_pool_audit'] LOOP
    IF has_table_privilege('authenticated', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_table_privilege('anon', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION '063: a client role holds a write (or anon any) privilege on %', t;
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION '063: RLS not enabled on %', t;
    END IF;
  END LOOP;
  IF NOT public.cup_place_shares_valid('{1.0}') OR public.cup_place_shares_valid('{0.5,0.4}')
     OR public.cup_place_shares_valid('{1.0,0}') THEN
    RAISE EXCEPTION '063: cup_place_shares_valid misbehaves';
  END IF;
END $$;
