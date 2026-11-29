/**
 * Windex Cup betting (A-Pool + Cup Parimutuel) — client data layer.
 *
 * Schema: windex-api migrations 063–066 (066: finalist scratch). Every write goes through a SECURITY
 * DEFINER RPC (cup_submit_pick, cup_place_ticket); reads are PostgREST under the
 * caller's JWT, so RLS decides visibility: a bettor sees only their own tickets
 * and pick until the pool closes, while the tote totals and the coarse entry
 * progress are public to the group (and published on supabase_realtime).
 *
 * The pool is found by the Windex Cup GROUP and its status — never by "current
 * season". The December final belongs to the season that ended on Nov 30, while
 * the next season becomes date-current on Dec 1, so a current-season lookup
 * would point at the wrong (pool-less) season exactly when betting is live.
 */
import { useQuery } from '@tanstack/react-query';

import { useAuth } from '@/contexts/AuthContext';
import { useGroup } from '@/contexts/GroupContext';
import { getApiBase, getSupabaseAnonKey } from './config';
import { ApiError, getStoredAccessToken, listGroupMembers, rpcFetch, type MemberWithPlayer, getStandings } from './api';

export const WINDEX_CUP_GROUP_ID = '4kKh0sk1QpSvjPE6p8VNKA';

export type CupPoolStatus = 'draft' | 'open' | 'closed' | 'resolved' | 'settled';

export type CupPool = {
  id: string;
  group_id: string;
  season_id: string;
  subject_player_id: string;
  status: CupPoolStatus;
  apool_stake_cents: number;
  parimutuel_max_cents: number;
  unit_cents: number;
  min_self_stake_cents: number;
  soft_deadline_at: string | null;
  soft_deadline_cents: number | null;
  closes_at: string | null;
  subject_gross_override: number | null;
  times_closed: number;
  opened_at: string | null;
  closed_at: string | null;
  created_at: string;
};

export type CupFinalist = {
  pool_id: string;
  player_id: string;
  is_attending: boolean;
  /** Set by cup_scratch_finalist (migration 066): bets on them were refunded. */
  scratched_at: string | null;
};

/** cup_pool_results (written by resolve; readable by the group). */
export type CupPoolResults = {
  pool_total_cents: number;
  apool_pot_cents: number;
  actual_gross: number | null;
  apool_margin: number | null;
  apool_winner_ids: string[];
  cup_winners: { player_id: string; total_cents: number; odds_to_one: number | null }[];
};

/** The caller's own cup_payouts row (RLS: own row only). */
export type CupMyPayout = {
  apool_payout_cents: number;
  parimutuel_payout_cents: number;
  owed_cents: number;
  net_cents: number;
  is_apool_winner: boolean;
  settlement_status: 'pending' | 'done';
};

export type CupToteRow = {
  finalist_player_id: string;
  total_cents: number;
  pool_total_cents: number;
  implied_pct: number | null;
  odds_to_one: number | null;
};

export type CupMilestone = 'not_started' | 'deadline_met' | 'complete';

export type CupProgressRow = {
  pool_id: string;
  player_id: string;
  milestone: CupMilestone;
  has_apool_pick: boolean;
};

export type CupTicket = {
  id: string;
  finalist_player_id: string;
  amount_cents: number;
  is_auto: boolean;
  correction_of: string | null;
  created_at: string;
};

export type CupPick = { player_id: string; predicted_gross: number; is_proxy: boolean; updated_at: string };

export type CupCloseStake = { bettor_player_id: string; finalist_player_id: string; amount_cents: number };
export type CupCloseEntry = {
  player_id: string;
  is_finalist: boolean;
  has_apool_pick: boolean;
  predicted_gross: number | null;
  parimutuel_cents: number;
  auto_placed_cents: number;
  owed_cents: number;
};
export type CupCloseOdds = {
  finalist_player_id: string;
  total_cents: number;
  pool_total_cents: number;
  implied_pct: number | null;
  odds_to_one: number | null;
};

const POOL_COLUMNS =
  'id,group_id,season_id,subject_player_id,status,apool_stake_cents,parimutuel_max_cents,unit_cents,' +
  'min_self_stake_cents,soft_deadline_at,soft_deadline_cents,closes_at,subject_gross_override,times_closed,' +
  'opened_at,closed_at,created_at';

