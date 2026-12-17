// Bit-exact JavaScript mirror of `ApproximateNegativeScan.DensityWindow`
// (`Sources/FotufilmCore/NegativeScanBalance.swift`) for real-time 120fps WebGPU slider drags.
// Rebakes the 3×65 Vogel scanner balance LUT in ~0.02 ms on the client without invoking WASI Swift
// (`builder.wasm`) whenever Dmin, Dmax, Gamma, Tone Curves, Denoise, or live exposure trim move.

const DMIN_LO = -1.25;
const DMIN_HI = 2.5;
const DMAX_LO = 0.05;
const DMAX_HI = 3.5;
const GAMMA_LO = 0.4;
const GAMMA_HI = 2.5;
const DEFAULT_GAMMA = 1.0;
const MINIMUM_SPAN = 0.15;
const MAX_POINTS = 16;
const MIN_SEPARATION = 0.015;
const HISTOGRAM_BINS = 48;
// Matches `FF_PRINT_TONE_FIXED` (`film_capi.h`) and `FotufilmEngine.Options.PrintToneMode.fixed`.
export const PRINT_TONE_FIXED = 3;

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

function sanitizeCurvePoints(raw) {
  if (!Array.isArray(raw) || raw.length < 2) return null;
  const pts = [];
  for (const p of raw) {
    if (!Array.isArray(p) || p.length < 2) continue;
    const x = Number(p[0]);
    const y = Number(p[1]);
    if (!Number.isFinite(x) || !Number.isFinite(y)) continue;
    pts.push([clamp(x, 0, 1), clamp(y, 0, 1)]);
  }
  if (pts.length < 2) return null;
  pts.sort((a, b) => a[0] - b[0]);
  const out = [];
  for (const p of pts) {
    if (out.length === 0) {
      out.push(p);
    } else if (p[0] - out[out.length - 1][0] < MIN_SEPARATION) {
      out[out.length - 1] = p;
    } else {
      out.push(p);
    }
    if (out.length >= MAX_POINTS) break;
  }
  if (out.length < 2 || out[out.length - 1][0] - out[0][0] < MIN_SEPARATION) return null;
  // Identity check: 2 endpoints (0, 0) and (1, 1) within tolerance.
  if (
    out.length === 2 &&
    Math.abs(out[0][0]) < 1e-4 &&
    Math.abs(out[0][1]) < 1e-4 &&
    Math.abs(out[1][0] - 1) < 1e-4 &&
    Math.abs(out[1][1] - 1) < 1e-4
  ) {
    return null;
  }
  return out;
}

function compileToneCurve(raw) {
  const pts = sanitizeCurvePoints(raw);
  if (!pts) return null;
  const n = pts.length;
  const h = new Float64Array(n - 1);
  const delta = new Float64Array(n - 1);
  for (let i = 0; i < n - 1; i++) {
    h[i] = Math.max(pts[i + 1][0] - pts[i][0], 1e-6);
    delta[i] = (pts[i + 1][1] - pts[i][1]) / h[i];
  }
  const m = new Float64Array(n);
  if (n === 2) {
    m[0] = delta[0];
    m[1] = delta[0];
  } else {
    let d0 = ((2 * h[0] + h[1]) * delta[0] - h[0] * delta[1]) / (h[0] + h[1]);
    if (d0 * delta[0] <= 0) d0 = 0;
    else if (Math.abs(d0) > Math.abs(3 * delta[0])) d0 = 3 * delta[0];
    m[0] = d0;

    let dn = ((2 * h[n - 2] + h[n - 3]) * delta[n - 2] - h[n - 2] * delta[n - 3]) / (h[n - 2] + h[n - 3]);
    if (dn * delta[n - 2] <= 0) dn = 0;
    else if (Math.abs(dn) > Math.abs(3 * delta[n - 2])) dn = 3 * delta[n - 2];
    m[n - 1] = dn;

    for (let i = 1; i < n - 1; i++) {
      if (delta[i - 1] * delta[i] <= 0) {
        m[i] = 0;
      } else {
        const w1 = 2 * h[i] + h[i - 1];
        const w2 = h[i] + 2 * h[i - 1];
        m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i]);
      }
    }
    for (let i = 0; i < n - 1; i++) {
      if (Math.abs(delta[i]) < 1e-6) {
        m[i] = 0;
        m[i + 1] = 0;
      } else {
        const a = m[i] / delta[i];
        const b = m[i + 1] / delta[i];
        const r2 = a * a + b * b;
        if (r2 > 9) {
          const tau = 3 / Math.sqrt(r2);
          m[i] = tau * a * delta[i];
          m[i + 1] = tau * b * delta[i];
        }
      }
    }
  }
  return { pts, slopes: m };
}

