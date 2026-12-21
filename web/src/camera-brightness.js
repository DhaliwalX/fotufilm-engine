// Camera Brightness measurement and hue-preserving SDR highlight roll-off for the browser,
// matching the exact mathematical specification of Apple hosts (`RawDecode.swift`) and portable
// LibRaw C++ hosts (`CFotufilmCodecs/CameraBrightness.cpp`).
import {
  jpegSize,
  probeImage,
  PROBE_BYTES,
  validPreviews,
} from "./photo-library/image-probe.js";

export const TYPICAL_DNG_CAMERA_BRIGHTNESS_EV = 0.88;
export const TYPICAL_VENDOR_RAW_CAMERA_BRIGHTNESS_EV = 1.18;
export const CAMERA_BRIGHTNESS_MIN_EV = -1.5;
export const CAMERA_BRIGHTNESS_MAX_EV = 2.5;
export const CAMERA_HIGHLIGHT_ROLLOFF_KNEE = 0.65;

const SAMPLE_EDGE = 256;
// CIE Y weights for linear Rec. 2020 (identical to ColorScience.luminanceWeights).
const REC2020_YR = 0.2627002;
const REC2020_YG = 0.6779981;
const REC2020_YB = 0.0593017;
// CIE Y weights for linear sRGB (Rec. 709).
const SRGB_YR = 0.2126;
const SRGB_YG = 0.7152;
const SRGB_YB = 0.0722;

const SRGB_TO_LINEAR_8 = new Float32Array(256);
for (let i = 0; i < 256; i++) {
  const c = i / 255;
  SRGB_TO_LINEAR_8[i] =
    c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}

/**
 * Canonical inverse camera OOTF anchored identically at mid-grey T(0.18) = 0.18 with
 * system contrast gamma 1.30.
 */
export function inverseCameraOOTF(displayLuminance) {
  const m = 0.18;
  const invGamma = 1 / 1.3;
  const y = Math.min(Math.max(displayLuminance, 1e-5), 0.999);
  const ratio = (y * (1 - m)) / (m * (1 - y));
  return m * Math.pow(ratio, invGamma);
}

/**
 * Hue-preserving photographic SDR highlight roll-off for a linear Display P3 / sRGB triple.
 * Leaves everything <= knee untouched with C1 slope-1 continuity, compresses higher radiances
 * smoothly below 1.0 without hue twist, and gently converges extreme speculars to neutral white.
 */
export function cameraHighlightRollOff(
  r,
  g,
  b,
  knee = CAMERA_HIGHLIGHT_ROLLOFF_KNEE,
) {
  const peak = Math.max(r, g, b);
  if (!(peak > knee) || !Number.isFinite(peak)) return [r, g, b];
  const over = peak - knee;
  const room = Math.max(1 - knee, 1e-6);
  const compressed = knee + (room * over) / (over + room);
  const scale = compressed / peak;
  const sr = r * scale;
  const sg = g * scale;
  const sb = b * scale;
  const u = Math.min(Math.max((compressed - knee) / room, 0), 1);
  const desat = 0.5 * u * u * u;
  return [
    sr + (compressed - sr) * desat,
    sg + (compressed - sg) * desat,
    sb + (compressed - sb) * desat,
  ];
}

/**
 * Strips solid near-black letterbox/pillarbox borders (up to 25% per edge) from a linear RGBA
 * buffer (values in [0, 1+]) before quantile estimation.
 */
export function stripBlackBordersRGBA(rgba, width, height) {
  if (width < 16 || height < 16 || rgba.length < width * height * 4) {
    return { rgba, width, height };
  }
  const thresh = 0.001;
  const rowHasContent = (y) => {
    const base = y * width * 4;
    for (let x = 0; x < width; x++) {
      const p = base + x * 4;
      if (Math.max(rgba[p], rgba[p + 1], rgba[p + 2]) > thresh) return true;
    }
    return false;
  };
  let top = 0;
  let bottom = height - 1;
  while (top < (height >> 2) && !rowHasContent(top)) top++;
  while (bottom > height - 1 - (height >> 2) && !rowHasContent(bottom)) bottom--;
  const colHasContent = (x) => {
    for (let y = top; y <= bottom; y++) {
      const p = (y * width + x) * 4;
      if (Math.max(rgba[p], rgba[p + 1], rgba[p + 2]) > thresh) return true;
    }
    return false;
  };
  let left = 0;
  let right = width - 1;
  while (left < (width >> 2) && !colHasContent(left)) left++;
  while (right > width - 1 - (width >> 2) && !colHasContent(right)) right--;
  const cw = right - left + 1;
  const ch = bottom - top + 1;
  if (cw === width && ch === height) return { rgba, width, height };
  const out = new Float32Array(cw * ch * 4);
  for (let y = 0; y < ch; y++) {
    const srcStart = ((top + y) * width + left) * 4;
    out.set(rgba.subarray(srcStart, srcStart + cw * 4), y * cw * 4);
  }
  return { rgba: out, width: cw, height: ch };
}

