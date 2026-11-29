-- Migration 069: Windex Cup betting — rotating banner photos per pool.
--
-- Additive. cup_pool_banner_photos holds the banner photos for a pool; Cup
-- Betting shows one per visit, rotating in sort_order (position tracked per
-- device). No photos = fall back to the prior season's Cup champion's photo.
-- Files live in group-images/cup-banners/{season_id}/{uuid}.jpg.
--
-- RLS: SELECT for anyone who can view the pool (_cup_can_view_pool, same as the
-- other cup tables); INSERT/UPDATE/DELETE super admin (treasurer) only.
--
-- The existing cup_pools.banner_image_url (068) is copied into one row and the
-- column is kept for now, unused by the app.

CREATE TABLE IF NOT EXISTS public.cup_pool_banner_photos (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pool_id     UUID NOT NULL REFERENCES public.cup_pools(id) ON DELETE CASCADE,
  image_url   TEXT NOT NULL CHECK (btrim(image_url) <> ''),
  caption     TEXT NOT NULL CHECK (btrim(caption) <> ''),
  sort_order  INT  NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by  UUID NULL DEFAULT auth.uid()
);

CREATE INDEX IF NOT EXISTS cup_pool_banner_photos_pool_sort_idx
  ON public.cup_pool_banner_photos (pool_id, sort_order, created_at);

ALTER TABLE public.cup_pool_banner_photos ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS cup_pool_banner_photos_select ON public.cup_pool_banner_photos;
DROP POLICY IF EXISTS cup_pool_banner_photos_insert ON public.cup_pool_banner_photos;
DROP POLICY IF EXISTS cup_pool_banner_photos_update ON public.cup_pool_banner_photos;
DROP POLICY IF EXISTS cup_pool_banner_photos_delete ON public.cup_pool_banner_photos;

CREATE POLICY cup_pool_banner_photos_select ON public.cup_pool_banner_photos FOR SELECT TO authenticated
  USING (public._cup_can_view_pool(pool_id));
CREATE POLICY cup_pool_banner_photos_insert ON public.cup_pool_banner_photos FOR INSERT TO authenticated
  WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pool_banner_photos_update ON public.cup_pool_banner_photos FOR UPDATE TO authenticated
  USING (public.am_i_super_admin()) WITH CHECK (public.am_i_super_admin());
CREATE POLICY cup_pool_banner_photos_delete ON public.cup_pool_banner_photos FOR DELETE TO authenticated
  USING (public.am_i_super_admin());

REVOKE ALL ON public.cup_pool_banner_photos FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.cup_pool_banner_photos TO authenticated, service_role;
GRANT INSERT, UPDATE, DELETE ON public.cup_pool_banner_photos TO authenticated;

-- Carry the current single banner over as the first photo (idempotent).
INSERT INTO public.cup_pool_banner_photos (pool_id, image_url, caption, sort_order, created_by)
SELECT p.id, p.banner_image_url, '2025 Cup Champion — Alan Miller', 0, NULL
  FROM public.cup_pools p
 WHERE p.season_id = 'EL3Iy8WMR7COX0FSuaLV1Q'
   AND p.banner_image_url IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM public.cup_pool_banner_photos b WHERE b.pool_id = p.id);

COMMENT ON TABLE public.cup_pool_banner_photos IS
  'Cup Betting banner photos per pool; shown one per visit in sort_order. Treasurer-managed.';
COMMENT ON COLUMN public.cup_pools.banner_image_url IS
  'Superseded by cup_pool_banner_photos (069); kept for now, unused by the app.';
