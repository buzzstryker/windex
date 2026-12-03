/**
 * Windex Cup treasurer console inside the player app (super admins only — the
 * Cup screen renders this only when useGroup().isSuperAdmin; every action is
 * also refused server-side for anyone else).
 *
 * Phone-first: one task per card, big tap targets, no wide tables, a confirm
 * sheet for anything irreversible. Database refusals are shown verbatim.
 */
import { createElement, useCallback, useEffect, useMemo, useState, type ReactNode } from 'react';
import {
  ActivityIndicator,
  KeyboardAvoidingView,
  Linking,
  Modal,
  Platform,
  Pressable,
  StyleSheet,
  Text,
  TextInput,
  View,
} from 'react-native';

import { Image } from 'expo-image';

import { OLIVE, cupStyles } from '@/components/cup/CupPoolView';
import {
  cupTerms,
  type CupBannerCategory,
  type CupBannerPhoto,
  type CupClosedData,
  type CupFinalist,
  type CupPool,
  type CupProgressRow,
} from '@/lib/cup';
import {
  addAttending,
  closeCupPool,
  formatPacific,
  isoToPacificInput,
  openCupPool,
  pacificInputToIso,
  patchCupPool,
  removeAttending,
  closingOddsText,
  getAllCupPicks,
  getChampionshipRows,
  getCupAudit,
  getCupCloseWarnings,
  getCupResultsFull,
  getCupSettlement,
  mergeFinishingOrder,
  money,
  previewCupPayouts,
  proxyCupPick,
  reopenCupPool,
  resolveCupPool,
  resultsText,
  saveFinishingOrder,
  scratchCupFinalist,
  setCupSettlement,
  splitText,
  setSubjectGrossOverride,
  shareText,
  addBannerPhoto,
  deleteBannerPhoto,
  reorderBannerPhotos,
  updateBannerPhoto,
  type BannerPhotoFields,
  treasurerViewBettor,
  unresolveCupPool,
  venmoLink,
  voidCupTicket,
  type CupAuditRow,
  type CupBettorViewRow,
  type CupChampRow,
  type CupPayoutRow,
  type CupSettlementRow,
  type CupWarning,
} from '@/lib/cupTreasurer';
import { pickAndResizeImage } from '@/lib/imageResize';

const RED = '#C62828';
const GREEN = '#2E7D32';
const MUTED = '#8E8E93';
const errText = (e: unknown) => cupTerms(e instanceof Error ? e.message : String(e));
const when = (iso: string) =>
  new Date(iso).toLocaleString('en-US', { weekday: 'short', hour: 'numeric', minute: '2-digit' });

const WARNING_TEXT: Record<string, string> = {
  attendee_not_entered: 'is attending but has not entered — no auto-placement, owes $0',
  entrant_without_apool_pick: 'entered without an ATrain Pool pick — left out of the ATrain Pool',
};
const ACTION_TEXT: Record<string, string> = {
  open: 'Opened betting', close: 'Closed', reopen: 'Reopened', view_bettor: 'Viewed bettor',
  void_ticket: 'Voided ticket', proxy_pick: 'Proxy pick', correct_pick: 'Corrected pick', scratch: 'Scratched',
  resolve: 'Resolved', unresolve: 'Unresolved', settlement_done: 'Settled', settlement_pending: 'Marked pending',
};

type Tab = 'setup' | 'monitor' | 'close' | 'results' | 'settle' | 'announce';
const TAB_LABEL: Record<Tab, string> = {
  setup: 'Setup', monitor: 'Monitor', close: 'Close', results: 'Results', settle: 'Settle', announce: 'Announce',
};

function tabsFor(status: CupPool['status']): Tab[] {
  if (status === 'draft') return ['setup'];
  if (status === 'open') return ['monitor', 'close', 'setup'];
  if (status === 'closed') return ['results', 'close', 'monitor', 'announce', 'setup'];
  if (status === 'resolved' || status === 'settled') return ['settle', 'results', 'announce', 'monitor', 'setup'];
  return [];
}

export type TreasurerViewProps = {
  pool: CupPool;
  finalists: CupFinalist[];
  progress: CupProgressRow[];
  closed: CupClosedData | null;
  /** The treasurer's own player ids — excluded wherever the self-dealing block applies. */
  myIds: string[];
  /** Current Windex Cup members (active, not retired) — the Setup attending checklist. */
  memberIds: string[];
  /** Banner photos for this pool (069), in rotation order — Setup → Banner photos. */
  bannerPhotos: CupBannerPhoto[];
  /** Display caption per banner photo id (built from history, or free text). */
  bannerCaptions: Map<string, string>;
  nameOf: (id: string) => string;
  subjectName: string;
  /** Reload the whole Cup screen (pool status, finalists, tote). */
  onPoolChanged: () => Promise<void>;
  initialTab?: Tab;
};

export function TreasurerView(props: TreasurerViewProps) {
  const { pool } = props;
  const tabs = tabsFor(pool.status);
  const [tab, setTab] = useState<Tab>(props.initialTab ?? tabs[0] ?? 'monitor');
  const [toast, setToast] = useState<string | null>(null);
  useEffect(() => {
    if (tabs.length && !tabs.includes(tab)) setTab(tabs[0]);
  }, [pool.status]); // eslint-disable-line react-hooks/exhaustive-deps

  const done = useCallback(async (msg: string) => {
    setToast(msg);
    setTimeout(() => setToast(null), 3500);
    await props.onPoolChanged();
  }, [props]);

  return (
    <>
      <View style={s.tabs}>
        {tabs.map((t) => (
          <Pressable key={t} style={[s.tab, tab === t && s.tabOn]} onPress={() => setTab(t)}>
            <Text style={[s.tabText, tab === t && s.tabTextOn]}>{TAB_LABEL[t]}</Text>
          </Pressable>
        ))}
      </View>
      {toast && <View style={s.toast}><Text style={s.toastText}>{toast}</Text></View>}
      {tab === 'setup' && <SetupTab {...props} done={done} />}
      {tab === 'monitor' && <MonitorTab {...props} done={done} />}
      {tab === 'close' && <CloseTab {...props} done={done} />}
      {tab === 'results' && <ResultsTab {...props} done={done} />}
      {tab === 'settle' && <SettleTab {...props} done={done} />}
      {tab === 'announce' && <AnnounceTab {...props} />}
    </>
  );
}

type TabProps = TreasurerViewProps & { done: (msg: string) => Promise<void> };

// ---------------------------------------------------------------------------
// Shared bits
// ---------------------------------------------------------------------------

function Card({ title, hint, children }: { title: string; hint?: string; children?: ReactNode }) {
  return (
    <View style={cupStyles.card}>
      <Text style={cupStyles.cardTitle}>{title}</Text>
      {hint ? <Text style={cupStyles.hint}>{hint}</Text> : null}
      {children}
    </View>
  );
}

function Btn({ label, onPress, tone = 'primary', disabled, busy, small }: {
  label: string; onPress: () => void; tone?: 'primary' | 'secondary' | 'danger'; disabled?: boolean; busy?: boolean; small?: boolean;
}) {
  const bg = tone === 'primary' ? OLIVE : tone === 'danger' ? RED : '#FFF';
  const fg = tone === 'secondary' ? OLIVE : '#FFF';
  return (
    <Pressable
      onPress={onPress}
      disabled={disabled || busy}
      style={[s.btn, small && s.btnSmall, { backgroundColor: bg }, tone === 'secondary' && s.btnOutline, (disabled || busy) && cupStyles.btnDisabled]}
    >
      {busy ? <ActivityIndicator color={fg} /> : <Text style={[s.btnText, small && s.btnTextSmall, { color: fg }]}>{label}</Text>}
    </Pressable>
  );
}