/** GET a PostgREST path as the signed-in user. Throws ApiError on failure. */
export async function restGet<T>(path: string): Promise<T> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  if (!base) throw new ApiError(0, 'Supabase URL is not configured');
  const token = await getStoredAccessToken();
  if (!token) throw new ApiError(401, 'Sign in first');
  const anonKey = getSupabaseAnonKey();
  const res = await fetch(`${base}/rest/v1/${path}`, {
    headers: { Authorization: `Bearer ${token}`, apikey: anonKey || token },
  });
  const text = await res.text();
  if (!res.ok) {
    let msg = text;
    try {
      const j = JSON.parse(text) as { message?: string };
      if (j?.message) msg = j.message;
    } catch {
      /* keep text */
    }
    throw new ApiError(res.status, msg, path);
  }
  return (text ? JSON.parse(text) : []) as T;
}

const eq = (v: string) => `eq.${encodeURIComponent(v)}`;

/**
 * The pool players should see: the newest pool for the Windex Cup group that is
 * past draft. Super admins also get a draft pool (shown with a "hidden from
 * players" banner) so the treasurer can preview it before opening.
 */
export async function getCupPool(includeDraft: boolean): Promise<CupPool | null> {
  const statuses = includeDraft
    ? 'draft,open,closed,resolved,settled'
    : 'open,closed,resolved,settled';
  const rows = await restGet<CupPool[]>(
    `cup_pools?group_id=${eq(WINDEX_CUP_GROUP_ID)}&status=in.(${statuses})` +
      `&select=${POOL_COLUMNS}&order=created_at.desc&limit=1`,
  );
  return rows[0] ?? null;
}

export function getCupFinalists(poolId: string): Promise<CupFinalist[]> {
  return restGet<CupFinalist[]>(
    `cup_pool_finalists?pool_id=${eq(poolId)}&select=pool_id,player_id,is_attending,scratched_at`,
  );
}

export type CupBannerInfo = { imageUrl: string | null; caption: string | null };

export type CupBannerCategory = 'cup' | 'points' | 'socks';

/**
 * A banner photo (069/070): shown one per visit, rotating in sort_order. With
 * player_id + category the caption is built from history (getBannerCaptions);
 * otherwise `caption` is the free-text caption.
 */
export type CupBannerPhoto = {
  id: string;
  pool_id: string;
  image_url: string;
  caption: string | null;
  player_id: string | null;
  category: CupBannerCategory | null;
  sort_order: number;
  created_at: string;
};

export function getCupBannerPhotos(poolId: string): Promise<CupBannerPhoto[]> {
  return restGet<CupBannerPhoto[]>(
    `cup_pool_banner_photos?pool_id=${eq(poolId)}` +
      '&select=id,pool_id,image_url,caption,player_id,category,sort_order,created_at' +
      '&order=sort_order.asc,created_at.asc',
  );
}

const HONOR_LABEL: Record<CupBannerCategory, string> = {
  cup: 'Cup Champion',
  points: 'Points Champion',
  socks: 'Socks',
};

/**
 * Years (season end year, ascending) a player won each honor, over the Windex
 * Cup group's seasons BEFORE the pool's season (so the current pool's season is
 * excluded). Sources match Previous Seasons (app/group/[id].tsx):
 *   cup    = championship_results place 1 (co-champions count), else the
 *            seasons.cup_champion_player_id compat column for a season with no
 *            place-1 rows;
 *   points = that season's standings leader (getStandings()[0]); fetched only
 *            when asked for;
 *   socks  = championship_results.is_last_place.
 * Keys are `${player_id}:${category}`.
 */
