import { measureTone } from "../tone-base.js";
import { decodeRGBA } from "../engine.js";
import { loadFilmProfile } from "../film-profile.js";
import { profileRequestControls } from "../profile-settings.js";

const measurements = new WeakMap();
const check = (signal) => {
  if (signal?.aborted)
    throw new DOMException("Print timing cancelled.", "AbortError");
};

const srgbDecode = (c) =>
  c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;

// Exact linear sRGB -> linear Display P3 matrix (matching ColorScience.linearSRGBToDisplayP3).
export function toLinearDisplayP3(r, g, b, colorSpace) {
  const lr = srgbDecode(r);
  const lg = srgbDecode(g);
  const lb = srgbDecode(b);
  if (colorSpace === "display-p3") return [lr, lg, lb];
  return [
    0.8224621 * lr + 0.177538 * lg,
    0.0331942 * lr + 0.9668058 * lg,
    0.0170826 * lr + 0.0723974 * lg + 0.91052 * lb,
  ];
}

// Display P3 luminance weights (matching ColorScience.displayP3LuminanceWeights).
const P3_LUMA = [0.22897456, 0.69173852, 0.07928691];

export function samplePrintPatch(result, point) {
  const { printPixels, printWidth, printHeight, printInset, framePlan, colorSpace, viewport } =
    result || {};
  if (
    viewport ||
    !printPixels ||
    !printWidth ||
    !printHeight ||
    !Array.isArray(point) ||
    point.length !== 2
  )
    return null;
  let [px, py] = point;
  if (!Number.isFinite(px) || !Number.isFinite(py) || px < 0 || px > 1 || py < 0 || py > 1)
    return null;
  // `point` is in whole-photograph unit coordinates (from `frameSamplePoint`), whereas
  // `printPixels` covers only the aperture crop when a cropping Film Border is active.
  const crop = framePlan?.cropFraction;
  if (crop && crop.width > 0 && crop.height > 0) {
    px = (px - crop.x) / crop.width;
    py = (py - crop.y) / crop.height;
    if (px < 0 || px > 1 || py < 0 || py > 1) return null;
  }
  const inset = printInset || { left: 0, top: 0, width: printWidth, height: printHeight };
  const cx = Math.min(inset.left + inset.width - 1, Math.max(inset.left, Math.floor(inset.left + px * inset.width)));
  const cy = Math.min(inset.top + inset.height - 1, Math.max(inset.top, Math.floor(inset.top + py * inset.height)));
  const radius = Math.min(6, Math.max(2, Math.floor(Math.min(inset.width, inset.height) * 0.006)));
  const x0 = Math.max(inset.left, cx - radius);
  const x1 = Math.min(inset.left + inset.width - 1, cx + radius);
  const y0 = Math.max(inset.top, cy - radius);
  const y1 = Math.min(inset.top + inset.height - 1, cy + radius);
  let sr = 0, sg = 0, sb = 0, count = 0;
  for (let y = y0; y <= y1; y++) {
    const row = y * printWidth;
    for (let x = x0; x <= x1; x++) {
      const i = (row + x) * 4;
      const [lr, lg, lb] = toLinearDisplayP3(
        printPixels[i] / 255,
        printPixels[i + 1] / 255,
        printPixels[i + 2] / 255,
        colorSpace,
      );
      sr += lr;
      sg += lg;
      sb += lb;
      count++;
    }
  }
  return count > 0 ? [sr / count, sg / count, sb / count] : null;
}

export function regionPrintLuminances(result) {
  const { printPixels, printWidth, printHeight, printInset, colorSpace, viewport } = result || {};
  if (viewport || !printPixels || !printWidth || !printHeight) return [];
  const inset = printInset || { left: 0, top: 0, width: printWidth, height: printHeight };
  const long = Math.max(inset.width, inset.height);
  const cols = Math.min(inset.width, Math.max(1, Math.floor((inset.width * 64 + long / 2) / long)));
  const rows = Math.min(inset.height, Math.max(1, Math.floor((inset.height * 64 + long / 2) / long)));
  const logSums = new Float64Array(cols * rows);
  const counts = new Uint32Array(cols * rows);
  for (let y = 0; y < inset.height; y++) {
    const gy = Math.min(rows - 1, Math.floor((y * rows) / inset.height));
    const row = (inset.top + y) * printWidth;
    const gRow = gy * cols;
    for (let x = 0; x < inset.width; x++) {
      const gx = Math.min(cols - 1, Math.floor((x * cols) / inset.width));
      const i = (row + inset.left + x) * 4;
      const [lr, lg, lb] = toLinearDisplayP3(
        printPixels[i] / 255,
        printPixels[i + 1] / 255,
        printPixels[i + 2] / 255,
        colorSpace,
      );
      const cell = gRow + gx;
      const luma = Math.max(1e-6, P3_LUMA[0] * lr + P3_LUMA[1] * lg + P3_LUMA[2] * lb);
      logSums[cell] += Math.log2(luma);
      counts[cell]++;
    }
  }
  const out = [];
  for (let i = 0; i < cols * rows; i++) {
    if (counts[i] > 0) out.push(2 ** (logSums[i] / counts[i]));
  }
  return out;
}

