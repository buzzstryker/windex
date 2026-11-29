/**
 * The Cup screen body once a pool is loaded: the player view, plus — for super
 * admins ONLY — a Bet / Treasurer switch. Non-super-admins never get the switch
 * and never mount TreasurerView. (Every treasurer RPC also refuses non-admins
 * server-side; this is only about not showing the tools.)
 */
import { useState } from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';

import { CupBanner } from '@/components/cup/CupBanner';
import { OLIVE, PoolView, type PoolViewProps } from '@/components/cup/CupPoolView';
import { TreasurerView, type TreasurerViewProps } from '@/components/cup/TreasurerView';
import type { CupBannerInfo } from '@/lib/cup';

export function CupContent({ isSuperAdmin, poolView, treasurer, banner = null, initialMode = 'bet' }: {
  isSuperAdmin: boolean;
  /** Champion banner, shown at the very top in every view and state. */
  banner?: CupBannerInfo | null;
  poolView: PoolViewProps;
  treasurer: TreasurerViewProps;
  initialMode?: 'bet' | 'treasurer';
}) {
  const [mode, setMode] = useState<'bet' | 'treasurer'>(initialMode);
  if (!isSuperAdmin) {
    return (
      <>
        <CupBanner banner={banner} />
        <PoolView {...poolView} />
      </>
    );
  }
  return (
    <>
      <CupBanner banner={banner} />
      <View style={styles.segment}>
        {(['bet', 'treasurer'] as const).map((m) => (
          <Pressable key={m} style={[styles.segBtn, mode === m && styles.segBtnOn]} onPress={() => setMode(m)}>
            <Text style={[styles.segText, mode === m && styles.segTextOn]}>{m === 'bet' ? 'Bet' : 'Treasurer'}</Text>
          </Pressable>
        ))}
      </View>
      {mode === 'treasurer' ? <TreasurerView {...treasurer} /> : <PoolView {...poolView} />}
    </>
  );
}

const styles = StyleSheet.create({
  segment: { flexDirection: 'row', margin: 12, marginBottom: 0, backgroundColor: '#E6E8E1', borderRadius: 10, padding: 3 },
  segBtn: { flex: 1, paddingVertical: 11, borderRadius: 8, alignItems: 'center' },
  segBtnOn: { backgroundColor: OLIVE },
  segText: { fontSize: 16, fontWeight: '700', color: '#555' },
  segTextOn: { color: '#FFF' },
});
