/**
 * Windex Cup treasurer (super admin) actions for the in-app Treasurer tab.
 *
 * No new server permissions: every call here is an existing RPC that checks
 * am_i_super_admin() itself (063–066), or replace_finishing_order (047/050, the
 * same RPC /cup-champions uses), or a cup_pools PATCH that RLS limits to super
 * admins. Database refusals are surfaced verbatim.
 */
import { getApiBase, getSupabaseAnonKey } from './config';
import { ApiError, getStoredAccessToken, rpcFetch } from './api';
import { WINDEX_CUP_GROUP_ID, restGet, type CupBannerCategory, type CupBannerPhoto, type CupPool } from './cup';

const eq = (v: string) => `eq.${encodeURIComponent(v)}`;
const num = (v: unknown) => (v == null ? null : Number(v));

export type CupAuditRow = {
  id: number;
  action: string;
  target_player_id: string | null;
  details: Record<string, unknown>;
  /** NULL until the pool is closed. */
  sealed_details: Record<string, unknown> | null;
  created_at: string;
};
export const getCupAudit = (poolId: string) => rpcFetch<CupAuditRow[]>('get_cup_audit', { p_pool_id: poolId });

export type CupWarning = { kind: string; player_id: string };
export const getCupCloseWarnings = (poolId: string) =>
  rpcFetch<CupWarning[]>('cup_close_warnings', { p_pool_id: poolId });

export type CupBettorViewRow = {
  kind: 'ticket' | 'pick';
  ticket_id: string | null;
  finalist_player_id: string | null;
  amount_cents: number | null;
  is_auto: boolean | null;
  correction_of: string | null;
  predicted_gross: number | null;
  is_proxy: boolean | null;
  created_at: string;
};
export async function treasurerViewBettor(poolId: string, playerId: string, reason: string): Promise<CupBettorViewRow[]> {
  const rows = (await rpcFetch<CupBettorViewRow[]>('cup_treasurer_view_bettor', {
    p_pool_id: poolId, p_player_id: playerId, p_reason: reason,
  })) ?? [];
  return rows.map((r) => ({ ...r, amount_cents: num(r.amount_cents) }));
}
export const voidCupTicket = (ticketId: string, reason: string) =>
  rpcFetch<string>('cup_void_ticket', { p_ticket_id: ticketId, p_reason: reason });
export const proxyCupPick = (poolId: string, playerId: string, gross: number, reason: string) =>
  rpcFetch<void>('cup_proxy_pick', { p_pool_id: poolId, p_player_id: playerId, p_predicted_gross: gross, p_reason: reason });
export const scratchCupFinalist = (poolId: string, playerId: string, reason: string) =>
  rpcFetch<Record<string, unknown>>('cup_scratch_finalist', { p_pool_id: poolId, p_player_id: playerId, p_reason: reason });

export const closeCupPool = (poolId: string) => rpcFetch<Record<string, unknown>>('cup_close_pool', { p_pool_id: poolId });
export const reopenCupPool = (poolId: string, reason: string) =>
  rpcFetch<Record<string, unknown>>('cup_reopen_pool', { p_pool_id: poolId, p_reason: reason });

export type CupPayoutRow = {
  player_id: string;
  apool_payout_cents: number;
  parimutuel_payout_cents: number;
  owed_cents: number;
  net_cents: number;
  is_apool_winner: boolean;
};
export async function previewCupPayouts(poolId: string): Promise<CupPayoutRow[]> {
  const rows = (await rpcFetch<CupPayoutRow[]>('cup_preview_payouts', { p_pool_id: poolId })) ?? [];
  return rows.map((r) => ({
    ...r,
    apool_payout_cents: Number(r.apool_payout_cents),
    parimutuel_payout_cents: Number(r.parimutuel_payout_cents),
    owed_cents: Number(r.owed_cents),
    net_cents: Number(r.net_cents),
  }));
}
export const resolveCupPool = (poolId: string) => rpcFetch<Record<string, unknown>>('cup_resolve_pool', { p_pool_id: poolId });
export const unresolveCupPool = (poolId: string, reason: string) =>
  rpcFetch<void>('cup_unresolve_pool', { p_pool_id: poolId, p_reason: reason });