function ErrorLine({ text }: { text: string | null }) {
  return text ? <Text style={s.err}>{text}</Text> : null;
}

/** Bottom confirm sheet. With needReason, the confirm button stays disabled until a reason is typed. */
function ConfirmSheet({ open, title, body, confirmLabel, destructive, needReason, busy, error, onConfirm, onCancel, children }: {
  open: boolean; title: string; body?: string; confirmLabel: string; destructive?: boolean; needReason?: boolean;
  busy: boolean; error: string | null; onConfirm: (reason: string) => void; onCancel: () => void; children?: ReactNode;
}) {
  const [reason, setReason] = useState('');
  useEffect(() => { if (open) setReason(''); }, [open]);
  const blocked = needReason && !reason.trim();
  return (
    <Modal visible={open} transparent animationType="slide" onRequestClose={() => { if (!busy) onCancel(); }}>
      <KeyboardAvoidingView behavior={Platform.OS === 'ios' ? 'padding' : undefined} style={s.sheetWrap}>
        <Pressable style={s.sheetBackdrop} onPress={() => { if (!busy) onCancel(); }} />
        <View style={s.sheet}>
          <Text style={s.sheetTitle}>{title}</Text>
          {body ? <Text style={s.sheetBody}>{body}</Text> : null}
          {children}
          {needReason && (
            <>
              <Text style={s.label}>Reason (audited; sealed until close)</Text>
              <TextInput
                style={[cupStyles.input, s.reason]}
                value={reason}
                onChangeText={setReason}
                placeholder="Why?"
                placeholderTextColor={MUTED}
                multiline
                editable={!busy}
              />
            </>
          )}
          <ErrorLine text={error} />
          <View style={s.sheetBtns}>
            <Btn label="Cancel" tone="secondary" onPress={onCancel} disabled={busy} />
            <Btn label={confirmLabel} tone={destructive ? 'danger' : 'primary'} onPress={() => onConfirm(reason.trim())} disabled={blocked} busy={busy} />
          </View>
        </View>
      </KeyboardAvoidingView>
    </Modal>
  );
}

/** Pending irreversible action: title/body + the call to run with the reason. */
type Pending = {
  title: string; body?: string; confirmLabel: string; destructive?: boolean; needReason?: boolean;
  extra?: ReactNode; run: (reason: string) => Promise<string>;
};

function useConfirm(done: (msg: string) => Promise<void>) {
  const [pending, setPending] = useState<Pending | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const ask = (p: Pending) => { setError(null); setPending(p); };
  const sheet = (
    <ConfirmSheet
      open={pending !== null}
      title={pending?.title ?? ''}
      body={pending?.body}
      confirmLabel={pending?.confirmLabel ?? 'OK'}
      destructive={pending?.destructive}
      needReason={pending?.needReason}
      busy={busy}
      error={error}
      onCancel={() => setPending(null)}
      onConfirm={async (reason) => {
        if (!pending) return;
        setBusy(true);
        setError(null);
        try {
          const msg = await pending.run(reason);
          setPending(null);
          await done(msg);
        } catch (e) {
          setError(errText(e));
        } finally {
          setBusy(false);
        }
      }}
    >
      {pending?.extra}
    </ConfirmSheet>
  );
  return { ask, sheet };
}

// ---------------------------------------------------------------------------
// Setup: attending checklist (draft), deadlines (draft/open), open betting
// ---------------------------------------------------------------------------

/**
 * Banner photos (069/070): list with thumbnail + caption, up/down reorder,
 * remove (row + Storage file), edit, and Add photo — pick (iOS photo library,
 * the DOM-attached picker) → resize ≤1600px, JPEG 85 → upload → row. A photo
 * names a player + category (Cup / Points / Socks; caption built from history)
 * or is "Other" with a free-text caption. Any status.
 */
type HonorDraft = { player_id: string | null; category: CupBannerCategory | 'other'; caption: string };

const CATEGORY_LABEL: Record<HonorDraft['category'], string> = {
  cup: 'Cup', points: 'Points', socks: 'Socks', other: 'Other',
};

function draftOf(p: CupBannerPhoto): HonorDraft {
  return p.player_id && p.category
    ? { player_id: p.player_id, category: p.category, caption: '' }
    : { player_id: null, category: 'other', caption: p.caption ?? '' };
}

function draftError(d: HonorDraft): string | null {
  if (d.category === 'other') return d.caption.trim() ? null : 'Type a caption.';
  return d.player_id ? null : 'Pick a player.';
}

function draftFields(d: HonorDraft): BannerPhotoFields {
  return d.category === 'other'
    ? { player_id: null, category: null, caption: d.caption.trim() }
    : { player_id: d.player_id, category: d.category, caption: null };
}

function Chip({ label, on, onPress, disabled }: { label: string; on: boolean; onPress: () => void; disabled?: boolean }) {
  return (
    <Pressable style={[s.chip, on && s.chipOn, disabled && { opacity: 0.5 }]} onPress={onPress} disabled={disabled}>
      <Text style={[s.chipText, on && s.chipTextOn]}>{label}</Text>
    </Pressable>
  );
}

function HonorFields({ draft, setDraft, memberIds, nameOf, disabled }: {
  draft: HonorDraft;
  setDraft: (d: HonorDraft) => void;
  memberIds: string[];
  nameOf: (id: string) => string;
  disabled?: boolean;
}) {
  const people = useMemo(() => {
    const ids = new Set(memberIds);
    if (draft.player_id) ids.add(draft.player_id);
    return [...ids].sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  }, [memberIds, draft.player_id, nameOf]);
  return (
    <>
      <Text style={s.label}>Category</Text>
      <View style={s.chips}>
        {(['cup', 'points', 'socks', 'other'] as const).map((c) => (
          <Chip key={c} label={CATEGORY_LABEL[c]} on={draft.category === c} disabled={disabled}
            onPress={() => setDraft({ ...draft, category: c })} />
        ))}
      </View>
      {draft.category === 'other' ? (
        <>
          <Text style={s.label}>Caption</Text>
          <TextInput
            style={[cupStyles.input, s.inputFull]}
            value={draft.caption}
            onChangeText={(t) => setDraft({ ...draft, caption: t })}
            placeholder="Caption (required)"
            placeholderTextColor={MUTED}
            editable={!disabled}
          />
        </>
      ) : (
        <>
          <Text style={s.label}>Player</Text>
          <View style={s.chips}>
            {people.map((id) => (
              <Chip key={id} label={nameOf(id)} on={draft.player_id === id} disabled={disabled}
                onPress={() => setDraft({ ...draft, player_id: id })} />
            ))}
          </View>
        </>
      )}
    </>
  );
}

