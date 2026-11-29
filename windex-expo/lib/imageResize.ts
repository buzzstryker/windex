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
 * Opens the photo picker and resolves with the resized JPEG, or null if the
 * picker was cancelled (where the browser reports it). Rejects if the image
 * can't be read or this isn't the web app. `onPicked` fires as soon as a file
 * is chosen (before the resize), so the caller can show a spinner.
 *
 * The input is attached to the document for the whole pick: iOS Safari (and
 * especially the installed PWA) can drop the change event of a detached input,
 * or collect it while the photo library is open. Both `change` and `input` are
 * handled, once.
 */
export function pickAndResizeImage(
  maxEdge: number,
  quality: number,
  onPicked?: () => void,
): Promise<ResizedImage | null> {
  return new Promise((resolve, reject) => {
    if (Platform.OS !== 'web' || typeof document === 'undefined') {
      reject(new Error('Photo upload works in the web app (windexgolf.com).'));
      return;
    }
    const input = document.createElement('input');
    input.type = 'file';
    input.accept = 'image/*';
    input.setAttribute('aria-hidden', 'true');
    input.style.cssText = 'position:fixed;left:-10000px;top:0;width:1px;height:1px;opacity:0;';
    document.body.appendChild(input);
    let settled = false;
    const cleanup = () => input.remove();

    const onFile = async () => {
      const file = input.files?.[0];
      if (settled || !file) return;
      settled = true;
      onPicked?.();
      try {
        const out = await resizeToJpeg(file, maxEdge, quality);
        if (out) resolve(out);
        else reject(new Error('Could not read that image. Try a different photo.'));
      } catch (e) {
        reject(e instanceof Error ? e : new Error(String(e)));
      } finally {
        cleanup();
      }
    };
    input.addEventListener('change', onFile);
    input.addEventListener('input', onFile);
    input.addEventListener('cancel', () => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(null);
    });
    input.click();
  });
}
