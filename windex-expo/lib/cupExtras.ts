/**
 * Windex Cup Extras ledger (migration 071): merch / pizza / beer charges,
 * payments, Venmo requests and expenses. Kept apart from cup betting
 * settlement — never combined into betting nets, its own Venmo note.
 */
import { rpcFetch } from './api';
import { restGet } from './cup';

const eq = (v: string) => `eq.${encodeURIComponent(v)}`;

export const EXTRAS_VENMO_NOTE = 'Windex Cup 2026 – Extras';

export type ExtrasChargeLine = { item_id: string; name: string; qty: number; unit_price_cents: number; amount_cents: number };
export type ExtrasPaymentLine = { id: string; amount_cents: number; paid_on: string; note: string | null };

export type ExtrasLedgerRow = {
  player_id: string;
  display_name: string | null;
  venmo_handle: string | null;
  charges_cents: number;
  payments_cents: number;
  /** charges − payments: > 0 they owe; < 0 a credit to refund. */
  balance_cents: number;
  charges: ExtrasChargeLine[];
  payments: ExtrasPaymentLine[];
  last_request_cents: number | null;
  last_request_on: string | null;
  /** The last request was recorded after the last payment — still awaiting payment. */
  request_open: boolean;
};

export type ExtrasSummary = {
  charged_cents: number;
  collected_cents: number;
  spent_cents: number;
  outstanding_cents: number;
  treasurer_out_of_pocket_cents: number;
  projected_out_of_pocket_cents: number;
};

export type ExtrasItem = { id: string; name: string; price_cents: number; required_for_attending: boolean; sort_order: number };
export type ExtrasExpense = {
  id: string; payee: string; payee_player_id: string | null; amount_cents: number; paid_on: string; purpose: string;
};
export type MyExtrasRow = { player_id: string; kind: 'charge' | 'payment'; label: string; qty: number | null; amount_cents: number; on_date: string };

const n = (v: unknown) => Number(v);
const nn = (v: unknown) => (v == null ? null : Number(v));

export async function getExtrasLedger(poolId: string): Promise<ExtrasLedgerRow[]> {
  const rows = (await rpcFetch<ExtrasLedgerRow[]>('get_cup_extras_ledger', { p_pool_id: poolId })) ?? [];
  return rows.map((r) => ({
    ...r,
    charges_cents: n(r.charges_cents),
    payments_cents: n(r.payments_cents),
    balance_cents: n(r.balance_cents),
    charges: (r.charges ?? []).map((c) => ({ ...c, qty: n(c.qty), unit_price_cents: n(c.unit_price_cents), amount_cents: n(c.amount_cents) })),
    payments: (r.payments ?? []).map((p) => ({ ...p, amount_cents: n(p.amount_cents) })),
    last_request_cents: nn(r.last_request_cents),
    request_open: !!r.request_open,
  }));
}

export async function getExtrasSummary(poolId: string): Promise<ExtrasSummary | null> {
  const rows = (await rpcFetch<ExtrasSummary[]>('get_cup_extras_summary', { p_pool_id: poolId })) ?? [];
  const r = rows[0];
  if (!r) return null;
  return {
    charged_cents: n(r.charged_cents),
    collected_cents: n(r.collected_cents),
    spent_cents: n(r.spent_cents),
    outstanding_cents: n(r.outstanding_cents),
    treasurer_out_of_pocket_cents: n(r.treasurer_out_of_pocket_cents),
    projected_out_of_pocket_cents: n(r.projected_out_of_pocket_cents),
  };
}

export async function getExtrasItems(poolId: string): Promise<ExtrasItem[]> {
  const rows = await restGet<ExtrasItem[]>(
    `cup_extra_items?pool_id=${eq(poolId)}&select=id,name,price_cents,required_for_attending,sort_order&order=sort_order,name`,
  );
  return rows.map((r) => ({ ...r, price_cents: n(r.price_cents) }));
}