function BannerPhotosCard({ pool, photos, captions, memberIds, nameOf, done, ask }: {
  pool: CupPool;
  photos: CupBannerPhoto[];
  captions: Map<string, string>;
  memberIds: string[];
  nameOf: (id: string) => string;
  done: (msg: string) => Promise<void>;
  ask: (p: Pending) => void;
}) {
  const [draft, setDraft] = useState<HonorDraft>({ player_id: null, category: 'cup', caption: '' });
  const [adding, setAdding] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [editing, setEditing] = useState<{ id: string; draft: HonorDraft } | null>(null);

  const add = () => {
    setErr(null);
    const bad = draftError(draft);
    if (bad) {
      setErr(bad);
      return;
    }
    pickAndResizeImage(1600, 0.85, () => setAdding(true))
      .then(async (img) => {
        if (!img) {
          setAdding(false);
          return;
        }
        setAdding(true);
        try {
          const next = photos.reduce((m, p) => Math.max(m, p.sort_order), -1) + 1;
          await addBannerPhoto(pool, img.blob, draftFields(draft), next);
          setDraft({ player_id: null, category: draft.category, caption: '' });
          await done('Photo added');
        } catch (e) {
          setErr(errText(e));
        } finally {
          setAdding(false);
        }
      })
      .catch((e) => {
        setAdding(false);
        setErr(errText(e));
      });
  };

  const run = async (id: string, fn: () => Promise<void>, msg: string) => {
    setErr(null);
    setBusyId(id);
    try {
      await fn();
      await done(msg);
    } catch (e) {
      setErr(errText(e));
    } finally {
      setBusyId(null);
    }
  };

  const move = (i: number, dir: -1 | 1) => {
    const order = photos.map((p) => p.id);
    const j = i + dir;
    [order[i], order[j]] = [order[j], order[i]];
    void run(photos[i].id, () => reorderBannerPhotos(photos, order), 'Order saved');
  };

  const saveEdit = () => {
    if (!editing) return;
    const bad = draftError(editing.draft);
    if (bad) {
      setErr(bad);
      return;
    }
    const { id, draft: d } = editing;
    void run(id, async () => {
      await updateBannerPhoto(id, draftFields(d));
      setEditing(null);
    }, 'Photo updated');
  };

  return (
    <Card
      title={`Banner photos · ${photos.length}`}
      hint="One shows at the top of Cup Betting per visit, rotating in this order. With none, the prior Cup champion's photo is used (if there is one)."
    >
      <ErrorLine text={err} />
      {photos.map((p, i) => {
        const busy = busyId === p.id;
        const isEditing = editing?.id === p.id;
        return (
          <View key={p.id} style={s.photoRow}>
            <Image source={{ uri: p.image_url }} style={s.thumb} contentFit="cover" />
            <View style={{ flex: 1, gap: 6 }}>
              <Text style={s.rowName}>{captions.get(p.id) ?? p.caption ?? '—'}</Text>
              {isEditing ? (
                <>
                  <HonorFields draft={editing.draft} setDraft={(d) => setEditing({ id: p.id, draft: d })}
                    memberIds={memberIds} nameOf={nameOf} disabled={busy} />
                  <View style={s.photoBtns}>
                    <Btn small label="Save" busy={busy} onPress={saveEdit} />
                    <Btn small tone="secondary" label="Cancel" disabled={busy} onPress={() => setEditing(null)} />
                  </View>
                </>
              ) : (
                <View style={s.photoBtns}>
                  <Btn small tone="secondary" label="Edit" disabled={busyId !== null}
                    onPress={() => { setErr(null); setEditing({ id: p.id, draft: draftOf(p) }); }} />
                  <Btn small tone="secondary" label="▲" disabled={i === 0 || busyId !== null} onPress={() => move(i, -1)} />
                  <Btn small tone="secondary" label="▼" disabled={i === photos.length - 1 || busyId !== null} onPress={() => move(i, 1)} />
                  <Btn small tone="danger" label="Remove" disabled={busyId !== null} onPress={() => ask({
                    title: 'Remove this photo?',
                    body: `“${captions.get(p.id) ?? p.caption ?? 'This photo'}” comes out of the rotation and its file is deleted.`,
                    confirmLabel: 'Remove',
                    destructive: true,
                    run: async () => {
                      const r = await deleteBannerPhoto(p);
                      return r.fileDeleted ? 'Photo removed' : `Photo removed (file left in Storage: ${r.fileNote})`;
                    },
                  })} />
                </View>
              )}
            </View>
          </View>
        );
      })}

      <Text style={[s.label, { marginTop: 12, fontSize: 16 }]}>Add a photo</Text>
      <HonorFields draft={draft} setDraft={setDraft} memberIds={memberIds} nameOf={nameOf} disabled={adding} />
      <View style={{ marginTop: 8 }}>
        <Btn label="Add photo…" busy={adding} disabled={!!draftError(draft)} onPress={add} />
      </View>
    </Card>
  );
}

/** Native date+time picker on the web/PWA (iOS wheel); plain text entry elsewhere. The value is Pacific wall time. */
function DateTimeField({ value, onChange, disabled }: { value: string; onChange: (v: string) => void; disabled?: boolean }) {
  if (Platform.OS === 'web') {
    return createElement('input', {
      type: 'datetime-local',
      value,
      disabled,
      onChange: (e: { target: { value: string } }) => onChange(e.target.value),
      style: {
        fontSize: 18, padding: '10px 12px', border: '1px solid #CCC', borderRadius: 8, width: '100%',
        boxSizing: 'border-box', background: disabled ? '#F3F3F3' : '#FFF', color: '#1A1A1A', minHeight: 46,
      },
    });
  }
  return (
    <TextInput style={cupStyles.input} value={value.replace('T', ' ')} onChangeText={onChange} editable={!disabled}
      placeholder="YYYY-MM-DD HH:MM" placeholderTextColor={MUTED} />
  );
}

const dollarsField = (c: number | null) => (c == null ? '' : String(c / 100));

