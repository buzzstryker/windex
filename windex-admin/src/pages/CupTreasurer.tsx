/**
 * Release 2 treasurer cards for /cup-betting: live monitor + corrections, close /
 * reopen, results + resolve, settlement. Every action is an RPC; database errors
 * are shown verbatim. Treasurer pickers never offer the treasurer's own player
 * rows (the database refuses them too — self-dealing block).
 */
import { Link } from 'react-router-dom';
import { useEffect, useState, type ReactNode } from 'react';
import { ConfirmModal } from '../components/ConfirmModal';
import {
  closeCupPool,
  getCupAudit,
  getCupChampionshipRows,
  getCupCloseWarnings,
  getCupSettlement,
  previewCupPayouts,
  proxyCupPick,
  reopenCupPool,
  resolveCupPool,
  scratchCupFinalist,
  setCupSettlement,
  treasurerViewBettor,
  unresolveCupPool,
  updateCupPool,
  venmoLink,
  voidCupTicket,
  type CupAuditRow,
  type CupBettorViewRow,
  type CupChampionshipRow,
  type CupFinalist,
  type CupPayoutPreviewRow,
  type CupPool,
  type CupProgressRow,
  type CupSettlementRow,
  type CupWarning,
} from '../api/cupBetting';

export const money = (c: number | null | undefined) => (c == null ? '—' : `$${(c / 100).toFixed(2)}`);
const errText = (e: unknown) => (e instanceof Error ? e.message : String(e));
const fmtWhen = (iso: string | null) =>
  iso ? new Date(iso).toLocaleString('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }) : '—';

const WARNING_TEXT: Record<string, string> = {
  attendee_not_entered: 'attending but has not entered (no auto-placement, owes $0)',
  entrant_without_apool_pick: 'entered without an ATrain Pool pick (left out of the ATrain Pool)',
};

const ACTION_TEXT: Record<string, string> = {
  open: 'Opened betting',
  close: 'Closed',
  reopen: 'Reopened',
  view_bettor: 'Viewed bettor',
  void_ticket: 'Voided ticket',
  proxy_pick: 'Proxy ATrain Pool pick',
  correct_pick: 'Corrected ATrain Pool pick',
  scratch: 'Scratched',
  resolve: 'Resolved',
  unresolve: 'Unresolved',
  settlement_done: 'Settlement done',
  settlement_pending: 'Settlement pending',
};

/** ConfirmModal with a required reason field. */
function ReasonModal({ open, title, confirmLabel, destructive, busy, error, children, onConfirm, onCancel }: {
  open: boolean;
  title: string;
  confirmLabel: string;
  destructive?: boolean;
  busy: boolean;
  error: string | null;
  children?: ReactNode;
  onConfirm: (reason: string) => void;
  onCancel: () => void;
}) {
  const [reason, setReason] = useState('');
  const [local, setLocal] = useState<string | null>(null);
  useEffect(() => {
    if (open) {
      setReason('');
      setLocal(null);
    }
  }, [open]);
  return (
    <ConfirmModal
      open={open}
      title={title}
      confirmLabel={confirmLabel}
      destructive={destructive}
      busy={busy}
      errorMessage={local ?? error}
      onConfirm={() => {
        if (!reason.trim()) {
          setLocal('A reason is required.');
          return;
        }
        setLocal(null);
        onConfirm(reason.trim());
      }}
      onCancel={onCancel}
    >
      {children}
      <label className="cup-label" htmlFor="cup-reason">Reason (in the audit log; sealed until close)</label>
      <textarea id="cup-reason" className="cup-input" rows={3} value={reason} onChange={(e) => setReason(e.target.value)} />
    </ConfirmModal>
  );
}

// ---------------------------------------------------------------------------
// Scratch (per attending finalist, open/closed) — rendered inside the Attending card.
// ---------------------------------------------------------------------------

export function ScratchButton({ pool, finalist, name, isSubject, onDone }: {
  pool: CupPool;
  finalist: CupFinalist;
  name: string;
  isSubject: boolean;
  onDone: (msg: string) => Promise<void>;
}) {
  const [open, setOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  if (finalist.scratched_at) return <span className="cup-muted">Scratched {fmtWhen(finalist.scratched_at)}</span>;
  if (pool.status !== 'open' && pool.status !== 'closed') return <span className="cup-done">Attending</span>;
  return (
    <>
      <button type="button" className="btn btn-secondary" onClick={() => { setErr(null); setOpen(true); }}>Scratch</button>
      <ReasonModal
        open={open}
        title={`Scratch ${name}?`}
        confirmLabel="Scratch"
        destructive
        busy={busy}
        error={err}
        onCancel={() => { if (!busy) setOpen(false); }}
        onConfirm={async (reason) => {
          setBusy(true);
          setErr(null);
          try {
            await scratchCupFinalist(pool.id, finalist.player_id, reason);
            setOpen(false);
            await onDone(`${name} scratched — bets on them refunded`);
          } catch (e) {
            setErr(errText(e));
          } finally {
            setBusy(false);
          }
        }}
      >
        <p>
          Only for someone who will not play. An attending player who tees off and withdraws is <b>not</b> scratched.
          Every bet on {name} is voided and they are no longer attending; their own bets on others and their ATrain Pool pick stand.
        </p>
        {pool.status === 'closed' && (
          <p>
            The pool is closed: this reopens, scratches and re-closes in one step. Freed money of other attending players goes
            on themselves; players not attending simply owe less. Bettors stay locked out.
          </p>
        )}
        {isSubject && <p><b>{name} is the ATrain Pool subject: the ATrain Pool becomes void and every pick is refunded.</b></p>}
        <p>This cannot be undone.</p>
      </ReasonModal>
    </>
  );
}

// ---------------------------------------------------------------------------
// Live monitor: audit log, close warnings, treasurer corrections.
// ---------------------------------------------------------------------------

export function MonitorCard({ pool, progress, myIds, nameOf, onChanged }: {
  pool: CupPool;
  progress: CupProgressRow[];
  myIds: string[];
  nameOf: (id: string) => string;
  onChanged: (msg: string) => Promise<void>;
}) {
  const [audit, setAudit] = useState<CupAuditRow[]>([]);
  const [warnings, setWarnings] = useState<CupWarning[]>([]);
  const [err, setErr] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    Promise.all([getCupAudit(pool.id), pool.status === 'open' ? getCupCloseWarnings(pool.id) : Promise.resolve([])])
      .then(([a, w]) => {
        if (cancelled) return;
        setAudit(a ?? []);
        setWarnings(w ?? []);
        setErr(null);
      })
      .catch((e) => { if (!cancelled) setErr(errText(e)); });
    return () => { cancelled = true; };
  }, [pool.id, pool.status, pool.times_closed, tick]);

  const refresh = async (msg: string) => {
    setTick((t) => t + 1);
    await onChanged(msg);
  };

  return (
    <>
      {pool.status === 'open' && (
        <div className="card">
          <h2>Close warnings ({warnings.length})</h2>
          {warnings.length === 0 ? (
            <p className="cup-hint">None.</p>
          ) : (
            <ul className="cup-list">
              {warnings.map((w) => (
                <li key={w.kind + w.player_id} className="cup-list-row">
                  <span className="cup-name"><b>{nameOf(w.player_id)}</b> {WARNING_TEXT[w.kind] ?? w.kind}</span>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
      {pool.status === 'open' && (
        <CorrectionsCard pool={pool} progress={progress} myIds={myIds} nameOf={nameOf} onChanged={refresh} />
      )}
      <div className="card">
        <div className="cup-row">
          <h2 style={{ margin: 0 }}>Audit log ({audit.length})</h2>
          <button type="button" className="btn btn-secondary" onClick={() => setTick((t) => t + 1)}>Refresh</button>
        </div>
        <p className="cup-hint">Visible to every member live. Reasons and amounts unseal at close.</p>
        {err && <div className="cup-error-text">{err}</div>}
        <ul className="cup-list">
          {[...audit].reverse().map((a) => {
            const reason = a.sealed_details && typeof a.sealed_details.reason === 'string' ? a.sealed_details.reason : null;
            return (
              <li key={a.id} className="cup-list-row" style={{ alignItems: 'flex-start' }}>
                <span className="cup-name">
                  <b>{ACTION_TEXT[a.action] ?? a.action}</b>
                  {a.target_player_id ? ` · ${nameOf(a.target_player_id)}` : ''}
                  {reason && <span className="cup-muted"> — {reason}</span>}
                  {!a.sealed_details && a.action !== 'open' && <span className="cup-muted"> (sealed)</span>}
                </span>
                <span className="cup-muted" style={{ whiteSpace: 'nowrap' }}>{fmtWhen(a.created_at)}</span>
              </li>
            );
          })}
        </ul>
      </div>
    </>
  );
}

function CorrectionsCard({ pool, progress, myIds, nameOf, onChanged }: {
  pool: CupPool;
  progress: CupProgressRow[];
  myIds: string[];
  nameOf: (id: string) => string;
  onChanged: (msg: string) => Promise<void>;
}) {
  const bettors = progress
    .map((p) => p.player_id)
    .filter((id) => !myIds.includes(id))
    .sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const [bettor, setBettor] = useState('');
  const [reason, setReason] = useState('');
  const [gross, setGross] = useState('');
  const [rows, setRows] = useState<CupBettorViewRow[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const hasPick = progress.find((p) => p.player_id === bettor)?.has_apool_pick ?? false;

  const need = () => {
    if (!bettor) return 'Pick a bettor.';
    if (!reason.trim()) return 'A reason is required.';
    return null;
  };
  const run = async (fn: () => Promise<void>) => {
    const n = need();
    if (n) { setErr(n); return; }
    setBusy(true);
    setErr(null);
    try { await fn(); } catch (e) { setErr(errText(e)); } finally { setBusy(false); }
  };

  const voided = new Set((rows ?? []).filter((r) => r.correction_of).map((r) => r.correction_of as string));

  return (
    <div className="card">
      <h2>Treasurer corrections</h2>
      <p className="cup-hint">Each action needs a reason and is audited. Your own entries are not listed.</p>
      <div className="cup-field">
        <label className="cup-label" htmlFor="cup-bettor">Bettor</label>
        <select id="cup-bettor" className="cup-input" value={bettor} onChange={(e) => { setBettor(e.target.value); setRows(null); setErr(null); }}>
          <option value="">Choose…</option>
          {bettors.map((id) => <option key={id} value={id}>{nameOf(id)}</option>)}
        </select>
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="cup-corr-reason">Reason</label>
        <input id="cup-corr-reason" className="cup-input" value={reason} onChange={(e) => setReason(e.target.value)} />
      </div>
      {err && <div className="cup-error-text">{err}</div>}
      <div className="cup-actions">
        <button type="button" className="btn btn-secondary cup-btn" disabled={busy}
          onClick={() => run(async () => {
            setRows(await treasurerViewBettor(pool.id, bettor, reason.trim()));
            await onChanged('Viewed (audited)');
          })}>
          View bettor
        </button>
      </div>

      {rows && (
        <ul className="cup-list" style={{ marginTop: 10 }}>
          {rows.length === 0 && <li className="cup-list-row cup-muted">No tickets or pick.</li>}
          {rows.map((r, i) => (
            <li key={r.ticket_id ?? `pick-${i}`} className="cup-list-row">
              {r.kind === 'pick' ? (
                <span className="cup-name">ATrain Pool pick <b>{r.predicted_gross}</b>{r.is_proxy ? ' (proxy)' : ''}</span>
              ) : (
                <>
                  <span className="cup-name" style={r.correction_of || voided.has(r.ticket_id ?? '') ? { textDecoration: 'line-through', color: '#888' } : undefined}>
                    {money(r.amount_cents)} on {nameOf(r.finalist_player_id ?? '')}
                    {r.is_auto ? ' (auto)' : ''}{r.correction_of ? ' (void)' : ''}
                  </span>
                  {!r.correction_of && !r.is_auto && !voided.has(r.ticket_id ?? '') && (
                    <button type="button" className="btn btn-secondary" disabled={busy}
                      onClick={() => run(async () => {
                        const id = await voidCupTicket(r.ticket_id as string, reason.trim());
                        // Show the reversal locally instead of a second (audited) view.
                        setRows((cur) => [...(cur ?? []), { ...r, ticket_id: id, amount_cents: -(r.amount_cents ?? 0), correction_of: r.ticket_id }]);
                        await onChanged('Ticket voided');
                      })}>
                      Void
                    </button>
                  )}
                </>
              )}
            </li>
          ))}
        </ul>
      )}

      {bettor && !hasPick && pool.apool_stake_cents > 0 && (
        <div className="cup-field" style={{ marginTop: 14 }}>
          <label className="cup-label" htmlFor="cup-proxy">Proxy ATrain Pool pick for {nameOf(bettor)} (gross)</label>
          <input id="cup-proxy" className="cup-input" inputMode="numeric" value={gross}
            onChange={(e) => setGross(e.target.value.replace(/[^0-9]/g, ''))} />
          <div className="cup-actions">
            <button type="button" className="btn btn-primary cup-btn" disabled={busy || !gross}
              onClick={() => run(async () => {
                await proxyCupPick(pool.id, bettor, Number(gross), reason.trim());
                setGross('');
                await onChanged('Proxy pick saved');
              })}>
              Submit proxy pick
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

// ---------------------------------------------------------------------------
// Close / reopen
// ---------------------------------------------------------------------------

export function CloseCard({ pool, nameOf, onChanged }: {
  pool: CupPool;
  nameOf: (id: string) => string;
  onChanged: (msg: string) => Promise<void>;
}) {
  const [mode, setMode] = useState<'close' | 'reopen' | null>(null);
  const [warnings, setWarnings] = useState<CupWarning[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const startClose = async () => {
    setErr(null);
    setWarnings(null);
    setMode('close');
    try { setWarnings(await getCupCloseWarnings(pool.id)); } catch (e) { setErr(errText(e)); }
  };

  return (
    <div className="card">
      <h2>{pool.status === 'open' ? 'Close betting' : 'Reopen betting'}</h2>
      {pool.status === 'open' ? (
        <>
          <p className="cup-hint">Bell: {fmtWhen(pool.closes_at)}. Close freezes the odds and auto-places each entered attending player's unplaced balance on themselves.</p>
          <button type="button" className="btn btn-primary cup-btn" onClick={startClose}>Close betting…</button>
        </>
      ) : (
        <>
          <p className="cup-hint">Reopen drops the closing snapshot and reverses the auto tickets. You stay locked out of betting.</p>
          <button type="button" className="btn btn-secondary cup-btn" onClick={() => { setErr(null); setMode('reopen'); }}>Reopen…</button>
        </>
      )}

      <ConfirmModal
        open={mode === 'close'}
        title="Close betting now?"
        confirmLabel="Close betting"
        busy={busy}
        errorMessage={err}
        onCancel={() => { if (!busy) setMode(null); }}
        onConfirm={async () => {
          setBusy(true);
          setErr(null);
          try {
            await closeCupPool(pool.id);
            setMode(null);
            await onChanged('Betting closed — odds frozen');
          } catch (e) {
            setErr(errText(e));
          } finally {
            setBusy(false);
          }
        }}
      >
        {warnings === null ? (
          <p>Loading warnings…</p>
        ) : warnings.length === 0 ? (
          <p>No warnings.</p>
        ) : (
          <>
            <p>Warnings (close is not blocked by these):</p>
            <ul>
              {warnings.map((w) => <li key={w.kind + w.player_id}><b>{nameOf(w.player_id)}</b> {WARNING_TEXT[w.kind] ?? w.kind}</li>)}
            </ul>
          </>
        )}
      </ConfirmModal>

      <ReasonModal
        open={mode === 'reopen'}
        title="Reopen betting?"
        confirmLabel="Reopen"
        busy={busy}
        error={err}
        onCancel={() => { if (!busy) setMode(null); }}
        onConfirm={async (reason) => {
          setBusy(true);
          setErr(null);
          try {
            await reopenCupPool(pool.id, reason);
            setMode(null);
            await onChanged('Pool reopened');
          } catch (e) {
            setErr(errText(e));
          } finally {
            setBusy(false);
          }
        }}
      >
        <p>If the bell has passed, move it later in Deadlines first or bettors still cannot bet.</p>
      </ReasonModal>
    </div>
  );
}

// ---------------------------------------------------------------------------
// Results (closed) + resolve / unresolve
// ---------------------------------------------------------------------------

export function ResultsCard({ pool, finalists, subjectName, nameOf, onPoolSaved, onChanged }: {
  pool: CupPool;
  finalists: CupFinalist[];
  subjectName: string;
  nameOf: (id: string) => string;
  onPoolSaved: (p: CupPool) => void;
  onChanged: (msg: string) => Promise<void>;
}) {
  const [rows, setRows] = useState<CupChampionshipRow[]>([]);
  const [override, setOverride] = useState(pool.subject_gross_override == null ? '' : String(pool.subject_gross_override));
  const [preview, setPreview] = useState<CupPayoutPreviewRow[] | null>(null);
  const [mode, setMode] = useState<'resolve' | 'unresolve' | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [modalErr, setModalErr] = useState<string | null>(null);

  useEffect(() => {
    getCupChampionshipRows(pool.season_id).then(setRows).catch((e) => setErr(errText(e)));
  }, [pool.season_id, pool.status]);
  useEffect(() => {
    setOverride(pool.subject_gross_override == null ? '' : String(pool.subject_gross_override));
  }, [pool.subject_gross_override]);

  const scratched = new Set(finalists.filter((f) => f.scratched_at).map((f) => f.player_id));
  const finalistIds = new Set(finalists.map((f) => f.player_id));
  const order = rows.filter((r) => finalistIds.has(r.player_id) && r.place != null);
  const champGross = rows.find((r) => r.player_id === pool.subject_player_id)?.gross_score ?? null;
  const apoolVoid = scratched.has(pool.subject_player_id);
  const closed = pool.status === 'closed';

  const saveOverride = async () => {
    setErr(null);
    const v = override.trim() === '' ? null : Number(override);
    if (v != null && (!Number.isInteger(v) || v <= 0)) {
      setErr('Gross must be a whole number of strokes.');
      return;
    }
    setBusy(true);
    try {
      onPoolSaved(await updateCupPool(pool.id, { subject_gross_override: v }));
      setPreview(null);
    } catch (e) {
      setErr(errText(e));
    } finally {
      setBusy(false);
    }
  };

  const runPreview = async () => {
    setErr(null);
    setBusy(true);
    try { setPreview(await previewCupPayouts(pool.id)); } catch (e) { setPreview(null); setErr(errText(e)); } finally { setBusy(false); }
  };

  return (
    <div className="card">
      <h2>Results</h2>
      <div className="cup-row">
        <span className="cup-label" style={{ margin: 0 }}>Finishing order</span>
        <Link to="/cup-champions">Edit on Cup Champions →</Link>
      </div>
      {order.length === 0 ? (
        <p className="cup-hint">No places recorded for the attending players yet.</p>
      ) : (
        <ul className="cup-list">
          {order.map((r) => (
            <li key={r.player_id} className="cup-list-row">
              <span style={{ width: 28 }}>{r.place}</span>
              <span className="cup-name" style={scratched.has(r.player_id) ? { textDecoration: 'line-through', color: '#888' } : undefined}>
                {nameOf(r.player_id)}{scratched.has(r.player_id) ? ' (scratched — ignored)' : ''}
              </span>
            </li>
          ))}
        </ul>
      )}

      <div className="cup-field" style={{ marginTop: 14 }}>
        <span className="cup-label">{subjectName} — GROSS</span>
        {apoolVoid ? (
          <div className="cup-muted">ATrain Pool void (subject scratched). No gross needed.</div>
        ) : champGross != null ? (
          <div><b>{champGross}</b> <span className="cup-muted">from championship results</span>
            {pool.subject_gross_override != null && pool.subject_gross_override !== champGross && (
              <div className="cup-error-text">Interim entry {pool.subject_gross_override} differs — clear it below to resolve.</div>
            )}
          </div>
        ) : (
          <div className="cup-muted">Not in championship results yet — enter it here (interim).</div>
        )}
        {!apoolVoid && closed && (champGross == null || pool.subject_gross_override != null) && (
          <div className="cup-actions">
            <input className="cup-input" style={{ flex: 1, minWidth: 120 }} inputMode="numeric" placeholder="Gross"
              value={override} onChange={(e) => setOverride(e.target.value.replace(/[^0-9]/g, ''))} />
            <button type="button" className="btn btn-secondary cup-btn" disabled={busy} onClick={saveOverride}>Save gross</button>
          </div>
        )}
      </div>
      {err && <div className="cup-error-text">{err}</div>}

      {closed && (
        <>
          <div className="cup-actions">
            <button type="button" className="btn btn-secondary cup-btn" disabled={busy} onClick={runPreview}>Preview payouts</button>
            <button type="button" className="btn btn-primary cup-btn" disabled={busy || !preview}
              onClick={() => { setModalErr(null); setMode('resolve'); }}>
              Resolve…
            </button>
          </div>
          {preview && <PayoutTable rows={preview} nameOf={nameOf} />}
        </>
      )}
      {(pool.status === 'resolved' || pool.status === 'settled') && (
        <div className="cup-actions">
          <button type="button" className="btn btn-secondary cup-btn" onClick={() => { setModalErr(null); setMode('unresolve'); }}>Unresolve…</button>
        </div>
      )}

      <ConfirmModal
        open={mode === 'resolve'}
        title="Resolve the pool?"
        confirmLabel="Resolve"
        busy={busy}
        errorMessage={modalErr}
        onCancel={() => { if (!busy) setMode(null); }}
        onConfirm={async () => {
          setBusy(true);
          setModalErr(null);
          try {
            await resolveCupPool(pool.id);
            setMode(null);
            await onChanged('Resolved — settlement ready');
          } catch (e) {
            setModalErr(errText(e));
          } finally {
            setBusy(false);
          }
        }}
      >
        <p>Writes the payouts shown in the preview and opens settlement. Players see their results immediately.</p>
      </ConfirmModal>
      <ReasonModal
        open={mode === 'unresolve'}
        title="Unresolve?"
        confirmLabel="Unresolve"
        destructive
        busy={busy}
        error={modalErr}
        onCancel={() => { if (!busy) setMode(null); }}
        onConfirm={async (reason) => {
          setBusy(true);
          setModalErr(null);
          try {
            await unresolveCupPool(pool.id, reason);
            setMode(null);
            setPreview(null);
            await onChanged('Unresolved — back to closed');
          } catch (e) {
            setModalErr(errText(e));
          } finally {
            setBusy(false);
          }
        }}
      >
        <p>Deletes the payouts. Refused once any settlement is marked done (mark it pending first).</p>
      </ReasonModal>
    </div>
  );
}

function PayoutTable({ rows, nameOf }: { rows: CupPayoutPreviewRow[]; nameOf: (id: string) => string }) {
  const sorted = [...rows].sort((a, b) => b.net_cents - a.net_cents);
  const sum = rows.reduce((s, r) => s + r.net_cents, 0);
  return (
    <table className="cup-table" style={{ marginTop: 10 }}>
      <thead><tr><th>Player</th><th>ATrain Pool</th><th>Pari</th><th>Owed</th><th>Net</th></tr></thead>
      <tbody>
        {sorted.map((r) => (
          <tr key={r.player_id}>
            <td>{nameOf(r.player_id)}{r.is_apool_winner ? ' ★' : ''}</td>
            <td>{money(r.apool_payout_cents)}</td>
            <td>{money(r.parimutuel_payout_cents)}</td>
            <td>{money(r.owed_cents)}</td>
            <td style={{ fontWeight: 600 }}>{money(r.net_cents)}</td>
          </tr>
        ))}
      </tbody>
      <tfoot><tr><td colSpan={4}>Sum of nets</td><td style={{ fontWeight: 600 }}>{money(sum)}</td></tr></tfoot>
    </table>
  );
}

// ---------------------------------------------------------------------------
// Settlement (resolved / settled)
// ---------------------------------------------------------------------------

export function SettlementCard({ pool, myIds, nameOf, onChanged }: {
  pool: CupPool;
  myIds: string[];
  nameOf: (id: string) => string;
  onChanged: (msg: string) => Promise<void>;
}) {
  const [rows, setRows] = useState<CupSettlementRow[]>([]);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    getCupSettlement(pool.id)
      .then((r) => setRows([...r].sort((a, b) => b.net_cents - a.net_cents || a.player_id.localeCompare(b.player_id))))
      .catch((e) => setErr(errText(e)));
  }, [pool.id, pool.status, tick]);

  const sum = rows.reduce((s, r) => s + r.net_cents, 0);
  const pending = rows.filter((r) => r.settlement_status === 'pending').length;

  const toggle = async (r: CupSettlementRow) => {
    setErr(null);
    setBusyId(r.player_id);
    try {
      await setCupSettlement(pool.id, r.player_id, r.settlement_status !== 'done');
      setTick((t) => t + 1);
      await onChanged(r.settlement_status === 'done' ? 'Marked pending' : 'Marked done');
    } catch (e) {
      setErr(errText(e));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <div className="card">
      <h2>Settlement · {pending} pending</h2>
      <p className="cup-hint">Tapping a Venmo link changes nothing here — mark each row done once the money has moved.</p>
      {err && <div className="cup-error-text">{err}</div>}
      <ul className="cup-list">
        {rows.map((r) => {
          const mine = myIds.includes(r.player_id);
          const name = r.display_name ?? nameOf(r.player_id);
          const handle = r.venmo_handle?.trim() || null;
          return (
            <li key={r.player_id} className="cup-list-row" style={{ flexWrap: 'wrap' }}>
              <span className="cup-name">
                <b>{name}</b>{' '}
                <span style={{ color: r.net_cents > 0 ? '#2e7d32' : r.net_cents < 0 ? '#c62828' : '#666' }}>
                  {r.net_cents > 0 ? '+' : ''}{money(r.net_cents)}
                </span>
                {mine && <span className="cup-muted"> · you</span>}
              </span>
              {!mine && r.net_cents !== 0 && (handle ? (
                <a className="btn btn-secondary" href={venmoLink(handle, r.net_cents)} target="_blank" rel="noreferrer">
                  {r.net_cents > 0 ? `Pay ${money(r.net_cents)}` : `Request ${money(-r.net_cents)}`}
                </a>
              ) : (
                <span className="cup-error-text" style={{ margin: 0 }}>No Venmo handle</span>
              ))}
              <label className="cup-check cup-attend">
                <input type="checkbox" checked={r.settlement_status === 'done'} disabled={busyId !== null} onChange={() => toggle(r)} />
                <span>{r.settlement_status === 'done' ? 'Done' : 'Pending'}</span>
              </label>
            </li>
          );
        })}
      </ul>
      <div className="cup-kv" style={{ borderBottom: 'none', fontWeight: 600 }}>
        <span>Sum of nets</span>
        <span style={{ color: sum === 0 ? '#2e7d32' : '#c62828' }}>{money(sum)}</span>
      </div>
    </div>
  );
}