function buildControls(edit, stock) {
  const controls = stock ? profileRequestControls(edit, stock) : { ...(edit.profile || {}) };
  if (edit.digitalReference && controls.digitalReference == null) {
    controls.digitalReference = edit.digitalReference;
  }
  return controls;
}

export function extractProfile(result) {
  const profile = {};
  for (const key of [
    "printExposure",
    "printCyan",
    "printMagenta",
    "printYellow",
    "screenExposure",
    "screenCyan",
    "screenMagenta",
    "screenYellow",
    "printerEnabled",
    "printerLamp",
    "printerExposure",
    "printerMagenta",
    "printerYellow",
    "printerRed",
    "printerGreen",
    "printerBlue",
  ]) {
    if (result[key] !== undefined && result[key] !== null) profile[key] = result[key];
  }
  return { profile, limited: !!result.limited };
}

async function cachedRegionStops({ image, edit, session, signal, onProgress }) {
  const { source } = await session.source(image, edit, 1600, false, null, true, onProgress);
  check(signal);
  let stops = measurements.get(source);
  if (!stops) {
    const measurement = await measureTone(source, { ev: 0 }, decodeRGBA, [1, 1, 1], { signal });
    stops = Array.from(measurement.regionStops);
    measurements.set(source, stops);
  }
  return stops;
}

export async function solveAutoPrintExposure({
  image,
  edit,
  stock,
  session,
  shownResult,
  signal,
  onProgress = () => {},
}) {
  check(signal);
  if (!image || !session) throw new Error("Open a photograph to auto-expose the print.");
  if (!edit?.stock) throw new Error("Choose a film stock to auto-expose the print.");
  const effectiveEdit = edit.negative && shownResult?.edit ? shownResult.edit : edit;
  const payload = {
    kind: "print-auto-exposure",
    stock: effectiveEdit.stock,
    medium: effectiveEdit.medium || stock?.defaultMedium || "screen",
    digitalReference: effectiveEdit.digitalReference || null,
    format: effectiveEdit.format || null,
    filters: effectiveEdit.filters?.length ? effectiveEdit.filters : null,
    filterMetering: effectiveEdit.filterMetering || null,
    sceneKelvin: effectiveEdit.sceneKelvin ?? null,
    exposureEV: effectiveEdit.params?.ev ?? 0,
    highlights: effectiveEdit.params?.highlights ?? 0,
    shadows: effectiveEdit.params?.shadows ?? 0,
    params: effectiveEdit.params || null,
    gradeSpace: effectiveEdit.gradeSpace ?? null,
    controls: buildControls(effectiveEdit, stock),
  };
  if (effectiveEdit.negative) {
    // `shownResult` is the print of the picture alone: the caller frames a picked picture area
    // in place of the crop, so a rebate or a holder printed around it does not time the print.
    const lumas = regionPrintLuminances(shownResult);
    if (!lumas.length) {
      throw new Error("Wait for the scanned negative print to render before auto-exposing.");
    }
    payload.printLuminances = lumas;
    if (shownResult?.negativeRequest) payload.negative = shownResult.negativeRequest;
  } else {
    onProgress("Measuring the photograph");
    payload.regionStops = await cachedRegionStops({
      image,
      edit: effectiveEdit,
      session,
      signal,
      onProgress,
    });
  }
  check(signal);
  const bytes = await loadFilmProfile(payload, (message) => {
    if (!signal?.aborted) onProgress(message);
  });
  check(signal);
  return extractProfile(JSON.parse(new TextDecoder().decode(bytes)));
}

export async function solvePrintBalance({
  result,
  image,
  session,
  edit,
  stock,
  point,
  signal,
  onProgress = () => {},
}) {
  check(signal);
  const effectiveEdit = result?.edit ?? edit;
  if (!effectiveEdit?.stock) throw new Error("Choose a film stock to balance print colour.");
  const sampledRGB = samplePrintPatch(result, point);
  if (!sampledRGB) throw new Error("Pick a point inside the photograph.");
  const medium = effectiveEdit.medium || stock?.defaultMedium || "screen";
  const payload = {
    kind: "print-balance",
    stock: effectiveEdit.stock,
    medium,
    digitalReference: effectiveEdit.digitalReference || null,
    format: effectiveEdit.format || null,
    filters: effectiveEdit.filters?.length ? effectiveEdit.filters : null,
    filterMetering: effectiveEdit.filterMetering || null,
    sceneKelvin: effectiveEdit.sceneKelvin ?? null,
    exposureEV: effectiveEdit.params?.ev ?? 0,
    highlights: effectiveEdit.params?.highlights ?? 0,
    shadows: effectiveEdit.params?.shadows ?? 0,
    params: effectiveEdit.params || null,
    gradeSpace: effectiveEdit.gradeSpace ?? null,
    controls: buildControls(effectiveEdit, stock),
    sampledRGB,
  };
  if (effectiveEdit.negative && result?.negativeRequest) {
    payload.negative = result.negativeRequest;
  } else if (!effectiveEdit.negative && medium === "lab-scan" && image && session) {
    payload.regionStops = await cachedRegionStops({
      image,
      edit: effectiveEdit,
      session,
      signal,
      onProgress,
    });
  }
  const bytes = await loadFilmProfile(payload, (message) => {
    if (!signal?.aborted) onProgress(message);
  });
  check(signal);
  return extractProfile(JSON.parse(new TextDecoder().decode(bytes)));
}