function SetupTab({ pool, finalists, memberIds, bannerPhotos, bannerCaptions, nameOf, done }: TabProps) {
  const isDraft = pool.status === 'draft';
  const editableDates = isDraft || pool.status === 'open';
  const [busyId, setBusyId] = useState<string | null>(null);
  const [listErr, setListErr] = useState<string | null>(null);
  const [soft, setSoft] = useState(isoToPacificInput(pool.soft_deadline_at));
  const [amount, setAmount] = useState(dollarsField(pool.soft_deadline_cents));
  const [bell, setBell] = useState(isoToPacificInput(pool.closes_at));
  const [saving, setSaving] = useState(false);
  const [dateErr, setDateErr] = useState<string | null>(null);
  const { ask, sheet } = useConfirm(done);

  useEffect(() => {
    setSoft(isoToPacificInput(pool.soft_deadline_at));
    setAmount(dollarsField(pool.soft_deadline_cents));
    setBell(isoToPacificInput(pool.closes_at));
  }, [pool.soft_deadline_at, pool.soft_deadline_cents, pool.closes_at]);

  const attending = new Set(finalists.map((f) => f.player_id));
  const attendingCount = finalists.filter((f) => !f.scratched_at).length;
  const rows = isDraft
    ? Array.from(new Set([...memberIds, ...attending])).sort((a, b) => nameOf(a).localeCompare(nameOf(b)))
    : finalists.map((f) => f.player_id).sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const dirty =
    soft !== isoToPacificInput(pool.soft_deadline_at) ||
    bell !== isoToPacificInput(pool.closes_at) ||
    (isDraft && amount !== dollarsField(pool.soft_deadline_cents));

  const toggle = async (id: string) => {
    setListErr(null);
    setBusyId(id);
    const was = attending.has(id);
    try {
      if (was) await removeAttending(pool.id, id);
      else await addAttending(pool.id, id);
      await done(`${nameOf(id)} ${was ? 'removed' : 'attending'}`);
    } catch (e) {
      setListErr(errText(e));
    } finally {
      setBusyId(null);
    }
  };

  const saveDates = async () => {
    setDateErr(null);
    let patch: Parameters<typeof patchCupPool>[1];
    try {
      patch = { soft_deadline_at: pacificInputToIso(soft), closes_at: pacificInputToIso(bell) };
    } catch (e) {
      setDateErr(errText(e));
      return;
    }
    if (isDraft) {
      const a = amount.trim() === '' ? null : Number(amount);
      if (a != null && (!Number.isInteger(a) || a < 0 || a * 100 > pool.parimutuel_max_cents)) {
        setDateErr(`Amount must be whole dollars from 0 to ${pool.parimutuel_max_cents / 100}.`);
        return;
      }
      patch.soft_deadline_cents = a == null ? null : a * 100;
    }
    setSaving(true);
    try {
      await patchCupPool(pool.id, patch);
      await done('Deadlines saved');
    } catch (e) {
      setDateErr(errText(e));
    } finally {
      setSaving(false);
    }
  };

  return (
    <>
      <BannerPhotosCard pool={pool} photos={bannerPhotos} captions={bannerCaptions} memberIds={memberIds}
        nameOf={nameOf} done={done} ask={ask} />
      {editableDates && (
      <>
      <Card
        title={`Attending · ${attendingCount}`}
        hint={isDraft
          ? 'Playing in the final. Tick everyone who is attending. The list locks once betting opens.'
          : 'Locked — betting is open. Use Scratch (Monitor) for anyone who will not play.'}
      >
        <ErrorLine text={listErr} />
        {rows.map((id) => {
          const on = attending.has(id);
          const f = finalists.find((x) => x.player_id === id);
          return isDraft ? (
            <Pressable key={id} style={s.row} disabled={busyId !== null} onPress={() => toggle(id)}>
              <View style={[s.check, on && s.checkOn]}>
                {busyId === id ? <ActivityIndicator size="small" color={on ? '#FFF' : OLIVE} /> : on ? <Text style={s.checkMark}>✓</Text> : null}
              </View>
              <Text style={s.rowName}>{nameOf(id)}</Text>
              {on && <Text style={s.attendOn}>Attending</Text>}
            </Pressable>
          ) : (
            <View key={id} style={s.row}>
              <Text style={[s.rowName, f?.scratched_at ? cupStyles.scratched : null]}>{nameOf(id)}</Text>
              <Text style={f?.scratched_at ? s.muted : s.attendOn}>{f?.scratched_at ? 'Scratched' : 'Attending'}</Text>
            </View>
          );
        })}
      </Card>

      <Card title="Deadlines" hint="Pacific time.">
        <Text style={s.label}>Soft deadline</Text>
        <DateTimeField value={soft} onChange={setSoft} disabled={!editableDates} />
        <Text style={s.label}>Amount due by the soft deadline ($){isDraft ? '' : ' — fixed once open'}</Text>
        <TextInput
          style={[cupStyles.input, s.inputFull, !isDraft && s.inputOff]}
          value={amount}
          onChangeText={(t) => setAmount(t.replace(/[^0-9]/g, ''))}
          keyboardType="number-pad"
          maxLength={2}
          editable={isDraft}
          placeholder="e.g. 20"
          placeholderTextColor={MUTED}
        />
        <Text style={s.label}>Bell — hard close</Text>
        <DateTimeField value={bell} onChange={setBell} disabled={!editableDates} />
        <Text style={[s.muted, { marginTop: 8 }]}>Saved: soft {formatPacific(pool.soft_deadline_at)} · bell {formatPacific(pool.closes_at)}</Text>
        <ErrorLine text={dateErr} />
        {editableDates && <Btn label="Save deadlines" busy={saving} disabled={!dirty} onPress={saveDates} />}
      </Card>
      </>
      )}

      {isDraft && (
        <Card title="Open betting" hint="Players see the pool the moment it opens.">
          {dirty && <Text style={s.warn}>Save the deadlines first.</Text>}
          <Btn label="Open betting…" disabled={attendingCount === 0 || dirty} onPress={() => ask({
            title: 'Open betting?',
            body:
              `Attending: ${attendingCount}\n` +
              `Soft deadline: ${formatPacific(pool.soft_deadline_at)}` +
              (pool.soft_deadline_cents != null ? ` · $${pool.soft_deadline_cents / 100} in` : '') +
              `\nBell: ${formatPacific(pool.closes_at)}\n\n` +
              'Attending list locks once open. Stakes and the soft-deadline amount lock too; the dates stay editable until close.',
            confirmLabel: 'Open betting',
            run: async () => { await openCupPool(pool.id); return 'Betting is open'; },
          })} />
          {attendingCount === 0 && <Text style={s.muted}>Tick who is attending first.</Text>}
        </Card>
      )}
      {sheet}
    </>
  );
}


// ---------------------------------------------------------------------------
// Monitor
// ---------------------------------------------------------------------------