export function evaluateToneCurve(curve, u) {
  if (!Number.isFinite(u)) return 0;
  if (!curve) return u;
  const { pts, slopes } = curve;
  const n = pts.length;
  const first = pts[0];
  const last = pts[n - 1];
  if (u <= first[0]) {
    if (first[0] > 1e-4) return first[1];
    const s0 = clamp(slopes[0], 0.15, 2.5);
    return first[1] + (u - first[0]) * s0;
  }
  if (u >= last[0]) {
    if (last[0] < 1 - 1e-4) return last[1];
    const s1 = clamp(slopes[n - 1], 0.15, 2.5);
    return last[1] + (u - last[0]) * s1;
  }
  let seg = 0;
  while (seg + 1 < n - 1 && u > pts[seg + 1][0]) seg += 1;
  const p0 = pts[seg];
  const p1 = pts[seg + 1];
  const hi = Math.max(p1[0] - p0[0], 1e-6);
  const t = (u - p0[0]) / hi;
  const t2 = t * t;
  const t3 = t2 * t;
  const y =
    p0[1] * (2 * t3 - 3 * t2 + 1) +
    slopes[seg] * hi * (t3 - 2 * t2 + t) +
    p1[1] * (-2 * t3 + 3 * t2) +
    slopes[seg + 1] * hi * (t3 - t2);
  return clamp(y, 0, 1);
}

function shapeGamma(u, gamma) {
  if (!Number.isFinite(u)) return 0;
  if (Math.abs(gamma - 1.0) <= 1e-4) return u;
  const eps = 0.02;
  const p = 1.0 / gamma;
  const e0 = Math.pow(eps, p);
  const e1 = Math.pow(1.0 + eps, p);
  const denom = Math.max(e1 - e0, 1e-6);
  if (u <= 0) {
    const s0 = (p * Math.pow(eps, p - 1.0)) / denom;
    return u * s0;
  }
  if (u >= 1) {
    const s1 = (p * Math.pow(1.0 + eps, p - 1.0)) / denom;
    return 1.0 + (u - 1.0) * s1;
  }
  return (Math.pow(u + eps, p) - e0) / denom;
}