export async function getHonorYears(
  pool: CupPool,
  wanted: { player_id: string; category: CupBannerCategory }[],
): Promise<Map<string, string[]>> {
  const out = new Map<string, string[]>();
  if (wanted.length === 0) return out;
  const [season] = await restGet<{ start_date: string }[]>(`seasons?id=${eq(pool.season_id)}&select=start_date`);
  if (!season?.start_date) return out;
  const past = await restGet<{ id: string; end_date: string; cup_champion_player_id: string | null }[]>(
    `seasons?group_id=${eq(pool.group_id)}&start_date=lt.${encodeURIComponent(season.start_date)}` +
      '&order=start_date.asc&select=id,end_date,cup_champion_player_id',
  );
  const yearOf = new Map(past.map((s) => [s.id, s.end_date.slice(0, 4)]));
  const rows = await restGet<{ season_id: string; player_id: string; place: number | null; is_last_place: boolean }[]>(
    `championship_results?group_id=${eq(pool.group_id)}&select=season_id,player_id,place,is_last_place`,
  );
  const add = (player: string, cat: CupBannerCategory, seasonId: string) => {
    const y = yearOf.get(seasonId);
    if (!y) return;
    const k = `${player}:${cat}`;
    const list = out.get(k) ?? [];
    if (!list.includes(y)) list.push(y);
    out.set(k, list);
  };
  const seasonsWithWinner = new Set<string>();
  for (const r of rows) {
    if (!yearOf.has(r.season_id)) continue;
    if (r.place === 1) {
      add(r.player_id, 'cup', r.season_id);
      seasonsWithWinner.add(r.season_id);
    }
    if (r.is_last_place) add(r.player_id, 'socks', r.season_id);
  }
  for (const s of past) {
    if (!seasonsWithWinner.has(s.id) && s.cup_champion_player_id) add(s.cup_champion_player_id, 'cup', s.id);
  }
  if (wanted.some((w) => w.category === 'points')) {
    const leaders = await Promise.all(
      past.map((s) => getStandings(s.id, pool.group_id).then((st) => st[0]?.player_id ?? null).catch(() => null)),
    );
    past.forEach((s, i) => {
      const leader = leaders[i];
      if (leader) add(leader, 'points', s.id);
    });
  }
  for (const list of out.values()) list.sort();
  return out;
}

/**
 * Caption per banner photo id: "{Cup Champion | Points Champion | Socks} —
 * {full_name} · {years}" for player+category photos (no " · …" when they have
 * no such years), else the free-text caption. Never throws: on a lookup
 * failure the free-text caption (if any) is used.
 */
export async function getBannerCaptions(pool: CupPool, photos: CupBannerPhoto[]): Promise<Map<string, string>> {
  const out = new Map<string, string>();
  for (const p of photos) if (p.caption) out.set(p.id, p.caption);
  const honored = photos.filter(
    (p): p is CupBannerPhoto & { player_id: string; category: CupBannerCategory } => !!p.player_id && !!p.category,
  );
  if (honored.length === 0) return out;
  try {
    const ids = [...new Set(honored.map((p) => p.player_id))];
    const [years, people] = await Promise.all([
      getHonorYears(pool, honored),
      restGet<{ id: string; full_name: string | null; display_name: string }[]>(
        `players?id=in.(${ids.map((i) => `"${i}"`).join(',')})&select=id,full_name,display_name`,
      ),
    ]);
    const nameBy = new Map(people.map((x) => [x.id, (x.full_name || x.display_name).trim()]));
    for (const p of honored) {
      const ys = years.get(`${p.player_id}:${p.category}`) ?? [];
      out.set(
        p.id,
        `${HONOR_LABEL[p.category]} — ${nameBy.get(p.player_id) ?? '—'}` + (ys.length ? ` · ${ys.join(', ')}` : ''),
      );
    }
  } catch {
    /* keep free-text captions */
  }
  return out;
}

/**
 * This visit's slot in the banner rotation for a pool, per device: the stored
 * position + 1, saved back. Storage unavailable (private mode, blocked) → a
 * random slot. Callers reduce it modulo the photo count.
 */
export function nextBannerSlot(poolId: string): number {
  const key = `cupBannerSlot:${poolId}`;
  try {
    const ls = globalThis.localStorage;
    if (!ls) throw new Error('no localStorage');
    const prev = Number.parseInt(ls.getItem(key) ?? '', 10);
    const next = Number.isFinite(prev) && prev >= 0 ? prev + 1 : 0;
    ls.setItem(key, String(next));
    return next;
  } catch {
    return Math.floor(Math.random() * 1_000_000);
  }
}

/**
 * Fallback banner when a pool has no photos: the prior season's Windex Cup
 * champion's players.photo_url (the season before the pool's season, same
 * group), captioned "{prior season year} Cup Champion — {full_name}" (the year
 * is that season's end_date year). Never throws: a failed lookup = no banner.
 */