function MonitorTab(p: TabProps) {
  const { pool, progress, finalists, nameOf, myIds, done } = p;
  const [audit, setAudit] = useState<CupAuditRow[] | null>(null);
  const [warnings, setWarnings] = useState<CupWarning[]>([]);
  const [err, setErr] = useState<string | null>(null);
  const [tick, setTick] = useState(0);
  const { ask, sheet } = useConfirm(async (m) => { setTick((t) => t + 1); await done(m); });

  useEffect(() => {
    let off = false;
    Promise.all([getCupAudit(pool.id), pool.status === 'open' ? getCupCloseWarnings(pool.id) : Promise.resolve([])])
      .then(([a, w]) => { if (!off) { setAudit(a ?? []); setWarnings(w ?? []); setErr(null); } })
      .catch((e) => { if (!off) setErr(errText(e)); });
    return () => { off = true; };
  }, [pool.id, pool.status, pool.times_closed, tick]);

  const canScratch = pool.status === 'open' || pool.status === 'closed';
  const active = finalists.filter((f) => !f.scratched_at).sort((a, b) => nameOf(a.player_id).localeCompare(nameOf(b.player_id)));
  const scratched = finalists.filter((f) => f.scratched_at);

  return (
    <>
      {pool.status === 'open' && (
        <Card title={`Entries · ${progress.length}`} hint="Coarse progress only — amounts stay sealed until close.">
          {[...progress].sort((a, b) => nameOf(a.player_id).localeCompare(nameOf(b.player_id))).map((r) => (
            <View key={r.player_id} style={cupStyles.progressRow}>
              <Text style={cupStyles.progressName} numberOfLines={1}>{nameOf(r.player_id)}</Text>
              <Text style={[cupStyles.progressState, r.milestone === 'complete' && cupStyles.progressDone]}>
                {r.milestone === 'complete' ? 'All in' : r.milestone === 'deadline_met' ? 'Deadline met' : 'Started'}
              </Text>
              <Text style={cupStyles.progressPick}>{r.has_apool_pick ? 'Pick ✓' : 'No pick'}</Text>
            </View>
          ))}
        </Card>
      )}

      {pool.status === 'open' && (
        <Card title={`Close warnings · ${warnings.length}`}>
          {warnings.length === 0 ? <Text style={cupStyles.cardBody}>None.</Text> : warnings.map((w) => (
            <Text key={w.kind + w.player_id} style={s.line}><Text style={cupStyles.bold}>{nameOf(w.player_id)}</Text> {WARNING_TEXT[w.kind] ?? w.kind}</Text>
          ))}
        </Card>
      )}

      {pool.status === 'open' && <CorrectionsCard {...p} onDone={async (m) => { setTick((t) => t + 1); await done(m); }} />}

      {canScratch && (
        <Card title="Scratch" hint="Only for an attending player who will not play. Someone who tees off and withdraws is NOT scratched.">
          {active.map((f) => {
            const name = nameOf(f.player_id);
            const isSubject = f.player_id === pool.subject_player_id;
            return (
              <View key={f.player_id} style={s.row}>
                <Text style={s.rowName}>{name}{myIds.includes(f.player_id) ? ' (you)' : ''}</Text>
                <Btn small tone="danger" label="Scratch" onPress={() => ask({
                  title: `Scratch ${name}?`,
                  body:
                    `Every bet on ${name} is refunded and they are no longer attending. Their own bets on others and their ATrain Pool pick stand.` +
                    (pool.status === 'closed' ? ' The pool is closed: this reopens, scratches and re-closes in one step; bettors stay locked out.' : '') +
                    (isSubject ? ` ${name} is the ATrain Pool subject — the ATrain Pool becomes void and every pick is refunded.` : '') +
                    ' This cannot be undone.',
                  confirmLabel: 'Scratch',
                  destructive: true,
                  needReason: true,
                  run: async (reason) => { await scratchCupFinalist(pool.id, f.player_id, reason); return `${name} scratched — bets refunded`; },
                })} />
              </View>
            );
          })}
          {scratched.map((f) => (
            <View key={f.player_id} style={s.row}>
              <Text style={[s.rowName, cupStyles.scratched]}>{nameOf(f.player_id)}</Text>
              <Text style={s.muted}>Scratched</Text>
            </View>
          ))}
        </Card>
      )}

      <Card title="Audit log" hint="Visible to every member live. Reasons and amounts unseal at close.">
        <ErrorLine text={err} />
        {audit === null && !err && <ActivityIndicator color={OLIVE} />}
        {(audit ?? []).slice().reverse().map((a) => {
          const reason = typeof a.sealed_details?.reason === 'string' ? a.sealed_details.reason : null;
          return (
            <View key={a.id} style={s.auditRow}>
              <Text style={s.line}>
                <Text style={cupStyles.bold}>{ACTION_TEXT[a.action] ?? a.action}</Text>
                {a.target_player_id ? ` · ${nameOf(a.target_player_id)}` : ''}
              </Text>
              <Text style={s.muted}>{when(a.created_at)}{reason ? ` — ${reason}` : a.sealed_details ? '' : ' · details sealed'}</Text>
            </View>
          );
        })}
        <Btn small tone="secondary" label="Refresh" onPress={() => setTick((t) => t + 1)} />
      </Card>
      {sheet}
    </>
  );
}

function CorrectionsCard({ pool, progress, myIds, nameOf, onDone }: TabProps & { onDone: (m: string) => Promise<void> }) {
  // The self-dealing block applies to view / void / proxy: never offer the treasurer's own rows.
  const bettors = progress.map((r) => r.player_id).filter((id) => !myIds.includes(id))
    .sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const [bettor, setBettor] = useState<string | null>(null);
  const [rows, setRows] = useState<CupBettorViewRow[] | null>(null);
  const [gross, setGross] = useState('');
  const { ask, sheet } = useConfirm(onDone);
  const hasPick = progress.find((r) => r.player_id === bettor)?.has_apool_pick ?? false;
  const voided = new Set((rows ?? []).filter((r) => r.correction_of).map((r) => r.correction_of as string));

  return (
    <Card title="Corrections" hint="Pick a bettor. Every action needs a reason and is audited. Your own entry is not listed.">
      <View style={s.chips}>
        {bettors.map((id) => (
          <Pressable key={id} style={[s.chip, bettor === id && s.chipOn]} onPress={() => { setBettor(id); setRows(null); }}>
            <Text style={[s.chipText, bettor === id && s.chipTextOn]}>{nameOf(id)}</Text>
          </Pressable>
        ))}
        {bettors.length === 0 && <Text style={s.muted}>No other entrants yet.</Text>}
      </View>
      {bettor && (
        <>
          <Btn label={`View ${nameOf(bettor)}'s bets`} tone="secondary" onPress={() => ask({
            title: `View ${nameOf(bettor)}'s bets?`,
            body: 'The view is logged in the audit trail that every member can see.',
            confirmLabel: 'View', needReason: true,
            run: async (reason) => { setRows(await treasurerViewBettor(pool.id, bettor, reason)); return 'Viewed (audited)'; },
          })} />
          {rows && rows.map((r, i) => r.kind === 'pick' ? (
            <View key={`pick${i}`} style={s.row}>
              <Text style={s.rowName}>ATrain Pool pick <Text style={cupStyles.bold}>{r.predicted_gross}</Text>{r.is_proxy ? ' (proxy)' : ''}</Text>
            </View>
          ) : (
            <View key={r.ticket_id ?? i} style={s.row}>
              <Text style={[s.rowName, (r.correction_of || voided.has(r.ticket_id ?? '')) && cupStyles.scratched]}>
                {money(r.amount_cents ?? 0)} on {nameOf(r.finalist_player_id ?? '')}{r.is_auto ? ' (auto)' : ''}{r.correction_of ? ' (void)' : ''}
              </Text>
              {!r.correction_of && !r.is_auto && !voided.has(r.ticket_id ?? '') && (
                <Btn small tone="danger" label="Void" onPress={() => ask({
                  title: `Void ${money(r.amount_cents ?? 0)} on ${nameOf(r.finalist_player_id ?? '')}?`,
                  body: `Refunds this ticket to ${nameOf(bettor)}. Cannot be undone.`,
                  confirmLabel: 'Void ticket', destructive: true, needReason: true,
                  run: async (reason) => {
                    const id = await voidCupTicket(r.ticket_id as string, reason);
                    setRows((cur) => [...(cur ?? []), { ...r, ticket_id: id, amount_cents: -(r.amount_cents ?? 0), correction_of: r.ticket_id }]);
                    return 'Ticket voided';
                  },
                })} />
              )}
            </View>
          ))}
          {rows && rows.length === 0 && <Text style={s.muted}>No tickets or pick.</Text>}
          {!hasPick && pool.apool_stake_cents > 0 && (
            <View style={{ marginTop: 12 }}>
              <Text style={s.label}>Proxy ATrain Pool pick for {nameOf(bettor)}</Text>
              <View style={cupStyles.inputRow}>
                <TextInput style={cupStyles.input} value={gross} onChangeText={(t) => setGross(t.replace(/[^0-9]/g, ''))}
                  keyboardType="number-pad" maxLength={3} placeholder="Gross" placeholderTextColor={MUTED} />
                <Btn label="Submit" disabled={!gross} onPress={() => ask({
                  title: `Proxy pick ${gross} for ${nameOf(bettor)}?`,
                  confirmLabel: 'Submit pick', needReason: true,
                  run: async (reason) => { await proxyCupPick(pool.id, bettor, Number(gross), reason); setGross(''); return 'Proxy pick saved'; },
                })} />
              </View>
            </View>
          )}
        </>
      )}
      {sheet}
    </Card>
  );
}

// ---------------------------------------------------------------------------
// Close / reopen
// ---------------------------------------------------------------------------

