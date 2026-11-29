/**
 * Web/PWA photo pick + client-side resize: hidden <input type="file"> (iOS shows
 * the photo library), decode, downscale so the long edge is at most `maxEdge`
 * (never upscales), re-encode JPEG. Same pipeline as the chat composer
 * (app/(tabs)/chat.tsx), parameterised.
 */
import { Platform } from 'react-native';

export type ResizedImage = { blob: Blob; width: number; height: number };

async function decode(file: File): Promise<{ source: CanvasImageSource; w: number; h: number } | null> {
  const bitmap = await createImageBitmap(file).catch(() => null);
  if (bitmap) return { source: bitmap, w: bitmap.width, h: bitmap.height };
  // Fallback decoder for types createImageBitmap rejects.
  const objUrl = URL.createObjectURL(file);
  try {
    const img = await new Promise<HTMLImageElement>((resolve, reject) => {
      const el = new window.Image();
      el.onload = () => resolve(el);
      el.onerror = reject;
      el.src = objUrl;
    });
    return { source: img, w: img.naturalWidth, h: img.naturalHeight };
  } finally {
    URL.revokeObjectURL(objUrl);
  }
}

export async function resizeToJpeg(file: File, maxEdge: number, quality: number): Promise<ResizedImage | null> {
  try {
    const d = await decode(file);
    if (!d || !d.w || !d.h) return null;
    const scale = Math.min(1, maxEdge / Math.max(d.w, d.h));
    const width = Math.max(1, Math.round(d.w * scale));
    const height = Math.max(1, Math.round(d.h * scale));
    const canvas = document.createElement('canvas');
    canvas.width = width;
    canvas.height = height;
    const ctx = canvas.getContext('2d');
    if (!ctx) return null;
    ctx.drawImage(d.source, 0, 0, width, height);
    const blob = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, 'image/jpeg', quality));
    return blob ? { blob, width, height } : null;
  } catch {
    return null;
  }
}

/**
 * Opens the photo picker and resolves with the resized JPEG. Rejects if the
 * image can't be read or this isn't the web app. (If the picker is dismissed
 * without a choice, nothing fires and the promise simply never settles.)
 */
export function pickAndResizeImage(maxEdge: number, quality: number): Promise<ResizedImage> {
  return new Promise((resolve, reject) => {
    if (Platform.OS !== 'web' || typeof document === 'undefined') {
      reject(new Error('Photo upload works in the web app (windexgolf.com).'));
      return;
    }
    const input = document.createElement('input');
    input.type = 'file';
    input.accept = 'image/*';
    input.onchange = async () => {
      const file = input.files?.[0];
      if (!file) return;
      const out = await resizeToJpeg(file, maxEdge, quality);
      if (out) resolve(out);
      else reject(new Error('Could not read that image.'));
    };
    input.click();
  });
}