export async function getCupChampionBanner(pool: CupPool): Promise<CupBannerInfo> {
  try {
    const [season] = await restGet<{ start_date: string }[]>(`seasons?id=${eq(pool.season_id)}&select=start_date`);
    if (!season?.start_date) return { imageUrl: null, caption: null };
    const [prior] = await restGet<{ end_date: string; cup_champion_player_id: string | null }[]>(
      `seasons?group_id=${eq(pool.group_id)}&start_date=lt.${encodeURIComponent(season.start_date)}` +
        '&order=start_date.desc&limit=1&select=end_date,cup_champion_player_id',
    );
    if (!prior?.cup_champion_player_id) return { imageUrl: null, caption: null };
    const [p] = await restGet<{ full_name: string | null; display_name: string; photo_url: string | null }[]>(
      `players?id=${eq(prior.cup_champion_player_id)}&select=full_name,display_name,photo_url`,
    );
    if (!p) return { imageUrl: null, caption: null };
    return {
      imageUrl: p.photo_url || null,
      caption: `${prior.end_date.slice(0, 4)} Cup Champion — ${(p.full_name || p.display_name).trim()}`,
    };
  } catch {
    return { imageUrl: null, caption: null };
  }
}

/** True when the A-Pool subject was scratched: the A-Pool is void and every pick refunded. */
export function isApoolVoid(pool: CupPool, finalists: CupFinalist[]): boolean {
  return finalists.some((f) => f.player_id === pool.subject_player_id && !!f.scratched_at);
}

export async function getCupResults(poolId: string): Promise<CupPoolResults | null> {
  const rows = await restGet<CupPoolResults[]>(
    `cup_pool_results?pool_id=${eq(poolId)}` +
      '&select=pool_total_cents,apool_pot_cents,actual_gross,apool_margin,apool_winner_ids,cup_winners',
  );
  const r = rows[0];
  if (!r) return null;
  const n = (v: unknown) => (v == null ? null : Number(v));
  return {
    pool_total_cents: Number(r.pool_total_cents),
    apool_pot_cents: Number(r.apool_pot_cents),
    actual_gross: n(r.actual_gross),
    apool_margin: n(r.apool_margin),
    apool_winner_ids: r.apool_winner_ids ?? [],
    cup_winners: (r.cup_winners ?? []).map((w) => ({
      player_id: w.player_id,
      total_cents: Number(w.total_cents),
      odds_to_one: n(w.odds_to_one),
    })),
  };
}

export async function getMyCupPayout(poolId: string, playerId: string): Promise<CupMyPayout | null> {
  const rows = await restGet<CupMyPayout[]>(
    `cup_payouts?pool_id=${eq(poolId)}&player_id=${eq(playerId)}` +
      '&select=apool_payout_cents,parimutuel_payout_cents,owed_cents,net_cents,is_apool_winner,settlement_status',
  );
  const r = rows[0];
  if (!r) return null;
  return {
    ...r,
    apool_payout_cents: Number(r.apool_payout_cents),
    parimutuel_payout_cents: Number(r.parimutuel_payout_cents),
    owed_cents: Number(r.owed_cents),
    net_cents: Number(r.net_cents),
  };
}

export async function getCupTote(poolId: string): Promise<CupToteRow[]> {
  const rows = await rpcFetch<CupToteRow[]>('get_cup_tote', { p_pool_id: poolId });
  // NUMERIC / BIGINT arrive as numbers or numeric strings depending on size.
  return (rows ?? []).map((r) => ({
    finalist_player_id: r.finalist_player_id,
    total_cents: Number(r.total_cents),
    pool_total_cents: Number(r.pool_total_cents),
    implied_pct: r.implied_pct == null ? null : Number(r.implied_pct),
    odds_to_one: r.odds_to_one == null ? null : Number(r.odds_to_one),
  }));
}

export function getCupProgress(poolId: string): Promise<CupProgressRow[]> {
  return restGet<CupProgressRow[]>(
    `cup_entry_progress?pool_id=${eq(poolId)}&select=pool_id,player_id,milestone,has_apool_pick`,
  );
}

/** Own tickets only (RLS) until close. Includes treasurer corrections (negative rows). */
export async function getMyCupTickets(poolId: string, playerId: string): Promise<CupTicket[]> {
  const rows = await restGet<CupTicket[]>(
    `cup_tickets?pool_id=${eq(poolId)}&bettor_player_id=${eq(playerId)}` +
      `&select=id,finalist_player_id,amount_cents,is_auto,correction_of,created_at&order=created_at.asc`,
  );
  return rows.map((t) => ({ ...t, amount_cents: Number(t.amount_cents) }));
}

export async function getMyCupPick(poolId: string, playerId: string): Promise<CupPick | null> {
  const rows = await restGet<CupPick[]>(
    `cup_apool_picks?pool_id=${eq(poolId)}&player_id=${eq(playerId)}&select=player_id,predicted_gross,is_proxy,updated_at`,
  );
  return rows[0] ?? null;
}

