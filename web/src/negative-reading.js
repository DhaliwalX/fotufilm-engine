import { assetUrl, decodeRGBA } from "./engine.js";
import { relatedAssetUrl } from "./runtime-assets.js";

// What the browser measures of a scanned negative, as the desktop host measures it
// (Sources/FotufilmHost/HostNegativeScan.swift). Scans are linear Rec. 2020 RGBA. The engine's
// kernels read the pixels: the print profile reads a scan as the film
// (`negative` in Sources/FotufilmEditModel/WebProfileRequest.swift), and the scan preparation
// module reads one without a film.

// A scan drawn down to the readings' 512 pixels by area, as the desktop host draws it
// (Sources/FotufilmHost/AreaResample.swift): every output pixel is the exact mean of the scan it
// covers. The readings take a scan's extremes, which a sharper resampler would overshoot and
// point sampling would leave grainy.
export function areaPreview(pixels, width, height, maxEdge = 512) {
  const longest = Math.max(width, height);
  if (longest <= maxEdge) return { pixels, width, height };
  const scale = maxEdge / longest;
  const w = Math.max(1, Math.round(width * scale)),
    h = Math.max(1, Math.round(height * scale));
  const taps = (source, target) =>
    Array.from({ length: target }, (_, index) => {
      const step = source / target,
        start = index * step,
        end = start + step;
      const first = Math.floor(start),
        last = Math.min(source - 1, Math.floor(end - 1e-9));
      const weights = [];
      for (let i = first; i <= last; i++)
        weights.push((Math.min(end, i + 1) - Math.max(start, i)) / step);
      return { first, weights };
    });
  const columns = taps(width, w),
    rows = taps(height, h);
  const horizontal = new Float32Array(w * height * 4);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < w; x++) {
      const { first, weights } = columns[x];
      const o = (y * w + x) * 4;
      for (let k = 0; k < weights.length; k++) {
        const i = (y * width + first + k) * 4;
        for (let c = 0; c < 4; c++) horizontal[o + c] += pixels[i + c] * weights[k];
      }
    }
  const reduced = new Float32Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    const { first, weights } = rows[y];
    for (let k = 0; k < weights.length; k++)
      for (let x = 0; x < w; x++) {
        const i = ((first + k) * w + x) * 4,
          o = (y * w + x) * 4;
        for (let c = 0; c < 4; c++) reduced[o + c] += horizontal[i + c] * weights[k];
      }
  }
  return { pixels: reduced, width: w, height: h };
}

const positive = (pixels, i) =>
  [0, 1, 2].every((c) => Number.isFinite(pixels[i + c]) && pixels[i + c] > 0);

// A stand-in for the film border until one is sampled: the median of the percent of the scan
// that passes the most light across all three channels. Null when no pixel passes light.
export function estimatedBorder(pixels, share = 100) {
  const film = [];
  for (let i = 0; i < pixels.length; i += 4)
    if (positive(pixels, i))
      film.push({
        i,
        transmission: Math.log10(pixels[i]) + Math.log10(pixels[i + 1]) + Math.log10(pixels[i + 2]),
      });
  if (!film.length) return null;
  film.sort((a, b) => b.transmission - a.transmission);
  const brightest = film.slice(0, Math.max(1, Math.floor(film.length / share)));
  return [0, 1, 2].map((c) => {
    const values = brightest.map(({ i }) => pixels[i + c]).sort((a, b) => a - b);
    return values[Math.floor(values.length / 2)];
  });
}

// The scan channels' densities over `border` of the central 80% of the frame, at the pixels that
// pass light in every channel. Null with fewer than sixteen of them.
function framedDensities(border, pixels, width, height) {
  if (width < 2 || height < 2) return null;
  const densities = [];
  const mx = Math.floor(width / 10),
    my = Math.floor(height / 10);
  for (let y = my; y < height - my; y++)
    for (let x = mx; x < width - mx; x++) {
      const i = (y * width + x) * 4;
      if (!positive(pixels, i)) continue;
      densities.push([0, 1, 2].map((c) => -Math.log10(pixels[i + c] / border[c])));
    }
  return densities.length >= 16 ? densities : null;
}

// The framed picture's densest end, its highlights, in the scan channels' densities over
// `border`: the densest hundredth of the central 80%, judged by each pixel's thinnest channel,
// and each channel's median over those pixels. One set of pixels gives all three channels, so a
// saturated colour, dense to one channel or two, cannot stand in for a white. Null for a frame
// too small to read. Mirrors ApproximateNegativeScan.denseEnd(border:preview:).
export function denseEnd(border, pixels, width, height) {
  const densities = framedDensities(border, pixels, width, height);
  if (!densities) return null;
  const thinnest = densities.map((density) => Math.min(...density));
  const level = [...thinnest].sort((a, b) => a - b)[Math.trunc((thinnest.length - 1) * 0.99)];
  const densest = densities.filter((_, i) => thinnest[i] >= level);
  return [0, 1, 2].map((c) => {
    const values = densest.map((density) => density[c]).sort((a, b) => a - b);
    return values[Math.floor(values.length / 2)];
  });
}

// The densest end as the first reading takes it, which an edit made with it keeps: each
// channel's own density over `border` at the 99.5th percentile of the central 80%. Mirrors
// ApproximateNegativeScan.channelEnds.
export function channelEnds(border, pixels, width, height) {
  const densities = framedDensities(border, pixels, width, height);
  if (!densities) return null;
  return [0, 1, 2].map((c) => {
    const values = densities.map((density) => density[c]).sort((a, b) => a - b);
    return values[Math.trunc((values.length - 1) * 0.995)];
  });
}

// The framed picture's mid-tones in the scan channels' densities over `border`: each channel's
// mean over the central 80%. They keep a small highlight far over them from timing the print
// (ApproximateNegativeScan.timedHighlight). Null for a frame too small to read. Mirrors
// ApproximateNegativeScan.midtone.
export function midtone(border, pixels, width, height) {
  const densities = framedDensities(border, pixels, width, height);
  if (!densities) return null;
  return [0, 1, 2].map((c) => densities.reduce((sum, density) => sum + density[c], 0) / densities.length);
}

// Compact interior density grid (up to 48×32 cells over the central 80% of the frame) in net
// scan optical density over `border`: `[dR, dG, dB, weight]` per cell. Used by the client-side
// Auto-Range DensityWindow solver and live density histogram without any extra WASI round-trip.
export function densityGrid(border, pixels, width, height, maxCols = 48, maxRows = 32) {
  if (width < 4 || height < 4 || !border?.every((v) => Number.isFinite(v) && v > 0)) return null;
  const mx = Math.floor(width / 10);
  const my = Math.floor(height / 10);
  const innerW = width - 2 * mx;
  const innerH = height - 2 * my;
  if (innerW < 4 || innerH < 4) return null;
  const gw = Math.min(maxCols, innerW);
  const gh = Math.min(maxRows, innerH);
  const cells = new Float32Array(gw * gh * 4);
  let validCells = 0;
  for (let gy = 0; gy < gh; gy++) {
    const y0 = my + Math.floor((gy * innerH) / gh);
    const y1 = Math.max(y0 + 1, my + Math.floor(((gy + 1) * innerH) / gh));
    for (let gx = 0; gx < gw; gx++) {
      const x0 = mx + Math.floor((gx * innerW) / gw);
      const x1 = Math.max(x0 + 1, mx + Math.floor(((gx + 1) * innerW) / gw));
      let s0 = 0, s1 = 0, s2 = 0, valid = 0, total = 0;
      for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
          total++;
          const i = (y * width + x) * 4;
          if (!positive(pixels, i)) continue;
          s0 += pixels[i];
          s1 += pixels[i + 1];
          s2 += pixels[i + 2];
          valid++;
        }
      }
      const out = (gy * gw + gx) * 4;
      const w = total > 0 ? valid / total : 0;
      if (w >= 0.25 && valid > 0) {
        const m0 = s0 / valid;
        const m1 = s1 / valid;
        const m2 = s2 / valid;
        cells[out] = Math.max(0, -Math.log10(m0 / border[0]));
        cells[out + 1] = Math.max(0, -Math.log10(m1 / border[1]));
        cells[out + 2] = Math.max(0, -Math.log10(m2 / border[2]));
        cells[out + 3] = w;
        validCells++;
      }
    }
  }
  return validCells >= 8 ? { width: gw, height: gh, cells } : null;
}