function weightedMedian(items) {
  items.sort((a, b) => a[0] - b[0]);
  let total = 0;
  for (let i = 0; i < items.length; i++) total += items[i][1];
  if (!(total > 0)) return 0;
  const half = total * 0.5;
  let acc = 0;
  for (let i = 0; i < items.length; i++) {
    acc += items[i][1];
    if (acc >= half) return items[i][0];
  }
  return items[items.length - 1][0];
}

/**
 * Estimates Camera Brightness EV from CIE luminances of the linear RAW decode (`linear`) and
 * the camera's embedded preview (`camera`). Returns `null` if the preview cannot be trusted.
 */
export function estimateCameraBrightnessEV(
  linear,
  camera,
  { isLinearDNG = false } = {},
) {
  if (!linear || !camera || linear.length < 256 || camera.length < 256) {
    return null;
  }
  const sLin = Float32Array.from(linear).sort();
  const sCam = Float32Array.from(camera).sort();
  const steps = 48;
  const midGrey = 0.18;
  const sigma = 0.85;
  const rawDiffs = [];
  const samples = [];

  for (let i = 0; i < steps; i++) {
    const q = 0.03 + (0.94 * i) / (steps - 1);
    const lin = sLin[Math.min(sLin.length - 1, Math.floor(q * (sLin.length - 1)))];
    const cam = sCam[Math.min(sCam.length - 1, Math.floor(q * (sCam.length - 1)))];
    if (!Number.isFinite(lin) || !Number.isFinite(cam) || lin <= 1e-4) continue;
    if (cam >= 0.015 && cam <= 0.88) {
      rawDiffs.push(Math.log2(cam / lin));
    }
    if (cam < 0.012 || cam > 0.82) continue;
    const sceneFromCam = inverseCameraOOTF(cam);
    const stops = Math.log2(sceneFromCam / lin);
    if (!Number.isFinite(stops)) continue;
    const dist = Math.log2(cam / midGrey);
    const midWeight = Math.exp(-0.5 * (dist / sigma) * (dist / sigma));
    const edgeWeight = Math.min(1, Math.min(q / 0.06, (1 - q) / 0.06));
    samples.push([stops, Math.max(midWeight * edgeWeight, 1e-4)]);
  }

  if (rawDiffs.length >= 8) {
    rawDiffs.sort((a, b) => a - b);
    const medRaw = rawDiffs[rawDiffs.length >> 1];
    const devs = rawDiffs.map((d) => Math.abs(d - medRaw)).sort((a, b) => a - b);
    const madRaw = devs[devs.length >> 1];
    if (Math.abs(medRaw) < 0.08 && madRaw < 0.05) {
      return isLinearDNG ? 0 : null;
    }
  }

  if (samples.length < 4) return null;
  const med = weightedMedian(samples);
  const mad = weightedMedian(samples.map(([v, w]) => [Math.abs(v - med), w]));
  if (
    mad > 0.65 ||
    med < CAMERA_BRIGHTNESS_MIN_EV ||
    med > CAMERA_BRIGHTNESS_MAX_EV
  ) {
    return null;
  }
  return med;
}

/**
 * Samples area-averaged CIE luminance Y directly from a decoded RawImage's linear Rec. 2020
 * Uint16Array onto a grid of up to `maxEdge` px on the long edge (averaging up to 6x6 pixels per
 * cell to suppress high-ISO shot noise without touching the full frame).
 */
