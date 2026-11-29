-- Local test harness only. NOT a migration.
--
-- Recreates just enough of the production database (as of migration 062) for
-- migrations 063-065 to apply and be exercised on a scratch Postgres 16:
--   * Supabase roles (anon / authenticated / service_role), auth schema,
--     auth.uid() reading request.jwt.claims, the supabase_realtime publication,
--     and Supabase's default ACL (anon + authenticated get ALL on new public
--     tables and EXECUTE on new public functions — the exposure migration 057
--     documents).
--   * groups / seasons / players / group_members / championship_results with
--     the columns they carry after 062, and the 014 / 055 RLS helpers copied
--     verbatim. Triggers on those base tables are not reproduced (none of them
--     touch the cup tables).

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$ BEGIN
  CREATE ROLE anon NOLOGIN;          EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE ROLE authenticated NOLOGIN; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE ROLE service_role NOLOGIN BYPASSRLS; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

CREATE SCHEMA IF NOT EXISTS auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY, email TEXT);

CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
  SELECT nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid;
$$;
GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated, service_role;

DO $$ BEGIN
  CREATE PUBLICATION supabase_realtime; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Supabase default ACL on public.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES    TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

-- Base tables (shape after migration 062).
CREATE TABLE public.groups (
  id TEXT PRIMARY KEY,
  user_id UUID,
  name TEXT NOT NULL,
  season_start_month INT NOT NULL DEFAULT 1,
  dollars_per_point DOUBLE PRECISION,
  group_type TEXT NOT NULL DEFAULT 'league' CHECK (group_type IN ('league','roster')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.players (
  id TEXT PRIMARY KEY,
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  display_name TEXT NOT NULL,
  full_name TEXT,
  email TEXT,
  venmo_handle TEXT,
  is_active SMALLINT NOT NULL DEFAULT 1,
  is_super_admin SMALLINT NOT NULL DEFAULT 0,
  is_heckler BOOLEAN NOT NULL DEFAULT false,
  retired_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.group_members (
  id TEXT PRIMARY KEY,
  group_id TEXT NOT NULL REFERENCES public.groups(id) ON DELETE CASCADE,
  player_id TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('admin','member')),
  is_active SMALLINT NOT NULL DEFAULT 1,
  joined_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (group_id, player_id)
);

CREATE TABLE public.seasons (
  id TEXT PRIMARY KEY,
  group_id TEXT NOT NULL REFERENCES public.groups(id) ON DELETE CASCADE,
  start_date TEXT NOT NULL,
  end_date TEXT NOT NULL,
  cup_champion_player_id TEXT REFERENCES public.players(id) ON DELETE SET NULL,
  cup_champion_notes TEXT,
  playoff_format BOOLEAN NOT NULL DEFAULT false,
  closed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.championship_results (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_id TEXT NOT NULL REFERENCES public.seasons(id) ON DELETE CASCADE,
  group_id TEXT NOT NULL REFERENCES public.groups(id) ON DELETE CASCADE,
  player_id TEXT NOT NULL REFERENCES public.players(id) ON DELETE RESTRICT,
  place INT CHECK (place >= 1),
  is_last_place BOOLEAN NOT NULL DEFAULT false,
  gross_score NUMERIC(5,1),
  net_score NUMERIC(5,1),
  free_pops NUMERIC(3,1) NOT NULL DEFAULT 0,
  net_net NUMERIC(6,1) GENERATED ALWAYS AS (net_score - free_pops) STORED,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (season_id, player_id),
  CONSTRAINT championship_results_place_or_award CHECK (place IS NOT NULL OR is_last_place)
);

ALTER TABLE public.groups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.players ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.seasons ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.championship_results ENABLE ROW LEVEL SECURITY;
CREATE POLICY groups_select ON public.groups FOR SELECT TO authenticated USING (true);
CREATE POLICY players_select ON public.players FOR SELECT TO authenticated USING (true);
CREATE POLICY group_members_select ON public.group_members FOR SELECT TO authenticated USING (true);
CREATE POLICY seasons_select ON public.seasons FOR SELECT TO authenticated USING (true);
CREATE POLICY championship_results_select ON public.championship_results FOR SELECT TO authenticated USING (true);

-- 014 helpers (verbatim bodies).
CREATE OR REPLACE FUNCTION get_my_player_ids() RETURNS SETOF TEXT
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT id FROM players WHERE user_id = auth.uid();
$$;
CREATE OR REPLACE FUNCTION am_i_super_admin() RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT EXISTS (SELECT 1 FROM players WHERE user_id = auth.uid() AND is_super_admin = 1);
$$;
CREATE OR REPLACE FUNCTION am_i_group_admin(gid TEXT) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT EXISTS (SELECT 1 FROM group_members gm WHERE gm.group_id = gid AND gm.role = 'admin'
                   AND gm.player_id IN (SELECT id FROM players WHERE user_id = auth.uid()));
$$;
CREATE OR REPLACE FUNCTION am_i_group_member(gid TEXT) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT EXISTS (SELECT 1 FROM group_members gm WHERE gm.group_id = gid
                   AND gm.player_id IN (SELECT id FROM players WHERE user_id = auth.uid()));
$$;
CREATE OR REPLACE FUNCTION get_my_player_id() RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT id FROM players WHERE user_id = auth.uid() LIMIT 1;
$$;
-- 055
CREATE OR REPLACE FUNCTION public.am_i_heckler() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $$
  SELECT EXISTS (SELECT 1 FROM players p WHERE p.user_id = auth.uid() AND p.is_heckler);
$$;