export type CupSettlementRow = CupPayoutRow & {
  display_name: string | null;
  venmo_handle: string | null;
  settlement_status: 'pending' | 'done';
  done_at: string | null;
};
export async function getCupSettlement(poolId: string): Promise<CupSettlementRow[]> {
  const rows = (await rpcFetch<CupSettlementRow[]>('get_cup_settlement', { p_pool_id: poolId })) ?? [];
  return rows
    .map((r) => ({
      ...r,
      apool_payout_cents: Number(r.apool_payout_cents),
      parimutuel_payout_cents: Number(r.parimutuel_payout_cents),
      owed_cents: Number(r.owed_cents),
      net_cents: Number(r.net_cents),
      is_apool_winner: !!r.is_apool_winner,
    }))
    .sort((a, b) => b.net_cents - a.net_cents || a.player_id.localeCompare(b.player_id));
}
export const setCupSettlement = (poolId: string, playerId: string, done: boolean) =>
  rpcFetch<string>('cup_set_settlement', { p_pool_id: poolId, p_player_id: playerId, p_done: done });

// ---- Finishing order (championship_results) --------------------------------

/** One championship_results row with every field replace_finishing_order accepts. */
export type CupChampRow = {
  player_id: string;
  place: number | null;
  is_last_place: boolean;
  gross_score: number | null;
  net_score: number | null;
};
export async function getChampionshipRows(seasonId: string): Promise<CupChampRow[]> {
  const rows = await restGet<CupChampRow[]>(
    `championship_results?season_id=${eq(seasonId)}` +
      '&select=player_id,place,is_last_place,gross_score,net_score&order=place.asc.nullslast',
  );
  return rows.map((r) => ({ ...r, place: num(r.place), gross_score: num(r.gross_score), net_score: num(r.net_score) }));
}

/**
 * Merge the treasurer's places for the pool's finalists into the season's
 * existing rows and send the FULL list to replace_finishing_order (it is a
 * full replace). Every other row — non-finalists, the last-place award,
 * scratched players — goes back exactly as it was, with its gross/net scores.
 * A finalist left blank keeps their row only if it carries the last-place award
 * (place then NULL); otherwise they get no row (withdrew / no finish).
 */
export function mergeFinishingOrder(existing: CupChampRow[], places: Map<string, number | null>): CupChampRow[] {
  const out: CupChampRow[] = [];
  const seen = new Set<string>();
  for (const r of existing) {
    seen.add(r.player_id);
    if (!places.has(r.player_id)) {
      out.push(r);
      continue;
    }
    const p = places.get(r.player_id) ?? null;
    if (p != null) out.push({ ...r, place: p });
    else if (r.is_last_place) out.push({ ...r, place: null });
  }
  for (const [pid, p] of places) {
    if (!seen.has(pid) && p != null) {
      out.push({ player_id: pid, place: p, is_last_place: false, gross_score: null, net_score: null });
    }
  }
  return out;
}

export function saveFinishingOrder(seasonId: string, rows: CupChampRow[]): Promise<void> {
  return rpcFetch<void>('replace_finishing_order', {
    p_season_id: seasonId,
    p_group_id: WINDEX_CUP_GROUP_ID,
    p_rows: rows.map((r) => ({
      player_id: r.player_id,
      place: r.place,
      is_last_place: r.is_last_place,
      gross_score: r.gross_score,
      net_score: r.net_score,
    })),
  });
}

