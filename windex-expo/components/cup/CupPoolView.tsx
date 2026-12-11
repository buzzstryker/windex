/**
 * Windex Cup betting — presentational pool view (A-Pool, parimutuel stepper,
 * deadlines, entry progress, closed results). Data loading, Realtime and the
 * access gate live in app/cup/index.tsx.
 */
import { useEffect, useState } from 'react';
import { Image } from 'expo-image';
import { ActivityIndicator, Modal, Pressable, StyleSheet, Text, TextInput, View } from 'react-native';

import {
  formatCountdown,
  formatDollars,
  formatOdds,
  formatPct,
  formatWhen,
  friendlyCupError,
  isApoolVoid,
  placeCupTicket,
  submitCupPick,
  type CupClosedData,
  type CupFinalist,
  type CupMyPayout,
  type CupPick,
  type CupPool,
  type CupPoolResults,
  type CupProgressRow,
  type CupTicket,
  type CupToteRow,
} from '@/lib/cup';
import { dollars, getMyExtras, shortDate, type MyExtrasRow } from '@/lib/cupExtras';

export const OLIVE = '#4B5E2A';
const MUTED = '#8E8E93';

// ---------------------------------------------------------------------------

export type PoolViewProps = {
  pool: CupPool;
  finalists: CupFinalist[];
  tote: CupToteRow[];
  progress: CupProgressRow[];
  myTickets: CupTicket[];
  myPick: CupPick | null;
  closed: CupClosedData | null;
  /** Resolved / settled only. */
  results: CupPoolResults | null;
  myPayout: CupMyPayout | null;
  members: string[];
  myPlayerId: string | null;
  nameOf: (id: string) => string;
  subjectFirstName: string;
  now: number;
  onChanged: () => Promise<void>;
};

export function PoolView(props: PoolViewProps) {
  const { pool, myPlayerId, subjectFirstName } = props;
  const isOpen = pool.status === 'open';
  const isClosedish = pool.status === 'closed' || pool.status === 'resolved' || pool.status === 'settled';
  const pastBell = !!pool.closes_at && new Date(pool.closes_at).getTime() <= props.now;
  const canBet = isOpen && !pastBell && !!myPlayerId;

  const resolved = (pool.status === 'resolved' || pool.status === 'settled') && !!props.results;
  const showClosed = isClosedish && !!props.closed;

  // Order: banners, deadlines, Cup Parimutuel, then the ATrain Pool (hero + pick).
  return (
    <>
      {pool.status === 'draft' && (
        <Banner tone="warn" text="Draft — hidden from players. Open it from Treasurer → Setup when it's ready." />
      )}
      {pool.status === 'closed' && <Banner tone="info" text="Betting closed — awaiting treasurer." />}
      {(pool.status === 'resolved' || pool.status === 'settled') && (
        <Banner tone="info" text="Betting closed — the pool has been resolved." />
      )}
      {isOpen && pastBell && <Banner tone="info" text="The bell has rung — betting is closed." />}
      {isOpen && !myPlayerId && (
        <Banner tone="info" text="Viewing as treasurer — you have no Windex Cup entry to bet with." />
      )}

      {!isClosedish && <Deadlines pool={pool} now={props.now} />}

      {resolved && <ResolvedSummary {...props} results={props.results!} part="parimutuel" />}
      {myPlayerId && pool.status !== 'draft' && <MyExtrasCard poolId={pool.id} />}
      {showClosed ? (
        <ClosedResults closed={props.closed!} finalists={props.finalists} nameOf={props.nameOf} />
      ) : (
        <>
          <ParimutuelCard {...props} canBet={canBet} />
          <ProgressBoard {...props} />
        </>
      )}

      {/* Anchored to the top so the crop never cuts off the subject's head. */}
      <Image source={require('@/assets/images/apool-hero.jpg')} style={[cupStyles.hero, cupStyles.heroSection]} contentFit="cover" contentPosition="top" />
      <View style={cupStyles.titleBlock}>
        <Text style={cupStyles.title}>ATrain Pool</Text>
        <Text style={cupStyles.subtitle}>Closest to {subjectFirstName}&apos;s gross wins the pot.</Text>
      </View>
      {resolved && <ResolvedSummary {...props} results={props.results!} part="apool" />}
      {!showClosed && <APoolCard {...props} canBet={canBet} />}
    </>
  );
}

