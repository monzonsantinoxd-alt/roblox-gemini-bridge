import { PNG } from "pngjs";
import jpeg from "jpeg-js";

const MAX_EDITABLE_IMAGE_SIZE = 512;

/**
 * Decodes a PNG or JPEG buffer into RGBA pixels and resizes to targetSize x targetSize.
 */
export function decodeAndResizeToRgba(buffer, targetSize = 256) {
  const size = Math.max(16, Math.min(MAX_EDITABLE_IMAGE_SIZE, targetSize));
  const decoded = decodeImageBuffer(buffer);
  const resized = resizeRgbaBilinear(
    decoded.data,
    decoded.width,
    decoded.height,
    size,
    size
  );

  return {
    width: size,
    height: size,
    rgbaBase64: Buffer.from(resized).toString("base64"),
  };
}

function decodeImageBuffer(buffer) {
  const isPng =
    buffer.length >= 8 &&
    buffer[0] === 0x89 &&
    buffer[1] === 0x50 &&
    buffer[2] === 0x4e &&
    buffer[3] === 0x47;

  if (isPng) {
    const png = PNG.sync.read(buffer);
    return { width: png.width, height: png.height, data: png.data };
  }

  const isJpeg = buffer.length >= 2 && buffer[0] === 0xff && buffer[1] === 0xd8;
  if (isJpeg) {
    const raw = jpeg.decode(buffer, { useTArray: true, formatAsRGBA: true });
    return { width: raw.width, height: raw.height, data: raw.data };
  }

  throw new Error("Unsupported image format (expected PNG or JPEG)");
}

function resizeRgbaBilinear(src, srcW, srcH, dstW, dstH) {
  if (srcW === dstW && srcH === dstH) return src;
  const dst = new Uint8Array(dstW * dstH * 4);
  const xRatio = (srcW - 1) / Math.max(1, dstW - 1);
  const yRatio = (srcH - 1) / Math.max(1, dstH - 1);

  for (let y = 0; y < dstH; y++) {
    const sy = y * yRatio;
    const y0 = Math.floor(sy);
    const y1 = Math.min(srcH - 1, y0 + 1);
    const fy = sy - y0;

    for (let x = 0; x < dstW; x++) {
      const sx = x * xRatio;
      const x0 = Math.floor(sx);
      const x1 = Math.min(srcW - 1, x0 + 1);
      const fx = sx - x0;

      const idx00 = (y0 * srcW + x0) * 4;
      const idx10 = (y0 * srcW + x1) * 4;
      const idx01 = (y1 * srcW + x0) * 4;
      const idx11 = (y1 * srcW + x1) * 4;
      const outIdx = (y * dstW + x) * 4;

      for (let c = 0; c < 4; c++) {
        const top = src[idx00 + c] * (1 - fx) + src[idx10 + c] * fx;
        const bot = src[idx01 + c] * (1 - fx) + src[idx11 + c] * fx;
        dst[outIdx + c] = Math.round(top * (1 - fy) + bot * fy);
      }
    }
  }
  return dst;
}

/**
 * Fetches an image from a URL and converts it to RGBA + PNG preview.
 */
export async function fetchImageFromUrl(url, size = 256) {
  const res = await fetch(url, { signal: AbortSignal.timeout(20000) });
  if (!res.ok) {
    throw new Error(`Failed to fetch image (${res.status}): ${res.statusText}`);
  }
  const arrayBuf = await res.arrayBuffer();
  const buf = Buffer.from(arrayBuf);
  const rgba = decodeAndResizeToRgba(buf, size);
  return { ...rgba, sourceBuffer: buf };
}

/**
 * Generates an image from a text prompt.
 * Uses GEMINI_API_KEY if configured, otherwise Pollinations AI, with procedural PNG fallback.
 */