function CloseTab({ pool, nameOf, done }: TabProps) {
  const { ask, sheet } = useConfirm(done);
  const [loading, setLoading] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const startClose = async () => {
    setErr(null);
    setLoading(true);
    try {
      const w = await getCupCloseWarnings(pool.id);
      ask({
        title: 'Close betting now?',
        body: 'Freezes the odds and puts each entered attending player’s unplaced balance on themselves. Close is not blocked by warnings.',
        confirmLabel: 'Close betting',
        destructive: true,
        extra: (
          <View style={{ marginTop: 8 }}>
            <Text style={s.label}>Warnings · {w.length}</Text>
            {w.length === 0 ? <Text style={s.sheetBody}>None.</Text> : w.map((x) => (
              <Text key={x.kind + x.player_id} style={s.sheetBody}>• <Text style={cupStyles.bold}>{nameOf(x.player_id)}</Text> {WARNING_TEXT[x.kind] ?? x.kind}</Text>
            ))}
          </View>
        ),
        run: async () => { await closeCupPool(pool.id); return 'Betting closed — odds frozen'; },
      });
    } catch (e) {
      setErr(errText(e));
    } finally {
      setLoading(false);
    }
  };

  return (
    <>
      {pool.status === 'open' ? (
        <Card title="Close betting" hint={pool.closes_at ? `Bell: ${when(pool.closes_at)}` : 'No bell set — close manually.'}>
          <Btn label="Close betting…" tone="danger" busy={loading} onPress={startClose} />
        </Card>
      ) : (
        <Card title="Reopen betting" hint="Drops the closing snapshot and reverses auto tickets. You stay locked out of betting. If the bell has passed, bettors still cannot bet.">
          <Btn label="Reopen…" tone="secondary" onPress={() => ask({
            title: 'Reopen betting?', confirmLabel: 'Reopen', needReason: true,
            run: async (reason) => { await reopenCupPool(pool.id, reason); return 'Pool reopened'; },
          })} />
        </Card>
      )}
      <ErrorLine text={err} />
      {sheet}
    </>
  );
}

// ---------------------------------------------------------------------------
// Results: finishing order, gross, preview, resolve / unresolve
// ---------------------------------------------------------------------------

function ResultsTab({ pool, finalists, nameOf, subjectName, done }: TabProps) {
  const [rows, setRows] = useState<CupChampRow[] | null>(null);
  const [places, setPlaces] = useState<Map<string, number | null>>(new Map());
  const [gross, setGross] = useState(pool.subject_gross_override == null ? '' : String(pool.subject_gross_override));
  const [preview, setPreview] = useState<CupPayoutRow[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [tick, setTick] = useState(0);
  const { ask, sheet } = useConfirm(async (m) => { setTick((t) => t + 1); await done(m); });

  const closed = pool.status === 'closed';
  const runners = useMemo(
    () => finalists.filter((f) => f.is_attending && !f.scratched_at).map((f) => f.player_id)
      .sort((a, b) => nameOf(a).localeCompare(nameOf(b))),
    [finalists, nameOf],
  );
  const scratched = finalists.filter((f) => f.scratched_at).map((f) => f.player_id);
  const apoolVoid = scratched.includes(pool.subject_player_id);

  useEffect(() => {
    getChampionshipRows(pool.season_id)
      .then((r) => {
        setRows(r);
        setPlaces(new Map(runners.map((id) => [id, r.find((x) => x.player_id === id)?.place ?? null])));
      })
      .catch((e) => setErr(errText(e)));
  }, [pool.season_id, runners, tick]);
  useEffect(() => { setGross(pool.subject_gross_override == null ? '' : String(pool.subject_gross_override)); }, [pool.subject_gross_override]);

  const champGross = rows?.find((r) => r.player_id === pool.subject_player_id)?.gross_score ?? null;
  const setPlace = (id: string, v: number | null) => {
    setPreview(null);
    setPlaces((m) => new Map(m).set(id, v));
  };
  const ordered = [...runners].sort((a, b) => (places.get(a) ?? 99) - (places.get(b) ?? 99) || nameOf(a).localeCompare(nameOf(b)));

  const guard = async (fn: () => Promise<void>) => {
    setErr(null);
    setBusy(true);
    try { await fn(); } catch (e) { setErr(errText(e)); } finally { setBusy(false); }
  };

  return (
    <>
      <Card title="Finishing order" hint={closed
        ? 'Place for each attending player. Ties share a place (1, 2, 2, 4). Leave blank for no finish (withdrew). Scratched players are ignored.'
        : 'Read-only once resolved — unresolve to change it.'}>
        {rows === null && !err && <ActivityIndicator color={OLIVE} />}
        {rows && ordered.map((id) => {
          const v = places.get(id) ?? null;
          return (
            <View key={id} style={s.row}>
              <Text style={s.rowName}>{nameOf(id)}</Text>
              {closed ? (
                <View style={s.stepper}>
                  <Pressable style={[cupStyles.stepBtn, v == null && cupStyles.btnDisabled]} disabled={v == null}
                    onPress={() => setPlace(id, v != null && v > 1 ? v - 1 : null)}>
                    <Text style={cupStyles.stepText}>−</Text>
                  </Pressable>
                  <Text style={s.place}>{v ?? '—'}</Text>
                  <Pressable style={[cupStyles.stepBtn, v != null && v >= runners.length && cupStyles.btnDisabled]}
                    disabled={v != null && v >= runners.length}
                    onPress={() => setPlace(id, v == null ? 1 : v + 1)}>
                    <Text style={cupStyles.stepText}>+</Text>
                  </Pressable>
                </View>
              ) : (
                <Text style={s.place}>{v ?? '—'}</Text>
              )}
            </View>
          );
        })}
        {scratched.map((id) => (
          <View key={id} style={s.row}>
            <Text style={[s.rowName, cupStyles.scratched]}>{nameOf(id)}</Text>
            <Text style={s.muted}>Scratched</Text>
          </View>
        ))}
        {closed && rows && (
          <Btn label="Save finishing order" busy={busy} onPress={() => ask({
            title: 'Save the finishing order?',
            body: ordered.map((id) => `${places.get(id) ?? '—'}  ${nameOf(id)}`).join('\n') +
              '\n\nThis replaces the season’s championship results (same as Cup Champions). Other rows and scores are kept.',
            confirmLabel: 'Save',
            run: async () => { await saveFinishingOrder(pool.season_id, mergeFinishingOrder(rows, places)); setPreview(null); return 'Finishing order saved'; },
          })} />
        )}
      </Card>

      {pool.apool_stake_cents > 0 && (
        <Card title={`${subjectName} — GROSS`}>
          {apoolVoid ? (
            <Text style={cupStyles.cardBody}>ATrain Pool void ({subjectName} scratched). No gross needed.</Text>
          ) : champGross != null ? (
            <>
              <Text style={cupStyles.cardBody}><Text style={s.big}>{champGross}</Text>  from championship results</Text>
              {pool.subject_gross_override != null && pool.subject_gross_override !== champGross && (
                <Text style={s.err}>Your interim entry {pool.subject_gross_override} differs — clear it to resolve.</Text>
              )}
            </>
          ) : (
            <Text style={cupStyles.cardBody}>Not in championship results — enter it here.</Text>
          )}
          {!apoolVoid && closed && (champGross == null || pool.subject_gross_override != null) && (
            <View style={cupStyles.inputRow}>
              <TextInput style={cupStyles.input} value={gross} onChangeText={(t) => setGross(t.replace(/[^0-9]/g, ''))}
                keyboardType="number-pad" maxLength={3} placeholder="Gross" placeholderTextColor={MUTED} />
              <Btn label={gross ? 'Save' : 'Clear'} busy={busy} onPress={() => guard(async () => {
                await setSubjectGrossOverride(pool.id, gross ? Number(gross) : null);
                setPreview(null);
                await done(gross ? `Gross ${gross} saved` : 'Gross cleared');
              })} />
            </View>
          )}
        </Card>
      )}

      {closed && (
        <Card title="Payouts" hint="Preview first; Resolve writes exactly these numbers.">
          <Btn label="Preview payouts" tone="secondary" busy={busy} onPress={() => guard(async () => setPreview(await previewCupPayouts(pool.id)))} />
          {preview && <PayoutCards rows={preview} nameOf={nameOf} />}
          {preview && (
            <Btn label="Resolve…" onPress={() => ask({
              title: 'Resolve the pool?',
              body: 'Writes these payouts and opens settlement. Players see their results immediately.',
              confirmLabel: 'Resolve',
              run: async () => { await resolveCupPool(pool.id); return 'Resolved — settle up'; },
            })} />
          )}
        </Card>
      )}

      {(pool.status === 'resolved' || pool.status === 'settled') && (
        <Card title="Unresolve" hint="Deletes the payouts and returns to closed. Refused once any settlement is marked done.">
          <Btn label="Unresolve…" tone="secondary" onPress={() => ask({
            title: 'Unresolve?', confirmLabel: 'Unresolve', destructive: true, needReason: true,
            run: async (reason) => { await unresolveCupPool(pool.id, reason); return 'Unresolved — back to closed'; },
          })} />
        </Card>
      )}
      <View style={{ marginHorizontal: 12 }}><ErrorLine text={err} /></View>
      {sheet}
    </>
  );
}

function PayoutCards({ rows, nameOf }: { rows: CupPayoutRow[]; nameOf: (id: string) => string }) {
  const sorted = [...rows].sort((a, b) => b.net_cents - a.net_cents);
  const sum = rows.reduce((a, r) => a + r.net_cents, 0);
  return (
    <View style={{ marginTop: 10 }}>
      {sorted.map((r) => (
        <View key={r.player_id} style={s.personCard}>
          <View style={s.row0}>
            <Text style={s.rowName}>{nameOf(r.player_id)}{r.is_apool_winner ? '  ★' : ''}</Text>
            <NetText cents={r.net_cents} />
          </View>
          <Text style={s.muted}>{splitText(r)}</Text>
        </View>
      ))}
      <SumLine cents={sum} />
    </View>
  );
}

function NetText({ cents }: { cents: number }) {
  return (
    <Text style={[s.net, { color: cents > 0 ? GREEN : cents < 0 ? RED : '#1A1A1A' }]}>
      {cents > 0 ? '+' : cents < 0 ? '−' : ''}{money(cents)}
    </Text>
  );
}
function SumLine({ cents }: { cents: number }) {
  return (
    <View style={[s.row0, { marginTop: 10 }]}>
      <Text style={cupStyles.bold}>Sum of nets</Text>
      <Text style={[cupStyles.bold, { color: cents === 0 ? GREEN : RED }]}>{cents < 0 ? '−' : ''}{money(cents)}</Text>
    </View>
  );
}

// ---------------------------------------------------------------------------
// Settle
// ---------------------------------------------------------------------------

function SettleTab({ pool, myIds, nameOf, done }: TabProps) {
  const [rows, setRows] = useState<CupSettlementRow[] | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    getCupSettlement(pool.id).then(setRows).catch((e) => setErr(errText(e)));
  }, [pool.id, pool.status, tick]);

  const toggle = async (r: CupSettlementRow) => {
    setErr(null);
    setBusyId(r.player_id);
    try {
      await setCupSettlement(pool.id, r.player_id, r.settlement_status !== 'done');
      setTick((t) => t + 1);
      await done(r.settlement_status === 'done' ? `${nameOf(r.player_id)} marked pending` : `${nameOf(r.player_id)} done`);
    } catch (e) {
      setErr(errText(e));
    } finally {
      setBusyId(null);
    }
  };

  const sum = (rows ?? []).reduce((a, r) => a + r.net_cents, 0);
  const pending = (rows ?? []).filter((r) => r.settlement_status === 'pending').length;

  return (
    <>
      <Card title={`Settle · ${pending} pending`} hint="Tap Pay / Request to open Venmo. Tapping changes nothing here — tick Done once the money has moved.">
        <ErrorLine text={err} />
        {rows === null && !err && <ActivityIndicator color={OLIVE} />}
      </Card>
      {(rows ?? []).map((r) => (
        <SettleCard key={r.player_id} r={r} mine={myIds.includes(r.player_id)} busyId={busyId}
          nameOf={nameOf} onToggle={toggle} />
      ))}
      {rows && <View style={cupStyles.card}><SumLine cents={sum} /></View>}
    </>
  );
}