function Deadlines({ pool, now }: { pool: CupPool; now: number }) {
  const softLeft = formatCountdown(pool.soft_deadline_at, now);
  const bellLeft = formatCountdown(pool.closes_at, now);
  return (
    <View style={cupStyles.card}>
      {pool.soft_deadline_at && (
        <View style={cupStyles.deadlineRow}>
          <View style={{ flex: 1 }}>
            <Text style={cupStyles.deadlineLabel}>Soft deadline</Text>
            <Text style={cupStyles.deadlineWhen}>
              {formatWhen(pool.soft_deadline_at)}
              {pool.soft_deadline_cents ? ` · have ${formatDollars(pool.soft_deadline_cents)} in` : ''}
            </Text>
          </View>
          <Text style={cupStyles.countdown}>{softLeft ?? 'passed'}</Text>
        </View>
      )}
      <View style={cupStyles.deadlineRow}>
        <View style={{ flex: 1 }}>
          <Text style={cupStyles.deadlineLabel}>Bell</Text>
          <Text style={cupStyles.deadlineWhen}>
            {pool.closes_at ? formatWhen(pool.closes_at) : 'The treasurer rings it'}
          </Text>
        </View>
        <Text style={cupStyles.countdown}>{pool.closes_at ? bellLeft ?? 'rung' : ''}</Text>
      </View>
    </View>
  );
}

/** Bottom confirm sheet for a bettor's final action (pick lock-in, each bet). */
function FinalConfirm({ open, title, confirmLabel, onConfirm, onCancel }: {
  open: boolean; title: string; confirmLabel: string; onConfirm: () => void; onCancel: () => void;
}) {
  return (
    <Modal visible={open} transparent animationType="slide" onRequestClose={onCancel}>
      <View style={cupStyles.sheetWrap}>
        <Pressable style={cupStyles.sheetBackdrop} onPress={onCancel} />
        <View style={cupStyles.sheet}>
          <Text style={cupStyles.sheetTitle}>{title}</Text>
          <View style={cupStyles.sheetBtns}>
            <Pressable style={[cupStyles.btn, cupStyles.btnSecondary]} onPress={onCancel}>
              <Text style={[cupStyles.btnText, cupStyles.btnSecondaryText]}>Cancel</Text>
            </Pressable>
            <Pressable style={cupStyles.btn} onPress={onConfirm}>
              <Text style={cupStyles.btnText}>{confirmLabel}</Text>
            </Pressable>
          </View>
        </View>
      </View>
    </Modal>
  );
}

function APoolCard({ pool, finalists, myPlayerId, myPick, canBet: canBetPool, subjectFirstName, onChanged }: PoolViewProps & { canBet: boolean }) {
  const [value, setValue] = useState('');
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);
  const [confirming, setConfirming] = useState<number | null>(null);

  if (pool.apool_stake_cents === 0) return null;
  const isVoid = isApoolVoid(pool, finalists);
  const canBet = canBetPool && !isVoid;
  if (isVoid) {
    return (
      <View style={cupStyles.card}>
        <Text style={cupStyles.cardTitle}>ATrain Pool · void</Text>
        <Text style={cupStyles.cardBody}>
          {subjectFirstName} was scratched, so the ATrain Pool is off and every pick is refunded — nobody owes the{' '}
          {formatDollars(pool.apool_stake_cents)} stake.
        </Text>
        {myPick && <Text style={cupStyles.hint}>Your pick was {myPick.predicted_gross}.</Text>}
      </View>
    );
  }

  // Validate, then ask: a pick is final once submitted (067).
  const submit = () => {
    setMsg(null);
    const v = value.trim();
    if (!/^\d+$/.test(v) || Number(v) < 1 || Number(v) > 300) {
      setMsg({ ok: false, text: 'Enter a whole-stroke gross between 1 and 300.' });
      return;
    }
    if (!myPlayerId) return;
    setConfirming(Number(v));
  };

  const lockIn = async (v: number) => {
    setConfirming(null);
    if (!myPlayerId) return;
    setBusy(true);
    try {
      await submitCupPick(pool.id, myPlayerId, v);
      setValue('');
      setMsg({ ok: true, text: `Pick locked in: ${v}.` });
      await onChanged();
    } catch (e) {
      setMsg({ ok: false, text: friendlyCupError(e, pool) });
    } finally {
      setBusy(false);
    }
  };

  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardTitle}>ATrain Pool · {formatDollars(pool.apool_stake_cents)}</Text>
      {myPick ? (
        <Text style={cupStyles.cardBody}>
          Your pick: <Text style={cupStyles.bold}>{myPick.predicted_gross}</Text> (locked)
          {myPick.is_proxy ? ' · entered by the treasurer' : ''}
        </Text>
      ) : (
        !canBet && <Text style={cupStyles.cardBody}>Your pick: none</Text>
      )}
      {canBet && !myPick && (
        <View style={cupStyles.inputRow}>
          <TextInput
            style={cupStyles.input}
            value={value}
            onChangeText={(t) => setValue(t.replace(/[^0-9]/g, ''))}
            placeholder="Whole-stroke gross"
            placeholderTextColor={MUTED}
            keyboardType="number-pad"
            maxLength={3}
            editable={!busy}
            onSubmitEditing={submit}
          />
          <Pressable style={[cupStyles.btn, busy && cupStyles.btnDisabled]} onPress={submit} disabled={busy}>
            {busy ? <ActivityIndicator color="#FFF" size="small" /> : <Text style={cupStyles.btnText}>Submit</Text>}
          </Pressable>
        </View>
      )}
      {canBet && !myPick && <Text style={cupStyles.hint}>Your pick is final once submitted.</Text>}
      {msg && <Text style={[cupStyles.msg, { color: msg.ok ? '#2E7D32' : '#C62828' }]}>{msg.text}</Text>}
      <FinalConfirm
        open={confirming !== null}
        title={`Lock in ${confirming ?? ''}? This can't be changed.`}
        confirmLabel="Lock in"
        onConfirm={() => { if (confirming !== null) void lockIn(confirming); }}
        onCancel={() => setConfirming(null)}
      />
    </View>
  );
}