export type CupClosedData = { stakes: CupCloseStake[]; entries: CupCloseEntry[]; odds: CupCloseOdds[] };

/** The closing snapshot (written only by cup_close_pool; readable by the group). */
export async function getCupClosedData(poolId: string): Promise<CupClosedData> {
  const [stakes, entries, odds] = await Promise.all([
    restGet<CupCloseStake[]>(`cup_close_stakes?pool_id=${eq(poolId)}&select=bettor_player_id,finalist_player_id,amount_cents`),
    restGet<CupCloseEntry[]>(
      `cup_close_entries?pool_id=${eq(poolId)}` +
        `&select=player_id,is_finalist,has_apool_pick,predicted_gross,parimutuel_cents,auto_placed_cents,owed_cents`,
    ),
    restGet<CupCloseOdds[]>(
      `cup_close_odds?pool_id=${eq(poolId)}&select=finalist_player_id,total_cents,pool_total_cents,implied_pct,odds_to_one`,
    ),
  ]);
  const n = (v: unknown) => (v == null ? null : Number(v));
  return {
    stakes: stakes.map((s) => ({ ...s, amount_cents: Number(s.amount_cents) })),
    entries: entries.map((e) => ({
      ...e,
      parimutuel_cents: Number(e.parimutuel_cents),
      auto_placed_cents: Number(e.auto_placed_cents),
      owed_cents: Number(e.owed_cents),
    })),
    odds: odds.map((o) => ({
      finalist_player_id: o.finalist_player_id,
      total_cents: Number(o.total_cents),
      pool_total_cents: Number(o.pool_total_cents),
      implied_pct: n(o.implied_pct),
      odds_to_one: n(o.odds_to_one),
    })),
  };
}

export function submitCupPick(poolId: string, playerId: string, gross: number): Promise<void> {
  return rpcFetch<void>('cup_submit_pick', {
    p_pool_id: poolId,
    p_player_id: playerId,
    p_predicted_gross: gross,
  });
}

export function placeCupTicket(poolId: string, playerId: string, finalistId: string, amountCents: number): Promise<string> {
  return rpcFetch<string>('cup_place_ticket', {
    p_pool_id: poolId,
    p_player_id: playerId,
    p_finalist_player_id: finalistId,
    p_amount_cents: amountCents,
  });
}

/** Current Windex Cup members: active membership and not retired (the same rule cup_entries_guard enforces). */
export function currentCupMembers(members: MemberWithPlayer[]): MemberWithPlayer[] {
  return members.filter((m) => m.is_active === 1 && m.player.retired_at == null);
}

export type CupAccess = {
  loading: boolean;
  /** May open the cup screen: a super admin always; a current Windex Cup member
   *  only once a pool is past draft (open / closed / resolved / settled). */
  canView: boolean;
  /** The caller's own players row in the Windex Cup group (null = cannot bet). */
  myPlayerId: string | null;
  members: MemberWithPlayer[];
};

/**
 * Drawer gate + bettor identity (also guards the app/cup route). Super admins
 * always pass; members pass only while a non-draft pool exists, so nothing
 * shows to players before the treasurer opens betting. Both reads are cached
 * for five minutes so opening the drawer repeatedly does not refetch.
 */
export function useCupAccess(): CupAccess {
  const { signedIn, userId } = useAuth();
  const { isSuperAdmin, myPlayerIds } = useGroup();
  const enabled = signedIn && !!userId;
  const q = useQuery({
    queryKey: ['cupMembers', userId],
    queryFn: () => listGroupMembers(WINDEX_CUP_GROUP_ID),
    enabled,
    staleTime: 5 * 60 * 1000,
  });
  const live = useQuery({
    queryKey: ['cupLivePool', userId],
    queryFn: async () => (await getCupPool(false)) !== null,
    enabled: enabled && !isSuperAdmin,
    staleTime: 5 * 60 * 1000,
  });
  const members = currentCupMembers(q.data ?? []);
  const mine = members.find((m) => myPlayerIds.includes(m.player_id)) ?? null;
  return {
    loading: q.isLoading || (!isSuperAdmin && live.isLoading),
    canView: isSuperAdmin || (mine !== null && live.data === true),
    myPlayerId: mine?.player_id ?? null,
    members,
  };
}

/**
 * Players never see "finalist" or "A-Pool" — the database's terms. Rewrites RAISE
 * text from the cup RPCs/guards into the UI's word, "attending".
 */