// Lightweight rectangular Auto-Crop detector for the browser bridge: trims dark film holders
// and clear film rebates on scanned negatives, or uniform matte/letterbox borders on standard
// photographs, returning the HostAutoCrop JSON schema.
export function detectAutoCrop(pixels, width, height, { isNegative = false, border = null } = {}) {
  const full = {
    detected: false,
    alreadyCropped: true,
    cropShape: "rectangle",
    crop: [[0, 0], [1, 0], [1, 1], [0, 1]],
    straighten: 0,
    perspectiveV: 0,
    perspectiveH: 0,
  };
  if (!pixels || width < 24 || height < 24) return full;

  const luma = new Float32Array(width * height);
  for (let i = 0; i < width * height; i++) {
    const o = i * 4;
    const r = Number.isFinite(pixels[o]) ? Math.max(0, pixels[o]) : 0;
    const g = Number.isFinite(pixels[o + 1]) ? Math.max(0, pixels[o + 1]) : 0;
    const b = Number.isFinite(pixels[o + 2]) ? Math.max(0, pixels[o + 2]) : 0;
    luma[i] = 0.2627 * r + 0.678 * g + 0.0593 * b;
  }

  let left = 0, right = width - 1, top = 0, bottom = height - 1;
  const maxTrimX = Math.floor(width * 0.32);
  const maxTrimY = Math.floor(height * 0.32);

  if (isNegative) {
    const base = border && border.every((v) => Number.isFinite(v) && v > 0)
      ? border
      : estimatedBorder(pixels);
    if (!base) return full;
    const hInfo = holder(base, pixels, width, height);
    const baseLum = 0.2627 * base[0] + 0.678 * base[1] + 0.0593 * base[2];
    const holderLim = hInfo?.limit ?? null;
    const isEdgeSample = (x, y) => {
      const o = (y * width + x) * 4;
      if (!positive(pixels, o)) return true;
      const dMean =
        -(Math.log10(pixels[o] / base[0]) +
          Math.log10(pixels[o + 1] / base[1]) +
          Math.log10(pixels[o + 2] / base[2])) / 3;
      if (holderLim != null && dMean >= holderLim) return true;
      // Clear unexposed film rebate or bare backlight beyond film base.
      return luma[y * width + x] >= baseLum * 0.90 && dMean <= 0.04;
    };
    const rowEdgeFrac = (y) => {
      let n = 0;
      for (let x = left; x <= right; x++) if (isEdgeSample(x, y)) n++;
      return n / Math.max(1, right - left + 1);
    };
    const colEdgeFrac = (x) => {
      let n = 0;
      for (let y = top; y <= bottom; y++) if (isEdgeSample(x, y)) n++;
      return n / Math.max(1, bottom - top + 1);
    };
    while (top < maxTrimY && rowEdgeFrac(top) > 0.65) top++;
    while (bottom > height - 1 - maxTrimY && rowEdgeFrac(bottom) > 0.65) bottom--;
    while (left < maxTrimX && colEdgeFrac(left) > 0.65) left++;
    while (right > width - 1 - maxTrimX && colEdgeFrac(right) > 0.65) right--;
  } else {
    // Standard photograph: trim uniform letterbox / print matte strips matching corner tone.
    const sampleCorner = (cx, cy) => {
      let sum = 0, count = 0;
      for (let dy = 0; dy < 4; dy++) {
        for (let dx = 0; dx < 4; dx++) {
          const x = Math.min(width - 1, Math.max(0, cx + dx));
          const y = Math.min(height - 1, Math.max(0, cy + dy));
          sum += luma[y * width + x];
          count++;
        }
      }
      return sum / Math.max(1, count);
    };
    const cRef = (
      sampleCorner(0, 0) +
      sampleCorner(width - 4, 0) +
      sampleCorner(0, height - 4) +
      sampleCorner(width - 4, height - 4)
    ) * 0.25;
    const tol = Math.max(0.015, cRef * 0.08);
    const isUniformRow = (y) => {
      let match = 0;
      for (let x = 0; x < width; x++) {
        if (Math.abs(luma[y * width + x] - cRef) <= tol) match++;
      }
      return match / width > 0.92;
    };
    const isUniformCol = (x) => {
      let match = 0;
      for (let y = 0; y < height; y++) {
        if (Math.abs(luma[y * width + x] - cRef) <= tol) match++;
      }
      return match / height > 0.92;
    };
    while (top < maxTrimY && isUniformRow(top)) top++;
    while (bottom > height - 1 - maxTrimY && isUniformRow(bottom)) bottom--;
    while (left < maxTrimX && isUniformCol(left)) left++;
    while (right > width - 1 - maxTrimX && isUniformCol(right)) right--;
  }

  // Add a small 0.5% inward inset on trimmed edges so blurred carrier edges stay excluded.
  const insetX = Math.max(1, Math.round(width * 0.005));
  const insetY = Math.max(1, Math.round(height * 0.005));
  if (left > 0) left = Math.min(left + insetX, Math.floor(width * 0.35));
  if (right < width - 1) right = Math.max(right - insetX, Math.ceil(width * 0.65));
  if (top > 0) top = Math.min(top + insetY, Math.floor(height * 0.35));
  if (bottom < height - 1) bottom = Math.max(bottom - insetY, Math.ceil(height * 0.65));

  const x0 = left / width;
  const x1 = (right + 1) / width;
  const y0 = top / height;
  const y1 = (bottom + 1) / height;
  const area = (x1 - x0) * (y1 - y0);
  const trimmed = x0 > 0.015 || 1 - x1 > 0.015 || y0 > 0.015 || 1 - y1 > 0.015;
  if (!trimmed || area < 0.36 || x1 - x0 < 0.3 || y1 - y0 < 0.3) return full;
  return {
    detected: true,
    alreadyCropped: false,
    cropShape: "rectangle",
    crop: [[x0, y0], [x1, y0], [x1, y1], [x0, y1]],
    straighten: 0,
    perspectiveV: 0,
    perspectiveH: 0,
  };
}

// A picture area picked on the scan, for what a frame measures: `pixels`, the area drawn as a
// picture of its own (RGBA), set in the middle of a frame a quarter larger with nothing around
// it. The measures read a frame's central 80%, which of a picked area is then all of it; what
// surrounds it is no number, which every measure passes over. Mirrors
// ApproximateNegativeScan.pictureArea.
export function pictureAreaFrame(pixels, width, height) {
  if (!(width > 0 && height > 0)) return { pixels, width, height };
  const padded = (size) => {
    let whole = size;
    while (whole - 2 * Math.floor(whole / 10) < size) whole++;
    return whole;
  };
  const w = padded(width),
    h = padded(height);
  const frame = new Float32Array(w * h * 4).fill(NaN);
  const left = Math.floor(w / 10),
    top = Math.floor(h / 10);
  for (let y = 0; y < height; y++)
    frame.set(pixels.subarray(y * width * 4, (y + 1) * width * 4), ((y + top) * w + left) * 4);
  return { pixels: frame, width: w, height: h };
}