function ParimutuelCard({
  pool, finalists, tote, myTickets, myPlayerId, nameOf, canBet, onChanged,
}: PoolViewProps & { canBet: boolean }) {
  const [steps, setSteps] = useState<Record<string, number>>({});
  const [busyId, setBusyId] = useState<string | null>(null);
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);
  const [confirmFor, setConfirmFor] = useState<string | null>(null);

  const unit = pool.unit_cents;
  const myByFinalist = new Map<string, number>();
  for (const t of myTickets) myByFinalist.set(t.finalist_player_id, (myByFinalist.get(t.finalist_player_id) ?? 0) + t.amount_cents);
  const myTotal = [...myByFinalist.values()].reduce((a, b) => a + b, 0);
  const remaining = Math.max(0, pool.parimutuel_max_cents - myTotal);
  // A scratched player is no longer a finalist (no self-stake rule, no auto-placement).
  const iAmFinalist = !!myPlayerId && finalists.some((f) => f.player_id === myPlayerId && !f.scratched_at);
  const onOthers = [...myByFinalist.entries()]
    .filter(([fid]) => fid !== myPlayerId)
    .reduce((a, [, c]) => a + c, 0);
  const othersCap = Math.max(0, pool.parimutuel_max_cents - pool.min_self_stake_cents - onOthers);

  const capFor = (fid: string) => (iAmFinalist && fid !== myPlayerId ? Math.min(remaining, othersCap) : remaining);

  const toteBy = new Map(tote.map((t) => [t.finalist_player_id, t]));
  const poolTotal = tote[0]?.pool_total_cents ?? 0;
  // Scratched finalists sink to the bottom, struck through, with no stepper.
  const rows = [...finalists].sort((a, b) => {
    const s = Number(!!a.scratched_at) - Number(!!b.scratched_at);
    if (s !== 0) return s;
    const d = (toteBy.get(b.player_id)?.total_cents ?? 0) - (toteBy.get(a.player_id)?.total_cents ?? 0);
    return d !== 0 ? d : nameOf(a.player_id).localeCompare(nameOf(b.player_id));
  });

  const place = async (fid: string) => {
    setConfirmFor(null);
    const n = steps[fid] ?? 0;
    if (!myPlayerId || n <= 0) return;
    setMsg(null);
    setBusyId(fid);
    try {
      await placeCupTicket(pool.id, myPlayerId, fid, n * unit);
      setSteps((s) => ({ ...s, [fid]: 0 }));
      setMsg({ ok: true, text: `Placed ${formatDollars(n * unit)} on ${nameOf(fid)}.` });
      await onChanged();
    } catch (e) {
      setMsg({ ok: false, text: friendlyCupError(e, pool) });
    } finally {
      setBusyId(null);
    }
  };

  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardTitle}>Cup Parimutuel</Text>
      <Text style={cupStyles.hint}>Current odds — final odds set at close. Pool {formatDollars(poolTotal)}.</Text>
      {myPlayerId && (
        <Text style={cupStyles.cardBody}>
          You have {formatDollars(myTotal)} placed · <Text style={cupStyles.bold}>{formatDollars(remaining)}</Text> of{' '}
          {formatDollars(pool.parimutuel_max_cents)} left
        </Text>
      )}
      {iAmFinalist && (
        <Text style={cupStyles.finalistNote}>
          You&apos;re attending: at least {formatDollars(pool.min_self_stake_cents)} on yourself — any unplaced balance goes on you at close.
        </Text>
      )}

      {rows.map((f) => {
        const t = toteBy.get(f.player_id);
        const mine = myByFinalist.get(f.player_id) ?? 0;
        const n = steps[f.player_id] ?? 0;
        const cap = Math.floor(capFor(f.player_id) / unit);
        if (f.scratched_at) {
          return (
            <View key={f.player_id} style={cupStyles.finalistRow}>
              <Text style={[cupStyles.finalistName, cupStyles.scratched]}>{nameOf(f.player_id)}</Text>
              <Text style={cupStyles.finalistMeta}>Scratched — bets on him refunded.</Text>
            </View>
          );
        }
        return (
          <View key={f.player_id} style={cupStyles.finalistRow}>
            <View style={cupStyles.finalistTop}>
              <View style={{ flex: 1 }}>
                <Text style={cupStyles.finalistName}>
                  {nameOf(f.player_id)}
                  {f.player_id === myPlayerId ? ' (you)' : ''}
                </Text>
                <Text style={cupStyles.finalistMeta}>
                  {formatDollars(t?.total_cents ?? 0)} · {formatPct(t?.implied_pct ?? null)} · {formatOdds(t?.odds_to_one ?? null)}
                  {mine !== 0 ? `  ·  yours ${formatDollars(mine)}` : ''}
                </Text>
              </View>
            </View>
            {canBet && (
              <View style={cupStyles.stepperRow}>
                <Pressable
                  style={[cupStyles.stepBtn, n <= 0 && cupStyles.btnDisabled]}
                  disabled={n <= 0 || busyId !== null}
                  onPress={() => setSteps((s) => ({ ...s, [f.player_id]: Math.max(0, n - 1) }))}
                >
                  <Text style={cupStyles.stepText}>−</Text>
                </Pressable>
                <Text style={cupStyles.stepValue}>{formatDollars(n * unit)}</Text>
                <Pressable
                  style={[cupStyles.stepBtn, n >= cap && cupStyles.btnDisabled]}
                  disabled={n >= cap || busyId !== null}
                  onPress={() => setSteps((s) => ({ ...s, [f.player_id]: Math.min(cap, n + 1) }))}
                >
                  <Text style={cupStyles.stepText}>+</Text>
                </Pressable>
                <Pressable
                  style={[cupStyles.btn, cupStyles.placeBtn, (n <= 0 || busyId !== null) && cupStyles.btnDisabled]}
                  disabled={n <= 0 || busyId !== null}
                  onPress={() => { setMsg(null); setConfirmFor(f.player_id); }}
                >
                  {busyId === f.player_id ? (
                    <ActivityIndicator color="#FFF" size="small" />
                  ) : (
                    <Text style={cupStyles.btnText}>Submit</Text>
                  )}
                </Pressable>
              </View>
            )}
          </View>
        );
      })}
      {msg && <Text style={[cupStyles.msg, { color: msg.ok ? '#2E7D32' : '#C62828' }]}>{msg.text}</Text>}
      <FinalConfirm
        open={confirmFor !== null}
        title={confirmFor
          ? `Bet ${formatDollars((steps[confirmFor] ?? 0) * unit)} on ${nameOf(confirmFor)}? Bets are final.`
          : ''}
        confirmLabel="Bet"
        onConfirm={() => { if (confirmFor) void place(confirmFor); }}
        onCancel={() => setConfirmFor(null)}
      />
    </View>
  );
}