export function sampleRawImageLuminances(image, maxEdge = SAMPLE_EDGE) {
  const raw = image?.raw;
  if (!raw?.data) return null;
  const width = image.naturalWidth || image.width;
  const height = image.naturalHeight || image.height;
  if (!width || !height) return null;
  const { data, colors = 3, sceneScale = 1, profile } = raw;
  const scale = sceneScale / 65535;
  const m = profile?.matrix || null;
  const longEdge = Math.max(width, height);
  const target = Math.max(1, maxEdge);
  const sw = longEdge > target ? Math.max(1, Math.round((width * target) / longEdge)) : width;
  const sh = longEdge > target ? Math.max(1, Math.round((height * target) / longEdge)) : height;
  const out = new Float32Array(sw * sh);
  out.fill(1e-6);
  for (let gy = 0; gy < sh; gy++) {
    const y0 = Math.floor((gy * height) / sh);
    const y1 = Math.max(y0 + 1, Math.floor(((gy + 1) * height) / sh));
    const sy = Math.max(1, Math.floor((y1 - y0) / 6));
    for (let gx = 0; gx < sw; gx++) {
      const x0 = Math.floor((gx * width) / sw);
      const x1 = Math.max(x0 + 1, Math.floor(((gx + 1) * width) / sw));
      const sx = Math.max(1, Math.floor((x1 - x0) / 6));
      let sum = 0;
      let count = 0;
      for (let y = y0; y < y1; y += sy) {
        const row = y * width;
        for (let x = x0; x < x1; x += sx) {
          const idx = (row + x) * colors;
          let r, g, b;
          if (colors === 1) {
            r = g = b = data[idx] * scale;
          } else {
            r = data[idx] * scale;
            g = data[idx + 1] * scale;
            b = data[idx + 2] * scale;
          }
          if (m) {
            const mr = m[0] * r + m[1] * g + m[2] * b;
            const mg = m[3] * r + m[4] * g + m[5] * b;
            const mb = m[6] * r + m[7] * g + m[8] * b;
            r = mr;
            g = mg;
            b = mb;
          }
          const luma = REC2020_YR * r + REC2020_YG * g + REC2020_YB * b;
          if (Number.isFinite(luma)) {
            sum += luma;
            count++;
          }
        }
      }
      if (count > 0) {
        out[gy * sw + gx] = Math.max(sum / count, 1e-6);
      }
    }
  }
  return out;
}

/**
 * Inspects a TIFF/DNG header to detect DNG and non-Apple Linear DNG files (such as Lightroom
 * Linear DNG exports, where PhotometricInterpretation == 34892 and Make != Apple).
 */