// The green density over the clear film a pixel has to count toward a frame's average
// (ApproximateNegativeScan.averageRange).
const AVERAGE_RANGE = [0.1, 1.5];

// The framed picture's average in the scan channels' densities over `border`: over the central
// 80%'s pixels whose green lies in AVERAGE_RANGE, the median green, and red and blue that far
// from it as the medians of their differences from green. It stands for the frame's neutral, and
// over a roll's frames for the roll's. Null where fewer than one pixel in 128 counts. Mirrors
// ApproximateNegativeScan.average(border:preview:).
export function average(border, pixels, width, height) {
  const densities = framedDensities(border, pixels, width, height);
  if (!densities) return null;
  const counted = densities.filter(
    (density) => density[1] >= AVERAGE_RANGE[0] && density[1] <= AVERAGE_RANGE[1],
  );
  if (counted.length < Math.max(16, Math.floor(densities.length / 128))) return null;
  const median = (values) => values.sort((a, b) => a - b)[Math.floor(values.length / 2)];
  const green = median(counted.map((density) => density[1]));
  return [
    green + median(counted.map((density) => density[0] - density[1])),
    green,
    green + median(counted.map((density) => density[2] - density[1])),
  ];
}

// How far a frame's own clear film may be off its roll's colour, in density, and still take it
// (ApproximateNegativeScan.RollBalance.clearReach).
const CLEAR_REACH = 0.15;

// A frame's clear film on its roll: `own`, linear scan RGB as estimated from its scan, at its own
// green with red and blue in the roll's proportion to it (`roll.clear`). `own` as it is without a
// roll, for one kept without the colour, or one further from it than CLEAR_REACH. Mirrors
// ApproximateNegativeScan.RollBalance.clearFilm.
export function rollClearFilm(own, roll) {
  const clear = roll?.clear;
  if (
    !Array.isArray(clear) ||
    clear.length !== 2 ||
    !own.every((v) => Number.isFinite(v) && v > 0) ||
    Math.abs(Math.log10(own[0] / own[1] / clear[0])) > CLEAR_REACH ||
    Math.abs(Math.log10(own[2] / own[1] / clear[1])) > CLEAR_REACH
  )
    return own;
  return [clear[0] * own[1], own[1], clear[1] * own[1]];
}

// A scan's stray light: what the lens and the room add to every sample alike, which a reading
// takes off before a density is read. Mirrors Sources/FotufilmCore/NegativeScanFlare.swift and
// WebNativeEdit.Negative.strayLight (Sources/FotufilmEditModel/WebNativeEdit+NegativeReading.swift).

// The shares of a frame's average light an edit's flare can be, and how much of a channel's
// clear film can be stray light.
export const FLARE_SHARES = [0, 0.02];
const FLARE_LIMIT = 0.5;

const finite = (pixels, i) => [0, 1, 2].every((c) => Number.isFinite(pixels[i + c]));

// The framed picture's average light, linear scan RGB: the mean over the central 80% of the
// samples that are numbers, none counted under zero. Null for a frame too small to read.
export function frameLight(pixels, width, height) {
  if (width < 2 || height < 2) return null;
  const mx = Math.floor(width / 10),
    my = Math.floor(height / 10);
  const sum = [0, 0, 0];
  let count = 0;
  for (let y = my; y < height - my; y++)
    for (let x = mx; x < width - mx; x++) {
      const i = (y * width + x) * 4;
      if (!finite(pixels, i)) continue;
      for (let c = 0; c < 3; c++) sum[c] += Math.max(pixels[i + c], 0);
      count++;
    }
  return count >= 16 ? sum.map((v) => v / count) : null;
}

// The stray light of a whole scan that shows its holder, read from the holder. The holder is
// taken to be in view only where the darkest twentieth of the scan lies around its edge, is even
// to within a stop, and is darker than the densest film in the scan's middle by a stop or more in
// every channel. It is then that twentieth's lower quartile, no more than the largest share of
// the middle's average light an edit's flare can be. Null where no holder shows, or it shows no
// light.
export function strayLight(border, pixels, width, height) {
  return holder(border, pixels, width, height)?.stray ?? null;
}

// The light a whole scan's holder shows (`light`), the stray light read from it (`stray`,
// above) and where the holder ends (`limit`, a density over the clear film): all from one look
// at the scan. Null where no holder shows. Mirrors ApproximateNegativeScan.holder.
export function holder(border, pixels, width, height) {
  if (width < 16 || height < 16 || !border.every((v) => Number.isFinite(v) && v > 0)) return null;
  const lit = [];
  for (let index = 0; index < width * height; index++) {
    const i = index * 4;
    if (!finite(pixels, i)) continue;
    let light = 0;
    for (let c = 0; c < 3; c++) light += Math.fround(Math.max(pixels[i + c], 0) / border[c]);
    lit.push({ index, light: Math.fround(light) });
  }
  if (lit.length < 320) return null;
  const mx = Math.floor(width / 5),
    my = Math.floor(height / 5);
  const central = (index) => {
    const x = index % width,
      y = Math.floor(index / width);
    return x >= mx && x < width - mx && y >= my && y < height - my;
  };
  const count = Math.max(16, Math.floor(lit.length / 20));
  lit.sort((a, b) => a.light - b.light || a.index - b.index);
  const dark = lit.slice(0, count);
  const outside = dark.reduce((n, { index }) => n + (central(index) ? 0 : 1), 0);
  if (outside * 5 < count * 4) return null;
  const low = dark[Math.floor((count - 1) / 10)].light,
    high = dark[Math.floor(((count - 1) * 9) / 10)].light;
  if (!(low > 0) || high > 2 * low) return null;
  const middle = [[], [], []];
  for (let index = 0; index < width * height; index++) {
    if (!central(index) || !finite(pixels, index * 4)) continue;
    for (let c = 0; c < 3; c++) middle[c].push(Math.max(pixels[index * 4 + c], 0));
  }
  if (middle[0].length < 16) return null;
  const light = [0, 0, 0],
    stray = [0, 0, 0],
    densest = [0, 0, 0];
  for (let c = 0; c < 3; c++) {
    const values = dark.map(({ index }) => Math.max(pixels[index * 4 + c], 0)).sort((a, b) => a - b);
    const shown = values[Math.floor((count - 1) / 4)];
    const film = middle[c].sort((a, b) => a - b);
    densest[c] = film[Math.floor((film.length - 1) / 1000)];
    if (shown * 2 > densest[c]) return null;
    const mean = film.reduce((a, b) => a + b, 0) / film.length;
    light[c] = shown;
    stray[c] = Math.min(shown, FLARE_SHARES[1] * mean);
  }
  if (!(Math.min(...light) > 0) || !(Math.min(...densest) > 0)) return null;
  // Where the holder ends: the fewest pixels between the middle's densest film and the holder,
  // by the mean of a pixel's channels' densities over the clear film.
  const density = (v) => -(Math.log10(v[0] / border[0]) + Math.log10(v[1] / border[1]) + Math.log10(v[2] / border[2])) / 3;
  const from = density(densest),
    to = density(light);
  const bins = Math.trunc((to - from) / HOLDER_BIN);
  if (bins < 2) return { light, stray, limit: (from + to) / 2 };
  const counts = new Array(bins).fill(0);
  for (let i = 0; i < width * height * 4; i += 4) {
    if (!finite(pixels, i) || !positive(pixels, i)) continue;
    const bin = Math.floor((density([pixels[i], pixels[i + 1], pixels[i + 2]]) - from) / HOLDER_BIN);
    if (bin >= 0 && bin < bins) counts[bin]++;
  }
  const smoothed = counts.map(
    (_, i) => (counts[Math.max(i - 1, 0)] + 2 * counts[i] + counts[Math.min(i + 1, bins - 1)]) / 4,
  );
  // The middle of the widest stretch as empty as the emptiest step.
  const empty = Math.min(...smoothed) + width * height * 0.0005;
  let best = [0, 1],
    run = null;
  for (let i = 0; i <= bins; i++) {
    if (i < bins && smoothed[i] <= empty) run = [run ? run[0] : i, i + 1];
    else if (run) {
      if (run[1] - run[0] > best[1] - best[0] || smoothed[best[0]] > empty) best = run;
      run = null;
    }
  }
  return { light, stray, limit: from + ((best[0] + best[1]) / 2) * HOLDER_BIN };
}

