/**
 * Windex Cup betting — treasurer (super admin) data access. Schema: windex-api
 * migrations 063–065.
 *
 * cup_pools / cup_pool_finalists are written directly through PostgREST (RLS:
 * super admin only; guard triggers freeze config once the pool leaves draft).
 * Lifecycle moves only through RPCs (cup_open_pool here). Errors surface the
 * database's RAISE text verbatim.
 */
import { getAuthToken, writeHeaders } from './client';

const SUPABASE_URL = (
  typeof import.meta.env !== 'undefined' && import.meta.env.VITE_LATE_ADD_API_URL
    ? import.meta.env.VITE_LATE_ADD_API_URL
    : 'https://ftmqzxykwcccocogkjhc.supabase.co/functions/v1'
).replace(/\/functions\/v1\/?$/, '');

const ANON_KEY =
  typeof import.meta.env !== 'undefined' && import.meta.env.VITE_SUPABASE_ANON_KEY
    ? import.meta.env.VITE_SUPABASE_ANON_KEY
    : null;

export const WINDEX_CUP_GROUP_ID = '4kKh0sk1QpSvjPE6p8VNKA';
/** Default A-Pool subject: Alan Miller. */
export const DEFAULT_SUBJECT_PLAYER_ID = 'bqlxMT63OrpmLySa7nix';
export const DEFAULT_SOFT_DEADLINE_CENTS = 2000;

export type CupPoolStatus = 'draft' | 'open' | 'closed' | 'resolved' | 'settled';

export interface CupPool {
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
}

export interface CupFinalist {
  pool_id: string;
  player_id: string;
  is_attending: boolean;
  /** Set by cup_scratch_finalist (migration 066). */
  scratched_at: string | null;
}
export interface CupToteRow {
  finalist_player_id: string;
  total_cents: number;
  pool_total_cents: number;
  implied_pct: number | null;
  odds_to_one: number | null;
}
export interface CupProgressRow { player_id: string; milestone: 'not_started' | 'deadline_met' | 'complete'; has_apool_pick: boolean }
export interface CupMember { player_id: string; display_name: string; full_name: string | null }

