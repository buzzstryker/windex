/**
 * /cup-betting — treasurer console for the Windex Cup betting pool (super admin only).
 *
 * Release 1: create a draft pool for a chosen Windex Cup season, mark who is
 * attending, set soft deadline / bell, open it, watch the tote + entry progress.
 * Release 2 (CupTreasurer.tsx): live monitor + corrections, scratch, close /
 * reopen, results + resolve, settlement.
 *
 * Laid out for a phone: single column, 16px inputs (no iOS focus zoom), big
 * tap targets. Times are entered and shown in the device's local time zone.
 */
import { useCallback, useEffect, useMemo, useState } from 'react';
import { ConfirmModal } from '../components/ConfirmModal';
import { LoadingSpinner } from '../components/LoadingSpinner';
import { isCurrentUserSuperAdmin, listSeasons } from '../api/groups';
import {
  DEFAULT_SOFT_DEADLINE_CENTS,
  DEFAULT_SUBJECT_PLAYER_ID,
  WINDEX_CUP_GROUP_ID,
  addFinalist,
  createCupPool,
  deleteDraftCupPool,
  getMyPlayerIds,
  getCupProgress,
  getCupTote,
  getPlayerLabels,
  listCupPools,
  listCurrentCupMembers,
  listFinalists,
  openCupPool,
  removeFinalist,
  updateCupPool,
  type CupFinalist,
  type CupMember,
  type CupPool,
  type CupProgressRow,
  type CupToteRow,
} from '../api/cupBetting';
import type { Season } from '../types';
import { seasonLabel } from '../types';
import { CloseCard, MonitorCard, ResultsCard, ScratchButton, SettlementCard } from './CupTreasurer';

const dollars = (c: number | null | undefined) => (c == null ? '—' : `$${(c / 100).toFixed(c % 100 ? 2 : 0)}`);
const odds = (o: number | null) => (o == null ? '—' : `${Math.round(o * 10) / 10}–1`);
const pct = (p: number | null) => (p == null ? '—' : `${Math.round(p)}%`);

/** ISO → value for <input type="datetime-local"> (device local time). */
function toLocalInput(iso: string | null): string {
  if (!iso) return '';
  const d = new Date(iso);
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
}
/** datetime-local value → ISO (null when blank). */
function fromLocalInput(v: string): string | null {
  if (!v) return null;
  const d = new Date(v);
  return Number.isNaN(d.getTime()) ? null : d.toISOString();
}
const fmtWhen = (iso: string | null) =>
  iso ? new Date(iso).toLocaleString('en-US', { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }) : '—';

/**
 * The season this December's final belongs to: the latest season that ends
 * within ~6 weeks from today (Nov 30 ending season, through the Dec final).
 * Never "the date-current season", which flips to next year on Dec 1.
 */
function defaultSeasonId(seasons: Season[], pools: CupPool[]): string | null {
  const withPool = pools.find((p) => p.status !== 'settled');
  if (withPool) return withPool.season_id;
  const horizon = new Date(Date.now() + 45 * 86400000).toISOString().slice(0, 10);
  const candidates = seasons.filter((s) => s.end_date <= horizon).sort((a, b) => b.end_date.localeCompare(a.end_date));
  return candidates[0]?.id ?? seasons[0]?.id ?? null;
}

const STATUS_STYLE: Record<string, { bg: string; fg: string }> = {
  draft: { bg: '#fff3e0', fg: '#e65100' },
  open: { bg: '#e8f5e9', fg: '#2e7d32' },
  closed: { bg: '#e3f2fd', fg: '#1565c0' },
  resolved: { bg: '#ede7f6', fg: '#6a1b9a' },
  settled: { bg: '#f5f5f5', fg: '#616161' },
};