const HOLDER_BIN = 0.05;

// A framed picture with the scan's holder left out, for what a reading measures of the frame:
// its densest end, which times the print, would otherwise be the holder's where a scan shows
// much of one. A pixel is the holder's where its density over `border`, the mean of its
// channels', is past `limit` (holder), or it passes no light, or it lies beside one that is;
// it is made no number, which the measures pass over. Mirrors
// ApproximateNegativeScan.withoutHolder.
export function withoutHolder(pixels, width, height, border, limit) {
  const count = width * height;
  const shown = new Uint8Array(count);
  for (let p = 0; p < count; p++) {
    const i = p * 4;
    const kept =
      positive(pixels, i) &&
      -(
        Math.log10(pixels[i] / border[0]) +
        Math.log10(pixels[i + 1] / border[1]) +
        Math.log10(pixels[i + 2] / border[2])
      ) /
        3 <=
        limit;
    shown[p] = kept ? 0 : 1;
  }
  // The holder's edge is blurred into the film beside it, so the holder is grown over those
  // pixels, by a hundredth of the frame's long edge.
  const reach = Math.max(2, Math.floor(Math.max(width, height) / 100));
  const across = new Uint8Array(shown);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) {
      if (shown[y * width + x]) continue;
      const to = Math.min(width - 1, x + reach);
      for (let k = Math.max(0, x - reach); k <= to; k++)
        if (shown[y * width + k]) {
          across[y * width + x] = 1;
          break;
        }
    }
  const film = new Float32Array(pixels);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) {
      const to = Math.min(height - 1, y + reach);
      for (let k = Math.max(0, y - reach); k <= to; k++)
        if (across[k * width + x]) {
          for (let c = 0; c < 3; c++) film[(y * width + x) * 4 + c] = NaN;
          break;
        }
    }
  return film;
}

// The stray light a reading takes off the scan: the edit's share of the frame's `light`
// (frameLight), or where the edit leaves it to be measured what the scan's `holder` shows
// (strayLight), none where it shows none. No more than half the clear film's, and none on the
// first reading.
export function readingFlare(negative, border, light, holder) {
  if ((negative?.reading ?? 1) < 2) return [0, 0, 0];
  let stray;
  if (Array.isArray(negative.flareRGB) && negative.flareRGB.length === 3) {
    stray = (light ?? [0, 0, 0]).map(
      (v, c) => v * Math.min(Math.max(negative.flareRGB[c], FLARE_SHARES[0]), FLARE_SHARES[1]),
    );
  } else if (negative.flare != null) {
    const share = Math.min(Math.max(negative.flare, FLARE_SHARES[0]), FLARE_SHARES[1]);
    stray = (light ?? [0, 0, 0]).map((v) => v * share);
  } else {
    stray = holder ?? [0, 0, 0];
  }
  return stray.map((v, c) =>
    Number.isFinite(v) && Number.isFinite(border[c]) && border[c] > 0
      ? Math.min(Math.max(v, 0), FLARE_LIMIT * border[c])
      : 0,
  );
}

// Scan `pixels` with `flare` taken off each channel, for the measures a reading takes net of it.
export function netOfFlare(pixels, flare) {
  if (!flare.some((v) => v > 0)) return pixels;
  const net = new Float32Array(pixels.length);
  for (let i = 0; i < pixels.length; i += 4) {
    for (let c = 0; c < 3; c++) net[i + c] = pixels[i + c] - flare[c];
    net[i + 3] = pixels[i + 3];
  }
  return net;
}

// How red and blue rise per unit of green across the framed picture's tonal steps, in the scan
// channels' densities over `border`: the medians over pairs of pixels a little apart in the
// central 80% whose green differs by a tenth of a density or more, both three tenths or more over
// the clear film: under that the film is on its toe, where a record rises by less than its
// contrast. A roll's frames give it how steep its records read against each other. Null for a
// frame with too few steps to tell.
// Mirrors ApproximateNegativeScan.tonalSlopes in Sources/FotufilmCore/NegativeScanContrast.swift.
const TONAL_FLOOR = 0.3;
export function tonalSlopes(border, pixels, width, height) {
  if (width < 2 || height < 2 || !border.every((v) => Number.isFinite(v) && v > 0)) return null;
  const mx = Math.floor(width / 10),
    my = Math.floor(height / 10);
  const w = width - 2 * mx,
    h = height - 2 * my;
  const density = [0, 1, 2].map(() => new Float32Array(w * h).fill(NaN));
  for (let y = 0; y < h; y++)
    for (let x = 0; x < w; x++) {
      const i = ((y + my) * width + x + mx) * 4;
      if (!positive(pixels, i)) continue;
      for (let c = 0; c < 3; c++) density[c][y * w + x] = -Math.log10(pixels[i + c] / border[c]);
    }
  // Far enough apart to span an edge the preview has softened.
  const apart = Math.max(1, Math.floor(Math.max(width, height) / 170));
  const red = [],
    blue = [];
  const step = (from, to) => {
    const green = density[1][to] - density[1][from];
    if (!(Math.abs(green) >= 0.1) || !(Math.min(density[1][to], density[1][from]) >= TONAL_FLOOR))
      return;
    const rises = [0, 2].map((c) => (density[c][to] - density[c][from]) / green);
    if (!rises.every(Number.isFinite)) return;
    red.push(rises[0]);
    blue.push(rises[1]);
  };
  for (let y = 0; y < h; y++)
    for (let x = 0; x < w; x++) {
      if (x + apart < w) step(y * w + x, y * w + x + apart);
      if (y + apart < h) step(y * w + x, (y + apart) * w + x);
    }
  if (red.length < 256) return null;
  red.sort((a, b) => a - b);
  blue.sort((a, b) => a - b);
  return [red[red.length >> 1], blue[blue.length >> 1]];
}

// The full crosstalk correction of a scan read without a film, by the light it was scanned under:
// what each channel reads from the three channels' densities, rows summing to one, before the
// frame's densest end is kept. NegativeScanCrosstalk.plainWeights in
// Sources/FotufilmCore/NegativeScanCrosstalk.swift, which NegativeScanCrosstalkTests pins.
export const PLAIN_CROSSTALK = {
  white: [
    [1.8741934, -0.8167563, -0.057437092],
    [-0.07067131, 1.0591061, 0.011565179],
    [0.0047098156, -0.04486931, 1.0401592],
  ],
  rgb: [
    [1.014058, -0.014435816, 0.00037779874],
    [-1.604771e-5, 1.0268912, -0.02687511],
    [7.733554e-9, -0.0008941038, 1.0008941],
  ],
};