function ProgressBoard({ pool, progress, members, nameOf }: PoolViewProps) {
  const byPlayer = new Map(progress.map((p) => [p.player_id, p]));
  const ids = Array.from(new Set([...members, ...progress.map((p) => p.player_id)]));
  ids.sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const soft = pool.soft_deadline_cents;
  const label = (p?: CupProgressRow) => {
    if (!p || p.milestone === 'not_started') return 'Not started';
    if (p.milestone === 'deadline_met') return `${soft ? formatDollars(soft) : 'Deadline'} in`;
    return 'All in';
  };
  const entered = progress.length;
  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardTitle}>Entry progress</Text>
      <Text style={cupStyles.hint}>{entered} of {ids.length} entered. Amounts stay private until the bell.</Text>
      {ids.map((id) => {
        const p = byPlayer.get(id);
        return (
          <View key={id} style={cupStyles.progressRow}>
            <Text style={cupStyles.progressName} numberOfLines={1}>{nameOf(id)}</Text>
            <Text style={[cupStyles.progressState, p?.milestone === 'complete' && cupStyles.progressDone]}>{label(p)}</Text>
            <Text style={cupStyles.progressPick}>{p?.has_apool_pick ? 'ATrain Pool ✓' : ''}</Text>
          </View>
        );
      })}
    </View>
  );
}