/** One settlement card: net, the resolved ATrain / Pari / Owed split, Venmo, Done toggle. */
export function SettleCard({ r, mine, busyId, nameOf, onToggle }: {
  r: CupSettlementRow;
  mine: boolean;
  busyId: string | null;
  nameOf: (id: string) => string;
  onToggle: (r: CupSettlementRow) => void;
}) {
  const handle = r.venmo_handle?.trim() || null;
  const isDone = r.settlement_status === 'done';
  return (
    <View style={cupStyles.card}>
      <View style={s.row0}>
        <Text style={s.personName}>{r.display_name ?? nameOf(r.player_id)}{mine ? ' (you)' : ''}</Text>
        <NetText cents={r.net_cents} />
      </View>
      <Text style={s.muted}>{splitText(r)}</Text>
      {/* Once marked done, no Pay/Request button — guards against paying twice. */}
      {!mine && !isDone && r.net_cents !== 0 && (handle ? (
        <Btn
          label={r.net_cents > 0 ? `Pay ${money(r.net_cents)}` : `Request ${money(r.net_cents)}`}
          tone={r.net_cents > 0 ? 'primary' : 'secondary'}
          onPress={() => { void Linking.openURL(venmoLink(handle, r.net_cents)); }}
        />
      ) : (
        <Text style={s.warn}>No Venmo handle on file — settle another way.</Text>
      ))}
      {mine && <Text style={s.muted}>Your own row — nothing to send.</Text>}
      {!mine && r.net_cents === 0 && <Text style={s.muted}>Even — nothing to move.</Text>}
      <Pressable style={[s.doneToggle, isDone && s.doneToggleOn]} disabled={busyId !== null} onPress={() => onToggle(r)}>
        {busyId === r.player_id ? <ActivityIndicator color={isDone ? '#FFF' : OLIVE} /> : (
          <Text style={[s.doneText, isDone && { color: '#FFF' }]}>{isDone ? '✓ Done' : 'Mark done'}</Text>
        )}
      </Pressable>
    </View>
  );
}

// ---------------------------------------------------------------------------
// Announce
// ---------------------------------------------------------------------------