const dot = (row, v) => row[0] * v[0] + row[1] * v[1] + row[2] * v[2];

// The plain reading's weights: `strength` of the way from each channel alone to the full
// correction for `light`, its rows scaled so the frame's densest end `neutral` reads as it did, or
// to sum to one where there is none or a row would scale by more than two. Mirrors
// NegativeScanCrosstalk.weights(dyes:correction:neutral:).
export function plainCrosstalk(strength = 0, light = "white", neutral = null) {
  const s = Number.isFinite(strength) ? Math.min(Math.max(strength, 0), 1) : 0;
  const identity = [0, 1, 2].map((r) => [0, 1, 2].map((c) => (r === c ? 1 : 0)));
  if (!(s > 0)) return identity;
  const rows = PLAIN_CROSSTALK[light] ?? PLAIN_CROSSTALK.white;
  const scales = (target) => {
    const scale = rows.map((row, r) => target[r] / dot(row, target));
    return scale.every((v) => Number.isFinite(v) && v >= 0.5 && v <= 2) ? scale : null;
  };
  const readable =
    Array.isArray(neutral) && neutral.every((v) => Number.isFinite(v) && v > 0.05) ? neutral : null;
  const scale = (readable && scales(readable)) ?? scales([1, 1, 1]) ?? [1, 1, 1];
  return rows.map((row, r) =>
    row.map((w, c) => identity[r][c] + s * (w * scale[r] - identity[r][c])),
  );
}

// The scan read without a film, as Normal reads a negative (Sources/FotufilmCore/
// PlainNegativeScan.swift): each channel's density above the clear base, weighted across the
// channels against the dyes' crosstalk, balanced on the frame's densest end. The reading's light
// comes from the engine's scan preparation.
export function plainReading(border, raw, crosstalk = 0, scanLight = "white") {
  const weights = plainCrosstalk(crosstalk, scanLight, raw);
  const gains = [1, 1, 1];
  let reference = 1;
  const dense =
    raw && raw.every(Number.isFinite)
      ? weights.map((row) => row[0] * raw[0] + row[1] * raw[1] + row[2] * raw[2])
      : null;
  if (dense && dense[1] > 0.05) {
    reference = dense[1];
    for (const channel of [0, 2])
      if (dense[channel] > 0.05)
        gains[channel] = Math.min(Math.max(dense[1] / dense[channel], 0.5), 2);
  }
  return { border, gains, reference, weights };
}

// The median of the scan over a patch of the framed picture around `point`, normalised to the
// frame, each channel read from the positive, finite samples, which must be nine in ten of them:
// clear film to read the scan against, or something neutral in the picture to balance it on.
export const filmBase = (source, point) => scanPatch(source, point, INVALID_BORDER);
export const pickedNeutral = (source, point) => scanPatch(source, point, INVALID_NEUTRAL);

// The clearest film in a rectangle drawn on the framed scan, `area` its left, top, right and
// bottom as shares of the frame: the median of the tenth of it that passes the most light,
// which leaves out the picture, edge print and dust an area over a rebate takes in. Mirrors
// ApproximateNegativeScan.clearestFilm and the host's negativeSampleFilmBase.
export function filmBaseArea(source, area) {
  const { width, height } = source;
  if (
    !Array.isArray(area) ||
    area.length !== 4 ||
    !area.every((v) => Number.isFinite(v) && v >= 0 && v <= 1) ||
    !(area[0] < area[2] && area[1] < area[3])
  )
    throw new Error(INVALID_BORDER);
  const x0 = Math.min(width - 1, Math.floor(area[0] * width)),
    y0 = Math.min(height - 1, Math.floor(area[1] * height));
  const x1 = Math.min(width, Math.max(x0 + 1, Math.ceil(area[2] * width))),
    y1 = Math.min(height, Math.max(y0 + 1, Math.ceil(area[3] * height)));
  if (x1 - x0 < 2 || y1 - y0 < 2) throw new Error(INVALID_BORDER);
  const clear = estimatedBorder(decodeRGBA(source.read(x0, y0, x1 - x0, y1 - y0)), 10);
  if (!clear) throw new Error(INVALID_BORDER);
  return clear;
}

function scanPatch(source, point, unreadable) {
  const { width, height } = source;
  const radius = Math.max(2, Math.floor(Math.max(width, height) / 80));
  const x = Math.floor(point[0] * width),
    y = Math.floor(point[1] * height);
  const x0 = Math.max(0, x - radius),
    y0 = Math.max(0, y - radius);
  const x1 = Math.min(width, x + radius + 1),
    y1 = Math.min(height, y + radius + 1);
  if (x1 - x0 < 2 || y1 - y0 < 2) throw new Error(unreadable);
  const pixels = decodeRGBA(source.read(x0, y0, x1 - x0, y1 - y0));
  const count = (x1 - x0) * (y1 - y0);
  return [0, 1, 2].map((c) => {
    const values = [];
    for (let i = 0; i < count; i++) {
      const v = pixels[i * 4 + c];
      if (Number.isFinite(v) && v > 0) values.push(v);
    }
    if (!values.length || values.length < Math.floor((count * 9) / 10))
      throw new Error(unreadable);
    return values.sort((a, b) => a - b)[Math.floor(values.length / 2)];
  });
}

export const INVALID_BORDER =
  "Pick clear, unexposed film: the gap between frames or the film's edge, away from the holder, sprocket holes and lettering.";
export const INVALID_NEUTRAL =
  "Pick something grey or white in the picture, where the scan shows the film.";

// The engine's scan preparation (Sources/FotufilmHalide/Pipeline/NegativeScan.h), built by
// tools/build-negative-wasm.sh and loaded once.
let preparation = null;
export function loadScanPreparation(url = assetUrl("negative/prepare.mjs")) {
  preparation ??= import(/* @vite-ignore */ url)
    .then(({ default: create }) => create({ locateFile: (name) => relatedAssetUrl(name, url) }))
    .catch((error) => {
      preparation = null;
      throw error;
    });
  return preparation;
}

// How many values a plain reading hands the scan preparation (web/engine/negative_wasm.cpp):
// clear film, gains, reference, weights, stray light, the toe's light and the light scales.
const PLAIN_PARAMETERS = 23;

// Reads linear scan RGBA `pixels` of `width`×`height`, in place, as the plain reading's scene
// light with `module` (loadScanPreparation); black where a sample passes no light. The reading is
// plainReading's, or the engine's own for the current reading (WebNegativePlainRequest.Result).
export function readPlain(
  module,
  pixels,
  width,
  height,
  // The first reading has no stray light, toe or balance: a straight line.
  { border, gains, reference, weights, flare = [0, 0, 0], toe = 0, scale = [1, 1, 1] },
) {
  const bytes = pixels.length * 4;
  const data = module._malloc(bytes),
    reading = module._malloc(PLAIN_PARAMETERS * 4);
  if (!data || !reading) {
    module._free(data);
    module._free(reading);
    throw new Error("Not enough memory to read the negative.");
  }
  try {
    module.HEAPF32.set(pixels, data / 4);
    module.HEAPF32.set(
      [...border, ...gains, reference, ...weights.flat(), ...flare, toe, ...scale],
      reading / 4,
    );
    const code = module._scan_prepare_plain(data, data, width, height, reading);
    if (code) throw new Error(`The negative could not be read (${code}).`);
    pixels.set(module.HEAPF32.subarray(data / 4, data / 4 + pixels.length));
    return pixels;
  } finally {
    module._free(data);
    module._free(reading);
  }
}