export function resolveDensityWindow(negativeEdit, measuredDMax, fallbackWhite) {
  if (!negativeEdit) return null;
  const validMin = Number.isFinite(negativeEdit.dMin) ? negativeEdit.dMin : null;
  const validMax = Number.isFinite(negativeEdit.dMax) ? negativeEdit.dMax : null;
  const validGamma = Number.isFinite(negativeEdit.dGamma) ? negativeEdit.dGamma : null;
  const hasGamma = validGamma != null && Math.abs(validGamma - DEFAULT_GAMMA) > 1e-4;
  const tc = negativeEdit.toneCurve || null;
  const masterRaw = negativeEdit.dCurve ?? tc?.master ?? null;
  const redRaw = negativeEdit.dRedCurve ?? tc?.red ?? null;
  const greenRaw = negativeEdit.dGreenCurve ?? tc?.green ?? null;
  const blueRaw = negativeEdit.dBlueCurve ?? tc?.blue ?? null;
  const curves =
    masterRaw || redRaw || greenRaw || blueRaw
      ? {
          master: compileToneCurve(masterRaw),
          channels: [
            compileToneCurve(redRaw),
            compileToneCurve(greenRaw),
            compileToneCurve(blueRaw),
          ],
        }
      : null;
  const hasCurves = !!(
    curves &&
    (curves.master || curves.channels[0] || curves.channels[1] || curves.channels[2])
  );
  if (validMin == null && validMax == null && !hasGamma && !hasCurves) return null;

  let lo = validMin != null ? clamp(validMin, DMIN_LO, DMIN_HI) : 0;
  const autoHi = Math.max(
    Number.isFinite(measuredDMax) ? measuredDMax : fallbackWhite,
    Math.max(DMAX_LO, lo + MINIMUM_SPAN),
  );
  let hi = validMax != null ? clamp(validMax, DMAX_LO, DMAX_HI) : autoHi;
  if (hi < lo + MINIMUM_SPAN) {
    if (validMax != null && validMin == null) {
      lo = Math.max(DMIN_LO, hi - MINIMUM_SPAN);
    } else {
      hi = Math.min(DMAX_HI, Math.max(DMAX_LO, lo + MINIMUM_SPAN));
      lo = Math.min(lo, hi - MINIMUM_SPAN);
    }
  }
  const gamma = validGamma != null ? clamp(validGamma, GAMMA_LO, GAMMA_HI) : DEFAULT_GAMMA;
  return { dMin: lo, dMax: hi, gamma, curves: hasCurves ? curves : null };
}