export async function generateImageFromPrompt(prompt, size = 256) {
  const geminiKey = process.env.GEMINI_API_KEY;
  if (geminiKey) {
    try {
      const buf = await generateWithGeminiImagen(prompt, geminiKey);
      const rgba = decodeAndResizeToRgba(buf, size);
      return { ...rgba, provider: "gemini-imagen", previewPngBase64: toPngBase64(rgba) };
    } catch (err) {
      console.warn("Gemini Imagen fallback:", err.message);
    }
  }

  try {
    const encoded = encodeURIComponent(prompt);
    const url = `https://image.pollinations.ai/prompt/${encoded}?width=${size}&height=${size}&nologo=true`;
    const res = await fetch(url, { signal: AbortSignal.timeout(25000) });
    if (res.ok) {
      const buf = Buffer.from(await res.arrayBuffer());
      const rgba = decodeAndResizeToRgba(buf, size);
      return { ...rgba, provider: "pollinations", previewPngBase64: toPngBase64(rgba) };
    }
  } catch (err) {
    console.warn("Pollinations fallback:", err.message);
  }

  const proc = generateProceduralTexture(prompt, size);
  return { ...proc, provider: "procedural-fallback", previewPngBase64: toPngBase64(proc) };
}

async function generateWithGeminiImagen(prompt, apiKey) {
  const url = `https://generativelanguage.googleapis.com/v1beta/models/imagen-3.0-generate-002:predict?key=${apiKey}`;
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      instances: [{ prompt }],
      parameters: { sampleCount: 1, aspectRatio: "1:1" },
    }),
    signal: AbortSignal.timeout(25000),
  });
  if (!res.ok) {
    throw new Error(`Imagen API ${res.status}`);
  }
  const data = await res.json();
  const b64 = data?.predictions?.[0]?.bytesBase64Encoded;
  if (!b64) throw new Error("No image bytes returned from Imagen API");
  return Buffer.from(b64, "base64");
}

function generateProceduralTexture(prompt, size) {
  const rgba = new Uint8Array(size * size * 4);
  let seed = 0;
  for (let i = 0; i < prompt.length; i++) {
    seed = (seed * 31 + prompt.charCodeAt(i)) >>> 0;
  }
  const baseR = 80 + (seed % 140);
  const baseG = 80 + ((seed >> 8) % 140);
  const baseB = 80 + ((seed >> 16) % 140);

  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const wave = Math.sin(x * 0.08 + seed) * Math.cos(y * 0.08) * 35;
      const idx = (y * size + x) * 4;
      rgba[idx] = clampByte(baseR + wave);
      rgba[idx + 1] = clampByte(baseG + wave * 0.7);
      rgba[idx + 2] = clampByte(baseB - wave * 0.5);
      rgba[idx + 3] = 255;
    }
  }
  return {
    width: size,
    height: size,
    rgbaBase64: Buffer.from(rgba).toString("base64"),
  };
}

function toPngBase64({ width, height, rgbaBase64 }) {
  const png = new PNG({ width, height });
  png.data = Buffer.from(rgbaBase64, "base64");
  return PNG.sync.write(png).toString("base64");
}

/**
 * Encodes a map/camera RGB grid captured from Roblox Studio raycasts into a PNG base64 string.
 */
export function renderMapGridToPng(width, height, rgbBase64, upscale = 4) {
  const raw = Buffer.from(rgbBase64, "base64");
  const outW = width * upscale;
  const outH = height * upscale;
  const png = new PNG({ width: outW, height: outH });

  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const srcIdx = (y * width + x) * 3;
      const r = raw[srcIdx] ?? 30;
      const g = raw[srcIdx + 1] ?? 30;
      const b = raw[srcIdx + 2] ?? 40;

      for (let dy = 0; dy < upscale; dy++) {
        for (let dx = 0; dx < upscale; dx++) {
          const dstIdx = ((y * upscale + dy) * outW + (x * upscale + dx)) * 4;
          png.data[dstIdx] = r;
          png.data[dstIdx + 1] = g;
          png.data[dstIdx + 2] = b;
          png.data[dstIdx + 3] = 255;
        }
      }
    }
  }

  return PNG.sync.write(png).toString("base64");
}

function clampByte(n) {
  return Math.max(0, Math.min(255, Math.round(n)));
}
