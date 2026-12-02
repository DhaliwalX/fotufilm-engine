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
  const { printPixels, printWidth, printHeight, printInset, colorSpace } = result || {};
  if (
    !printPixels ||
    !printWidth ||
    !printHeight ||
    !Array.isArray(point) ||
    point.length !== 2
  )
    return null;
  const [px, py] = point;
  if (!Number.isFinite(px) || !Number.isFinite(py) || px < 0 || px > 1 || py < 0 || py > 1)
    return null;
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
  const { printPixels, printWidth, printHeight, printInset, colorSpace } = result || {};
  if (!printPixels || !printWidth || !printHeight) return [];
  const inset = printInset || { left: 0, top: 0, width: printWidth, height: printHeight };
  const cols = Math.min(64, inset.width);
  const rows = Math.min(64, inset.height);
  const sums = new Float64Array(cols * rows);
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
      sums[cell] += Math.max(0, P3_LUMA[0] * lr + P3_LUMA[1] * lg + P3_LUMA[2] * lb);
      counts[cell]++;
    }
  }
  const out = [];
  for (let i = 0; i < cols * rows; i++) {
    if (counts[i] > 0) out.push(sums[i] / counts[i]);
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
    "screenExposure",
    "screenCyan",
    "screenMagenta",
    "screenYellow",
    "printerEnabled",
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
  const payload = {
    kind: "print-auto-exposure",
    stock: edit.stock,
    medium: edit.medium || stock?.defaultMedium || "screen",
    digitalReference: edit.digitalReference || null,
    format: edit.format || null,
    filters: edit.filters?.length ? edit.filters : null,
    filterMetering: edit.filterMetering || null,
    sceneKelvin: edit.sceneKelvin ?? null,
    exposureEV: edit.params?.ev ?? 0,
    highlights: edit.params?.highlights ?? 0,
    shadows: edit.params?.shadows ?? 0,
    controls: buildControls(edit, stock),
  };
  if (edit.negative && shownResult?.printPixels) {
    payload.printLuminances = regionPrintLuminances(shownResult);
  } else {
    onProgress("Measuring the photograph");
    const { source } = await session.source(image, edit, 1600, false, null, true, onProgress);
    check(signal);
    let stops = measurements.get(source);
    if (!stops) {
      const measurement = await measureTone(source, { ev: 0 }, decodeRGBA, [1, 1, 1], { signal });
      stops = Array.from(measurement.regionStops);
      measurements.set(source, stops);
    }
    payload.regionStops = stops;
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
  edit,
  stock,
  point,
  signal,
  onProgress = () => {},
}) {
  check(signal);
  if (!edit?.stock) throw new Error("Choose a film stock to balance print colour.");
  const sampledRGB = samplePrintPatch(result, point);
  if (!sampledRGB) throw new Error("Pick a point inside the photograph.");
  const payload = {
    kind: "print-balance",
    stock: edit.stock,
    medium: edit.medium || stock?.defaultMedium || "screen",
    digitalReference: edit.digitalReference || null,
    format: edit.format || null,
    filters: edit.filters?.length ? edit.filters : null,
    filterMetering: edit.filterMetering || null,
    sceneKelvin: edit.sceneKelvin ?? null,
    exposureEV: edit.params?.ev ?? 0,
    highlights: edit.params?.highlights ?? 0,
    shadows: edit.params?.shadows ?? 0,
    controls: buildControls(edit, stock),
    sampledRGB,
  };
  const bytes = await loadFilmProfile(payload, (message) => {
    if (!signal?.aborted) onProgress(message);
  });
  check(signal);
  return extractProfile(JSON.parse(new TextDecoder().decode(bytes)));
}