function ClosedResults({ closed, finalists, nameOf }: {
  closed: CupClosedData;
  finalists: CupFinalist[];
  nameOf: (id: string) => string;
}) {
  const scratched = finalists.filter((f) => f.scratched_at).map((f) => f.player_id);
  const odds = [...closed.odds]
    .filter((o) => !scratched.includes(o.finalist_player_id))
    .sort((a, b) => b.total_cents - a.total_cents);
  const poolTotal = odds[0]?.pool_total_cents ?? 0;
  const stakesBy = new Map<string, { fid: string; c: number }[]>();
  for (const s of closed.stakes) {
    const list = stakesBy.get(s.bettor_player_id) ?? [];
    list.push({ fid: s.finalist_player_id, c: s.amount_cents });
    stakesBy.set(s.bettor_player_id, list);
  }
  const entries = [...closed.entries].sort((a, b) => nameOf(a.player_id).localeCompare(nameOf(b.player_id)));
  return (
    <>
      <View style={cupStyles.card}>
        <Text style={cupStyles.cardTitle}>Closing odds</Text>
        <Text style={cupStyles.hint}>Pool {formatDollars(poolTotal)}</Text>
        {odds.map((o) => (
          <View key={o.finalist_player_id} style={cupStyles.progressRow}>
            <Text style={cupStyles.progressName} numberOfLines={1}>{nameOf(o.finalist_player_id)}</Text>
            <Text style={cupStyles.oddsCell}>{formatDollars(o.total_cents)}</Text>
            <Text style={cupStyles.oddsCell}>{formatPct(o.implied_pct)}</Text>
            <Text style={[cupStyles.oddsCell, cupStyles.bold]}>{formatOdds(o.odds_to_one)}</Text>
          </View>
        ))}
        {scratched.map((id) => (
          <View key={id} style={cupStyles.progressRow}>
            <Text style={[cupStyles.progressName, cupStyles.scratched]} numberOfLines={1}>{nameOf(id)}</Text>
            <Text style={cupStyles.finalistMeta}>Scratched — bets on him refunded.</Text>
          </View>
        ))}
      </View>
      <View style={cupStyles.card}>
        <Text style={cupStyles.cardTitle}>All bets</Text>
        {entries.map((e) => (
          <View key={e.player_id} style={cupStyles.betBlock}>
            <View style={cupStyles.betHead}>
              <Text style={cupStyles.finalistName}>{nameOf(e.player_id)}</Text>
              <Text style={cupStyles.finalistMeta}>owes {formatDollars(e.owed_cents)}</Text>
            </View>
            <Text style={cupStyles.finalistMeta}>
              ATrain Pool: {e.has_apool_pick ? e.predicted_gross : 'no pick'}
            </Text>
            <Text style={cupStyles.finalistMeta}>
              {(stakesBy.get(e.player_id) ?? [])
                .sort((a, b) => b.c - a.c)
                .map((s) => `${nameOf(s.fid)} ${formatDollars(s.c)}`)
                .join('  ·  ') || 'No parimutuel bets'}
              {e.auto_placed_cents > 0 ? `  (incl. ${formatDollars(e.auto_placed_cents)} auto-placed on self)` : ''}
            </Text>
          </View>
        ))}
      </View>
    </>
  );
}

