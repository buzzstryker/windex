-- Migration 068: Windex Cup betting — champion banner image per pool.
--
-- Additive. cup_pools.banner_image_url is the public URL of the banner shown at
-- the top of Cup Betting (normally group-images/cup-banners/{season_id}.jpg,
-- uploaded from Treasurer -> Setup). NULL = fall back to the prior season's
-- Windex Cup champion's players.photo_url, else no banner.
--
-- Editable by the treasurer through the existing cup_pools_update RLS policy
-- (am_i_super_admin()) in any status: cup_pools_guard only freezes lifecycle,
-- stake/payout configuration and deadlines, and does not list this column.

ALTER TABLE public.cup_pools ADD COLUMN IF NOT EXISTS banner_image_url TEXT NULL;

COMMENT ON COLUMN public.cup_pools.banner_image_url IS
  'Cup Betting banner image (public URL). NULL = prior season Cup champion photo, else none.';