function median5(a, b, c, d, e) {
  let t;
  if (a > b) { t = a; a = b; b = t; }
  if (c > d) { t = c; c = d; d = t; }
  if (a > c) { t = a; a = c; c = t; t = b; b = d; d = t; }
  if (b > e) { t = b; b = e; e = t; }
  return b < c ? Math.min(e, c) : Math.min(b, d);
}

// Colour-noise tuning, mirrored from NegativeScanDenoise in Swift and film_scanner.cpp. The first
// octave takes the speckle out with wide colour limits; each later one, already cleaner, is held
// closer to the colour it is centred on so small coloured detail survives.
const CHROMA_REACH = 8; // px at a 2000 px long edge
const CHROMA_MAX_STEP = 32;
const CHROMA_FIRST_WIDTH = 2;
const CHROMA_WIDTH_DECAY = 0.6;
const CHROMA_MIN_WIDTH = 0.15;

// Share of the filtered colour used: 0 at 0%, 0.875 at 50%, 1 at 100%.
const chromaBlend = (strength) => 1 - (1 - strength) ** 3;

// Consecutive power-of-2 à-trous octave plan normalized continuously to full-frame physical size.
// Exact mirror of NegativeScanDenoise.passes in Swift and buildDenoisePasses in C++.
export function denoisePasses(
  fullWidth,
  fullHeight,
  size = 0.5,
  chroma = 0,
  luma = 0,
  isMonochrome = false,
) {
  const chromaNr = isMonochrome ? 0 : Number.isFinite(chroma) ? Math.min(Math.max(chroma, 0), 1) : 0;
  const lumaNr = Number.isFinite(luma) ? Math.min(Math.max(luma, 0), 1) : 0;
  if (chromaNr <= 0.001 && lumaNr <= 0.001) return [];
  const safeSize = Number.isFinite(size) ? Math.min(Math.max(size, 0), 1) : 0.5;
  const sizeMult = Math.pow(2, (safeSize - 0.5) * 2.0);
  const fullLong = Math.max(fullWidth || 0, fullHeight || 0, 2000);
  const scale = fullLong / 2000.0;
  const maxC = chromaNr > 0.001 ? Math.min(Math.max(CHROMA_REACH * scale * sizeMult, 1.0), CHROMA_MAX_STEP) : 0;
  const maxL = lumaNr > 0.001 ? Math.min(Math.max(2.0 * scale * sizeMult, 1.0), 8.0) : 0;
  const out = [];
  for (const step of [1, 2, 4, 8, 16, 32]) {
    const half = step * 0.5;
    const wc = maxC <= 0 ? 0 : step <= maxC ? 1 : step > 1 ? Math.max(0, (maxC - half) / half) : 1;
    const wl = maxL <= 0 ? 0 : step <= maxL ? 1 : step > 1 ? Math.max(0, (maxL - half) / half) : 1;
    if (wc > 0.01 || wl > 0.01) out.push({ step, chromaWeight: wc, lumaWeight: wl });
  }
  return out;
}

// Total spatial halo radius (sum of active octave strides) required for seam-free tiled/strip reads.
export function denoiseHaloRadius(
  fullWidth,
  fullHeight,
  size = 0.5,
  chroma = 0,
  luma = 0,
  isMonochrome = false,
) {
  return denoisePasses(fullWidth, fullHeight, size, chroma, luma, isMonochrome).reduce(
    (sum, p) => sum + p.step,
    0,
  );
}