/** part 'parimutuel': Cup winner + your results; part 'apool': the ATrain Pool result. */
function ResolvedSummary({ pool, finalists, results, myPayout, myPlayerId, nameOf, subjectFirstName, part }: PoolViewProps & {
  results: CupPoolResults;
  part: 'parimutuel' | 'apool';
}) {
  const names = (ids: string[]) => ids.map(nameOf).join(', ');
  const apoolVoid = isApoolVoid(pool, finalists);
  const net = myPayout?.net_cents ?? 0;
  return (
    <>
      {part === 'parimutuel' && (
      <View style={cupStyles.card}>
        <Text style={cupStyles.cardTitle}>Cup winner</Text>
        {results.cup_winners.length === 0 ? (
          <Text style={cupStyles.cardBody}>No finishing order was recorded for the attending players.</Text>
        ) : (
          results.cup_winners.map((w) => (
            <Text key={w.player_id} style={cupStyles.cardBody}>
              <Text style={cupStyles.bold}>{nameOf(w.player_id)}</Text> at {formatOdds(w.odds_to_one)} · backed with{' '}
              {formatDollars(w.total_cents)} of {formatDollars(results.pool_total_cents)}
            </Text>
          ))
        )}
      </View>
      )}

      {part === 'apool' && pool.apool_stake_cents > 0 && (
        <View style={cupStyles.card}>
          <Text style={cupStyles.cardTitle}>ATrain Pool</Text>
          {apoolVoid || results.apool_pot_cents === 0 ? (
            <Text style={cupStyles.cardBody}>
              {apoolVoid ? `Void — ${subjectFirstName} was scratched; every pick refunded.` : 'No ATrain Pool picks were in at close.'}
            </Text>
          ) : (
            <>
              <Text style={cupStyles.cardBody}>
                {subjectFirstName}&apos;s gross: <Text style={cupStyles.bold}>{results.actual_gross ?? '—'}</Text>
              </Text>
              <Text style={cupStyles.cardBody}>
                {results.apool_winner_ids.length > 1 ? 'Winners' : 'Winner'}:{' '}
                <Text style={cupStyles.bold}>{names(results.apool_winner_ids) || '—'}</Text>
                {results.apool_margin != null ? ` · off by ${results.apool_margin}` : ''} · pot {formatDollars(results.apool_pot_cents)}
              </Text>
            </>
          )}
        </View>
      )}

      {part === 'parimutuel' && myPlayerId && (
        <View style={cupStyles.card}>
          <Text style={cupStyles.cardTitle}>Your results</Text>
          {!myPayout ? (
            <Text style={cupStyles.cardBody}>You had no entry in this pool.</Text>
          ) : (
            <>
              <ResultLine label="ATrain Pool payout" cents={myPayout.apool_payout_cents} />
              <ResultLine label="Parimutuel payout" cents={myPayout.parimutuel_payout_cents} />
              <ResultLine label="Owed" cents={myPayout.owed_cents} />
              <Text style={[cupStyles.netLine, { color: net > 0 ? '#2E7D32' : net < 0 ? '#C62828' : '#1A1A1A' }]}>
                {net > 0 ? `You receive ${formatMoney(net)}` : net < 0 ? `You owe ${formatMoney(-net)}` : 'All square — nothing to settle'}
              </Text>
              <Text style={cupStyles.hint}>
                Settlement: {myPayout.settlement_status === 'done' ? 'done ✓' : 'pending — the treasurer settles by Venmo'}
              </Text>
            </>
          )}
        </View>
      )}
    </>
  );
}

const formatMoney = (cents: number) => `$${(cents / 100).toFixed(2)}`;

function ResultLine({ label, cents }: { label: string; cents: number }) {
  return (
    <View style={cupStyles.deadlineRow}>
      <Text style={[cupStyles.cardBody, { flex: 1, marginTop: 0 }]}>{label}</Text>
      <Text style={[cupStyles.cardBody, { marginTop: 0, fontVariant: ['tabular-nums'] }]}>{formatMoney(cents)}</Text>
    </View>
  );
}

function Banner({ text, tone }: { text: string; tone: 'info' | 'warn' }) {
  return (
    <View style={[cupStyles.banner, tone === 'warn' ? cupStyles.bannerWarn : cupStyles.bannerInfo]}>
      <Text style={[cupStyles.bannerText, tone === 'warn' && { color: '#7A4F01' }]}>{text}</Text>
    </View>
  );
}

export function Notice({ text }: { text: string }) {
  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardBody}>{text}</Text>
    </View>
  );
}

export function ErrorCard({ text }: { text: string }) {
  return (
    <View style={cupStyles.errorCard}>
      <Text style={cupStyles.errorText}>{text}</Text>
    </View>
  );
}