function AnnounceTab({ pool, finalists, closed, nameOf, subjectName }: TreasurerViewProps) {
  const [text, setText] = useState<string | null>(null);
  const [status, setStatus] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const scratched = finalists.filter((f) => f.scratched_at).map((f) => f.player_id);
  const resolved = pool.status === 'resolved' || pool.status === 'settled';

  const build = async (): Promise<string> => {
    const odds = (closed?.odds ?? []).filter((o) => !scratched.includes(o.finalist_player_id));
    if (!resolved) return closingOddsText({ pool, nameOf, subjectName, odds, scratched });
    const [results, settlement, picks] = await Promise.all([
      getCupResultsFull(pool.id), getCupSettlement(pool.id), getAllCupPicks(pool.id),
    ]);
    if (!results) throw new Error('No results yet.');
    const winners = new Set(results.cup_winners.map((w) => w.player_id));
    const stakeBy = new Map<string, number>();
    for (const st of closed?.stakes ?? []) {
      if (winners.has(st.finalist_player_id)) stakeBy.set(st.bettor_player_id, (stakeBy.get(st.bettor_player_id) ?? 0) + st.amount_cents);
    }
    const winnerBackers = [...stakeBy].map(([pid, c]) => ({
      player_id: pid, stake_cents: c,
      payout_cents: settlement.find((x) => x.player_id === pid)?.parimutuel_payout_cents ?? 0,
    }));
    return resultsText({
      pool, nameOf, subjectName, odds, scratched, results, winnerBackers,
      settlement,
      apoolPicks: picks,
    });
  };

  const go = async () => {
    setErr(null);
    setStatus(null);
    setBusy(true);
    try {
      const t = await build();
      setText(t);
      const r = await shareText(resolved ? 'Windex Cup results' : 'Windex Cup closing odds', t);
      setStatus(r === 'shared' ? 'Shared.' : r === 'copied' ? 'Copied to the clipboard — paste it into the chat.' : r === 'cancelled' ? null : 'Could not share or copy — select the text below.');
    } catch (e) {
      setErr(errText(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Card title="Announce" hint="Plain text for the group chat. Opens the share sheet; falls back to copying.">
      {pool.status === 'closed' && <Btn label="Share closing odds" busy={busy} onPress={go} />}
      {resolved && <Btn label="Share results" busy={busy} onPress={go} />}
      {status && <Text style={[s.line, { color: status.startsWith('Could not') ? '#7A4F01' : GREEN }]}>{status}</Text>}
      <ErrorLine text={err} />
      {text && <Text selectable style={s.announce}>{text}</Text>}
    </Card>
  );
}

const s = StyleSheet.create({
  tabs: { flexDirection: 'row', marginHorizontal: 12, marginTop: 12, backgroundColor: '#E6E8E1', borderRadius: 10, padding: 3 },
  tab: { flex: 1, paddingVertical: 10, borderRadius: 8, alignItems: 'center' },
  tabOn: { backgroundColor: '#FFF', shadowColor: '#000', shadowOpacity: 0.08, shadowRadius: 2, shadowOffset: { width: 0, height: 1 } },
  tabText: { fontSize: 14, fontWeight: '600', color: '#555' },
  tabTextOn: { color: OLIVE },
  toast: { marginHorizontal: 12, marginTop: 10, backgroundColor: '#E8F5E9', borderRadius: 10, padding: 12 },
  toastText: { color: GREEN, fontWeight: '700', fontSize: 15 },
  btn: { minHeight: 48, borderRadius: 10, paddingHorizontal: 18, alignItems: 'center', justifyContent: 'center', marginTop: 10 },
  btnSmall: { minHeight: 40, paddingHorizontal: 14, marginTop: 0 },
  btnOutline: { borderWidth: 1.5, borderColor: OLIVE },
  btnText: { fontSize: 17, fontWeight: '700' },
  btnTextSmall: { fontSize: 15 },
  err: { color: RED, fontSize: 14, marginTop: 8 },
  warn: { color: '#7A4F01', backgroundColor: '#FFF4D6', borderRadius: 8, padding: 10, marginTop: 10, fontSize: 14 },
  muted: { color: MUTED, fontSize: 13, marginTop: 2 },
  line: { fontSize: 15, color: '#1A1A1A', marginTop: 6 },
  label: { fontSize: 13, fontWeight: '700', color: '#555', marginTop: 10, marginBottom: 4 },
  row: { flexDirection: 'row', alignItems: 'center', gap: 10, minHeight: 52, borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5', paddingVertical: 6 },
  row0: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 10 },
  rowName: { flex: 1, fontSize: 16, color: '#1A1A1A' },
  auditRow: { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5', paddingVertical: 8 },
  chips: { flexDirection: 'row', flexWrap: 'wrap', gap: 8, marginTop: 10 },
  chip: { borderWidth: 1.5, borderColor: '#CCC', borderRadius: 20, paddingHorizontal: 14, paddingVertical: 9 },
  chipOn: { borderColor: OLIVE, backgroundColor: OLIVE },
  chipText: { fontSize: 15, color: '#1A1A1A' },
  chipTextOn: { color: '#FFF', fontWeight: '700' },
  stepper: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  place: { minWidth: 32, textAlign: 'center', fontSize: 20, fontWeight: '800', color: '#1A1A1A', fontVariant: ['tabular-nums'] },
  big: { fontSize: 24, fontWeight: '800' },
  personCard: { borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: '#E5E5E5', paddingVertical: 10 },
  personName: { flex: 1, fontSize: 18, fontWeight: '700', color: '#1A1A1A' },
  net: { fontSize: 18, fontWeight: '800', fontVariant: ['tabular-nums'] },
  doneToggle: { marginTop: 10, minHeight: 44, borderRadius: 10, borderWidth: 1.5, borderColor: OLIVE, alignItems: 'center', justifyContent: 'center' },
  doneToggleOn: { backgroundColor: GREEN, borderColor: GREEN },
  doneText: { fontSize: 16, fontWeight: '700', color: OLIVE },
  announce: { marginTop: 12, fontSize: 13, color: '#1A1A1A', backgroundColor: '#F5F5F5', borderRadius: 8, padding: 10, fontFamily: Platform.OS === 'ios' ? 'Menlo' : 'monospace' },
  sheetWrap: { flex: 1, justifyContent: 'flex-end' },
  sheetBackdrop: { ...StyleSheet.absoluteFillObject, backgroundColor: 'rgba(0,0,0,0.4)' },
  sheet: { backgroundColor: '#FFF', borderTopLeftRadius: 16, borderTopRightRadius: 16, padding: 18, paddingBottom: 34 },
  sheetTitle: { fontSize: 19, fontWeight: '800', color: '#1A1A1A' },
  sheetBody: { fontSize: 15, color: '#333', marginTop: 8, lineHeight: 21 },
  sheetBtns: { flexDirection: 'row', gap: 10, marginTop: 8, justifyContent: 'flex-end' },
  reason: { minHeight: 64, textAlignVertical: 'top', flex: 0 },
  check: { width: 30, height: 30, borderRadius: 7, borderWidth: 2, borderColor: OLIVE, alignItems: 'center', justifyContent: 'center' },
  checkOn: { backgroundColor: OLIVE },
  checkMark: { color: '#FFF', fontSize: 18, fontWeight: '800' },
  attendOn: { color: GREEN, fontWeight: '700', fontSize: 14 },
  inputOff: { backgroundColor: '#F3F3F3', color: '#777' },
  inputFull: { flex: 0 },
  photoRow: { flexDirection: 'row', gap: 10, paddingVertical: 10, borderBottomWidth: StyleSheet.hairlineWidth, borderBottomColor: '#DDD' },
  thumb: { width: 64, height: 64, borderRadius: 8, backgroundColor: '#EEE' },
  photoBtns: { flexDirection: 'row', gap: 8, flexWrap: 'wrap' },
});
