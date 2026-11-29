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
import { WINDEX_CUP_GROUP_ID, restGet, type CupPool } from './cup';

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

/** cup_pools.subject_gross_override (RLS: super admin; frozen by the guard once resolved). */
export async function setSubjectGrossOverride(poolId: string, gross: number | null): Promise<void> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getStoredAccessToken();
  if (!token) throw new ApiError(401, 'Sign in first');
  const res = await fetch(`${base}/rest/v1/cup_pools?id=${eq(poolId)}&select=id`, {
    method: 'PATCH',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${token}`,
      apikey: getSupabaseAnonKey() || token,
      Prefer: 'return=representation',
    },
    body: JSON.stringify({ subject_gross_override: gross }),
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
    throw new ApiError(res.status, msg);
  }
  const rows = text ? (JSON.parse(text) as unknown[]) : [];
  if (rows.length !== 1) throw new ApiError(403, 'Save had no effect (are you signed in as the treasurer?).');
}

// ---- Settlement links + announcements ---------------------------------------

export const VENMO_NOTE_ENC = 'Windex%20Cup%202026%20-%20ATrain%20Pool%20%2B%20Parimutuel';

/** net > 0: the treasurer pays them; net < 0: the treasurer requests from them. */
export function venmoLink(handle: string, netCents: number): string {
  const txn = netCents > 0 ? 'pay' : 'charge';
  const amount = (Math.abs(netCents) / 100).toFixed(2);
  return `https://venmo.com/${encodeURIComponent(handle.trim().replace(/^@/, ''))}?txn=${txn}&amount=${amount}&note=${VENMO_NOTE_ENC}`;
}

export const money = (cents: number) => `$${(Math.abs(cents) / 100).toFixed(2)}`;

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
  /** Resolved only: everybody's net, any order. */
  settlement?: { player_id: string; net_cents: number }[];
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
      const guesses = r.apool_winner_ids
        .map((id) => {
          const g = a.apoolPicks?.find((p) => p.player_id === id)?.predicted_gross;
          return g == null ? a.nameOf(id) : `${a.nameOf(id)} (${g})`;
        })
        .join(', ');
      lines.push(
        `ATrain Pool: ${a.subjectName} shot ${r.actual_gross ?? '?'} gross.`,
        `Winning guess: ${guesses || 'none'}${r.apool_margin != null ? `, off by ${r.apool_margin}` : ''}. Pot ${money(r.apool_pot_cents)}.`,
      );
    }
    lines.push('');
  }
  if (r.best_bettor_ids.length && r.best_bettor_net_cents != null) {
    lines.push(`Best bettor: ${names(r.best_bettor_ids)} (${r.best_bettor_net_cents >= 0 ? '+' : '-'}${money(r.best_bettor_net_cents)})`, '');
  }
  lines.push('Settlement:');
  for (const s of [...(a.settlement ?? [])].sort((x, y) => y.net_cents - x.net_cents)) {
    lines.push(
      s.net_cents > 0 ? `  ${a.nameOf(s.player_id)}: Receives ${money(s.net_cents)}`
        : s.net_cents < 0 ? `  ${a.nameOf(s.player_id)}: Owes ${money(s.net_cents)}`
          : `  ${a.nameOf(s.player_id)}: Even`,
    );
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