// ---------------------------------------------------------------------------
// "Your Cup extras" (071): the player's own extras charges, payments and
// balance. Separate from the betting results; hidden when they have none.
// ---------------------------------------------------------------------------
export function MyExtrasCard({ poolId }: { poolId: string }) {
  const [rows, setRows] = useState<MyExtrasRow[] | null>(null);
  useEffect(() => {
    let live = true;
    getMyExtras(poolId).then((r) => { if (live) setRows(r); }).catch(() => { if (live) setRows([]); });
    return () => { live = false; };
  }, [poolId]);
  if (!rows?.length) return null;
  return <MyExtrasView rows={rows} />;
}

export function MyExtrasView({ rows }: { rows: MyExtrasRow[] }) {
  const charges = rows.filter((r) => r.kind === 'charge');
  const payments = rows.filter((r) => r.kind === 'payment');
  const balance = charges.reduce((a, r) => a + r.amount_cents, 0) - payments.reduce((a, r) => a + r.amount_cents, 0);
  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardTitle}>Your Cup extras</Text>
      {charges.map((r, i) => (
        <ExtrasLine key={`c${i}`} label={`${r.label}${r.qty && r.qty > 1 ? ` ×${r.qty}` : ' ×1'}`} value={dollars(r.amount_cents)} />
      ))}
      {payments.map((r, i) => (
        <ExtrasLine key={`p${i}`} label={`${r.amount_cents < 0 ? 'Refunded' : 'Paid'} ${shortDate(r.on_date)}`}
          value={`${r.amount_cents < 0 ? '+' : '−'}${dollars(r.amount_cents)}`} />
      ))}
      <View style={[cupStyles.deadlineRow, { borderTopWidth: 1, borderTopColor: '#E5E5E5', marginTop: 8, paddingTop: 8 }]}>
        <Text style={[cupStyles.cardBody, cupStyles.bold, { flex: 1, marginTop: 0 }]}>Balance</Text>
        <Text style={[cupStyles.cardBody, cupStyles.bold, { marginTop: 0, color: balance > 0 ? '#C62828' : '#2E7D32' }]}>
          {balance > 0 ? `You owe ${dollars(balance)}` : balance < 0 ? `Credit ${dollars(balance)}` : '$0 · settled ✓'}
        </Text>
      </View>
      <Text style={cupStyles.hint}>
        {balance > 0 ? 'Buzz will send a Venmo request.' : balance < 0 ? 'Buzz will Venmo you the credit.' : 'Merch, pizza, beer — separate from your betting results.'}
      </Text>
    </View>
  );
}

function ExtrasLine({ label, value }: { label: string; value: string }) {
  return (
    <View style={cupStyles.deadlineRow}>
      <Text style={[cupStyles.cardBody, { flex: 1, marginTop: 0 }]}>{label}</Text>
      <Text style={[cupStyles.cardBody, { marginTop: 0, fontVariant: ['tabular-nums'] }]}>{value}</Text>
    </View>
  );
}