export function CupBetting() {
  const [isSuperAdmin, setIsSuperAdmin] = useState<boolean | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [toast, setToast] = useState<string | null>(null);

  const [seasons, setSeasons] = useState<Season[]>([]);
  const [pools, setPools] = useState<CupPool[]>([]);
  const [seasonId, setSeasonId] = useState<string | null>(null);
  const [members, setMembers] = useState<CupMember[]>([]);
  const [labels, setLabels] = useState<Map<string, CupMember>>(new Map());
  const [myIds, setMyIds] = useState<string[]>([]);

  const [finalists, setFinalists] = useState<CupFinalist[]>([]);
  const [tote, setTote] = useState<CupToteRow[]>([]);
  const [progress, setProgress] = useState<CupProgressRow[]>([]);

  const pool = useMemo(() => pools.find((p) => p.season_id === seasonId) ?? null, [pools, seasonId]);

  const flash = (msg: string) => {
    setToast(msg);
    window.setTimeout(() => setToast(null), 3000);
  };

  const nameOf = useCallback(
    (id: string) => members.find((m) => m.player_id === id)?.display_name ?? labels.get(id)?.display_name ?? id,
    [members, labels],
  );
  /** "ATrain (Alan Miller)" — the subject is named in full so there is no doubt whose gross it is. */
  const fullLabel = useCallback(
    (id: string) => {
      const p = members.find((m) => m.player_id === id) ?? labels.get(id);
      if (!p) return id;
      return p.full_name && p.full_name !== p.display_name ? `${p.display_name} (${p.full_name})` : p.display_name;
    },
    [members, labels],
  );

  const loadBase = useCallback(async () => {
    setError(null);
    const [s, p, m, mine] = await Promise.all([
      listSeasons(WINDEX_CUP_GROUP_ID),
      listCupPools(),
      listCurrentCupMembers(),
      getMyPlayerIds(),
    ]);
    const sorted = [...s].sort((a, b) => b.start_date.localeCompare(a.start_date));
    setSeasons(sorted);
    setPools(p);
    setMembers(m);
    setMyIds(mine);
    setSeasonId((cur) => cur ?? defaultSeasonId(sorted, p));
    return p;
  }, []);

  const loadPoolDetail = useCallback(async (p: CupPool | null) => {
    if (!p) {
      setFinalists([]);
      setTote([]);
      setProgress([]);
      // The create card names the default subject even when they aren't a current member.
      setLabels(await getPlayerLabels([DEFAULT_SUBJECT_PLAYER_ID]));
      return;
    }
    const [f, t, pr] = await Promise.all([
      listFinalists(p.id),
      p.status === 'draft' ? Promise.resolve([] as CupToteRow[]) : getCupTote(p.id),
      getCupProgress(p.id),
    ]);
    setFinalists(f);
    setTote(t);
    setProgress(pr);
    const lab = await getPlayerLabels([p.subject_player_id, ...f.map((x) => x.player_id), ...pr.map((x) => x.player_id)]);
    setLabels(lab);
  }, []);

  useEffect(() => {
    let cancelled = false;
    (async () => {
      const ok = await isCurrentUserSuperAdmin();
      if (cancelled) return;
      setIsSuperAdmin(ok);
      if (!ok) {
        setLoading(false);
        return;
      }
      try {
        await loadBase();
      } catch (e) {
        if (!cancelled) setError(e instanceof Error ? e.message : String(e));
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => { cancelled = true; };
  }, [loadBase]);

  useEffect(() => {
    if (!isSuperAdmin) return;
    loadPoolDetail(pool).catch((e) => setError(e instanceof Error ? e.message : String(e)));
  }, [pool, isSuperAdmin, loadPoolDetail]);

  const reload = async () => {
    try {
      const p = await loadBase();
      await loadPoolDetail(p.find((x) => x.season_id === seasonId) ?? null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    }
  };

  const changed = async (msg: string) => {
    flash(msg);
    await reload();
  };

  if (isSuperAdmin === null || loading) return <LoadingSpinner />;
  if (!isSuperAdmin) {
    return (
      <div className="cup-page">
        <div className="card">Restricted to super admins. Sign in as the treasurer.</div>
      </div>
    );
  }

  const season = seasons.find((s) => s.id === seasonId) ?? null;

  return (
    <div className="cup-page">
      <div className="page-header">
        <h1>Cup Betting</h1>
        <p>Windex Cup · ATrain Pool + Cup Parimutuel</p>
      </div>
      {error && <div className="card cup-error">{error}</div>}

      <div className="card">
        <label className="cup-label" htmlFor="cup-season">Season</label>
        <select
          id="cup-season"
          className="cup-input"
          value={seasonId ?? ''}
          onChange={(e) => setSeasonId(e.target.value || null)}
        >
          {seasons.map((s) => {
            const p = pools.find((x) => x.season_id === s.id);
            return (
              <option key={s.id} value={s.id}>
                {seasonLabel(s)} · ends {s.end_date}{p ? ` · ${p.status}` : ''}
              </option>
            );
          })}
        </select>
        <p className="cup-hint">
          The December final belongs to the season that ended on Nov 30. Players find the pool by group and status, not by date.
        </p>
      </div>

      {season && !pool && (
        <CreatePoolCard
          season={season}
          subjectName={fullLabel(DEFAULT_SUBJECT_PLAYER_ID)}
          onCreated={async (p) => {
            flash(`Draft pool created for ${seasonLabel(season)}`);
            setPools((cur) => [p, ...cur]);
          }}
        />
      )}

      {pool && (
        <>
          <StatusCard
            pool={pool}
            subjectName={fullLabel(pool.subject_player_id)}
            finalistCount={finalists.length}
            onOpened={async () => {
              flash('Pool is open — players can bet now');
              await reload();
            }}
            onDeleted={async () => {
              flash('Draft pool deleted');
              setPools((cur) => cur.filter((x) => x.id !== pool.id));
            }}
          />
          {(pool.status === 'closed' || pool.status === 'resolved' || pool.status === 'settled') && (
            <ResultsCard
              pool={pool}
              finalists={finalists}
              subjectName={fullLabel(pool.subject_player_id)}
              nameOf={nameOf}
              onPoolSaved={(p) => {
                flash('Gross saved');
                setPools((cur) => cur.map((x) => (x.id === p.id ? p : x)));
              }}
              onChanged={changed}
            />
          )}
          {(pool.status === 'resolved' || pool.status === 'settled') && (
            <SettlementCard pool={pool} myIds={myIds} nameOf={nameOf} onChanged={changed} />
          )}
          {(pool.status === 'open' || pool.status === 'closed') && (
            <CloseCard pool={pool} nameOf={nameOf} onChanged={changed} />
          )}
          {(pool.status === 'draft' || pool.status === 'open') && (
            <SettingsCard
              pool={pool}
              onSaved={(p) => {
                flash('Saved');
                setPools((cur) => cur.map((x) => (x.id === p.id ? p : x)));
              }}
            />
          )}
          <FinalistsCard
            pool={pool}
            members={members}
            finalists={finalists}
            nameOf={nameOf}
            onChanged={() => loadPoolDetail(pool)}
            onScratched={changed}
          />
          {pool.status !== 'draft' && (
            <ToteCard tote={tote} progress={progress} members={members} pool={pool} nameOf={nameOf} onRefresh={reload} />
          )}
          {pool.status !== 'draft' && (
            <MonitorCard pool={pool} progress={progress} myIds={myIds} nameOf={nameOf} onChanged={changed} />
          )}
        </>
      )}

      {toast && <div className="toast">{toast}</div>}
    </div>
  );
}

// ---------------------------------------------------------------------------

function CreatePoolCard({ season, subjectName, onCreated }: {
  season: Season;
  subjectName: string;
  onCreated: (p: CupPool) => Promise<void>;
}) {
  const [soft, setSoft] = useState('');
  const [softDollars, setSoftDollars] = useState(String(DEFAULT_SOFT_DEADLINE_CENTS / 100));
  const [bell, setBell] = useState('');
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const create = async () => {
    setErr(null);
    const sd = softDollars.trim() === '' ? null : Number(softDollars);
    if (sd != null && (!Number.isInteger(sd) || sd < 0 || sd > 50)) {
      setErr('Soft-deadline amount must be a whole dollar amount from 0 to 50.');
      return;
    }
    setBusy(true);
    try {
      const p = await createCupPool({
        season_id: season.id,
        subject_player_id: DEFAULT_SUBJECT_PLAYER_ID,
        soft_deadline_at: fromLocalInput(soft),
        soft_deadline_cents: sd == null ? null : sd * 100,
        closes_at: fromLocalInput(bell),
      });
      await onCreated(p);
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="card">
      <h2>Create pool · {seasonLabel(season)}</h2>
      <p className="cup-hint">
        Starts as a draft, hidden from players. Stakes use the schema defaults: ATrain Pool $10, parimutuel up to $50 in $1
        units, attending players keep at least $10 on themselves, winner takes all.
      </p>
      <div className="cup-field">
        <span className="cup-label">ATrain Pool subject</span>
        <div>{subjectName}</div>
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="cup-soft">Soft deadline (optional)</label>
        <input id="cup-soft" className="cup-input" type="datetime-local" value={soft} onChange={(e) => setSoft(e.target.value)} />
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="cup-soft-amt">Soft-deadline amount ($)</label>
        <input id="cup-soft-amt" className="cup-input" inputMode="numeric" value={softDollars} onChange={(e) => setSoftDollars(e.target.value.replace(/[^0-9]/g, ''))} />
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="cup-bell">Bell — hard close (optional)</label>
        <input id="cup-bell" className="cup-input" type="datetime-local" value={bell} onChange={(e) => setBell(e.target.value)} />
      </div>
      {err && <div className="cup-error-text">{err}</div>}
      <button type="button" className="btn btn-primary cup-btn" onClick={create} disabled={busy}>
        {busy ? 'Creating…' : 'Create draft pool'}
      </button>
    </div>
  );
}

function StatusCard({ pool, subjectName, finalistCount, onOpened, onDeleted }: {
  pool: CupPool;
  subjectName: string;
  finalistCount: number;
  onOpened: () => Promise<void>;
  onDeleted: () => Promise<void>;
}) {
  const [confirm, setConfirm] = useState<'open' | 'delete' | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const st = STATUS_STYLE[pool.status] ?? STATUS_STYLE.settled;

  const run = async () => {
    setBusy(true);
    setErr(null);
    try {
      if (confirm === 'open') {
        await openCupPool(pool.id);
        setConfirm(null);
        await onOpened();
      } else if (confirm === 'delete') {
        await deleteDraftCupPool(pool.id);
        setConfirm(null);
        await onDeleted();
      }
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="card">
      <div className="cup-row">
        <h2 style={{ margin: 0 }}>Status</h2>
        <span className="badge" style={{ background: st.bg, color: st.fg, fontSize: 14 }}>{pool.status.toUpperCase()}</span>
      </div>
      <div className="cup-kv"><span>Subject</span><span>{subjectName}</span></div>
      <div className="cup-kv"><span>Stakes</span><span>ATrain Pool {dollars(pool.apool_stake_cents)} · max {dollars(pool.parimutuel_max_cents)} · self ≥ {dollars(pool.min_self_stake_cents)}</span></div>
      <div className="cup-kv"><span>Opened</span><span>{fmtWhen(pool.opened_at)}</span></div>
      {pool.closed_at && <div className="cup-kv"><span>Closed</span><span>{fmtWhen(pool.closed_at)}</span></div>}

      {pool.status === 'draft' && (
        <div className="cup-actions">
          <button
            type="button"
            className="btn btn-primary cup-btn"
            disabled={finalistCount === 0}
            onClick={() => { setErr(null); setConfirm('open'); }}
          >
            Open betting
          </button>
          <button type="button" className="btn btn-secondary cup-btn" onClick={() => { setErr(null); setConfirm('delete'); }}>
            Delete draft
          </button>
          {finalistCount === 0 && <p className="cup-hint">Mark who is attending before opening.</p>}
        </div>
      )}

      <ConfirmModal
        open={confirm !== null}
        title={confirm === 'open' ? 'Open betting?' : 'Delete this draft pool?'}
        confirmLabel={confirm === 'open' ? 'Open betting' : 'Delete draft'}
        destructive={confirm === 'delete'}
        busy={busy}
        errorMessage={err}
        onConfirm={run}
        onCancel={() => { if (!busy) setConfirm(null); }}
      >
        {confirm === 'open' ? (
          <p>
            Players see the pool immediately. Stakes, who is attending and the soft-deadline amount freeze once it opens;
            the deadlines stay editable until close. Bell: {fmtWhen(pool.closes_at)}.
          </p>
        ) : (
          <p>Removes the draft and its attending list. Nothing has been bet on a draft.</p>
        )}
      </ConfirmModal>
    </div>
  );
}

function SettingsCard({ pool, onSaved }: { pool: CupPool; onSaved: (p: CupPool) => void }) {
  const editable = pool.status === 'draft' || pool.status === 'open';
  const [soft, setSoft] = useState(toLocalInput(pool.soft_deadline_at));
  const [softDollars, setSoftDollars] = useState(pool.soft_deadline_cents == null ? '' : String(pool.soft_deadline_cents / 100));
  const [bell, setBell] = useState(toLocalInput(pool.closes_at));
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    setSoft(toLocalInput(pool.soft_deadline_at));
    setSoftDollars(pool.soft_deadline_cents == null ? '' : String(pool.soft_deadline_cents / 100));
    setBell(toLocalInput(pool.closes_at));
  }, [pool.soft_deadline_at, pool.soft_deadline_cents, pool.closes_at]);

  const save = async () => {
    setErr(null);
    const patch: Parameters<typeof updateCupPool>[1] = {
      soft_deadline_at: fromLocalInput(soft),
      closes_at: fromLocalInput(bell),
    };
    // soft_deadline_cents is frozen once open (the milestones derive from it).
    if (pool.status === 'draft') {
      const sd = softDollars.trim() === '' ? null : Number(softDollars);
      if (sd != null && (!Number.isInteger(sd) || sd < 0 || sd > pool.parimutuel_max_cents / 100)) {
        setErr(`Soft-deadline amount must be a whole dollar amount from 0 to ${pool.parimutuel_max_cents / 100}.`);
        return;
      }
      patch.soft_deadline_cents = sd == null ? null : sd * 100;
    }
    setBusy(true);
    try {
      onSaved(await updateCupPool(pool.id, patch));
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="card">
      <h2>Deadlines</h2>
      <div className="cup-field">
        <label className="cup-label" htmlFor="set-soft">Soft deadline</label>
        <input id="set-soft" className="cup-input" type="datetime-local" value={soft} disabled={!editable} onChange={(e) => setSoft(e.target.value)} />
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="set-soft-amt">Soft-deadline amount ($){pool.status !== 'draft' ? ' — frozen once open' : ''}</label>
        <input
          id="set-soft-amt"
          className="cup-input"
          inputMode="numeric"
          value={softDollars}
          disabled={pool.status !== 'draft'}
          onChange={(e) => setSoftDollars(e.target.value.replace(/[^0-9]/g, ''))}
        />
      </div>
      <div className="cup-field">
        <label className="cup-label" htmlFor="set-bell">Bell — hard close</label>
        <input id="set-bell" className="cup-input" type="datetime-local" value={bell} disabled={!editable} onChange={(e) => setBell(e.target.value)} />
        <p className="cup-hint">Blank = no automatic close. Times are in this device's time zone ({Intl.DateTimeFormat().resolvedOptions().timeZone}).</p>
      </div>
      {err && <div className="cup-error-text">{err}</div>}
      {editable ? (
        <button type="button" className="btn btn-primary cup-btn" onClick={save} disabled={busy}>
          {busy ? 'Saving…' : 'Save deadlines'}
        </button>
      ) : (
        <p className="cup-hint">Deadlines are frozen after close.</p>
      )}
    </div>
  );
}

function FinalistsCard({ pool, members, finalists, nameOf, onChanged, onScratched }: {
  pool: CupPool;
  members: CupMember[];
  finalists: CupFinalist[];
  nameOf: (id: string) => string;
  onChanged: () => Promise<void>;
  onScratched: (msg: string) => Promise<void>;
}) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const isDraft = pool.status === 'draft';
  const attending = new Set(finalists.map((f) => f.player_id));

  // One checkbox per member. Ticked = a cup_pool_finalists row with
  // is_attending = true; unticked = no row. Draft only (the guard trigger
  // fixes the finalist set once the pool opens).
  const toggle = async (id: string) => {
    setErr(null);
    setBusyId(id);
    try {
      if (attending.has(id)) await removeFinalist(pool.id, id);
      else await addFinalist(pool.id, id);
      await onChanged();
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setBusyId(null);
    }
  };

  const rows: string[] = isDraft
    ? Array.from(new Set([...members.map((m) => m.player_id), ...finalists.map((f) => f.player_id)]))
    : finalists.map((f) => f.player_id).sort((a, b) => nameOf(a).localeCompare(nameOf(b)));

  return (
    <div className="card">
      <h2>Attending ({finalists.filter((f) => !f.scratched_at).length})</h2>
      <p className="cup-hint">
        Playing in the final.{' '}
        {isDraft
          ? 'Fixed once betting opens.'
          : 'Fixed — betting has opened. Scratch someone only if they will not play; a player who tees off and withdraws is not scratched.'}
      </p>
      {err && <div className="cup-error-text">{err}</div>}
      <ul className="cup-list">
        {rows.map((id) => {
          const f = finalists.find((x) => x.player_id === id);
          return (
          <li key={id} className="cup-list-row">
            <span className="cup-name" style={f?.scratched_at ? { textDecoration: 'line-through', color: '#888' } : undefined}>
              {nameOf(id)}
            </span>
            {isDraft ? (
              <label className="cup-check cup-attend">
                <input
                  type="checkbox"
                  checked={attending.has(id)}
                  disabled={busyId !== null}
                  onChange={() => toggle(id)}
                />
                <span>Attending</span>
              </label>
            ) : f ? (
              <ScratchButton
                pool={pool}
                finalist={f}
                name={nameOf(id)}
                isSubject={id === pool.subject_player_id}
                onDone={onScratched}
              />
            ) : null}
          </li>
          );
        })}
      </ul>
    </div>
  );
}

function ToteCard({ tote, progress, members, pool, nameOf, onRefresh }: {
  tote: CupToteRow[];
  progress: CupProgressRow[];
  members: CupMember[];
  pool: CupPool;
  nameOf: (id: string) => string;
  onRefresh: () => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const poolTotal = tote[0]?.pool_total_cents ?? 0;
  const byPlayer = new Map(progress.map((p) => [p.player_id, p]));
  const ids = Array.from(new Set([...members.map((m) => m.player_id), ...progress.map((p) => p.player_id)]))
    .sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const label = (p?: CupProgressRow) =>
    !p || p.milestone === 'not_started'
      ? 'Not started'
      : p.milestone === 'deadline_met'
        ? `${dollars(pool.soft_deadline_cents)} in`
        : 'All in';

  return (
    <>
      <div className="card">
        <div className="cup-row">
          <h2 style={{ margin: 0 }}>Tote · {dollars(poolTotal)}</h2>
          <button
            type="button"
            className="btn btn-secondary"
            disabled={busy}
            onClick={async () => { setBusy(true); await onRefresh(); setBusy(false); }}
          >
            {busy ? '…' : 'Refresh'}
          </button>
        </div>
        <p className="cup-hint">Read-only. Current odds — final odds set at close.</p>
        <table className="cup-table">
          <thead><tr><th>Attending</th><th>Total</th><th>%</th><th>Odds</th></tr></thead>
          <tbody>
            {tote.map((t) => (
              <tr key={t.finalist_player_id}>
                <td>{nameOf(t.finalist_player_id)}</td>
                <td>{dollars(t.total_cents)}</td>
                <td>{pct(t.implied_pct)}</td>
                <td>{odds(t.odds_to_one)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div className="card">
        <h2>Entry progress ({progress.length} of {ids.length} entered)</h2>
        <ul className="cup-list">
          {ids.map((id) => {
            const p = byPlayer.get(id);
            return (
              <li key={id} className="cup-list-row">
                <span className="cup-name">{nameOf(id)}</span>
                <span className={p?.milestone === 'complete' ? 'cup-done' : 'cup-muted'}>{label(p)}</span>
                <span className="cup-done" style={{ minWidth: 64, textAlign: 'right' }}>{p?.has_apool_pick ? 'ATrain Pool ✓' : ''}</span>
              </li>
            );
          })}
        </ul>
      </div>
    </>
  );
}