function readHeaders(): Record<string, string> {
  const token = getAuthToken() ?? ANON_KEY;
  return {
    'Content-Type': 'application/json',
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
    ...(ANON_KEY ? { apikey: ANON_KEY } : {}),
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

async function parse<T>(res: Response): Promise<T> {
  const text = await res.text();
  if (!res.ok) {
    let msg = text || `HTTP ${res.status}`;
    try {
      const j = JSON.parse(text) as { message?: string; details?: string };
      if (j?.message) msg = j.details ? `${j.message} — ${j.details}` : j.message;
    } catch {
      /* keep raw text */
    }
    throw new Error(cupTerms(msg));
  }
  return (text ? JSON.parse(text) : undefined) as T;
}

const rest = (path: string) => `${SUPABASE_URL}/rest/v1/${path}`;
const eq = (v: string) => `eq.${encodeURIComponent(v)}`;

const POOL_COLUMNS =
  'id,group_id,season_id,subject_player_id,status,apool_stake_cents,parimutuel_max_cents,unit_cents,' +
  'min_self_stake_cents,soft_deadline_at,soft_deadline_cents,closes_at,subject_gross_override,times_closed,' +
  'opened_at,closed_at,created_at';

export async function listCupPools(): Promise<CupPool[]> {
  const res = await fetch(rest(`cup_pools?group_id=${eq(WINDEX_CUP_GROUP_ID)}&select=${POOL_COLUMNS}&order=created_at.desc`), {
    headers: readHeaders(),
  });
  return parse<CupPool[]>(res);
}

export interface CreateCupPoolInput {
  season_id: string;
  subject_player_id: string;
  soft_deadline_at: string | null;
  soft_deadline_cents: number | null;
  closes_at: string | null;
}

/** Insert a draft pool; every stake/payout setting takes the schema default. */
export async function createCupPool(input: CreateCupPoolInput): Promise<CupPool> {
  const res = await fetch(rest(`cup_pools?select=${POOL_COLUMNS}`), {
    method: 'POST',
    headers: writeHeaders({ Prefer: 'return=representation' }),
    body: JSON.stringify({ group_id: WINDEX_CUP_GROUP_ID, ...input }),
  });
  const rows = await parse<CupPool[]>(res);
  if (!rows?.length) throw new Error('Pool was not created (no row returned).');
  return rows[0];
}

export type CupPoolPatch = Partial<
  Pick<CupPool, 'soft_deadline_at' | 'soft_deadline_cents' | 'closes_at' | 'subject_gross_override'>
>;

/** PATCH and require exactly one row back, so an RLS no-op never reads as "saved". */
export async function updateCupPool(poolId: string, patch: CupPoolPatch): Promise<CupPool> {
  const res = await fetch(rest(`cup_pools?id=${eq(poolId)}&select=${POOL_COLUMNS}`), {
    method: 'PATCH',
    headers: writeHeaders({ Prefer: 'return=representation' }),
    body: JSON.stringify(patch),
  });
  const rows = await parse<CupPool[]>(res);
  if (rows?.length !== 1) throw new Error('Save had no effect (are you signed in as a super admin?).');
  return rows[0];
}

export async function deleteDraftCupPool(poolId: string): Promise<void> {
  const res = await fetch(rest(`cup_pools?id=${eq(poolId)}`), {
    method: 'DELETE',
    headers: writeHeaders({ Prefer: 'return=representation' }),
  });
  const rows = await parse<unknown[]>(res);
  if (rows?.length !== 1) throw new Error('Delete had no effect.');
}

export async function listFinalists(poolId: string): Promise<CupFinalist[]> {
  const res = await fetch(rest(`cup_pool_finalists?pool_id=${eq(poolId)}&select=pool_id,player_id,is_attending,scratched_at`), {
    headers: readHeaders(),
  });
  return parse<CupFinalist[]>(res);
}

/** "Attending" ticked: a finalist row that is always is_attending = true (one checkbox in the UI). */
export async function addFinalist(poolId: string, playerId: string): Promise<void> {
  const res = await fetch(rest('cup_pool_finalists'), {
    method: 'POST',
    headers: writeHeaders({ Prefer: 'return=minimal' }),
    body: JSON.stringify({ pool_id: poolId, player_id: playerId, is_attending: true }),
  });
  await parse<void>(res);
}

export async function removeFinalist(poolId: string, playerId: string): Promise<void> {
  const res = await fetch(rest(`cup_pool_finalists?pool_id=${eq(poolId)}&player_id=${eq(playerId)}`), {
    method: 'DELETE',
    headers: writeHeaders({ Prefer: 'return=representation' }),
  });
  const rows = await parse<unknown[]>(res);
  if (rows?.length !== 1) throw new Error('Remove had no effect.');
}

export async function openCupPool(poolId: string): Promise<void> {
  const res = await fetch(rest('rpc/cup_open_pool'), {
    method: 'POST',
    headers: writeHeaders(),
    body: JSON.stringify({ p_pool_id: poolId }),
  });
  await parse<void>(res);
}

export async function getCupTote(poolId: string): Promise<CupToteRow[]> {
  const res = await fetch(rest('rpc/get_cup_tote'), {
    method: 'POST',
    headers: readHeaders(),
    body: JSON.stringify({ p_pool_id: poolId }),
  });
  const rows = (await parse<CupToteRow[]>(res)) ?? [];
  return rows.map((r) => ({
    finalist_player_id: r.finalist_player_id,
    total_cents: Number(r.total_cents),
    pool_total_cents: Number(r.pool_total_cents),
    implied_pct: r.implied_pct == null ? null : Number(r.implied_pct),
    odds_to_one: r.odds_to_one == null ? null : Number(r.odds_to_one),
  }));
}

export async function getCupProgress(poolId: string): Promise<CupProgressRow[]> {
  const res = await fetch(rest(`cup_entry_progress?pool_id=${eq(poolId)}&select=player_id,milestone,has_apool_pick`), {
    headers: readHeaders(),
  });
  return parse<CupProgressRow[]>(res);
}

/** Current Windex Cup members: active membership AND not retired (the rule cup_entries_guard enforces). */
export async function listCurrentCupMembers(): Promise<CupMember[]> {
  const [mRes, pRes] = await Promise.all([
    fetch(rest(`group_members?group_id=${eq(WINDEX_CUP_GROUP_ID)}&is_active=eq.1&select=player_id`), { headers: readHeaders() }),
    fetch(rest('players?select=id,display_name,full_name,retired_at'), { headers: readHeaders() }),
  ]);
  const members = await parse<{ player_id: string }[]>(mRes);
  const players = await parse<{ id: string; display_name: string; full_name: string | null; retired_at: string | null }[]>(pRes);
  const byId = new Map(players.map((p) => [p.id, p]));
  return members
    .map((m) => byId.get(m.player_id))
    .filter((p): p is NonNullable<typeof p> => !!p && p.retired_at == null)
    .map((p) => ({ player_id: p.id, display_name: p.display_name, full_name: p.full_name }))
    .sort((a, b) => a.display_name.localeCompare(b.display_name));
}

/** display_name / full_name for any player ids (subject, retired finalists). */
export async function getPlayerLabels(ids: string[]): Promise<Map<string, CupMember>> {
  const unique = Array.from(new Set(ids.filter(Boolean)));
  if (!unique.length) return new Map();
  const res = await fetch(rest(`players?id=in.(${unique.map((i) => `"${i}"`).join(',')})&select=id,display_name,full_name`), {
    headers: readHeaders(),
  });
  const rows = await parse<{ id: string; display_name: string; full_name: string | null }[]>(res);
  return new Map(rows.map((r) => [r.id, { player_id: r.id, display_name: r.display_name, full_name: r.full_name }]));
}

// ---------------------------------------------------------------------------
// Release 2: live monitor, close / reopen, scratch, resolve, settlement.
// Every call is an RPC; the database enforces the treasurer rules and audits.
// ---------------------------------------------------------------------------

async function rpc<T>(name: string, body: Record<string, unknown>, write = true): Promise<T> {
  const res = await fetch(rest(`rpc/${name}`), {
    method: 'POST',
    headers: write ? writeHeaders() : readHeaders(),
    body: JSON.stringify(body),
  });
  return parse<T>(res);
}

/** Player rows owned by the signed-in user (the treasurer's own entries; excluded from treasurer pickers). */
export async function getMyPlayerIds(): Promise<string[]> {
  const token = getAuthToken();
  if (!token) return [];
  let sub: string | null = null;
  try {
    sub = (JSON.parse(atob(token.split('.')[1])) as { sub?: string }).sub ?? null;
  } catch {
    sub = null;
  }
  if (!sub) return [];
  const res = await fetch(rest(`players?user_id=${eq(sub)}&select=id`), { headers: readHeaders() });
  return (await parse<{ id: string }[]>(res)).map((r) => r.id);
}

export interface CupAuditRow {
  id: number;
  actor: string | null;
  action: string;
  target_player_id: string | null;
  details: Record<string, unknown>;
  /** NULL until the pool is closed. */
  sealed_details: Record<string, unknown> | null;
  created_at: string;
}
export const getCupAudit = (poolId: string) => rpc<CupAuditRow[]>('get_cup_audit', { p_pool_id: poolId }, false);

export interface CupWarning { kind: string; player_id: string }
export const getCupCloseWarnings = (poolId: string) => rpc<CupWarning[]>('cup_close_warnings', { p_pool_id: poolId });

export interface CupBettorViewRow {
  kind: 'ticket' | 'pick';
  ticket_id: string | null;
  finalist_player_id: string | null;
  amount_cents: number | null;
  is_auto: boolean | null;
  correction_of: string | null;
  predicted_gross: number | null;
  is_proxy: boolean | null;
  created_at: string;
}
export const treasurerViewBettor = (poolId: string, playerId: string, reason: string) =>
  rpc<CupBettorViewRow[]>('cup_treasurer_view_bettor', { p_pool_id: poolId, p_player_id: playerId, p_reason: reason });

export const voidCupTicket = (ticketId: string, reason: string) =>
  rpc<string>('cup_void_ticket', { p_ticket_id: ticketId, p_reason: reason });

export const proxyCupPick = (poolId: string, playerId: string, gross: number, reason: string) =>
  rpc<void>('cup_proxy_pick', { p_pool_id: poolId, p_player_id: playerId, p_predicted_gross: gross, p_reason: reason });

export const scratchCupFinalist = (poolId: string, playerId: string, reason: string) =>
  rpc<Record<string, unknown>>('cup_scratch_finalist', { p_pool_id: poolId, p_player_id: playerId, p_reason: reason });

export const closeCupPool = (poolId: string) => rpc<Record<string, unknown>>('cup_close_pool', { p_pool_id: poolId });
export const reopenCupPool = (poolId: string, reason: string) =>
  rpc<Record<string, unknown>>('cup_reopen_pool', { p_pool_id: poolId, p_reason: reason });

export interface CupPayoutPreviewRow {
  player_id: string;
  apool_payout_cents: number;
  parimutuel_payout_cents: number;
  owed_cents: number;
  net_cents: number;
  is_apool_winner: boolean;
}
export async function previewCupPayouts(poolId: string): Promise<CupPayoutPreviewRow[]> {
  const rows = (await rpc<CupPayoutPreviewRow[]>('cup_preview_payouts', { p_pool_id: poolId })) ?? [];
  return rows.map((r) => ({
    ...r,
    apool_payout_cents: Number(r.apool_payout_cents),
    parimutuel_payout_cents: Number(r.parimutuel_payout_cents),
    owed_cents: Number(r.owed_cents),
    net_cents: Number(r.net_cents),
  }));
}
export const resolveCupPool = (poolId: string) => rpc<Record<string, unknown>>('cup_resolve_pool', { p_pool_id: poolId });
export const unresolveCupPool = (poolId: string, reason: string) =>
  rpc<void>('cup_unresolve_pool', { p_pool_id: poolId, p_reason: reason });

export interface CupSettlementRow {
  player_id: string;
  display_name: string | null;
  venmo_handle: string | null;
  apool_payout_cents: number;
  parimutuel_payout_cents: number;
  owed_cents: number;
  net_cents: number;
  settlement_status: 'pending' | 'done';
  done_at: string | null;
}
export async function getCupSettlement(poolId: string): Promise<CupSettlementRow[]> {
  const rows = (await rpc<CupSettlementRow[]>('get_cup_settlement', { p_pool_id: poolId })) ?? [];
  return rows.map((r) => ({
    ...r,
    apool_payout_cents: Number(r.apool_payout_cents),
    parimutuel_payout_cents: Number(r.parimutuel_payout_cents),
    owed_cents: Number(r.owed_cents),
    net_cents: Number(r.net_cents),
  }));
}
export const setCupSettlement = (poolId: string, playerId: string, done: boolean) =>
  rpc<string>('cup_set_settlement', { p_pool_id: poolId, p_player_id: playerId, p_done: done });

export interface CupChampionshipRow { player_id: string; place: number | null; gross_score: number | null }
/** Finishing order + gross straight from championship_results (read-only here; edited on /cup-champions). */
export async function getCupChampionshipRows(seasonId: string): Promise<CupChampionshipRow[]> {
  const res = await fetch(
    rest(`championship_results?season_id=${eq(seasonId)}&select=player_id,place,gross_score&order=place.asc.nullslast`),
    { headers: readHeaders() },
  );
  const rows = await parse<CupChampionshipRow[]>(res);
  return rows.map((r) => ({ ...r, gross_score: r.gross_score == null ? null : Number(r.gross_score) }));
}

/** Venmo link: txn=pay when the treasurer pays the player (net > 0), charge when requesting (net < 0). */
export function venmoLink(handle: string, netCents: number): string {
  const txn = netCents > 0 ? 'pay' : 'charge';
  const amount = (Math.abs(netCents) / 100).toFixed(2);
  return (
    `https://venmo.com/${encodeURIComponent(handle.trim().replace(/^@/, ''))}?txn=${txn}&amount=${amount}` +
    '&note=Windex%20Cup%202026%20-%20ATrain%20Pool%20%2B%20Parimutuel'
  );
}
