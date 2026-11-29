-- Migration 070: Windex Cup betting — banner photo captions from history.
--
-- Additive. A banner photo can name a player and an honor category; the app
-- then builds the caption from history:
--   "{Cup Champion | Points Champion | Socks} — {full_name} · {years, ascending}"
-- (cup = championship_results place 1, else seasons.cup_champion_player_id;
-- points = the season's standings leader, as Previous Seasons shows it;
-- socks = championship_results.is_last_place; Windex Cup group; seasons before
-- the pool's season). caption stays as the free-text fallback ("Other").
-- RLS/grants from 069 cover the new columns.

ALTER TABLE public.cup_pool_banner_photos
  ADD COLUMN IF NOT EXISTS player_id TEXT NULL REFERENCES public.players(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS category  TEXT NULL;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'cup_pool_banner_photos_category_check') THEN
    ALTER TABLE public.cup_pool_banner_photos
      ADD CONSTRAINT cup_pool_banner_photos_category_check CHECK (category IN ('cup', 'points', 'socks'));
  END IF;
END $$;

-- The free-text caption becomes optional (used only when no player/category).
ALTER TABLE public.cup_pool_banner_photos ALTER COLUMN caption DROP NOT NULL;

-- Existing Alan Miller banner (069 carry-over): Cup Champion.
UPDATE public.cup_pool_banner_photos b
   SET player_id = 'bqlxMT63OrpmLySa7nix', category = 'cup'
  FROM public.cup_pools p
 WHERE b.pool_id = p.id
   AND p.season_id = 'EL3Iy8WMR7COX0FSuaLV1Q'
   AND b.caption = '2025 Cup Champion — Alan Miller'
   AND b.player_id IS NULL;

-- Every photo needs something to caption it: a player + category, or free text.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'cup_pool_banner_photos_caption_source_check') THEN
    ALTER TABLE public.cup_pool_banner_photos
      ADD CONSTRAINT cup_pool_banner_photos_caption_source_check
      CHECK ((player_id IS NOT NULL AND category IS NOT NULL) OR caption IS NOT NULL);
  END IF;
END $$;