export async function getExtrasExpenses(poolId: string): Promise<ExtrasExpense[]> {
  const rows = await restGet<ExtrasExpense[]>(
    `cup_extra_expenses?pool_id=${eq(poolId)}&select=id,payee,payee_player_id,amount_cents,paid_on,purpose&order=paid_on,created_at`,
  );
  return rows.map((r) => ({ ...r, amount_cents: n(r.amount_cents) }));
}

export async function getMyExtras(poolId: string): Promise<MyExtrasRow[]> {
  const rows = (await rpcFetch<MyExtrasRow[]>('get_my_cup_extras', { p_pool_id: poolId })) ?? [];
  return rows.map((r) => ({ ...r, amount_cents: n(r.amount_cents), qty: nn(r.qty) }));
}

export const recordExtrasRequest = (poolId: string, playerId: string, cents: number, on: string, note?: string) =>
  rpcFetch<string>('cup_extra_request_record', {
    p_pool_id: poolId, p_player_id: playerId, p_amount_cents: cents, p_requested_on: on, p_note: note ?? null,
  });
export const addExtrasPayment = (poolId: string, playerId: string, cents: number, on: string, note?: string) =>
  rpcFetch<string>('cup_extra_payment_add', {
    p_pool_id: poolId, p_player_id: playerId, p_amount_cents: cents, p_paid_on: on, p_note: note ?? null,
  });
export const deleteExtrasPayment = (paymentId: string) =>
  rpcFetch<void>('cup_extra_payment_delete', { p_payment_id: paymentId });
export const setExtrasCharge = (poolId: string, playerId: string, itemId: string, qty: number) =>
  rpcFetch<string | null>('cup_extra_charge_set', { p_pool_id: poolId, p_player_id: playerId, p_item_id: itemId, p_qty: qty });
export const chargeExtrasAttendees = (poolId: string, playerIds: string[]) =>
  rpcFetch<number>('cup_extra_charge_attendees', { p_pool_id: poolId, p_player_ids: playerIds });
export const upsertExtrasItem = (poolId: string, itemId: string | null, name: string, priceCents: number, required: boolean, sort: number) =>
  rpcFetch<string>('cup_extra_item_upsert', {
    p_pool_id: poolId, p_item_id: itemId, p_name: name, p_price_cents: priceCents, p_required: required, p_sort: sort,
  });
export const addExtrasExpense = (poolId: string, payee: string, payeePlayerId: string | null, cents: number, on: string, purpose: string) =>
  rpcFetch<string>('cup_extra_expense_add', {
    p_pool_id: poolId, p_payee: payee, p_payee_player_id: payeePlayerId, p_amount_cents: cents, p_paid_on: on, p_purpose: purpose,
  });
export const deleteExtrasExpense = (expenseId: string) =>
  rpcFetch<void>('cup_extra_expense_delete', { p_expense_id: expenseId });

/** Today on this device, YYYY-MM-DD. */
export function todayISO(): string {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}
/** "Dec 10" from YYYY-MM-DD (no timezone shift). */
export function shortDate(iso: string): string {
  const [y, m, d] = iso.slice(0, 10).split('-').map(Number);
  return new Date(y, m - 1, d).toLocaleDateString('en-US', { month: 'short', day: 'numeric' });
}
/** "$140" when whole dollars, "$12.50" otherwise. */
export const dollars = (cents: number) => {
  const c = Math.abs(cents);
  return c % 100 === 0 ? `$${c / 100}` : `$${(c / 100).toFixed(2)}`;
};
/** Parse "140" / "$12.50" to cents; null when not a positive amount. */
export function parseCents(text: string): number | null {
  const t = text.replace(/[$,\s]/g, '');
  if (!/^\d+(\.\d{1,2})?$/.test(t)) return null;
  const c = Math.round(Number(t) * 100);
  return c > 0 ? c : null;
}
export const isISODate = (s: string) => /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(new Date(s).getTime());