/// Solves the Candidate D automatic linked-luminance `[dMin, dMax]` density window (`dMin >= 0`)
/// and 48-bin luminance net-density histogram directly from a frame's interior `DensityGrid`
/// (`negative-reading.js:densityGrid`) using the plan's pre-tabulated `densityWindowBase.baseDEq`.
/// Mirrors `ApproximateNegativeScan.DensityWindow.autoWindow` (`NegativeScanBalance.swift`).
export function solveAutoDensityWindow(grid, basePlan) {
  const dwBase = basePlan?.densityWindowBase;
  if (!grid?.cells || !dwBase || !Array.isArray(dwBase.baseDEq) || dwBase.baseDEq.length !== 195) {
    return null;
  }
  const { cells } = grid;
  const maxD = basePlan.balanceMaxD || 4.0;
  const isMono = !!basePlan.isMonochrome;
  const baseDEq = dwBase.baseDEq;
  const customUnmix = Array.isArray(basePlan.customUnmix) && basePlan.customUnmix.length === 9
    ? basePlan.customUnmix
    : null;
  const dyePeaks = Array.isArray(basePlan.dyePeaks) && basePlan.dyePeaks.length === 3
    ? basePlan.dyePeaks
    : [1, 1, 1];
  const scale = Number.isFinite(basePlan.unmixDensityScale) && basePlan.unmixDensityScale > 1e-6
    ? basePlan.unmixDensityScale
    : 1.0;
  const nonlinear = !!basePlan.useNonlinearSpectral;
  // Convert GPU `customUnmix` (which carries `dyePeaks / scale` when nonlinear) back to record units.
  let wMat = null;
  if (!isMono && customUnmix) {
    wMat = new Float64Array(9);
    for (let r = 0; r < 3; r++) {
      const k = nonlinear ? scale / (dyePeaks[r] || 1) : 1;
      wMat[r * 3 + 0] = customUnmix[r * 3 + 0] * k;
      wMat[r * 3 + 1] = customUnmix[r * 3 + 1] * k;
      wMat[r * 3 + 2] = customUnmix[r * 3 + 2] * k;
    }
  }

  const evalDEq = (r, read) => {
    const clamped = clamp(read, 0, maxD);
    const pos = (clamped / maxD) * 64.0;
    const i0 = Math.min(Math.floor(pos), 63);
    const frac = pos - i0;
    const off = r * 65 + i0;
    return baseDEq[off] * (1 - frac) + baseDEq[off + 1] * frac;
  };

  const samples = [];
  for (let i = 0; i < cells.length; i += 4) {
    const w = cells[i + 3];
    if (!(w >= 0.25)) continue;
    const r0 = cells[i], g0 = cells[i + 1], b0 = cells[i + 2];
    if (!(Number.isFinite(r0) && Number.isFinite(g0) && Number.isFinite(b0))) continue;
    let dLum;
    if (isMono) {
      dLum = Math.max(0, evalDEq(1, g0));
    } else {
      const u0 = wMat ? Math.max(0, wMat[0] * r0 + wMat[1] * g0 + wMat[2] * b0) : Math.max(0, r0);
      const u1 = wMat ? Math.max(0, wMat[3] * r0 + wMat[4] * g0 + wMat[5] * b0) : Math.max(0, g0);
      const u2 = wMat ? Math.max(0, wMat[6] * r0 + wMat[7] * g0 + wMat[8] * b0) : Math.max(0, b0);
      dLum = Math.max(0, 0.25 * evalDEq(0, u0) + 0.65 * evalDEq(1, u1) + 0.10 * evalDEq(2, u2));
    }
    if (Number.isFinite(dLum)) samples.push([dLum, w]);
  }
  if (samples.length < 8) return null;
  samples.sort((a, b) => a[0] - b[0]);
  let totalW = 0;
  for (let i = 0; i < samples.length; i++) totalW += samples[i][1];
  if (!(totalW > 1e-6)) return null;

  const pct = (q) => {
    const target = clamp(q, 0, 1) * totalW;
    let acc = 0;
    for (let i = 0; i < samples.length; i++) {
      const next = acc + samples[i][1];
      if (next >= target) {
        if (i === 0 || samples[i][1] <= 1e-6) return samples[i][0];
        const frac = clamp((target - acc) / samples[i][1], 0, 1);
        return samples[i - 1][0] + frac * (samples[i][0] - samples[i - 1][0]);
      }
      acc = next;
    }
    return samples[samples.length - 1][0];
  };

  const targetBlack = Number.isFinite(dwBase.targetBlack) ? dwBase.targetBlack : 0.16;
  const targetWhite = Number.isFinite(dwBase.targetWhite) ? dwBase.targetWhite : 1.25;
  const targetSpan = Math.max(0.30, targetWhite - targetBlack);

  const d01 = pct(0.01);
  const d25 = pct(0.25);
  const d50 = pct(0.50);
  const d75 = pct(0.75);
  const d90 = pct(0.90);
  const d99 = pct(0.99);

  const iqrMid = clamp(0.5 * (d25 + d75), d50 - 0.25 * targetSpan, d50 + 0.25 * targetSpan);
  const dKey = 0.70 * d50 + 0.30 * iqrMid;

  // 1. Black floor: strictly >= 0.00 D (max(auto_range_Dmin, 0)) so clear film base stays black.
  const dMinBlack = Math.max(0.0, d01 - 0.07 * targetSpan);

  // 2. Highlight ceiling: follow d99 + headroom while smoothly protecting backlit subject midtones.
  const dMaxHi = d99 + 0.04 * targetSpan;
  const tKey = clamp((dKey - (d01 + 0.08 * targetSpan)) / Math.max(0.20 * targetSpan, 1e-5), 0, 1);
  const keyAboveBase = tKey * tKey * (3 - 2 * tKey);
  const dMaxKey = Math.max(d90 + 0.06 * targetSpan, dKey + 0.54 * targetSpan);
  let dMax = dMaxHi > dMaxKey ? dMaxHi + keyAboveBase * (dMaxKey - dMaxHi) : dMaxHi;

  // 3. Minimum & maximum tonal span guards (calm black on blank frames, airy on high-key).
  const minSpan = 0.68 * targetSpan;
  const maxSpan = 1.25 * targetSpan;
  let dMin;
  if (dMax - dMinBlack < minSpan) {
    dMin = Math.max(0.0, dMax - minSpan);
    dMax = Math.max(dMax, dMin + minSpan);
  } else if (dMax - dMinBlack > maxSpan) {
    dMin = dMinBlack;
    dMax = dMin + maxSpan;
  } else {
    dMin = dMinBlack;
  }

  dMin = clamp(dMin, 0.0, DMIN_HI);
  dMax = clamp(dMax, Math.max(DMAX_LO, dMin + MINIMUM_SPAN), DMAX_HI);

  // Build normalized 48-bin density histogram matching `ApproximateNegativeScan.densityHistogramStats`.
  const maxSample = samples[samples.length - 1][0];
  const desiredMax = Math.max(d99 * 1.45, maxSample * 1.05);
  const histogramMaxD = clamp(Math.ceil(desiredMax * 2) * 0.5, 1.5, DMAX_HI);
  const counts = new Array(HISTOGRAM_BINS).fill(0);
  let peak = 0;
  for (let i = 0; i < samples.length; i++) {
    const pos = clamp(Math.floor((samples[i][0] / histogramMaxD) * HISTOGRAM_BINS), 0, HISTOGRAM_BINS - 1);
    counts[pos] += samples[i][1];
    if (counts[pos] > peak) peak = counts[pos];
  }
  const histogram = peak > 1e-6 ? counts.map((c) => c / peak) : counts;

  return { dMin, dMax, measuredDMin: d01, measuredDMax: d99, histogram, histogramMaxD };
}