/** PostgREST write as the signed-in user; requires `expectRows` rows back so an RLS no-op never reads as success. */
async function restWrite(method: 'PATCH' | 'POST' | 'DELETE', path: string, body: unknown, expectRows: number): Promise<void> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getStoredAccessToken();
  if (!token) throw new ApiError(401, 'Sign in first');
  const res = await fetch(`${base}/rest/v1/${path}`, {
    method,
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${token}`,
      apikey: getSupabaseAnonKey() || token,
      Prefer: 'return=representation',
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  if (!res.ok) {
    let msg = text;
    try {
      const j = JSON.parse(text) as { message?: string; details?: string };
      if (j?.message) msg = j.details ? `${j.message} — ${j.details}` : j.message;
    } catch {
      /* keep text */
    }
    throw new ApiError(res.status, msg);
  }
  const rows = text ? (JSON.parse(text) as unknown[]) : [];
  if (rows.length !== expectRows) throw new ApiError(403, 'Save had no effect (are you signed in as the treasurer?).');
}

export type CupPoolPatch = Partial<
  Pick<CupPool, 'soft_deadline_at' | 'soft_deadline_cents' | 'closes_at' | 'subject_gross_override'>
>;

/** cup_pools PATCH (RLS: super admin). The guard trigger freezes stakes / soft-deadline amount once open. */
export function patchCupPool(poolId: string, patch: CupPoolPatch): Promise<void> {
  return restWrite('PATCH', `cup_pools?id=${eq(poolId)}&select=id`, patch, 1);
}

// ---------------------------------------------------------------------------
// Banner photos (069). Files: group-images/cup-banners/{season_id}/{uuid}.jpg
// (Storage policy: super admin may insert/update/delete in group-images).
// ---------------------------------------------------------------------------

const BANNER_BUCKET = 'group-images';

async function storageFetch(method: 'POST' | 'DELETE', objectPath: string, body?: Blob): Promise<Response> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getStoredAccessToken();
  if (!token) throw new ApiError(401, 'Sign in first');
  return fetch(`${base}/storage/v1/object/${BANNER_BUCKET}/${objectPath}`, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      apikey: getSupabaseAnonKey() || token,
      ...(body ? { 'Content-Type': 'image/jpeg' } : {}),
    },
    body,
  });
}

async function storageError(res: Response): Promise<string> {
  const text = await res.text();
  try {
    const j = JSON.parse(text) as { message?: string; error?: string };
    return j.message || j.error || text || `HTTP ${res.status}`;
  } catch {
    return text || `HTTP ${res.status}`;
  }
}

/** Object path inside the bucket for one of our public URLs, else null (foreign URL: never deleted). */
function bannerObjectPath(url: string): string | null {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const prefix = `${base}/storage/v1/object/public/${BANNER_BUCKET}/`;
  if (!url.startsWith(prefix)) return null;
  const path = url.slice(prefix.length).split(/[?#]/)[0];
  return path.startsWith('cup-banners/') ? path : null;
}

/** Player + category (caption built from history), or free-text caption with both null ("Other"). */
export type BannerPhotoFields = {
  player_id: string | null;
  category: CupBannerCategory | null;
  caption: string | null;
};

/** Upload the JPEG, then insert the row. If the insert fails, the uploaded file is removed again. */
export async function addBannerPhoto(pool: CupPool, jpeg: Blob, fields: BannerPhotoFields, sortOrder: number): Promise<void> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const path = `cup-banners/${encodeURIComponent(pool.season_id)}/${globalThis.crypto.randomUUID()}.jpg`;
  const up = await storageFetch('POST', path, jpeg);
  if (!up.ok) throw new ApiError(up.status, `Photo upload failed: ${await storageError(up)}`);
  try {
    await restWrite('POST', 'cup_pool_banner_photos?select=id', {
      pool_id: pool.id,
      image_url: `${base}/storage/v1/object/public/${BANNER_BUCKET}/${path}`,
      ...fields,
      sort_order: sortOrder,
    }, 1);
  } catch (e) {
    await storageFetch('DELETE', path).catch(() => undefined);
    throw e;
  }
}

export function updateBannerPhoto(id: string, fields: BannerPhotoFields): Promise<void> {
  return restWrite('PATCH', `cup_pool_banner_photos?id=${eq(id)}&select=id`, fields, 1);
}

/** Write sort_order = position for every photo whose position changed. */
export async function reorderBannerPhotos(photos: CupBannerPhoto[], orderedIds: string[]): Promise<void> {
  const current = new Map(photos.map((p) => [p.id, p.sort_order]));
  for (const [i, id] of orderedIds.entries()) {
    if (current.get(id) !== i) {
      await restWrite('PATCH', `cup_pool_banner_photos?id=${eq(id)}&select=id`, { sort_order: i }, 1);
    }
  }
}

/** Delete the row, then (best effort) its Storage file. Reports whether the file went too. */
export async function deleteBannerPhoto(photo: CupBannerPhoto): Promise<{ fileDeleted: boolean; fileNote: string }> {
  await restWrite('DELETE', `cup_pool_banner_photos?id=${eq(photo.id)}&select=id`, undefined, 1);
  const path = bannerObjectPath(photo.image_url);
  if (!path) return { fileDeleted: false, fileNote: 'not a cup-banners file' };
  try {
    const res = await storageFetch('DELETE', path);
    if (res.ok) return { fileDeleted: true, fileNote: '' };
    return { fileDeleted: false, fileNote: await storageError(res) };
  } catch (e) {
    return { fileDeleted: false, fileNote: e instanceof Error ? e.message : String(e) };
  }
}

/** cup_pools.subject_gross_override (frozen by the guard once resolved). */
export function setSubjectGrossOverride(poolId: string, gross: number | null): Promise<void> {
  return patchCupPool(poolId, { subject_gross_override: gross });
}

/** Attending = a cup_pool_finalists row with is_attending = true (draft only; the guard locks the list once open). */
export function addAttending(poolId: string, playerId: string): Promise<void> {
  return restWrite('POST', 'cup_pool_finalists?select=player_id', { pool_id: poolId, player_id: playerId, is_attending: true }, 1);
}
export function removeAttending(poolId: string, playerId: string): Promise<void> {
  return restWrite('DELETE', `cup_pool_finalists?pool_id=${eq(poolId)}&player_id=${eq(playerId)}&select=player_id`, undefined, 1);
}

export const openCupPool = (poolId: string) => rpcFetch<void>('cup_open_pool', { p_pool_id: poolId });

// ---- Pacific time (the final is in California; phones may be elsewhere) ----

const PT = 'America/Los_Angeles';
function ptParts(ms: number): Record<string, number> {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone: PT, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit',
  }).formatToParts(new Date(ms));
  const o: Record<string, number> = {};
  for (const p of parts) if (p.type !== 'literal') o[p.type] = Number(p.value);
  return o;
}

/** ISO → 'YYYY-MM-DDTHH:mm' as Pacific wall-clock time ('' for null). */
export function isoToPacificInput(iso: string | null): string {
  if (!iso) return '';
  const p = ptParts(new Date(iso).getTime());
  const z = (n: number) => String(n).padStart(2, '0');
  return `${p.year}-${z(p.month)}-${z(p.day)}T${z(p.hour)}:${z(p.minute)}`;
}

/** 'YYYY-MM-DDTHH:mm' (or 'YYYY-MM-DD HH:mm') read as Pacific wall-clock time → ISO. null when blank; throws when unreadable. */
export function pacificInputToIso(v: string): string | null {
  const t = v.trim();
  if (!t) return null;
  const m = /^(\d{4})-(\d{2})-(\d{2})[T ](\d{1,2}):(\d{2})$/.exec(t);
  if (!m) throw new Error('Use YYYY-MM-DD HH:MM (24-hour, Pacific).');
  const [y, mo, d, h, mi] = m.slice(1).map(Number);
  const wall = Date.UTC(y, mo - 1, d, h, mi);
  let utc = wall;
  for (let i = 0; i < 2; i++) {
    const p = ptParts(utc);
    const shown = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute);
    utc += wall - shown;
  }
  return new Date(utc).toISOString();
}

/** "Fri Dec 5, 9:00 PM PT" */
export function formatPacific(iso: string | null): string {
  if (!iso) return 'not set';
  return `${new Date(iso).toLocaleString('en-US', {
    timeZone: PT, weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  })} PT`;
}

// ---- Settlement links + announcements ---------------------------------------

export const VENMO_NOTE_ENC = 'Windex%20Cup%202026%20-%20ATrain%20Pool%20%2B%20Parimutuel';

/** net > 0: the treasurer pays them; net < 0: the treasurer requests from them.
 *  noteEnc: an already-encoded note (default: the betting note). */
export function venmoLink(handle: string, netCents: number, noteEnc: string = VENMO_NOTE_ENC): string {
  const txn = netCents > 0 ? 'pay' : 'charge';
  const amount = (Math.abs(netCents) / 100).toFixed(2);
  return `https://venmo.com/${encodeURIComponent(handle.trim().replace(/^@/, ''))}?txn=${txn}&amount=${amount}&note=${noteEnc}`;
}

export const money = (cents: number) => `$${(Math.abs(cents) / 100).toFixed(2)}`;
/** Whole dollars when exact ("$142"), cents otherwise ("$141.67"). For the group-chat text. */
export const moneyShort = (cents: number) => {
  const c = Math.abs(cents);
  return c % 100 === 0 ? `$${c / 100}` : `$${(c / 100).toFixed(2)}`;
};

/** Per-product amounts from the resolved payouts (cup_payouts via get_cup_settlement / cup_preview_payouts). */
export type CupSplit = { apool_payout_cents: number; parimutuel_payout_cents: number; owed_cents: number };
/** "ATrain $X · Pari $Y · Owed $Z". */
export const splitText = (r: CupSplit, fmt: (cents: number) => string = money) =>
  `ATrain ${fmt(r.apool_payout_cents)} · Pari ${fmt(r.parimutuel_payout_cents)} · Owed ${fmt(r.owed_cents)}`;

const oddsText = (o: number | null) => {
  if (o == null) return 'unbacked';
  const r = Math.round(o * 10) / 10;
  return `${Number.isInteger(r) ? r.toFixed(0) : r.toFixed(1)}-1`;
};

export type AnnounceInput = {
  pool: CupPool;
  nameOf: (id: string) => string;
  subjectName: string;
  odds: { finalist_player_id: string; total_cents: number; pool_total_cents: number; odds_to_one: number | null }[];
  scratched: string[];
  /** Resolved only. */
  results?: {
    pool_total_cents: number;
    apool_pot_cents: number;
    actual_gross: number | null;
    apool_margin: number | null;
    apool_winner_ids: string[];
    cup_winners: { player_id: string; total_cents: number; odds_to_one: number | null }[];
    favorite_ids: string[];
    longest_shot_ids: string[];
    best_bettor_ids: string[];
    best_bettor_net_cents: number | null;
  };
  /** Resolved only: closing stakes on the winner(s), bettor → cents. */
  winnerBackers?: { player_id: string; stake_cents: number; payout_cents: number }[];
  /** Resolved only: everybody's resolved payout split and net, any order. */
  settlement?: (CupSplit & { player_id: string; net_cents: number })[];
  apoolPicks?: { player_id: string; predicted_gross: number }[];
};

/** Plain-text closing odds for the group chat. */
export function closingOddsText(a: AnnounceInput): string {
  const total = a.odds[0]?.pool_total_cents ?? 0;
  const sorted = [...a.odds].sort((x, y) => y.total_cents - x.total_cents);
  const lines = [
    'WINDEX CUP 2026 — BETTING IS CLOSED',
    '',
    `Closing odds (parimutuel pool ${money(total)}):`,
    ...sorted.map((o) => `${a.nameOf(o.finalist_player_id)}: ${oddsText(o.odds_to_one)} (${money(o.total_cents)})`),
  ];
  if (a.scratched.length) lines.push('', `Scratched (bets refunded): ${a.scratched.map(a.nameOf).join(', ')}`);
  return lines.join('\n');
}

/** Plain-text results for the group chat. */
export function resultsText(a: AnnounceInput): string {
  const r = a.results;
  if (!r) return '';
  const names = (ids: string[]) => ids.map(a.nameOf).join(', ') || 'none';
  const lines: string[] = ['WINDEX CUP 2026 — RESULTS', ''];
  if (r.cup_winners.length) {
    for (const w of r.cup_winners) lines.push(`Cup winner: ${a.nameOf(w.player_id)} at ${oddsText(w.odds_to_one)}`);
  } else {
    lines.push('Cup winner: no finishing order recorded');
  }
  lines.push('', `Parimutuel pool: ${money(r.pool_total_cents)}`);
  if (a.winnerBackers?.length) {
    lines.push('Backed the winner:');
    for (const b of [...a.winnerBackers].sort((x, y) => y.payout_cents - x.payout_cents)) {
      lines.push(`  ${a.nameOf(b.player_id)}: ${money(b.stake_cents)} bet, paid ${money(b.payout_cents)}`);
    }
  } else {
    lines.push('Nobody backed the winner — stakes returned pro rata.');
  }
  lines.push(`Favorite: ${names(r.favorite_ids)}`, `Longest shot: ${names(r.longest_shot_ids)}`);
  lines.push('');
  if (a.pool.apool_stake_cents > 0) {
    if (r.apool_pot_cents === 0) {
      lines.push(a.scratched.includes(a.pool.subject_player_id)
        ? `ATrain Pool: void — ${a.subjectName} was scratched; every pick refunded.`
        : 'ATrain Pool: no picks.');
    } else {
      const n = r.apool_winner_ids.length;
      const off = r.apool_margin != null ? `, off by ${r.apool_margin}` : '';
      lines.push(
        `ATrain Pool: ${a.subjectName} shot ${r.actual_gross ?? '?'} gross. Pot ${money(r.apool_pot_cents)}.`,
        n === 0 ? 'Winning guess: none'
          : n === 1 ? `Winning guess${off}:`
            : `Winning guesses (${n}-way tie, pot split)${off}:`,
      );
      // Each winner's dollar payout comes from the resolved payouts (ties already split there).
      for (const id of r.apool_winner_ids) {
        const g = a.apoolPicks?.find((p) => p.player_id === id)?.predicted_gross;
        const paid = a.settlement?.find((x) => x.player_id === id)?.apool_payout_cents;
        lines.push(`  ${a.nameOf(id)}${g == null ? '' : ` (${g})`}${paid == null ? '' : `: ${moneyShort(paid)}`}`);
      }
    }
    lines.push('');
  }
  if (r.best_bettor_ids.length && r.best_bettor_net_cents != null) {
    lines.push(`Best bettor: ${names(r.best_bettor_ids)} (${r.best_bettor_net_cents >= 0 ? '+' : '-'}${money(r.best_bettor_net_cents)})`, '');
  }
  lines.push('Settlement:');
  const sorted = [...(a.settlement ?? [])]
    .sort((x, y) => y.net_cents - x.net_cents || a.nameOf(x.player_id).localeCompare(a.nameOf(y.player_id)));
  for (const s of sorted) {
    const verdict = s.net_cents > 0 ? `Receives ${moneyShort(s.net_cents)}`
      : s.net_cents < 0 ? `Owes ${moneyShort(s.net_cents)}`
        : 'Even';
    lines.push(`${a.nameOf(s.player_id)} – ${splitText(s, moneyShort)} → ${verdict}`);
  }
  lines.push('', 'Venmo payments/requests coming from Buzz.');
  return lines.join('\n');
}

/** iOS share sheet when available; clipboard otherwise. */
export async function shareText(title: string, text: string): Promise<'shared' | 'copied' | 'cancelled' | 'failed'> {
  const nav = (globalThis as {
    navigator?: { share?: (d: { title?: string; text: string }) => Promise<void>; clipboard?: { writeText(t: string): Promise<void> } };
  }).navigator;
  if (nav?.share) {
    try {
      await nav.share({ title, text });
      return 'shared';
    } catch (e) {
      if (e instanceof Error && e.name === 'AbortError') return 'cancelled';
    }
  }
  try {
    if (nav?.clipboard?.writeText) {
      await nav.clipboard.writeText(text);
      return 'copied';
    }
  } catch {
    /* fall through */
  }
  return 'failed';
}

export type CupPoolResultsFull = NonNullable<AnnounceInput['results']>;
export async function getCupResultsFull(poolId: string): Promise<CupPoolResultsFull | null> {
  const rows = await restGet<CupPoolResultsFull[]>(
    `cup_pool_results?pool_id=${eq(poolId)}&select=pool_total_cents,apool_pot_cents,actual_gross,apool_margin,` +
      'apool_winner_ids,cup_winners,favorite_ids,longest_shot_ids,best_bettor_ids,best_bettor_net_cents',
  );
  const r = rows[0];
  if (!r) return null;
  return {
    ...r,
    pool_total_cents: Number(r.pool_total_cents),
    apool_pot_cents: Number(r.apool_pot_cents),
    actual_gross: num(r.actual_gross),
    apool_margin: num(r.apool_margin),
    best_bettor_net_cents: num(r.best_bettor_net_cents),
    cup_winners: (r.cup_winners ?? []).map((w) => ({ ...w, total_cents: Number(w.total_cents), odds_to_one: num(w.odds_to_one) })),
  };
}

/** All A-Pool picks (readable by the group once the pool is closed). */
export async function getAllCupPicks(poolId: string): Promise<{ player_id: string; predicted_gross: number }[]> {
  return restGet(`cup_apool_picks?pool_id=${eq(poolId)}&select=player_id,predicted_gross`);
}