// Density-space consecutive-octave à-trous luminance- and chroma-guided joint-bilateral denoiser
// for linear scan RGBA. Mirrors Sources/FotufilmCore/NegativeScanDenoise.swift and
// film-engine/shaders/ScanDenoiseDensity*.slang.
export function denoiseLinearScan(
  pixels,
  width,
  height,
  {
    fullWidth = null,
    fullHeight = null,
    border,
    flare = [0, 0, 0],
    chroma = 0,
    luma = 0,
    detail = 0.5,
    size = 0.5,
    isMonochrome = false,
    opaqueLimit = 3.6,
  } = {},
) {
  const chromaNr = isMonochrome ? 0 : Number.isFinite(chroma) ? Math.min(Math.max(chroma, 0), 1) : 0;
  const lumaNr = Number.isFinite(luma) ? Math.min(Math.max(luma, 0), 1) : 0;
  const detailNr = Number.isFinite(detail) ? Math.min(Math.max(detail, 0), 1) : 0.5;
  const sizeNr = Number.isFinite(size) ? Math.min(Math.max(size, 0), 1) : 0.5;
  const count = width * height;
  if (!(width > 0 && height > 0) || pixels.length < count * 4) return pixels;
  const passes = denoisePasses(
    fullWidth ?? width,
    fullHeight ?? height,
    sizeNr,
    chromaNr,
    lumaNr,
    isMonochrome,
  );
  if (!passes.length) return pixels;

  const f = [flare?.[0] ?? 0, flare?.[1] ?? 0, flare?.[2] ?? 0];
  const clear = [0, 1, 2].map((c) => Math.max((border?.[c] ?? 1) - f[c], 1e-6));
  const safeOpaque = Number.isFinite(opaqueLimit) ? Math.max(opaqueLimit, 1.5) : 3.6;
  const detailMult = Math.pow(2, (0.5 - detailNr) * 2.0);
  const lumaBaseBlend = lumaNr > 0.001 ? 0.85 * Math.pow(lumaNr, 0.8) : 0;
  const smoothstep = (e0, e1, x) => {
    const t = Math.min(Math.max((x - e0) / (e1 - e0), 0), 1);
    return t * t * (3 - 2 * t);
  };

  if (isMonochrome) {
    // Monochrome scans read green channel density only (mirrors Halide & Vogel mono paths).
    let src = new Float32Array(count);
    let dst = new Float32Array(count);
    const valid = new Uint8Array(count);
    for (let i = 0; i < count; i++) {
      const off = i * 4;
      const nr = pixels[off] - f[0];
      const ng = pixels[off + 1] - f[1];
      const nb = pixels[off + 2] - f[2];
      if (Number.isFinite(nr) && Number.isFinite(ng) && Number.isFinite(nb) && nr > 0 && ng > 0 && nb > 0) {
        const dg = -Math.log10(ng / clear[1]);
        if (Number.isFinite(dg) && dg < safeOpaque && dg > -0.34) {
          src[i] = dg;
          valid[i] = 1;
        }
      }
    }
    const lCurve = Math.sqrt(lumaNr);
    for (let pi = 0; pi < passes.length; pi++) {
      const pass = passes[pi];
      const lBlend = lumaBaseBlend * pass.lumaWeight;
      if (lBlend <= 0.001) continue;
      const stride = Math.max(pass.step, 1);
      const passScale = Math.max(0.45, Math.pow(0.8, pi));
      for (let y = 0; y < height; y++) {
        const rowOff = y * width;
        const ny0 = Math.max(0, Math.min(height - 1, y - stride)) * width;
        const ny1 = rowOff;
        const ny2 = Math.max(0, Math.min(height - 1, y + stride)) * width;
        for (let x = 0; x < width; x++) {
          const idx = rowOff + x;
          const d0 = src[idx];
          if (!valid[idx]) {
            dst[idx] = d0;
            continue;
          }
          const shadowBoost = 1.0 - smoothstep(0.05, 0.48, d0);
          const denseBoost = smoothstep(1.45, 2.45, d0);
          const snrL = 1.0 + 0.5 * shadowBoost + 0.35 * denseBoost;
          const sigmaY = (0.028 + 0.068 * lCurve) * detailMult * snrL * passScale;
          const inv2Y = 0.5 / (sigmaY * sigmaY);
          const nx0 = Math.max(0, Math.min(width - 1, x - stride));
          const nx1 = x;
          const nx2 = Math.max(0, Math.min(width - 1, x + stride));
          let sumD = 0;
          let wSum = 0;
          for (let r = 0; r < 3; r++) {
            const rBase = r === 0 ? ny0 : r === 1 ? ny1 : ny2;
            const wy = r === 1 ? 0.5 : 0.25;
            for (let col = 0; col < 3; col++) {
              const ni = rBase + (col === 0 ? nx0 : col === 1 ? nx1 : nx2);
              if (!valid[ni]) continue;
              const dn = src[ni];
              const dd = dn - d0;
              const wl = wy * (col === 1 ? 0.5 : 0.25) * Math.exp(-(dd * dd * inv2Y));
              sumD += wl * dn;
              wSum += wl;
            }
          }
          dst[idx] = wSum > 1e-6 ? d0 + lBlend * (sumD / wSum - d0) : d0;
        }
      }
      [src, dst] = [dst, src];
    }
    for (let i = 0; i < count; i++) {
      if (!valid[i]) continue;
      pixels[i * 4 + 1] = f[1] + clear[1] * 10 ** -src[i];
    }
    return pixels;
  }

  let srcC = new Float32Array(count);
  let srcM = new Float32Array(count);
  let srcY = new Float32Array(count);
  const valid = new Uint8Array(count);
  for (let i = 0; i < count; i++) {
    const off = i * 4;
    const nr = pixels[off] - f[0];
    const ng = pixels[off + 1] - f[1];
    const nb = pixels[off + 2] - f[2];
    if (Number.isFinite(nr) && Number.isFinite(ng) && Number.isFinite(nb) && nr > 0 && ng > 0 && nb > 0) {
      const dc = -Math.log10(nr / clear[0]);
      const dm = -Math.log10(ng / clear[1]);
      const dy = -Math.log10(nb / clear[2]);
      const hi = Math.max(dc, dm, dy);
      const lo = Math.min(dc, dm, dy);
      if (Number.isFinite(hi) && Number.isFinite(lo) && hi < safeOpaque && lo > -0.34) {
        srcC[i] = dc;
        srcM[i] = dm;
        srcY[i] = dy;
        valid[i] = 1;
      }
    }
  }

  let dstC = new Float32Array(count);
  let dstM = new Float32Array(count);
  let dstY = new Float32Array(count);
  const cCurve = Math.sqrt(chromaNr);
  const lCurve = Math.sqrt(lumaNr);
  const sigmaYGuide = (0.065 + 0.085 * cCurve) * detailMult;
  const inv2Guide = 0.5 / (sigmaYGuide * sigmaYGuide);

  for (let pi = 0; pi < passes.length; pi++) {
    const pass = passes[pi];
    const cBlend = chromaBlend(chromaNr) * pass.chromaWeight;
    const chromaWidth = Math.max(CHROMA_MIN_WIDTH, CHROMA_FIRST_WIDTH * CHROMA_WIDTH_DECAY ** pi);
    const lBlend = lumaBaseBlend * pass.lumaWeight;
    if (cBlend <= 0.001 && lBlend <= 0.001) continue;
    const stride = Math.max(pass.step, 1);
    const passScale = Math.max(0.45, Math.pow(0.8, pi));
    for (let y = 0; y < height; y++) {
      const rowOff = y * width;
      const ny0 = Math.max(0, Math.min(height - 1, y - stride)) * width;
      const ny1 = rowOff;
      const ny2 = Math.max(0, Math.min(height - 1, y + stride)) * width;
      for (let x = 0; x < width; x++) {
        const idx = rowOff + x;
        const c0 = srcC[idx], m0 = srcM[idx], yv0 = srcY[idx];
        if (!valid[idx]) {
          dstC[idx] = c0; dstM[idx] = m0; dstY[idx] = yv0;
          continue;
        }
        const l0 = 0.28 * c0 + 0.56 * m0 + 0.16 * yv0;
        const u0 = c0 - m0;
        const v0 = yv0 - m0;
        const shadowBoost = 1.0 - smoothstep(0.05, 0.48, l0);
        const denseBoost = smoothstep(1.45, 2.45, l0);
        const snrC = 1.0 + 0.7 * shadowBoost + 0.55 * denseBoost;
        const snrL = 1.0 + 0.5 * shadowBoost + 0.35 * denseBoost;
        const sigmaU = (0.055 + 0.125 * cCurve) * detailMult * snrC * chromaWidth;
        const sigmaV = (0.07 + 0.165 * cCurve) * detailMult * snrC * chromaWidth;
        const sigmaY = (0.028 + 0.068 * lCurve) * detailMult * snrL * passScale;
        const inv2U = 0.5 / (sigmaU * sigmaU);
        const inv2V = 0.5 / (sigmaV * sigmaV);
        const inv2Y = 0.5 / (sigmaY * sigmaY);
        const nx0 = Math.max(0, Math.min(width - 1, x - stride));
        const nx1 = x;
        const nx2 = Math.max(0, Math.min(width - 1, x + stride));

        let uRef = u0;
        let vRef = v0;
        // One-pixel octave only: further apart the neighbours vote small coloured detail out.
        if (cBlend > 0.001 && stride === 1) {
          const iN = ny0 + nx1;
          const iS = ny2 + nx1;
          const iW = ny1 + nx0;
          const iE = ny1 + nx2;
          const uN = valid[iN] ? srcC[iN] - srcM[iN] : u0;
          const vN = valid[iN] ? srcY[iN] - srcM[iN] : v0;
          const uS = valid[iS] ? srcC[iS] - srcM[iS] : u0;
          const vS = valid[iS] ? srcY[iS] - srcM[iS] : v0;
          const uW = valid[iW] ? srcC[iW] - srcM[iW] : u0;
          const vW = valid[iW] ? srcY[iW] - srcM[iW] : v0;
          const uE = valid[iE] ? srcC[iE] - srcM[iE] : u0;
          const vE = valid[iE] ? srcY[iE] - srcM[iE] : v0;
          uRef = median5(u0, uN, uS, uW, uE);
          vRef = median5(v0, vN, vS, vW, vE);
        }

        let sumU = 0, sumV = 0, wSumC = 0, sumY = 0, wSumL = 0;
        for (let r = 0; r < 3; r++) {
          const rBase = r === 0 ? ny0 : r === 1 ? ny1 : ny2;
          const wy = r === 1 ? 0.5 : 0.25;
          for (let col = 0; col < 3; col++) {
            const ni = rBase + (col === 0 ? nx0 : col === 1 ? nx1 : nx2);
            if (!valid[ni]) continue;
            const cn = srcC[ni], mn = srcM[ni], yn = srcY[ni];
            const wSp = wy * (col === 1 ? 0.5 : 0.25);
            const ln = 0.28 * cn + 0.56 * mn + 0.16 * yn;
            const dL = ln - l0;
            if (cBlend > 0.001) {
              const un = cn - mn;
              const vn = yn - mn;
              const du = un - uRef;
              const dv = vn - vRef;
              const wc = wSp * Math.exp(-(dL * dL * inv2Guide + du * du * inv2U + dv * dv * inv2V));
              sumU += wc * un;
              sumV += wc * vn;
              wSumC += wc;
            }
            if (lBlend > 0.001) {
              const wl = wSp * Math.exp(-(dL * dL * inv2Y));
              sumY += wl * ln;
              wSumL += wl;
            }
          }
        }
        const lOut = lBlend > 0.001 && wSumL > 1e-6 ? l0 + lBlend * (sumY / wSumL - l0) : l0;
        const uOut = cBlend > 0.001 && wSumC > 1e-6 ? u0 + cBlend * (sumU / wSumC - u0) : u0;
        const vOut = cBlend > 0.001 && wSumC > 1e-6 ? v0 + cBlend * (sumV / wSumC - v0) : v0;
        const mOut = lOut - 0.28 * uOut - 0.16 * vOut;
        dstC[idx] = mOut + uOut;
        dstM[idx] = mOut;
        dstY[idx] = mOut + vOut;
      }
    }
    [srcC, dstC] = [dstC, srcC];
    [srcM, dstM] = [dstM, srcM];
    [srcY, dstY] = [dstY, srcY];
  }

  for (let i = 0; i < count; i++) {
    if (!valid[i]) continue;
    const off = i * 4;
    pixels[off] = f[0] + clear[0] * 10 ** -srcC[i];
    pixels[off + 1] = f[1] + clear[1] * 10 ** -srcM[i];
    pixels[off + 2] = f[2] + clear[2] * 10 ** -srcY[i];
  }
  return pixels;
}