/// Applies live densityWindow (Dmin/Dmax/Gamma/Curves), automatic Candidate D DensityWindow,
/// denoise overrides (including draft bypass), and live Lab-Digital-Ref-v2 exposure trim onto a
/// cached base `WebNegativeVogelRequest.Plan` in ~0.02 ms without invoking WASI Swift.
export function patchNegativeVogelPlan(basePlan, { edit, reading, suppressDenoise = false }) {
  if (!basePlan) return basePlan;
  const neg = edit?.negative || {};
  const dwBase = basePlan.densityWindowBase || null;

  // Resolve automatic and user density windows, then rebake 3x65 balance LUT if base tables exist.
  let balanceLut = basePlan.balanceLut;
  let printToneMode = basePlan.printToneMode;
  let diagnostics = basePlan.diagnostics || null;
  if (dwBase && Array.isArray(dwBase.baseBalanceLut) && dwBase.baseBalanceLut.length === 195) {
    const autoStats = reading?.grid ? solveAutoDensityWindow(reading.grid, basePlan) : null;
    const measuredDMax = autoStats?.measuredDMax ?? (
      Array.isArray(reading?.dense) && reading.dense.length >= 2 ? reading.dense[1] : null
    );
    const userDw = resolveDensityWindow(neg, measuredDMax, dwBase.fallbackWhite ?? dwBase.targetWhite);
    const autoMode = basePlan.autoPrintToneMode ?? basePlan.printToneMode ?? 0;
    const effectiveDw = userDw ?? (
      autoMode !== 0 && autoStats
        ? { dMin: autoStats.dMin, dMax: autoStats.dMax, gamma: DEFAULT_GAMMA, curves: null }
        : null
    );
    if (!effectiveDw) {
      const hasNonZero = dwBase.baseBalanceLut.some((v) => v !== 0);
      balanceLut = hasNonZero ? dwBase.baseBalanceLut : null;
      printToneMode = autoMode;
    } else {
      const dw = effectiveDw;
      const span = Math.max(dw.dMax - dw.dMin, MINIMUM_SPAN);
      const targetBlack = dwBase.targetBlack;
      const targetSpan = dwBase.targetWhite - targetBlack;
      const maxD = basePlan.balanceMaxD || 4.0;
      const gains = basePlan.gains || [1, 1, 1];
      const isMono = !!basePlan.isMonochrome;
      const topG = dwBase.topG || 1.0;
      const topC = dwBase.topC || [topG, topG, topG];
      const baseDEq = dwBase.baseDEq;
      const gToC = dwBase.gToC;
      const lutN = 129;
      const out = new Array(195);
      let anyNonZero = false;
      for (let r = 0; r < 3; r++) {
        const gainR = gains[r] ?? 1;
        const chCurve = !isMono && dw.curves ? dw.curves.channels[r] : null;
        const masterCurve = dw.curves ? dw.curves.master : null;
        const gToCOff = r * lutN;
        const topCR = topC[r] ?? topG;
        for (let s = 0; s < 65; s++) {
          const idx = r * 65 + s;
          const read = (maxD * s) / 64.0;
          const baseD = gainR * read;
          const dEq = baseDEq[idx];
          let u = shapeGamma((dEq - dw.dMin) / span, dw.gamma);
          if (masterCurve) u = evaluateToneCurve(masterCurve, u);
          if (chCurve) u = evaluateToneCurve(chCurve, u);
          const dEqOut = targetBlack + u * targetSpan;
          let dMapped;
          if (isMono || r === 1) {
            dMapped = clamp(dEqOut, 0, maxD);
          } else if (dEqOut <= 0) {
            dMapped = 0;
          } else if (dEqOut <= topG) {
            const pos = (dEqOut / topG) * (lutN - 1);
            const i0 = Math.min(Math.floor(pos), lutN - 2);
            const frac = pos - i0;
            const cVal = gToC[gToCOff + i0] * (1 - frac) + gToC[gToCOff + i0 + 1] * frac;
            dMapped = clamp(cVal, 0, maxD);
          } else {
            const cVal = topCR + (dEqOut - topG) * (topCR / topG);
            dMapped = clamp(cVal, 0, maxD);
          }
          const delta = dMapped - baseD;
          if (delta !== 0) anyNonZero = true;
          out[idx] = delta;
        }
      }
      balanceLut = anyNonZero ? out : null;
      printToneMode = autoMode !== 0 ? PRINT_TONE_FIXED : 0;
    }
    if (diagnostics || autoStats) {
      diagnostics = {
        ...(diagnostics || {}),
        ...(autoStats
          ? {
              measuredDMin: autoStats.measuredDMin,
              measuredDMax: autoStats.measuredDMax,
              autoDMin: autoStats.dMin,
              autoDMax: autoStats.dMax,
              densityHistogram: autoStats.histogram,
              densityHistogramMaxD: autoStats.histogramMaxD,
            }
          : diagnostics?.autoDMin != null
            ? { autoDMin: Math.max(0.0, Number(diagnostics.autoDMin)) }
            : {}),
        activeDMin: userDw ? userDw.dMin : null,
        activeDMax: userDw ? userDw.dMax : null,
        activeDGamma: userDw ? userDw.gamma : null,
      };
    }
  }

  // Live exposure trim on Stage 1 Lab-Grade Digital Reference v2 (default Vogel negative paper).
  let printUserTrimEV = basePlan.printUserTrimEV;
  if (basePlan.useLabDigitalRefV2) {
    const ev = Number.isFinite(edit?.params?.ev) ? edit.params.ev : 0;
    const printEv = Number.isFinite(edit?.profile?.printExposure)
      ? clamp(edit.profile.printExposure, -6, 6)
      : 0;
    const screenEv = Number.isFinite(edit?.profile?.screenExposure)
      ? edit.profile.screenExposure
      : 0;
    printUserTrimEV = clamp(ev + printEv + screenEv, -4, 4);
  }

  // Live denoise slots (zeroed during non-noise interactive drags for 120fps responsiveness).
  const chromaDenoise = suppressDenoise ? 0 : clamp(Number(neg.chromaDenoise ?? 0) || 0, 0, 1);
  const lumaDenoise = suppressDenoise ? 0 : clamp(Number(neg.lumaDenoise ?? 0) || 0, 0, 1);
  const denoiseDetail = clamp(Number(neg.denoiseDetail ?? 0.5), 0, 1);
  const denoiseSize = clamp(Number(neg.denoiseSize ?? 0.5), 0, 1);

  return {
    ...basePlan,
    balanceLut,
    printToneMode,
    printUserTrimEV,
    chromaDenoise,
    lumaDenoise,
    denoiseDetail,
    denoiseSize,
    ...(diagnostics ? { diagnostics } : {}),
  };
}