export function cupTerms(raw: string): string {
  return raw
    .replace(/\bcup_(?:pool_finalists|scratch_finalist): /g, '')
    .replace(/\badd finalists first\b/i, 'tick who is attending first')
    .replace(/a finalist is scratched only through cup_scratch_finalist/i, 'use Scratch to take out an attending player')
    .replace(/finalists can only be added\/removed while the pool is draft/i, 'the attending list can only change while the pool is a draft')
    .replace(/only is_attending may change/i, 'only attendance may change')
    .replace(/is not a finalist in this pool/i, 'is not attending this pool')
    .replace(/finalist-bettor\(s\)/gi, 'attending bettor(s)')
    .replace(/\bnon-finalists\b/gi, 'players not attending')
    .replace(/\bscratched finalist\b/gi, 'scratched player')
    .replace(/\ba finalist\b/gi, 'an attending player')
    .replace(/\bfinalists\b/gi, 'attending players')
    .replace(/\bfinalist\b/gi, 'attending player')
    .replace(/\bA-Pool\b/g, 'ATrain Pool');
}

/** Database RAISE text → a plain sentence for the bettor. Unknown errors pass through verbatim. */
export function friendlyCupError(e: unknown, pool?: CupPool | null): string {
  const raw = e instanceof Error ? e.message : String(e);
  const dollars = (c: number | undefined) => (c == null ? '' : `$${Math.round(c / 100)}`);
  if (/exceeds the .* parimutuel maximum/i.test(raw)) {
    return `That would take you over the ${dollars(pool?.parimutuel_max_cents) || 'parimutuel'} limit.`;
  }
  if (/a finalist may stake at most/i.test(raw)) {
    const others = pool ? pool.parimutuel_max_cents - pool.min_self_stake_cents : undefined;
    return `As an attending player you must keep at least ${dollars(pool?.min_self_stake_cents) || 'the minimum'} on yourself, so at most ${dollars(others) || 'the rest'} can go on other attending players.`;
  }
  if (/is not open|closed at/i.test(raw)) return 'Betting is closed for this pool.';
  if (/is not a current member|is not you/i.test(raw)) return 'You are not eligible to bet in this pool.';
  if (/treasurer cannot bet/i.test(raw)) return 'The treasurer cannot bet or pick in a pool that has been closed and reopened.';
  if (/predicted_gross|cup_apool_picks_predicted_gross_check/i.test(raw)) return 'Enter a whole-stroke gross between 1 and 300.';
  if (/is not a multiple of/i.test(raw)) return 'Bets go in whole-dollar amounts.';
  if (/has no A-Pool/i.test(raw)) return 'This pool has no ATrain Pool.';
  if (/pick is locked/i.test(raw)) return 'Your ATrain Pool pick is locked — it can\'t be changed. Ask the treasurer if it was a mistake.';
  if (/A-Pool is void/i.test(raw)) return 'The ATrain Pool is void — the subject was scratched, so every pick is refunded.';
  if (/is scratched/i.test(raw)) return 'That player was scratched — bets on them are refunded and no new bets are accepted.';
  if (/Sign in first/i.test(raw)) return 'Your session ended. Sign in again.';
  return cupTerms(raw);
}

export function formatDollars(cents: number): string {
  const d = cents / 100;
  return Number.isInteger(d) ? `$${d}` : `$${d.toFixed(2)}`;
}

/** "3.5–1"; "—" when unbacked. Odds are (pool − total) / total. */
export function formatOdds(oddsToOne: number | null): string {
  if (oddsToOne == null) return '—';
  const r = Math.round(oddsToOne * 10) / 10;
  return `${Number.isInteger(r) ? r.toFixed(0) : r.toFixed(1)}–1`;
}

export function formatPct(pct: number | null): string {
  if (pct == null) return '—';
  return `${Math.round(pct)}%`;
}

/** "2d 4h", "3h 12m", "4m 09s"; null when the moment has passed. */
export function formatCountdown(targetIso: string | null, nowMs: number): string | null {
  if (!targetIso) return null;
  const ms = new Date(targetIso).getTime() - nowMs;
  if (!(ms > 0)) return null;
  const s = Math.floor(ms / 1000);
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (d > 0) return `${d}d ${h}h`;
  if (h > 0) return `${h}h ${m}m`;
  return `${m}m ${String(sec).padStart(2, '0')}s`;
}

export function formatWhen(iso: string | null): string {
  if (!iso) return '';
  return new Date(iso).toLocaleString('en-US', {
    weekday: 'short',
    month: 'short',
    day: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
  });
}