// Reads a halo-expanded rectangle from `source`, denoises at full-frame physical scale, and crops
// the exact requested interior so strip and viewport-tile reads are bit-identical to whole-frame reads.
export function readDenoisedRect(source, x, y, w, h, options) {
  const halo = denoiseHaloRadius(
    source.width,
    source.height,
    options.size ?? 0.5,
    options.chroma ?? 0,
    options.luma ?? 0,
    !!options.isMonochrome,
  );
  if (halo <= 0) return decodeRGBA(source.read(x, y, w, h));
  const x0 = Math.max(0, x - halo);
  const y0 = Math.max(0, y - halo);
  const x1 = Math.min(source.width, x + w + halo);
  const y1 = Math.min(source.height, y + h + halo);
  const exW = x1 - x0;
  const exH = y1 - y0;
  const expanded = decodeRGBA(source.read(x0, y0, exW, exH));
  denoiseLinearScan(expanded, exW, exH, {
    ...options,
    fullWidth: source.width,
    fullHeight: source.height,
  });
  if (x0 === x && y0 === y && exW === w && exH === h) return expanded;
  const cropped = new Float32Array(w * h * 4);
  const ox = x - x0;
  const oy = y - y0;
  for (let row = 0; row < h; row++) {
    const srcOff = ((oy + row) * exW + ox) * 4;
    cropped.set(expanded.subarray(srcOff, srcOff + w * 4), row * w * 4);
  }
  return cropped;
}

// Detects whether an untagged integer scan (decoded as linear sRGB -> linear Rec. 2020 when
// `bitDepth > 8`) holds linear light (γ1.0) or sRGB / gamma-2.2 values. Mirrors
// `ApproximateNegativeScan.detectUntaggedEncoding(preview:bitDepth:)`.
export function detectUntaggedEncoding(pixels, width, height, bitDepth) {
  if (bitDepth <= 8) return "srgb";
  if (!pixels || width < 16 || height < 16) return "linear";
  const base2020 = estimatedBorder(pixels);
  if (!base2020) return "linear";
  const r20 = base2020[0],
    g20 = base2020[1],
    b20 = base2020[2];
  const r = 1.660491 * r20 - 0.5876411 * g20 - 0.0728499 * b20;
  const g = -0.1245505 * r20 + 1.1328999 * g20 - 0.0083494 * b20;
  const b = -0.0181508 * r20 - 0.1005789 * g20 + 1.1187297 * b20;
  if (!(Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b))) return "linear";
  if (!(r >= 0.35 && r <= 1.001 && g <= 0.92 && b <= 0.85 && r > g && g > b && b > 0.05)) {
    return "linear";
  }
  const dRB = Math.log10(r / b);
  const dRG = Math.log10(r / g);
  const dGB = Math.log10(g / b);
  if (!(dRB >= 0.15 && dRB <= 0.39 && dRG >= 0.08 && dRG <= 0.26 && dGB >= 0.04 && dGB <= 0.18)) {
    return "linear";
  }
  const mx = Math.floor(width / 10);
  const my = Math.floor(height / 10);
  const greens = [];
  for (let y = my; y < height - my; y++) {
    for (let x = mx; x < width - mx; x++) {
      const i = (y * width + x) * 4;
      const gRaw = -0.1245505 * pixels[i] + 1.1328999 * pixels[i + 1] - 0.0083494 * pixels[i + 2];
      if (Number.isFinite(gRaw) && gRaw > 1e-4) greens.push(gRaw);
    }
  }
  if (greens.length < 64) return "linear";
  greens.sort((a, b) => a - b);
  const p01 = greens[Math.trunc((greens.length - 1) * 0.01)];
  const p99 = greens[Math.trunc((greens.length - 1) * 0.99)];
  const spanG = Math.log10(p99 / p01);
  return spanG >= 0.1 && spanG <= 0.8 ? "srgb" : "linear";
}

function srgbToLinearScalar(v) {
  const c = v > 0 ? v : 0;
  return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}

function linearToSrgbScalar(v) {
  const c = v <= 0 ? 0 : v >= 1 ? 1 : v;
  return c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
}

// Converts interleaved linear Rec. 2020 RGBA pixels of an untagged integer scan between
// linear-decoded raw sRGB code values and sRGB-decoded linear light, returning a new Float32Array.
// Mirrors `ApproximateNegativeScan.convertUntaggedScanEncoding`.
export function convertUntaggedScanEncoding(pixels, srgbToLinear) {
  const out = new Float32Array(pixels.length);
  const fn = srgbToLinear ? srgbToLinearScalar : linearToSrgbScalar;
  for (let i = 0; i < pixels.length; i += 4) {
    const r20 = pixels[i],
      g20 = pixels[i + 1],
      b20 = pixels[i + 2];
    const sr = fn(1.660491 * r20 - 0.5876411 * g20 - 0.0728499 * b20);
    const sg = fn(-0.1245505 * r20 + 1.1328999 * g20 - 0.0083494 * b20);
    const sb = fn(-0.0181508 * r20 - 0.1005789 * g20 + 1.1187297 * b20);
    out[i] = 0.627403896 * sr + 0.329283038 * sg + 0.043313066 * sb;
    out[i + 1] = 0.069097289 * sr + 0.919540395 * sg + 0.011362316 * sb;
    out[i + 2] = 0.016391439 * sr + 0.088013308 * sg + 0.895595253 * sb;
    out[i + 3] = pixels[i + 3];
  }
  return out;
}

// The framed scan as the plain reading's scene-linear light.
export function positiveSource(source, reading, module) {
  const chroma = reading.chromaDenoise ?? 0;
  const luma = reading.lumaDenoise ?? 0;
  const detail = reading.denoiseDetail ?? 0.5;
  const size = reading.denoiseSize ?? 0.5;
  const needsDenoise = chroma > 0.001 || luma > 0.001;
  // Note: WebNegativePlainRequest.Result.border is net of flare; add flare back for denoiseLinearScan.
  const flare = reading.flare || [0, 0, 0];
  const fullBorder = [0, 1, 2].map((c) => reading.border[c] + flare[c]);
  return {
    width: source.width,
    height: source.height,
    read(x, y, w, h) {
      const rgba = needsDenoise
        ? readDenoisedRect(source, x, y, w, h, {
            border: fullBorder,
            flare,
            chroma,
            luma,
            detail,
            size,
            isMonochrome: false,
          })
        : decodeRGBA(source.read(x, y, w, h));
      return readPlain(module, rgba, w, h, reading);
    },
  };
}