export const cupStyles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#F5F5F5' },

  header: { backgroundColor: OLIVE, width: '100%' },
  headerRow: {
    height: 56,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    paddingHorizontal: 16,
  },
  backButton: { width: 32, height: 32, justifyContent: 'center', alignItems: 'center' },
  backArrow: { fontSize: 32, color: '#FFFFFF', fontWeight: '300', lineHeight: 36 },
  headerTitleWrap: { flex: 1, alignItems: 'center' },
  headerTitle: { fontSize: 17, fontWeight: '600', color: '#FFFFFF', textAlign: 'center' },

  spinner: { marginVertical: 40 },
  errorCard: { backgroundColor: '#FFEBEE', borderRadius: 10, padding: 14, margin: 12 },
  errorText: { color: '#C62828', fontSize: 14 },

  hero: { width: '100%', height: 210, backgroundColor: '#DDD' },
  heroSection: { marginTop: 20 },
  titleBlock: { paddingHorizontal: 16, paddingTop: 14 },
  title: { fontSize: 26, fontWeight: '800', color: '#1A1A1A' },
  subtitle: { fontSize: 15, color: '#444', marginTop: 2 },

  banner: { marginHorizontal: 12, marginTop: 12, borderRadius: 10, padding: 12 },
  bannerInfo: { backgroundColor: '#E8EEF8' },
  bannerWarn: { backgroundColor: '#FFF4D6' },
  bannerText: { fontSize: 14, color: '#1F3A68', fontWeight: '600' },

  card: {
    backgroundColor: '#FFF', borderRadius: 12, marginHorizontal: 12, marginTop: 12,
    padding: 14, shadowColor: '#000', shadowOffset: { width: 0, height: 1 },
    shadowOpacity: 0.06, shadowRadius: 4, elevation: 2,
  },
  cardTitle: { fontSize: 17, fontWeight: '700', color: '#1A1A1A', marginBottom: 4 },
  cardBody: { fontSize: 15, color: '#1A1A1A', marginTop: 4 },
  bold: { fontWeight: '700' },
  hint: { fontSize: 13, color: MUTED, marginTop: 2 },
  msg: { fontSize: 14, marginTop: 10 },
  finalistNote: { fontSize: 13, color: '#7A4F01', backgroundColor: '#FFF4D6', borderRadius: 8, padding: 8, marginTop: 8 },

  deadlineRow: { flexDirection: 'row', alignItems: 'center', paddingVertical: 6 },
  deadlineLabel: { fontSize: 12, fontWeight: '700', color: MUTED, textTransform: 'uppercase', letterSpacing: 0.4 },
  deadlineWhen: { fontSize: 15, color: '#1A1A1A', marginTop: 1 },
  countdown: { fontSize: 18, fontWeight: '700', color: OLIVE, fontVariant: ['tabular-nums'] },

  inputRow: { flexDirection: 'row', alignItems: 'center', marginTop: 10, gap: 10 },
  // fontSize >= 16: iOS Safari zooms the page on focus for anything smaller.
  input: {
    flex: 1, fontSize: 18, borderWidth: 1, borderColor: '#CCC', borderRadius: 8,
    paddingHorizontal: 12, paddingVertical: 10, color: '#1A1A1A', backgroundColor: '#FFF',
  },
  btn: { backgroundColor: OLIVE, borderRadius: 8, paddingHorizontal: 16, paddingVertical: 11, alignItems: 'center', justifyContent: 'center' },
  btnDisabled: { opacity: 0.4 },
  btnText: { color: '#FFF', fontSize: 16, fontWeight: '700' },
  btnSecondary: { backgroundColor: '#E6E8E1' },
  btnSecondaryText: { color: '#333' },
  sheetWrap: { flex: 1, justifyContent: 'flex-end' },
  sheetBackdrop: { ...StyleSheet.absoluteFillObject, backgroundColor: 'rgba(0,0,0,0.4)' },
  sheet: { backgroundColor: '#FFF', borderTopLeftRadius: 16, borderTopRightRadius: 16, padding: 18, paddingBottom: 34 },
  sheetTitle: { fontSize: 19, fontWeight: '800', color: '#1A1A1A', lineHeight: 26 },
  sheetBtns: { flexDirection: 'row', gap: 10, marginTop: 18, justifyContent: 'flex-end' },

  finalistRow: { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5', paddingVertical: 10, marginTop: 6 },
  finalistTop: { flexDirection: 'row', alignItems: 'center' },
  finalistName: { fontSize: 16, fontWeight: '600', color: '#1A1A1A' },
  finalistMeta: { fontSize: 13, color: '#555', marginTop: 2 },
  stepperRow: { flexDirection: 'row', alignItems: 'center', marginTop: 8, gap: 10 },
  stepBtn: { width: 40, height: 40, borderRadius: 20, borderWidth: 1, borderColor: OLIVE, alignItems: 'center', justifyContent: 'center' },
  stepText: { fontSize: 22, color: OLIVE, fontWeight: '600', lineHeight: 24 },
  stepValue: { minWidth: 44, textAlign: 'center', fontSize: 17, fontWeight: '700', color: '#1A1A1A', fontVariant: ['tabular-nums'] },
  placeBtn: { marginLeft: 'auto', minWidth: 80 },

  progressRow: {
    flexDirection: 'row', alignItems: 'center', paddingVertical: 9,
    borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5',
  },
  progressName: { flex: 1, fontSize: 15, color: '#1A1A1A' },
  progressState: { fontSize: 14, color: MUTED, minWidth: 84, textAlign: 'right' },
  progressDone: { color: '#2E7D32', fontWeight: '700' },
  progressPick: { fontSize: 13, color: '#2E7D32', minWidth: 72, textAlign: 'right' },
  oddsCell: { fontSize: 14, color: '#1A1A1A', minWidth: 56, textAlign: 'right' },

  betBlock: { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5', paddingVertical: 10 },
  betHead: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'baseline' },
  scratched: { textDecorationLine: 'line-through', color: MUTED },
  netLine: { fontSize: 18, fontWeight: '800', marginTop: 10 },
});
