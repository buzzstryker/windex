/**
 * Champion banner at the very top of Cup Betting (Bet and Treasurer views, all
 * pool states). Image = this visit's photo from cup_pool_banner_photos (rotating,
 * see app/cup/index.tsx), else the prior season's Cup champion's photo
 * (getCupChampionBanner). The whole photo is shown (contain, no
 * crop): the box takes the image's own aspect ratio, capped at ~45% of the
 * window height.
 */
import { Image } from 'expo-image';
import { useEffect, useState } from 'react';
import { StyleSheet, Text, View, useWindowDimensions } from 'react-native';

import type { CupBannerInfo } from '@/lib/cup';

export function CupBanner({ banner }: { banner: CupBannerInfo | null }) {
  const { height: windowH } = useWindowDimensions();
  const [boxW, setBoxW] = useState(0);
  const [aspect, setAspect] = useState<number | null>(null);
  const uri = banner?.imageUrl ?? null;
  useEffect(() => setAspect(null), [uri]);

  if (!uri) return null;
  const maxH = Math.round(windowH * 0.45);
  const natural = boxW > 0 ? boxW / (aspect ?? 1.5) : maxH;
  const h = Math.max(120, Math.min(maxH, natural));

  return (
    <View style={styles.wrap} onLayout={(e) => setBoxW(e.nativeEvent.layout.width)}>
      <Image
        source={{ uri }}
        style={[styles.image, { height: h }]}
        contentFit="contain"
        transition={150}
        accessibilityLabel={banner?.caption ?? 'Windex Cup banner'}
        onLoad={(e) => {
          const { width, height } = e.source;
          if (width && height) setAspect(width / height);
        }}
      />
      {banner?.caption ? <Text style={styles.caption}>{banner.caption}</Text> : null}
    </View>
  );
}

const styles = StyleSheet.create({
  wrap: { marginHorizontal: 12, marginTop: 12, borderRadius: 12, overflow: 'hidden', backgroundColor: '#1A1A1A' },
  image: { width: '100%' },
  caption: {
    color: '#FFF', fontSize: 16, fontWeight: '700', textAlign: 'center',
    paddingVertical: 10, paddingHorizontal: 12, backgroundColor: '#4B5E2A',
  },
});