export function inspectTiffDngFlags(bytes) {
  if (!bytes || bytes.byteLength < 8) {
    return { isDNG: false, isNonAppleLinearDNG: false };
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const little = view.getUint16(0) === 0x4949;
  if (!little && view.getUint16(0) !== 0x4d4d) {
    return { isDNG: false, isNonAppleLinearDNG: false };
  }
  if (view.getUint16(2, little) !== 42) {
    return { isDNG: false, isNonAppleLinearDNG: false };
  }
  const u16 = (at) => view.getUint16(at, little);
  const u32 = (at) => view.getUint32(at, little);
  let isDNG = false;
  let isLinearRaw = false;
  let isApple = false;
  const visited = new Set();

  const walk = (offset, depth) => {
    for (let chain = 0; offset && chain < 4 && !visited.has(offset); chain++) {
      visited.add(offset);
      if (offset + 2 > view.byteLength) return;
      const count = u16(offset);
      if (offset + 6 + count * 12 > view.byteLength) return;
      const subIFDs = [];
      for (let i = 0; i < count; i++) {
        const entry = offset + 2 + i * 12;
        const tag = u16(entry);
        const type = u16(entry + 2);
        const cnt = u32(entry + 4);
        if (tag === 0xc612) isDNG = true; // DNGVersion
        if (tag === 0x0106 && cnt >= 1) {
          const val = type === 3 ? u16(entry + 8) : u32(entry + 8);
          if (val === 34892) isLinearRaw = true; // LinearRaw
        }
        if (tag === 0x010f && type === 2 && cnt >= 5) {
          const at = cnt <= 4 ? entry + 8 : u32(entry + 8);
          if (at + 5 <= view.byteLength) {
            const make = String.fromCharCode(
              ...bytes.subarray(at, at + Math.min(cnt, 16)),
            )
              .trim()
              .toLowerCase();
            if (make.startsWith("apple")) isApple = true;
          }
        }
        if (tag === 0x014a && depth < 2 && cnt <= 8) {
          const at = cnt === 1 ? entry + 8 : u32(entry + 8);
          if (at + cnt * 4 <= view.byteLength) {
            for (let j = 0; j < cnt; j++) subIFDs.push(u32(at + j * 4));
          }
        }
      }
      for (const child of subIFDs) walk(child, depth + 1);
      offset = u32(offset + 2 + count * 12);
    }
  };
  walk(u32(4), 0);
  return { isDNG, isNonAppleLinearDNG: isDNG && isLinearRaw && !isApple };
}

async function chooseEmbeddedPreviewBlob(file, previews, minEdge = SAMPLE_EDGE * 2) {
  const sized = [];
  for (const preview of validPreviews(previews, file.size)) {
    const head = new Uint8Array(
      await file.slice(preview.offset, preview.offset + 65536).arrayBuffer(),
    );
    const size = jpegSize(head);
    if (!size?.width || !size?.height) continue;
    sized.push({ ...preview, ...size });
  }
  if (!sized.length) return null;
  const long = (item) => Math.max(item.width, item.height);
  sized.sort((a, b) => long(a) - long(b));
  const picked = sized.find((item) => long(item) >= minEdge) || sized[sized.length - 1];
  return file.slice(picked.offset, picked.offset + picked.length, "image/jpeg");
}

async function decodePreviewLuminances(blob) {
  if (typeof createImageBitmap !== "function") return null;
  const bitmap = await createImageBitmap(blob);
  try {
    const scale = Math.min(1, SAMPLE_EDGE / Math.max(bitmap.width, bitmap.height, 1));
    const width = Math.max(1, Math.round(bitmap.width * scale));
    const height = Math.max(1, Math.round(bitmap.height * scale));
    const canvas =
      typeof OffscreenCanvas !== "undefined"
        ? new OffscreenCanvas(width, height)
        : typeof document !== "undefined"
          ? Object.assign(document.createElement("canvas"), { width, height })
          : null;
    if (!canvas) return null;
    const ctx = canvas.getContext("2d", { willReadFrequently: true });
    if (!ctx) return null;
    ctx.drawImage(bitmap, 0, 0, width, height);
    const { data } = ctx.getImageData(0, 0, width, height);
    const linearRGBA = new Float32Array(width * height * 4);
    for (let i = 0; i < width * height; i++) {
      const p = i * 4;
      linearRGBA[p] = SRGB_TO_LINEAR_8[data[p]];
      linearRGBA[p + 1] = SRGB_TO_LINEAR_8[data[p + 1]];
      linearRGBA[p + 2] = SRGB_TO_LINEAR_8[data[p + 2]];
      linearRGBA[p + 3] = 1;
    }
    const stripped = stripBlackBordersRGBA(linearRGBA, width, height);
    const count = stripped.width * stripped.height;
    const lumas = new Float32Array(count);
    for (let i = 0; i < count; i++) {
      const p = i * 4;
      const y =
        SRGB_YR * stripped.rgba[p] +
        SRGB_YG * stripped.rgba[p + 1] +
        SRGB_YB * stripped.rgba[p + 2];
      lumas[i] = Math.max(Number.isFinite(y) ? y : 0, 1e-6);
    }
    return lumas;
  } finally {
    bitmap.close?.();
  }
}

/**
 * Measures Camera Brightness EV for an imported browser RAW file against its embedded camera
 * preview, falling back to the calibrated LibRaw baseline (0.88 EV DNG / 1.18 EV vendor RAW)
 * only when no usable preview is present.
 */
export async function measureRawCameraBrightness(file, rawImage) {
  let isDNG = file?.name?.toLowerCase?.().endsWith(".dng") === true;
  let isNonAppleLinearDNG = false;
  try {
    const head = new Uint8Array(
      await file.slice(0, Math.min(file.size, PROBE_BYTES)).arrayBuffer(),
    );
    const dngFlags = inspectTiffDngFlags(head);
    isDNG = isDNG || dngFlags.isDNG;
    isNonAppleLinearDNG = dngFlags.isNonAppleLinearDNG;
    const fallback = isDNG
      ? TYPICAL_DNG_CAMERA_BRIGHTNESS_EV
      : TYPICAL_VENDOR_RAW_CAMERA_BRIGHTNESS_EV;
    const probe = probeImage(head, file.size);
    if (!probe?.previews?.length) return fallback;
    const blob = await chooseEmbeddedPreviewBlob(file, probe.previews);
    if (!blob) return fallback;
    const cameraLumas = await decodePreviewLuminances(blob);
    const linearLumas = sampleRawImageLuminances(rawImage, SAMPLE_EDGE);
    if (!cameraLumas || !linearLumas) return fallback;
    const measured = estimateCameraBrightnessEV(linearLumas, cameraLumas, {
      isLinearDNG: isNonAppleLinearDNG,
    });
    return measured != null ? measured : fallback;
  } catch {
    return isDNG
      ? TYPICAL_DNG_CAMERA_BRIGHTNESS_EV
      : TYPICAL_VENDOR_RAW_CAMERA_BRIGHTNESS_EV;
  }
}
