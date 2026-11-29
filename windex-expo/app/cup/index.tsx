/**
 * Windex Cup betting — A-Pool (closest to the subject's gross) + Cup Parimutuel.
 *
 * Visible to current Windex Cup members and super admins (see useCupAccess).
 * All rules (stake limits, window, eligibility) are enforced in the database;
 * this screen mirrors them only to disable controls early, and always shows
 * the database's own refusal when a write fails.
 *
 * Live updates: Realtime on cup_tote_totals + cup_entry_progress (+ the pool
 * row, for open → closed) through the session-less lib/supabase.ts client,
 * with pull-to-refresh as the fallback.
 */
import { useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import {
  ActivityIndicator,
  AppState,
  Pressable,
  RefreshControl,
  ScrollView,
  StyleSheet,
  Text,
  View,
} from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { ErrorCard, Notice, OLIVE } from '@/components/cup/CupPoolView';
import { CupContent } from '@/components/cup/CupContent';
import { useGroup } from '@/contexts/GroupContext';
import { getPlayerNames, getStoredAccessToken } from '@/lib/api';
import {
  friendlyCupError,
  getCupClosedData,
  getBannerCaptions,
  getCupBannerPhotos,
  getCupChampionBanner,
  getCupFinalists,
  getCupPool,
  getCupProgress,
  getCupResults,
  getCupTote,
  getMyCupPayout,
  getMyCupPick,
  getMyCupTickets,
  nextBannerSlot,
  useCupAccess,
  type CupBannerInfo,
  type CupBannerPhoto,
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
import { setRealtimeAuth, supabaseRealtime } from '@/lib/supabase';
import { useSafeBack } from '@/lib/useSafeBack';

type Names = Map<string, { display: string; first: string }>;

export default function CupScreen() {
  const insets = useSafeAreaInsets();
  const goBack = useSafeBack();
  const { isSuperAdmin, myPlayerIds } = useGroup();
  const access = useCupAccess();

  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [pool, setPool] = useState<CupPool | null>(null);
  const [finalists, setFinalists] = useState<CupFinalist[]>([]);
  const [tote, setTote] = useState<CupToteRow[]>([]);
  const [progress, setProgress] = useState<CupProgressRow[]>([]);
  const [myTickets, setMyTickets] = useState<CupTicket[]>([]);
  const [myPick, setMyPick] = useState<CupPick | null>(null);
  const [closed, setClosed] = useState<CupClosedData | null>(null);
  const [results, setResults] = useState<CupPoolResults | null>(null);
  const [myPayout, setMyPayout] = useState<CupMyPayout | null>(null);
  const [extraNames, setExtraNames] = useState<Names>(new Map());
  const [bannerPhotos, setBannerPhotos] = useState<CupBannerPhoto[]>([]);
  const [championBanner, setChampionBanner] = useState<CupBannerInfo | null>(null);
  const [bannerCaptions, setBannerCaptions] = useState<Map<string, string>>(new Map());
  // Rotation: one slot per mount of this screen (per pool), so a refresh or a
  // Realtime reload never advances it; the next visit does.
  const bannerSlots = useRef<Map<string, number>>(new Map());
  const [now, setNow] = useState(() => Date.now());

  const poolRef = useRef<CupPool | null>(null);
  const myPlayerId = access.myPlayerId;

  // Names: current members first (already loaded for the gate), then anyone
  // else the pool mentions (the subject, a since-retired finalist or bettor).
  const names: Names = useMemo(() => {
    const m: Names = new Map(extraNames);
    for (const mem of access.members) {
      m.set(mem.player_id, {
        display: mem.player.display_name,
        first: (mem.player.full_name ?? mem.player.display_name).trim().split(/\s+/)[0],
      });
    }
    return m;
  }, [access.members, extraNames]);
  const nameOf = useCallback((id: string) => names.get(id)?.display ?? '—', [names]);

  const banner: CupBannerInfo | null = useMemo(() => {
    if (!pool || bannerPhotos.length === 0) return championBanner;
    let slot = bannerSlots.current.get(pool.id);
    if (slot === undefined) {
      slot = nextBannerSlot(pool.id);
      bannerSlots.current.set(pool.id, slot);
    }
    const photo = bannerPhotos[slot % bannerPhotos.length];
    return { imageUrl: photo.image_url, caption: bannerCaptions.get(photo.id) ?? photo.caption };
  }, [pool, bannerPhotos, bannerCaptions, championBanner]);

  const loadMine = useCallback(async (p: CupPool) => {
    if (!myPlayerId) {
      setMyTickets([]);
      setMyPick(null);
      return;
    }
    const [t, k] = await Promise.all([getMyCupTickets(p.id, myPlayerId), getMyCupPick(p.id, myPlayerId)]);
    setMyTickets(t);
    setMyPick(k);
  }, [myPlayerId]);

  const loadLive = useCallback(async (p: CupPool) => {
    const [t, pr] = await Promise.all([getCupTote(p.id), getCupProgress(p.id)]);
    setTote(t);
    setProgress(pr);
  }, []);

  const loadAll = useCallback(async () => {
    setLoadError(null);
    try {
      const p = await getCupPool(isSuperAdmin);
      poolRef.current = p;
      setPool(p);
      if (!p) {
        setBannerPhotos([]);
        setChampionBanner(null);
        return;
      }
      // Non-blocking: the banner fills in when its lookups finish.
      void getCupBannerPhotos(p.id)
        .catch(() => [] as CupBannerPhoto[])
        .then(async (photos) => {
          setBannerPhotos(photos);
          const [captions, champ] = await Promise.all([
            getBannerCaptions(p, photos),
            photos.length ? Promise.resolve(null) : getCupChampionBanner(p),
          ]);
          setBannerCaptions(captions);
          setChampionBanner(champ);
        });
      const [f] = await Promise.all([getCupFinalists(p.id), loadLive(p), loadMine(p)]);
      setFinalists(f);
      const isClosed = p.status !== 'open' && p.status !== 'draft';
      const isResolved = p.status === 'resolved' || p.status === 'settled';
      const [c, r, mp] = await Promise.all([
        isClosed ? getCupClosedData(p.id) : Promise.resolve(null),
        isResolved ? getCupResults(p.id) : Promise.resolve(null),
        isResolved && myPlayerId ? getMyCupPayout(p.id, myPlayerId) : Promise.resolve(null),
      ]);
      setClosed(c);
      setResults(r);
      setMyPayout(mp);
      const ids = [
        p.subject_player_id,
        ...f.map((x) => x.player_id),
        ...(c?.entries.map((e) => e.player_id) ?? []),
        ...(r?.apool_winner_ids ?? []),
        ...(r?.cup_winners.map((w) => w.player_id) ?? []),
      ];
      const looked = await getPlayerNames(ids);
      setExtraNames(new Map([...looked].map(([id, n]) => [
        id,
        { display: n.display_name, first: (n.full_name ?? n.display_name).trim().split(/\s+/)[0] },
      ])));
    } catch (e) {
      setLoadError(friendlyCupError(e));
    }
  }, [isSuperAdmin, loadLive, loadMine, myPlayerId]);

  useEffect(() => {
    if (access.loading) return;
    if (!access.canView) {
      setLoading(false);
      return;
    }
    setLoading(true);
    void loadAll().finally(() => setLoading(false));
  }, [access.loading, access.canView, loadAll]);

  const onRefresh = useCallback(async () => {
    setRefreshing(true);
    await loadAll();
    setRefreshing(false);
  }, [loadAll]);

  // Countdown tick.
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, []);

  // ---- Realtime -----------------------------------------------------------
  const channelRef = useRef<ReturnType<NonNullable<typeof supabaseRealtime>['channel']> | null>(null);
  const poolId = pool?.id ?? null;

  const unsubscribe = useCallback(() => {
    if (supabaseRealtime && channelRef.current) supabaseRealtime.removeChannel(channelRef.current);
    channelRef.current = null;
  }, []);

  const subscribe = useCallback(async () => {
    if (!supabaseRealtime || !poolId || channelRef.current) return;
    setRealtimeAuth(await getStoredAccessToken());
    const refreshLive = () => {
      const p = poolRef.current;
      if (p) void loadLive(p).catch(() => undefined);
    };
    channelRef.current = supabaseRealtime
      .channel(`cup:${poolId}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'cup_tote_totals', filter: `pool_id=eq.${poolId}` }, refreshLive)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'cup_entry_progress', filter: `pool_id=eq.${poolId}` }, refreshLive)
      // Status changes (open → closed, reopen) reload everything.
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'cup_pools', filter: `id=eq.${poolId}` }, () => {
        void loadAll();
      })
      .subscribe();
  }, [poolId, loadLive, loadAll]);

  useFocusEffect(
    useCallback(() => {
      void subscribe();
      const sub = AppState.addEventListener('change', (state) => {
        if (state === 'active') {
          void subscribe();
          void loadAll();
        } else {
          unsubscribe();
        }
      });
      return () => {
        sub.remove();
        unsubscribe();
      };
    }, [subscribe, unsubscribe, loadAll]),
  );

  // ---- Render ---------------------------------------------------------------
  const header = (
    <View style={[styles.header, { paddingTop: insets.top }]}>
      <View style={styles.headerRow}>
        <Pressable onPress={goBack} hitSlop={8} style={styles.backButton}>
          <Text style={styles.backArrow}>{'‹'}</Text>
        </Pressable>
        <View style={styles.headerTitleWrap}>
          <Text style={styles.headerTitle} numberOfLines={1}>Windex Cup Betting</Text>
        </View>
        <View style={styles.backButton} />
      </View>
    </View>
  );

  let body: ReactNode;
  if (access.loading || loading) {
    body = <ActivityIndicator style={styles.spinner} size="large" color={OLIVE} />;
  } else if (!access.canView) {
    body = <Notice text="Cup betting is for current Windex Cup members." />;
  } else if (loadError) {
    body = <ErrorCard text={loadError} />;
  } else if (!pool) {
    body = <Notice text="No Cup betting pool is open yet. Check back once the treasurer opens it." />;
  } else {
    const subjectFirstName = names.get(pool.subject_player_id)?.first ?? 'the subject';
    body = (
      <CupContent
        isSuperAdmin={isSuperAdmin}
        banner={banner}
        poolView={{
          pool,
          finalists,
          tote,
          progress,
          myTickets,
          myPick,
          closed,
          results,
          myPayout,
          members: access.members.map((m) => m.player_id),
          myPlayerId,
          nameOf,
          subjectFirstName,
          now,
          onChanged: async () => {
            await Promise.all([loadMine(pool), loadLive(pool)]);
          },
        }}
        treasurer={{
          pool,
          finalists,
          progress,
          closed,
          myIds: myPlayerIds,
          memberIds: access.members.map((m) => m.player_id),
          bannerPhotos,
          bannerCaptions,
          nameOf,
          subjectName: subjectFirstName,
          onPoolChanged: loadAll,
        }}
      />
    );
  }

  return (
    <View style={styles.screen}>
      {header}
      <ScrollView
        contentContainerStyle={{ paddingBottom: insets.bottom + 40 }}
        keyboardShouldPersistTaps="handled"
        refreshControl={<RefreshControl refreshing={refreshing} onRefresh={onRefresh} tintColor={OLIVE} />}
      >
        {body}
      </ScrollView>
    </View>
  );
}


const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#F5F5F5' },
  // Back-chevron header — mirrors app/activity/index.tsx.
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
});
