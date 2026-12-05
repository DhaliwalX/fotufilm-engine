// Vogel WebGPU film simulation developer (100% WebGPU Core Baseline, requiredFeatures: []).
// Runs the compiled Slang WGSL compute and fused fragment shaders directly on the browser GPU
// using the resolved 64-profile catalog (`vogel/catalog.json`).
//
// Strict no-fallback contract: when Vogel WebGPU is selected, missing WebGPU support, device loss,
// shader/validation/OOM errors, or unsupported media throw explicit Errors rather than silently
// falling back to Halide WASM or CPU.

import { assetUrl, decodeRGBA } from "./engine.js";
import { whiteBalanceGains, packedGrade } from "./color-controls.js";

const LN10 = Math.LN10;
const LOG10_2 = Math.LOG10E * Math.LN2;
const SPECTRAL_BANDS = 81;

const COMPUTE_SHADERS = [
  ["build_exposure_lut", "buildExposureLUT"],
  ["build_film_to_receiver_lut", "buildFilmToReceiverLUT"],
  ["build_print_to_xyz_lut", "buildPrintToXYZLUT"],
  ["upstream_expose", "upstreamExpose"],
  ["pyramid_downsample", "pyramidDownsample"],
  ["separable_blur_h16", "separableBlurH16"],
  ["separable_blur_v16", "separableBlurV16"],
  ["develop_pre_dir", "developPreDir"],
  ["develop_finalize_u16", "developFinalizeU16"],
  ["develop_finalize_mono_r32f", "developFinalizeMonoR32F"],
];

const FRAGMENT_SHADERS = [
  ["fused_digital_frag", "fusedDigitalFrag"],
  ["fused_digital_mono_frag", "fusedDigitalMonoFrag"],
  ["fused_direct_view_frag", "fusedDirectViewFrag"],
  ["fused_direct_view_mono_frag", "fusedDirectViewMonoFrag"],
  ["fused_print_display_frag", "fusedPrintDisplayFrag"],
  ["fused_print_display_mono_frag", "fusedPrintDisplayMonoFrag"],
];

const CINE_NEGATIVES = new Set([
  "vision500t",
  "vision250d",
  "eterna500",
  "eternavivid500",
  "reala500d",
  "f64d",
  "verita200d",
  "cinestill800t",
  "cinestill400d",
]);

const FORMAT_GAUGES = {
  super8: [5.79, 4.01],
  "16mm": [12.5, 7.4],
  super35: [24.9, 18.7],
  "35mm": [36.0, 24.0],
  "120": [56.0, 56.0],
  "4x5": [120.0, 95.0],
  instaxmini: [62.0, 46.0],
  instaxsquare: [62.0, 62.0],
  instaxwide: [99.0, 62.0],
};

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

function clampCeil(v, lo, hi) {
  if (!Number.isFinite(v)) return lo;
  return clamp(Math.ceil(v), lo, hi);
}

// IEEE-754 float16 -> float32 decode for 16-bit WebGPU readback.
function float16ToFloat32(h) {
  const s = (h & 0x8000) >> 15;
  const e = (h & 0x7c00) >> 10;
  const f = h & 0x03ff;
  if (e === 0) return (s ? -1 : 1) * Math.pow(2, -14) * (f / 1024);
  if (e === 31) return f ? NaN : (s ? -Infinity : Infinity);
  return (s ? -1 : 1) * Math.pow(2, e - 15) * (1 + f / 1024);
}

// Bradford chromatic adaptation matrix (srcWhite XYZ -> dstWhite XYZ), row-major 3x3.
function bradfordMatrix(srcW, dstW) {
  const M = [
    0.8951, 0.2664, -0.1614,
    -0.7502, 1.7135, 0.0367,
    0.0389, -0.0685, 1.0296,
  ];
  const Mi = [
    0.9869929, -0.1470543, 0.1599627,
    0.4323053, 0.5183603, 0.0492912,
    -0.0085287, 0.0400428, 0.9684867,
  ];
  const mul3 = (A, v) => [
    A[0] * v[0] + A[1] * v[1] + A[2] * v[2],
    A[3] * v[0] + A[4] * v[1] + A[5] * v[2],
    A[6] * v[0] + A[7] * v[1] + A[8] * v[2],
  ];
  const sCone = mul3(M, srcW);
  const dCone = mul3(M, dstW);
  const scale = [
    dCone[0] / Math.max(sCone[0], 1e-9),
    dCone[1] / Math.max(sCone[1], 1e-9),
    dCone[2] / Math.max(sCone[2], 1e-9),
  ];
  const cols = [
    [1, 0, 0],
    [0, 1, 0],
    [0, 0, 1],
  ].map((e) => {
    const c = mul3(M, e);
    return mul3(Mi, [c[0] * scale[0], c[1] * scale[1], c[2] * scale[2]]);
  });
  return [
    [cols[0][0], cols[1][0], cols[2][0], 0],
    [cols[0][1], cols[1][1], cols[2][1], 0],
    [cols[0][2], cols[1][2], cols[2][2], 0],
  ];
}

function xyzToRec2020(xyz) {
  return [
    1.716651188 * xyz[0] - 0.3556707838 * xyz[1] - 0.2533662814 * xyz[2],
    -0.6666843518 * xyz[0] + 1.6164812366 * xyz[1] + 0.0157685458 * xyz[2],
    0.0176398574 * xyz[0] - 0.0427706133 * xyz[1] + 0.9421031212 * xyz[2],
  ];
}

function linearToSrgb(v) {
  const c = clamp(v, 0, 1);
  return c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
}

function planckianSpectrum(kelvin) {
  const T = clamp(Number.isFinite(kelvin) && kelvin > 0 ? kelvin : 3200, 1000, 25000);
  const c2 = 1.438776877e-2;
  const raw = new Float32Array(SPECTRAL_BANDS);
  for (let i = 0; i < SPECTRAL_BANDS; i++) {
    const wl = (380 + 5 * i) * 1e-9;
    raw[i] = Math.pow(wl, -5) / Math.max(Math.exp(c2 / (wl * T)) - 1, 1e-30);
  }
  const ref = raw[36] > 1e-30 ? raw[36] : 1; // 560 nm
  for (let i = 0; i < SPECTRAL_BANDS; i++) raw[i] /= ref;
  return raw;
}

function lensFilterGains(filters, metering) {
  if (!Array.isArray(filters) || filters.length === 0) return [1, 1, 1];
  const table = {
    w85b: [0.88, 0.56, 0.28],
    w85: [0.89, 0.60, 0.33],
    w81a: [0.90, 0.80, 0.67],
    w81b: [0.90, 0.76, 0.60],
    w80a: [0.17, 0.32, 0.56],
    w80b: [0.24, 0.40, 0.62],
    w82a: [0.72, 0.82, 0.90],
    w25: [0.86, 0.03, 0.005],
    w21: [0.88, 0.25, 0.01],
    w15: [0.90, 0.68, 0.03],
    w8: [0.90, 0.84, 0.12],
    w11: [0.35, 0.68, 0.22],
    fld: [0.78, 0.48, 0.82],
    nd03: [0.5, 0.5, 0.5],
    nd06: [0.25, 0.25, 0.25],
    nd09: [0.125, 0.125, 0.125],
    cc20m: [0.88, 0.63, 0.88],
    cc20g: [0.63, 0.88, 0.63],
  };
  const g = [1, 1, 1];
  let applied = false;
  for (const item of filters) {
    const id = typeof item === "string" ? item : item?.id;
    const f = id && table[id];
    if (f) {
      g[0] *= f[0];
      g[1] *= f[1];
      g[2] *= f[2];
      applied = true;
    }
  }
  if (!applied) return [1, 1, 1];
  let comp = 1;
  if (metering === "throughTheLens" || metering === 2) {
    comp = 1 / Math.max(0.2627 * g[0] + 0.6780 * g[1] + 0.0593 * g[2], 1e-4);
  } else if (metering === "filmSpeed" || metering === 3) {
    comp = 1 / Math.max(g[1], 1e-4);
  }
  return [g[0] * comp, g[1] * comp, g[2] * comp];
}

function writeOutputGrade(dvU, dvF, byteOffset, controls, labContrastDelta = 0, labSatDelta = 0) {
  const base = byteOffset / 4;

  // Normalize optional nested controls.grade object into flat keys expected by packedGrade().
  let gradeSrc = controls;
  if (controls.grade && typeof controls.grade === "object") {
    const g = controls.grade;
    gradeSrc = {
      ...controls,
      gradeShadowsWarmth: controls.gradeShadowsWarmth ?? g.shadows?.balanceX ?? 0,
      gradeShadowsTint: controls.gradeShadowsTint ?? g.shadows?.balanceY ?? 0,
      gradeShadowsLevel: controls.gradeShadowsLevel ?? g.shadows?.level ?? 0,
      gradeMidtonesWarmth: controls.gradeMidtonesWarmth ?? g.midtones?.balanceX ?? 0,
      gradeMidtonesTint: controls.gradeMidtonesTint ?? g.midtones?.balanceY ?? 0,
      gradeMidtonesLevel: controls.gradeMidtonesLevel ?? g.midtones?.level ?? 0,
      gradeHighlightsWarmth: controls.gradeHighlightsWarmth ?? g.highlights?.balanceX ?? 0,
      gradeHighlightsTint: controls.gradeHighlightsTint ?? g.highlights?.balanceY ?? 0,
      gradeHighlightsLevel: controls.gradeHighlightsLevel ?? g.highlights?.level ?? 0,
      blackPoint: controls.blackPoint ?? g.blackPoint ?? 0,
      whitePoint: controls.whitePoint ?? g.whitePoint ?? 1,
    };
  }
  const pg = packedGrade(gradeSrc); // [liftR,G,B, gainR,G,B, invGammaR,G,B]
  const hasColorGrade =
    Math.abs(pg[0]) > 1e-5 || Math.abs(pg[1]) > 1e-5 || Math.abs(pg[2]) > 1e-5 ||
    Math.abs(pg[3] - 1) > 1e-5 || Math.abs(pg[4] - 1) > 1e-5 || Math.abs(pg[5] - 1) > 1e-5 ||
    Math.abs(pg[6] - 1) > 1e-5 || Math.abs(pg[7] - 1) > 1e-5 || Math.abs(pg[8] - 1) > 1e-5;
  const gradeMode = hasColorGrade
    ? (controls.gradeSpace === true || controls.gradeSpace === "encoded" ? 2.0 : 1.0)
    : 0.0;

  // W14: Highlights, shadows, saturation, and vibrance shape the scene in UpstreamExpose
  // BEFORE film exposure. Post-print OutputGrade carries ColorGrade and Lab Scan look only.
  const effSat = labSatDelta;
  const enabled =
    hasColorGrade ||
    Math.abs(labContrastDelta) > 1e-4 ||
    Math.abs(effSat) > 1e-4;

  dvU[base + 0] = enabled ? 1 : 0;
  dvF[base + 1] = 0.0; // exposure_ev
  dvF[base + 2] = labContrastDelta;
  dvF[base + 3] = 0.0; // highlights (applied pre-emulsion in UpstreamExpose)
  dvF[base + 4] = 0.0; // shadows (applied pre-emulsion in UpstreamExpose)
  dvF[base + 5] = 0.0; // whites
  dvF[base + 6] = 0.0; // blacks
  dvF[base + 7] = 0.0; // temperature
  dvF[base + 8] = 0.0; // tint
  dvF[base + 9] = effSat;
  dvF[base + 10] = 0.0; // vibrance (applied pre-emulsion in UpstreamExpose)
  dvF[base + 11] = 0.0;
  // lift_rgb (base + 12..15), gamma_rgb (base + 16..19), gain_rgb (base + 20..23)
  if (hasColorGrade) {
    dvF[base + 12] = pg[0]; dvF[base + 13] = pg[1]; dvF[base + 14] = pg[2]; dvF[base + 15] = gradeMode;
    dvF[base + 16] = pg[6]; dvF[base + 17] = pg[7]; dvF[base + 18] = pg[8]; dvF[base + 19] = 0.0;
    dvF[base + 20] = pg[3]; dvF[base + 21] = pg[4]; dvF[base + 22] = pg[5]; dvF[base + 23] = 0.0;
  }
  // tone_curve_knots at base + 24: [0.25, 0.5, 0.75, 0]
  dvF[base + 24] = 0.25;
  dvF[base + 25] = 0.50;
  dvF[base + 26] = 0.75;
  dvF[base + 27] = 0.0;
  // identity color mixer at base + 28, 32, 36
  dvF[base + 28] = 1.0;
  dvF[base + 33] = 1.0;
  dvF[base + 38] = 1.0;
}

function writeDisplayParams(dvU, dvF, byteOffset, { gamutMode, transferMode, ditherBits, originX, originY }) {
  const base = byteOffset / 4;
  dvU[base + 0] = gamutMode;
  dvU[base + 1] = transferMode;
  dvU[base + 2] = ditherBits;
  dvF[base + 3] = 1.0;
  dvU[base + 4] = originX;
  dvU[base + 5] = originY;
}

function buildHdCurveFloat4(hd256) {
  const data = new Float32Array(256 * 4);
  for (let i = 0; i < 256; i++) {
    data[i * 4 + 0] = hd256[0][i];
    data[i * 4 + 1] = hd256[1][i];
    data[i * 4 + 2] = hd256[2][i];
    data[i * 4 + 3] = 0.0;
  }
  return data;
}

function buildEffectiveHdCurveFloat4(stock, { pushStops = 0, curveShift = [0, 0, 0], curveFog = [0, 0, 0], printCorrection = 0 }) {
  const isMono = !!stock.is_mono;
  const lo = stock.hd_logh_min;
  const hi = stock.hd_logh_max;
  const pushGamma = Math.pow(2, clamp(pushStops, -2, 3) * 0.14);
  const pushSpeedLogH = clamp(pushStops, -2, 3) * 0.16 * LOG10_2;
  const evalCh = (c, lh) => {
    const ch = isMono ? 0 : c;
    const raw = evalHdCurve(stock, ch, lh - curveShift[ch] + pushSpeedLogH);
    const d0 = evalHdCurve(stock, ch, lo);
    const pushed = pushStops !== 0 ? d0 + (raw - d0) * pushGamma : raw;
    return pushed + curveFog[ch];
  };

  const slopeScale = [1, 1, 1];
  const dMid = [0, 0, 0];
  const dMinFloor = [0, 0, 0];
  const dMaxCeil = [0, 0, 0];
  const pc = clamp(printCorrection, 0, 1);
  if (!isMono && pc > 1e-4) {
    const slope = [0, 0, 0];
    for (let c = 0; c < 3; c++) {
      dMid[c] = evalCh(c, 0);
      const dLo = evalCh(c, lo);
      const dHi = evalCh(c, hi);
      // E1: Polarity-agnostic bounds so slide film (decreasing D) is never pinned to Dmax.
      dMinFloor[c] = Math.min(dLo, dHi);
      dMaxCeil[c] = Math.max(dLo, dHi);
      slope[c] = (evalCh(c, 0.30103) - evalCh(c, -0.30103)) / 0.60206;
    }
    if (Math.abs(slope[1]) > 0.05) {
      for (const c of [0, 2]) {
        if (Math.abs(slope[c]) > 0.05 && slope[c] * slope[1] > 0) {
          const ratio = clamp(slope[1] / slope[c], 0.5, 2.0);
          slopeScale[c] = 1.0 + pc * (ratio - 1.0);
        }
      }
    }
  }

  const data = new Float32Array(256 * 4);
  for (let i = 0; i < 256; i++) {
    const lh = lo + (hi - lo) * (i / 255);
    const d = [evalCh(0, lh), evalCh(1, lh), evalCh(2, lh)];
    if (!isMono && pc > 1e-4) {
      for (const c of [0, 2]) {
        d[c] = clamp(dMid[c] + slopeScale[c] * (d[c] - dMid[c]), dMinFloor[c], dMaxCeil[c]);
      }
    }
    data[i * 4 + 0] = d[0];
    data[i * 4 + 1] = d[1];
    data[i * 4 + 2] = d[2];
    data[i * 4 + 3] = 0.0;
  }
  return data;
}

function invert3x3(A) {
  const det =
    A[0][0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1]) -
    A[0][1] * (A[1][0] * A[2][2] - A[1][2] * A[2][0]) +
    A[0][2] * (A[1][0] * A[2][1] - A[1][1] * A[2][0]);
  if (Math.abs(det) < 1e-14) return null;
  const invD = 1.0 / det;
  return [
    [
      (A[1][1] * A[2][2] - A[1][2] * A[2][1]) * invD,
      -(A[0][1] * A[2][2] - A[0][2] * A[2][1]) * invD,
      (A[0][1] * A[1][2] - A[0][2] * A[1][1]) * invD,
    ],
    [
      -(A[1][0] * A[2][2] - A[1][2] * A[2][0]) * invD,
      (A[0][0] * A[2][2] - A[0][2] * A[2][0]) * invD,
      -(A[0][0] * A[1][2] - A[0][2] * A[1][0]) * invD,
    ],
    [
      (A[1][0] * A[2][1] - A[1][1] * A[2][0]) * invD,
      -(A[0][0] * A[2][1] - A[0][1] * A[2][0]) * invD,
      (A[0][0] * A[1][1] - A[0][1] * A[1][0]) * invD,
    ],
  ];
}

// W19: Base-aware ISO Status-A spectral unmixer matching C++ BaseAwareDyeUnmixer.
function makeStatusAUnmixer(mat, statusA) {
  const baseW = [new Float64Array(SPECTRAL_BANDS), new Float64Array(SPECTRAL_BANDS), new Float64Array(SPECTRAL_BANDS)];
  const baseSum = [0, 0, 0];
  for (let w = 0; w < SPECTRAL_BANDS; w++) {
    const baseT = Math.exp(-mat.base_mask[w] * LN10);
    for (let c = 0; c < 3; c++) {
      const wt = statusA[c][w] * baseT;
      baseW[c][w] = wt;
      baseSum[c] += wt;
    }
  }
  const baseD = [
    -Math.log10(Math.max(baseSum[0], 1e-30)),
    -Math.log10(Math.max(baseSum[1], 1e-30)),
    -Math.log10(Math.max(baseSum[2], 1e-30)),
  ];
  const d0 = mat.unit_dyes[0];
  const d1 = mat.unit_dyes[1];
  const d2 = mat.unit_dyes[2];

  const forwardNet = (a) => {
    let s0 = 0, s1 = 0, s2 = 0;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      const t = Math.exp(-(a[0] * d0[w] + a[1] * d1[w] + a[2] * d2[w]) * LN10);
      s0 += baseW[0][w] * t;
      s1 += baseW[1][w] * t;
      s2 += baseW[2][w] * t;
    }
    return [
      -Math.log10(Math.max(s0, 1e-30)) - baseD[0],
      -Math.log10(Math.max(s1, 1e-30)) - baseD[1],
      -Math.log10(Math.max(s2, 1e-30)) - baseD[2],
    ];
  };

  const unmixNet = (target, init) => {
    const a = init ? [Math.max(0, init[0]), Math.max(0, init[1]), Math.max(0, init[2])]
                   : [Math.max(0, target[0]), Math.max(0, target[1]), Math.max(0, target[2])];
    const J = [[0, 0, 0], [0, 0, 0], [0, 0, 0]];
    for (let it = 0; it < 18; it++) {
      let s0 = 0, s1 = 0, s2 = 0;
      let j00 = 0, j01 = 0, j02 = 0;
      let j10 = 0, j11 = 0, j12 = 0;
      let j20 = 0, j21 = 0, j22 = 0;
      for (let w = 0; w < SPECTRAL_BANDS; w++) {
        const y0 = d0[w], y1 = d1[w], y2 = d2[w];
        const t = Math.exp(-(a[0] * y0 + a[1] * y1 + a[2] * y2) * LN10);
        const w0 = baseW[0][w] * t;
        const w1 = baseW[1][w] * t;
        const w2 = baseW[2][w] * t;
        s0 += w0; s1 += w1; s2 += w2;
        j00 += w0 * y0; j01 += w0 * y1; j02 += w0 * y2;
        j10 += w1 * y0; j11 += w1 * y1; j12 += w1 * y2;
        j20 += w2 * y0; j21 += w2 * y1; j22 += w2 * y2;
      }
      const f0 = -Math.log10(Math.max(s0, 1e-30)) - baseD[0];
      const f1 = -Math.log10(Math.max(s1, 1e-30)) - baseD[1];
      const f2 = -Math.log10(Math.max(s2, 1e-30)) - baseD[2];
      const r0 = f0 - target[0];
      const r1 = f1 - target[1];
      const r2 = f2 - target[2];
      const err = Math.max(Math.abs(r0), Math.abs(r1), Math.abs(r2));
      if (err < 1e-6) break;

      const is0 = 1.0 / Math.max(s0, 1e-30);
      const is1 = 1.0 / Math.max(s1, 1e-30);
      const is2 = 1.0 / Math.max(s2, 1e-30);
      J[0][0] = j00 * is0; J[0][1] = j01 * is0; J[0][2] = j02 * is0;
      J[1][0] = j10 * is1; J[1][1] = j11 * is1; J[1][2] = j12 * is1;
      J[2][0] = j20 * is2; J[2][1] = j21 * is2; J[2][2] = j22 * is2;

      // Damped Gauss-Newton (JTJ + lambda*I) step with non-negative projection.
      const H = [[0, 0, 0], [0, 0, 0], [0, 0, 0]];
      const g = [0, 0, 0];
      for (let r = 0; r < 3; r++) {
        g[r] = J[0][r] * r0 + J[1][r] * r1 + J[2][r] * r2;
        for (let c = 0; c < 3; c++) {
          H[r][c] = J[0][r] * J[0][c] + J[1][r] * J[1][c] + J[2][r] * J[2][c] + (r === c ? 1e-6 : 0);
        }
      }
      const invH = invert3x3(H);
      if (!invH) break;
      const dx0 = invH[0][0] * g[0] + invH[0][1] * g[1] + invH[0][2] * g[2];
      const dx1 = invH[1][0] * g[0] + invH[1][1] * g[1] + invH[1][2] * g[2];
      const dx2 = invH[2][0] * g[0] + invH[2][1] * g[1] + invH[2][2] * g[2];

      let step = 1.0;
      const curCost = r0 * r0 + r1 * r1 + r2 * r2;
      let accepted = false;
      for (let ls = 0; ls < 6; ls++) {
        const c0 = Math.max(0, a[0] - step * dx0);
        const c1 = Math.max(0, a[1] - step * dx1);
        const c2 = Math.max(0, a[2] - step * dx2);
        const fc = forwardNet([c0, c1, c2]);
        const e0 = fc[0] - target[0], e1 = fc[1] - target[1], e2 = fc[2] - target[2];
        if (e0 * e0 + e1 * e1 + e2 * e2 < curCost - 1e-12) {
          a[0] = c0; a[1] = c1; a[2] = c2;
          accepted = true;
          break;
        }
        step *= 0.5;
      }
      if (!accepted) break;
    }
    return a;
  };

  return { forwardNet, unmixNet };
}

// W19 + E3: Exact RA-4 / reflection paper neutral 18% timing solver (matching optical_print.cpp).
function computeSourceToRa4Timing(stock, paper, enlargerLamp, viewLamp, callierBlend, sh) {
  const evalPaperXYZ = (d) => {
    let X = 0, Y = 0, Z = 0, Yw = 0;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      const D =
        paper.base_mask[w] +
        d[0] * paper.unit_dyes[0][w] +
        d[1] * paper.unit_dyes[1][w] +
        d[2] * paper.unit_dyes[2][w];
      const R = Math.exp(-D * LN10);
      const L = viewLamp[w];
      X += L * R * sh.cie_x[w];
      Y += L * R * sh.cie_y[w];
      Z += L * R * sh.cie_z[w];
      Yw += L * sh.cie_y[w];
    }
    const inv = 1.0 / Math.max(Yw, 1e-12);
    return [X * inv, Y * inv, Z * inv];
  };

  let Xn = 0, Yn = 0, Zn = 0;
  for (let w = 0; w < SPECTRAL_BANDS; w++) {
    Xn += viewLamp[w] * sh.cie_x[w];
    Yn += viewLamp[w] * sh.cie_y[w];
    Zn += viewLamp[w] * sh.cie_z[w];
  }
  const invYn = 1.0 / Math.max(Yn, 1e-12);
  const targetXYZ = [0.18 * Xn * invYn, 0.18, 0.18 * Zn * invYn];

  const dPaper = [0.65, 0.65, 0.65];
  for (let it = 0; it < 20; it++) {
    const f = evalPaperXYZ(dPaper);
    const r = [
      Math.log(Math.max(f[0], 1e-9)) - Math.log(Math.max(targetXYZ[0], 1e-9)),
      Math.log(Math.max(f[1], 1e-9)) - Math.log(Math.max(targetXYZ[1], 1e-9)),
      Math.log(Math.max(f[2], 1e-9)) - Math.log(Math.max(targetXYZ[2], 1e-9)),
    ];
    if (Math.max(Math.abs(r[0]), Math.abs(r[1]), Math.abs(r[2])) < 1e-7) break;
    const J = [[0, 0, 0], [0, 0, 0], [0, 0, 0]];
    const eps = 1e-4;
    for (let k = 0; k < 3; k++) {
      const dp = [dPaper[0], dPaper[1], dPaper[2]];
      dp[k] += eps;
      const fp = evalPaperXYZ(dp);
      for (let c = 0; c < 3; c++) {
        J[c][k] = (Math.log(Math.max(fp[c], 1e-9)) - Math.log(Math.max(f[c], 1e-9))) / eps;
      }
    }
    const inv = invert3x3(J);
    if (!inv) break;
    for (let k = 0; k < 3; k++) {
      const step = inv[k][0] * r[0] + inv[k][1] * r[1] + inv[k][2] * r[2];
      dPaper[k] = clamp(dPaper[k] - step, 0.05, Math.max(paper.d_max[k] - 0.05, 0.1));
    }
  }

  let targetCurveD = dPaper;
  if (paper.curves_are_status_a) {
    const unmixer = makeStatusAUnmixer(paper, sh.status_a);
    targetCurveD = unmixer.forwardNet(dPaper);
  }

  const srcRaw = computeSourceToPrintTiming(stock, paper.sens, enlargerLamp, callierBlend);
  const offset = [0, 0, 0];
  let midLogHSum = 0;
  for (let c = 0; c < 3; c++) {
    let lo = paper.hd_logh_min;
    let hi = paper.hd_logh_max;
    const increasing = paper.hd_256[c][255] >= paper.hd_256[c][0];
    for (let it = 0; it < 36; it++) {
      const m = 0.5 * (lo + hi);
      const less = evalHdCurve(paper, c, m) < targetCurveD[c];
      if (increasing ? less : !less) lo = m;
      else hi = m;
    }
    const targetLogH = 0.5 * (lo + hi);
    midLogHSum += targetLogH;
    // srcRaw[c] = -log10(e), so adding targetLogH + srcRaw[c] places source mid-grey at targetLogH!
    offset[c] = targetLogH + srcRaw[c];
  }
  return { offset, paperMidLogH: midLogHSum / 3.0 };
}

function computeSourceToPrintTiming(stock, printSens, lamp, callierBlend = 0) {
  const d = stock.midgrey_d || [0.5, 0.5, 0.5];
  const isMono = !!stock.is_mono;
  const q = stock.callier_q || [1, 1, 1, 1];
  const out = [0, 0, 0];
  for (let c = 0; c < 3; c++) {
    let e = 0;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      let D = stock.base_mask[w];
      if (isMono) {
        const q0 = 1 + callierBlend * (q[0] - 1);
        D += q0 * d[0] * stock.unit_dyes[0][w];
      } else {
        const q0 = 1 + callierBlend * (q[0] - 1);
        const q1 = 1 + callierBlend * (q[1] - 1);
        const q2 = 1 + callierBlend * (q[2] - 1);
        D +=
          q0 * d[0] * stock.unit_dyes[0][w] +
          q1 * d[1] * stock.unit_dyes[1][w] +
          q2 * d[2] * stock.unit_dyes[2][w];
      }
      e += lamp[w] * Math.exp(-D * LN10) * printSens[c][w];
    }
    out[c] = -Math.log10(Math.max(e, 1e-12));
  }
  return out;
}

function computeSilverRecvAttn(stock, recvSens, lamp) {
  const out = [0, 0, 0];
  if (stock.is_mono) return out;
  const d = stock.midgrey_d || [0.5, 0.5, 0.5];
  const silverDye = stock.unit_dyes[3];
  for (let c = 0; c < 3; c++) {
    let e0 = 0;
    let e1 = 0;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      const D0 =
        stock.base_mask[w] +
        d[0] * stock.unit_dyes[0][w] +
        d[1] * stock.unit_dyes[1][w] +
        d[2] * stock.unit_dyes[2][w];
      const base = lamp[w] * Math.exp(-D0 * LN10) * recvSens[c][w];
      e0 += base;
      e1 += base * Math.exp(-silverDye[w] * LN10);
    }
    out[c] = e0 > 1e-12 && e1 > 1e-12 ? Math.log10(e0 / e1) : 1.0;
  }
  return out;
}

function evalHdCurve(stock, channel, logH) {
  const table = stock.hd_256[channel];
  const lo = stock.hd_logh_min;
  const hi = stock.hd_logh_max;
  const u = clamp((logH - lo) / Math.max(hi - lo, 1e-4), 0, 1) * 255;
  const i0 = Math.min(Math.floor(u), 254);
  const f = u - i0;
  return table[i0] * (1 - f) + table[i0 + 1] * f;
}

function evalDigitalReceiverLogH(stock, density, recvSens, lamp) {
  const out = [0, 0, 0];
  const isMono = !!stock.is_mono;
  for (let c = 0; c < 3; c++) {
    let e = 0;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      let D = stock.base_mask[w];
      if (isMono) {
        D += density[0] * stock.unit_dyes[0][w];
      } else {
        D +=
          density[0] * stock.unit_dyes[0][w] +
          density[1] * stock.unit_dyes[1][w] +
          density[2] * stock.unit_dyes[2][w];
      }
      e += lamp[w] * Math.exp(-D * LN10) * recvSens[c][w];
    }
    out[c] = Math.log10(Math.max(e, 1e-12));
  }
  return out;
}

function quantileOf(sorted, q) {
  if (!sorted.length) return 0;
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.floor(q * (sorted.length - 1))));
  return sorted[idx];
}

// Fast strided scene-to-density meter (~4096 samples) for Digital Reference Auto Levels in WebGPU,
// matching C++ solveDigitalAutoLevels / solvePositiveAutoLevelsEV.
function meterDigitalAutoLevels(sceneF32, width, height, stock, sh, exposureEv, wb, validRect = null) {
  const x0 = validRect ? clamp(Math.round(validRect[0]), 0, width) : 0;
  const y0 = validRect ? clamp(Math.round(validRect[1]), 0, height) : 0;
  const x1 = validRect ? clamp(Math.round(validRect[2]), x0, width) : width;
  const y1 = validRect ? clamp(Math.round(validRect[3]), y0, height) : height;
  const rw = x1 - x0;
  const rh = y1 - y0;
  const total = rw * rh;
  if (total === 0) return { shift: [0, 0, 0], positiveLiftEv: 0 };
  const stride = Math.max(1, Math.floor(total / 4096));
  const evGain = Math.pow(2, exposureEv);
  const isMono = !!stock.is_mono;
  const isPos = stock.polarity === 1;

  const d0 = [];
  const d1 = [];
  const d2 = [];
  for (let p = 0; p < total; p += stride) {
    const px = x0 + (p % rw);
    const py = y0 + Math.floor(p / rw);
    const i = (py * width + px) * 4;
    const r = Math.max(sceneF32[i + 0] * evGain * wb[0], 0);
    const g = Math.max(sceneF32[i + 1] * evGain * wb[1], 0);
    const b = Math.max(sceneF32[i + 2] * evGain * wb[2], 0);
    if (isMono) {
      const lum = 0.2627 * r + 0.6780 * g + 0.0593 * b;
      const logH = Math.log10(Math.max(lum / 0.18, 1e-6));
      d0.push(evalHdCurve(stock, 0, logH));
    } else {
      d0.push(evalHdCurve(stock, 0, Math.log10(Math.max(r / 0.18, 1e-6))));
      d1.push(evalHdCurve(stock, 1, Math.log10(Math.max(g / 0.18, 1e-6))));
      d2.push(evalHdCurve(stock, 2, Math.log10(Math.max(b / 0.18, 1e-6))));
    }
  }
  d0.sort((a, b) => a - b);
  if (!isMono) {
    d1.sort((a, b) => a - b);
    d2.sort((a, b) => a - b);
  }

  if (isPos) {
    const p01 = isMono ? quantileOf(d0, 0.01) : quantileOf(d1, 0.01);
    return { shift: [0, 0, 0], positiveLiftEv: clamp(Math.max(p01, 0) / LOG10_2, 0, 3.0) };
  }

  const recvSens = sh.status_m;
  const lamp = sh.d65;
  const anchorLH = stock.digital_anchor_log_h;
  const baseLH = evalDigitalReceiverLogH(stock, [0, 0, 0], recvSens, lamp);
  const ch = isMono ? 0 : 1;
  const baseG = Math.max(baseLH[ch] - anchorLH[ch], 0.05);
  const scale = 0.73 / baseG;
  const stopLev = scale * clamp(stock.digital_gamma || 0.65, 0.25, 3.0) * LOG10_2;

  const medD = isMono
    ? [quantileOf(d0, 0.5), quantileOf(d0, 0.5), quantileOf(d0, 0.5)]
    : [quantileOf(d0, 0.5), quantileOf(d1, 0.5), quantileOf(d2, 0.5)];
  const hiD = isMono
    ? [quantileOf(d0, 0.99), quantileOf(d0, 0.99), quantileOf(d0, 0.99)]
    : [quantileOf(d0, 0.99), quantileOf(d1, 0.99), quantileOf(d2, 0.99)];

  const medLH = evalDigitalReceiverLogH(stock, medD, recvSens, lamp);
  const hiLH = evalDigitalReceiverLogH(stock, hiD, recvSens, lamp);
  const medLev = scale * (medLH[ch] - anchorLH[ch]);
  const hiLev = scale * (hiLH[ch] - anchorLH[ch]);
  const whiteLev = clamp(hiLev, medLev - 3.5 * stopLev, medLev - 2.5 * stopLev);
  const gradedWhiteRead = ((0.02 - 0.46) * 0.73) / 0.54;
  const retimeShift = clamp(gradedWhiteRead - whiteLev, -2.5 * stopLev, 4.0 * stopLev);

  if (isMono) {
    return { shift: [retimeShift, retimeShift, retimeShift], positiveLiftEv: 0 };
  }
  const castR = clamp(scale * ((medLH[0] - anchorLH[0]) - (medLH[1] - anchorLH[1])), -2 * stopLev, 2 * stopLev);
  const castB = clamp(scale * ((medLH[2] - anchorLH[2]) - (medLH[1] - anchorLH[1])), -2 * stopLev, 2 * stopLev);
  return {
    shift: [retimeShift - 0.5 * castR, retimeShift, retimeShift - 0.5 * castB],
    positiveLiftEv: 0,
  };
}

function resolveDigitalStyleCode(mediumId, digitalReference) {
  if (mediumId === "cineon-log") return 4;
  if (mediumId === "lab-scan") return 3;
  if (mediumId === "telecine") return 2;
  if (digitalReference === "reference-exposure") return 1;
  if (digitalReference === "graded-print") return 2;
  return 3; // auto-levels default
}

export class VogelWebGpuDeveloper {
  constructor(device, adapterInfo, catalog) {
    this.backend = "vogel-webgpu";
    this.backendName = adapterInfo ? `Vogel/WebGPU (${adapterInfo})` : "Vogel/WebGPU";
    this.device = device;
    this.catalog = catalog;
    this.modules = new Map();
    this.computePipelines = new Map();
    this.renderPipelines = new Map();
    this.lutCache = new Map();
    this.hdBufferCache = new Map();
    this.scratch = null;
    this.deviceLostMessage = null;
    this.uncapturedErrorMessage = null;
    this.disposed = false;

    this._onUncapturedError = (event) => {
      this.uncapturedErrorMessage = event.error?.message || "Uncaptured WebGPU error";
    };
    device.addEventListener("uncapturederror", this._onUncapturedError);
    device.lost.then((info) => {
      if (info.reason !== "destroyed" && !this.disposed) {
        this.deviceLostMessage = `WebGPU device lost (${info.reason}): ${info.message || "unknown"}`;
      }
    });
  }

  static async create(baseUrlFn = assetUrl) {
    if (typeof navigator === "undefined" || !("gpu" in navigator) || !navigator.gpu) {
      throw new Error(
        "Vogel WebGPU: navigator.gpu is unavailable in this browser (no fallback to CPU).",
      );
    }
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) {
      throw new Error(
        "Vogel WebGPU: no compatible WebGPU adapter found (no fallback to CPU).",
      );
    }
    let device;
    try {
      device = await adapter.requestDevice({ requiredFeatures: [] });
    } catch (err) {
      throw new Error(`Vogel WebGPU: requestDevice failed: ${err.message}`, { cause: err });
    }
    const info = adapter.info
      ? `${adapter.info.vendor || ""} ${adapter.info.architecture || ""}`.trim()
      : "";

    const catalogUrl = baseUrlFn("vogel/catalog.json");
    let catalog;
    try {
      const resp = await fetch(catalogUrl);
      if (!resp.ok) throw new Error(`HTTP ${resp.status} loading ${catalogUrl}`);
      catalog = await resp.json();
    } catch (err) {
      device.destroy();
      throw new Error(`Vogel WebGPU: failed to load film catalog (${err.message})`, { cause: err });
    }

    const dev = new VogelWebGpuDeveloper(device, info, catalog);
    try {
      await dev.prewarmShaders(baseUrlFn);
    } catch (err) {
      dev.dispose();
      throw err;
    }
    return dev;
  }

  _checkDeviceHealth() {
    if (this.disposed) throw new Error("Vogel WebGPU developer has been disposed.");
    if (this.deviceLostMessage) throw new Error(`Vogel WebGPU: ${this.deviceLostMessage}`);
    if (this.uncapturedErrorMessage) {
      const msg = this.uncapturedErrorMessage;
      this.uncapturedErrorMessage = null;
      throw new Error(`Vogel WebGPU: ${msg}`);
    }
  }

  async _loadModule(stem, baseUrlFn) {
    if (this.modules.has(stem)) return this.modules.get(stem);
    const url = baseUrlFn(`vogel/shaders/wgsl/${stem}.wgsl`);
    const resp = await fetch(url);
    if (!resp.ok) {
      throw new Error(`Vogel WebGPU: failed to fetch WGSL shader ${stem} (HTTP ${resp.status})`);
    }
    const code = await resp.text();
    const mod = this.device.createShaderModule({ label: stem, code });
    const info = await mod.getCompilationInfo();
    const errors = info.messages.filter((m) => m.type === "error");
    if (errors.length > 0) {
      throw new Error(
        `Vogel WebGPU: WGSL compile error in ${stem}: ${errors.map((e) => `L${e.lineNum}: ${e.message}`).join("; ")}`,
      );
    }
    this.modules.set(stem, mod);
    return mod;
  }

  async prewarmShaders(baseUrlFn) {
    const stems = [
      "fullscreen_vs",
      ...COMPUTE_SHADERS.map(([s]) => s),
      ...FRAGMENT_SHADERS.map(([s]) => s),
    ];
    await Promise.all(stems.map((stem) => this._loadModule(stem, baseUrlFn)));

    await Promise.all(
      COMPUTE_SHADERS.map(async ([stem, entryPoint]) => {
        const pso = await this.device.createComputePipelineAsync({
          label: `${stem}::${entryPoint}`,
          layout: "auto",
          compute: { module: this.modules.get(stem), entryPoint },
        });
        this.computePipelines.set(stem, pso);
      }),
    );

    const vmod = this.modules.get("fullscreen_vs");
    for (const targetFormat of ["rgba8unorm", "rgba16float"]) {
      await Promise.all(
        FRAGMENT_SHADERS.map(async ([stem, entryPoint]) => {
          const pso = await this.device.createRenderPipelineAsync({
            label: `${stem}::${targetFormat}`,
            layout: "auto",
            vertex: { module: vmod, entryPoint: "fullscreenVS" },
            fragment: {
              module: this.modules.get(stem),
              entryPoint,
              targets: [{ format: targetFormat }],
            },
            primitive: { topology: "triangle-list" },
          });
          this.renderPipelines.set(`${stem}::${targetFormat}`, pso);
        }),
      );
    }
  }

  _bindGroup(pso, { buffers = [], textures = [] }) {
    const entries = [];
    let binding = 0;
    for (const b of buffers) {
      entries.push({ binding: binding++, resource: { buffer: b } });
    }
    for (const t of textures) {
      entries.push({ binding: binding++, resource: t.createView() });
    }
    return this.device.createBindGroup({
      layout: pso.getBindGroupLayout(0),
      entries,
    });
  }

  _dispatchCompute(enc, stem, bindings, gridW, gridH, gridD = 1, tgW = 16, tgH = 16, tgD = 1) {
    const pso = this.computePipelines.get(stem);
    if (!pso) throw new Error(`Vogel WebGPU: missing compute pipeline ${stem}`);
    const pass = enc.beginComputePass();
    pass.setPipeline(pso);
    pass.setBindGroup(0, this._bindGroup(pso, bindings));
    pass.dispatchWorkgroups(Math.ceil(gridW / tgW), Math.ceil(gridH / tgH), Math.ceil(gridD / tgD));
    pass.end();
  }

  _drawFullscreen(enc, stem, targetTex, targetFormat, bindings) {
    const pso = this.renderPipelines.get(`${stem}::${targetFormat}`);
    if (!pso) throw new Error(`Vogel WebGPU: missing render pipeline ${stem}::${targetFormat}`);
    const pass = enc.beginRenderPass({
      colorAttachments: [
        {
          view: targetTex.createView(),
          loadOp: "clear",
          storeOp: "store",
          clearValue: { r: 0, g: 0, b: 0, a: 1 },
        },
      ],
    });
    pass.setPipeline(pso);
    pass.setBindGroup(0, this._bindGroup(pso, bindings));
    pass.draw(3);
    pass.end();
  }

  async _submitChecked(recordFn, label) {
    this._checkDeviceHealth();
    const device = this.device;
    device.pushErrorScope("out-of-memory");
    device.pushErrorScope("validation");
    const enc = device.createCommandEncoder({ label });
    recordFn(enc);
    device.queue.submit([enc.finish()]);
    const validationErr = await device.popErrorScope();
    const oomErr = await device.popErrorScope();
    if (validationErr) {
      throw new Error(`Vogel WebGPU validation error (${label}): ${validationErr.message}`);
    }
    if (oomErr) {
      throw new Error(`Vogel WebGPU out-of-memory error (${label}): ${oomErr.message}`);
    }
    await device.queue.onSubmittedWorkDone();
    this._checkDeviceHealth();
  }

  _copyPackedBufferToTex3D(enc, srcBuf, dstTex, width, height, depth) {
    // WebGPU requires 256-byte bytesPerRow for multi-row copies, whereas LUT compute shaders
    // emit tightly packed RGBA32Float rows (97*16=1552 B or 33*16=528 B). Single-row copies
    // only require 16-byte block alignment and stay 100% GPU-resident with zero extra buffers.
    const rowBytes = width * 16;
    for (let z = 0; z < depth; z++) {
      for (let y = 0; y < height; y++) {
        enc.copyBufferToTexture(
          { buffer: srcBuf, offset: (z * height + y) * rowBytes },
          { texture: dstTex, origin: [0, y, z] },
          [width, 1, 1],
        );
      }
    }
  }

  _makeBuffer(bytes, usage, label) {
    const aligned = Math.max(Math.ceil(bytes.byteLength / 4) * 4, 16);
    const buf = this.device.createBuffer({ label, size: aligned, usage: usage | GPUBufferUsage.COPY_DST });
    this.device.queue.writeBuffer(buf, 0, bytes);
    return buf;
  }

  _getOrBuildHdBuffer(key, hd256) {
    if (this.hdBufferCache.has(key)) return this.hdBufferCache.get(key);
    const data = buildHdCurveFloat4(hd256);
    const buf = this._makeBuffer(data, GPUBufferUsage.STORAGE, `HD_${key}`);
    this.hdBufferCache.set(key, buf);
    return buf;
  }

  async _getOrBuildExposureLut(stock) {
    const key = `exp:${stock.id}`;
    if (this.lutCache.has(key)) return this.lutCache.get(key);

    const gridN = 97;
    const sh = this.catalog.shared;
    const ab = new ArrayBuffer(3408);
    const u = new Uint32Array(ab);
    const f = new Float32Array(ab);

    const hull = sh.hull_edges || [];
    const hullCount = Math.min(hull.length, 48);
    u[0] = gridN;
    u[1] = hullCount;
    f[2] = 0.995;
    f[3] = 0.0;

    const wp = sh.white_d65_xyz;
    f[4] = wp[0];
    f[5] = wp[1];
    f[6] = wp[2];
    f[7] = wp[0] + wp[1] + wp[2];

    const refD = [0, 0, 0];
    for (let i = 0; i < SPECTRAL_BANDS; i++) {
      const s = sh.cie_x[i] + sh.cie_y[i] + sh.cie_z[i];
      const d65 = sh.d65[i];
      if (s > 1e-9 && d65 > 1e-12) {
        const off = 12 + i * 4;
        f[off + 0] = sh.cie_x[i] / s;
        f[off + 1] = sh.cie_y[i] / s;
        f[off + 2] = d65 * s;
        f[off + 3] = d65;
      }
      const soff = 12 + 81 * 4 + i * 4;
      f[soff + 0] = stock.sens[0][i];
      f[soff + 1] = stock.sens[1][i];
      f[soff + 2] = stock.sens[2][i];
      f[soff + 3] = 0.0;
      for (let c = 0; c < 3; c++) refD[c] += d65 * stock.sens[c][i];
    }
    f[8] = refD[0];
    f[9] = refD[1];
    f[10] = refD[2];
    f[11] = 0.0;

    const hullBase = 12 + 162 * 4;
    for (let e = 0; e < hullCount; e++) {
      const off = hullBase + e * 4;
      f[off + 0] = hull[e][0];
      f[off + 1] = hull[e][1];
      f[off + 2] = hull[e][2];
      f[off + 3] = hull[e][3];
    }

    const ubo = this._makeBuffer(new Uint8Array(ab), GPUBufferUsage.UNIFORM, "ExpLutUbo");
    const lutBytes = gridN * gridN * 3 * 16;
    const outBuf = this.device.createBuffer({
      label: "ExpLutStage",
      size: lutBytes,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC,
    });
    const tex = this.device.createTexture({
      label: `ExpLUT_${stock.id}`,
      dimension: "3d",
      size: [gridN, gridN, 3],
      format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
    });

    try {
      await this._submitChecked((enc) => {
        this._dispatchCompute(enc, "build_exposure_lut", { buffers: [ubo, outBuf] }, gridN, gridN, 3, 8, 8, 1);
        this._copyPackedBufferToTex3D(enc, outBuf, tex, gridN, gridN, 3);
      }, `buildExposureLUT:${stock.id}`);
    } catch (err) {
      tex.destroy();
      throw err;
    } finally {
      ubo.destroy();
      outBuf.destroy();
    }

    this.lutCache.set(key, tex);
    return tex;
  }

  async _getOrBuildFilmToReceiverLut(key, stock, recvSens, lamp, timingOffset, callierBlend = 0.0) {
    if (this.lutCache.has(key)) return this.lutCache.get(key);

    const dim = 33;
    const ab = new ArrayBuffer(3952);
    const u = new Uint32Array(ab);
    const f = new Float32Array(ab);

    u[0] = dim;
    u[1] = stock.is_mono ? 1 : 0;
    f[2] = callierBlend;
    f[3] = 0.0;
    f.set([stock.d_max[0], stock.d_max[1], stock.d_max[2], 0], 4);
    f.set(stock.callier_q, 8);
    f.set([timingOffset[0], timingOffset[1], timingOffset[2], 0], 12);

    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      const bOff = 16 + w * 4;
      f[bOff + 0] = stock.base_mask[w];
      f[bOff + 1] = lamp[w];
      f[bOff + 2] = stock.unit_dyes[3][w];
      const dOff = 16 + 81 * 4 + w * 4;
      f[dOff + 0] = stock.unit_dyes[0][w];
      f[dOff + 1] = stock.unit_dyes[1][w];
      f[dOff + 2] = stock.unit_dyes[2][w];
      const rOff = 16 + 162 * 4 + w * 4;
      f[rOff + 0] = recvSens[0][w];
      f[rOff + 1] = recvSens[1][w];
      f[rOff + 2] = recvSens[2][w];
    }

    const ubo = this._makeBuffer(new Uint8Array(ab), GPUBufferUsage.UNIFORM, "FilmToRecvUbo");
    const outBuf = this.device.createBuffer({
      label: "FilmToRecvStage",
      size: dim * dim * dim * 16,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC,
    });
    const tex = this.device.createTexture({
      label: `FilmToRecv_${key}`,
      dimension: "3d",
      size: [dim, dim, dim],
      format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
    });

    try {
      await this._submitChecked((enc) => {
        this._dispatchCompute(enc, "build_film_to_receiver_lut", { buffers: [ubo, outBuf] }, dim, dim, dim, 4, 4, 4);
        this._copyPackedBufferToTex3D(enc, outBuf, tex, dim, dim, dim);
      }, `buildFilmToRecvLUT:${key}`);
    } catch (err) {
      tex.destroy();
      throw err;
    } finally {
      ubo.destroy();
      outBuf.destroy();
    }

    this.lutCache.set(key, tex);
    return tex;
  }

  async _getOrBuildPrintToXyzLut(
    key,
    mat,
    viewLamp,
    { normalizeClearBase = false, adaptToLad = false, unmixStatusA = false } = {},
  ) {
    if (this.lutCache.has(key)) return this.lutCache.get(key);

    const dim = 33;
    const sh = this.catalog.shared;
    const wp = sh.white_d65_xyz;

    let normScale = 1.0;
    let srcW = [...wp];
    if (adaptToLad && mat.midgrey_d) {
      const evalXYZ = (d) => {
        let X = 0, Y = 0, Z = 0;
        for (let i = 0; i < SPECTRAL_BANDS; i++) {
          const D =
            mat.base_mask[i] +
            d[0] * mat.unit_dyes[0][i] +
            d[1] * mat.unit_dyes[1][i] +
            d[2] * mat.unit_dyes[2][i];
          const s = viewLamp[i] * Math.exp(-D * LN10);
          X += s * sh.cie_x[i];
          Y += s * sh.cie_y[i];
          Z += s * sh.cie_z[i];
        }
        return [X, Y, Z];
      };
      const rawClear = evalXYZ([0, 0, 0]);
      const rawLad = evalXYZ(mat.midgrey_d);
      const clearY = Math.max(rawClear[1], 1e-12);
      const ladY = Math.max(rawLad[1], 1e-12);
      srcW = [rawLad[0] / ladY, 1.0, rawLad[2] / ladY];
      const B = bradfordMatrix(srcW, wp);
      const c = [rawClear[0] / clearY, rawClear[1] / clearY, rawClear[2] / clearY];
      const clearAdapt = [
        B[0][0] * c[0] + B[0][1] * c[1] + B[0][2] * c[2],
        B[1][0] * c[0] + B[1][1] * c[1] + B[1][2] * c[2],
        B[2][0] * c[0] + B[2][1] * c[1] + B[2][2] * c[2],
      ];
      const rec = xyzToRec2020(clearAdapt);
      const gain = 1.0 / Math.max(rec[0], rec[1], rec[2], 1e-6);
      normScale = gain / clearY;
    } else {
      let wX = 0, wY = 0, wZ = 0;
      for (let i = 0; i < SPECTRAL_BANDS; i++) {
        const baseT = normalizeClearBase ? Math.exp(-mat.base_mask[i] * LN10) : 1.0;
        const s = viewLamp[i] * baseT;
        wX += s * sh.cie_x[i];
        wY += s * sh.cie_y[i];
        wZ += s * sh.cie_z[i];
      }
      const norm = Math.max(wY, 1e-12);
      srcW = [wX / norm, 1.0, wZ / norm];
      normScale = 1.0 / norm;
    }

    const B = bradfordMatrix(srcW, wp);

    // W19: Exact 3D nonnegative Status-A dye unmixing for reflection papers whose H&D curves
    // are measured in Status-A density (matching spectral_lut_cache.cpp:650-715).
    if (unmixStatusA && !mat.is_mono) {
      const unmixer = makeStatusAUnmixer(mat, sh.status_a);
      const table = new Float32Array(dim * dim * dim * 4);
      const invN1 = 1.0 / (dim - 1);
      const d0 = mat.unit_dyes[0], d1 = mat.unit_dyes[1], d2 = mat.unit_dyes[2];
      const bm = mat.base_mask;
      const cx = sh.cie_x, cy = sh.cie_y, cz = sh.cie_z;
      const b00 = B[0][0], b01 = B[0][1], b02 = B[0][2];
      const b10 = B[1][0], b11 = B[1][1], b12 = B[1][2];
      const b20 = B[2][0], b21 = B[2][1], b22 = B[2][2];

      for (let z = 0; z < dim; z++) {
        const saB = z * invN1 * mat.d_max[2];
        for (let y = 0; y < dim; y++) {
          const saG = y * invN1 * mat.d_max[1];
          let prevD = null;
          for (let x = 0; x < dim; x++) {
            const saR = x * invN1 * mat.d_max[0];
            const anal = unmixer.unmixNet([saR, saG, saB], prevD);
            prevD = anal;

            let X = 0, Y = 0, Z = 0;
            for (let w = 0; w < SPECTRAL_BANDS; w++) {
              const D = bm[w] + anal[0] * d0[w] + anal[1] * d1[w] + anal[2] * d2[w];
              const s = viewLamp[w] * Math.exp(-D * LN10);
              X += s * cx[w];
              Y += s * cy[w];
              Z += s * cz[w];
            }
            X *= normScale;
            Y *= normScale;
            Z *= normScale;
            const aX = b00 * X + b01 * Y + b02 * Z;
            const aY = b10 * X + b11 * Y + b12 * Z;
            const aZ = b20 * X + b21 * Y + b22 * Z;
            const off = ((z * dim + y) * dim + x) * 4;
            table[off + 0] = Math.log10(Math.max(aX, 1e-6));
            table[off + 1] = Math.log10(Math.max(aY, 1e-6));
            table[off + 2] = Math.log10(Math.max(aZ, 1e-6));
            table[off + 3] = 0.0;
          }
        }
      }

      const tex = this.device.createTexture({
        label: `PrintToXYZ_StatusA_${key}`,
        dimension: "3d",
        size: [dim, dim, dim],
        format: "rgba32float",
        usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
      });
      this.device.queue.writeTexture(
        { texture: tex },
        table,
        { bytesPerRow: dim * 16, rowsPerImage: dim },
        [dim, dim, dim],
      );
      this.lutCache.set(key, tex);
      return tex;
    }
    const ab = new ArrayBuffer(4000);
    const u = new Uint32Array(ab);
    const f = new Float32Array(ab);

    u[0] = dim;
    u[1] = mat.is_mono ? 1 : 0;
    u[2] = 1; // adapt_to_d65
    f[3] = 0.0;
    f.set([mat.d_max[0], mat.d_max[1], mat.d_max[2], 0], 4);
    f.set(mat.callier_q || [1, 1, 1, 1], 8);
    f.set([normScale, 0, 0, 0], 12);
    f.set(B[0], 16);
    f.set(B[1], 20);
    f.set(B[2], 24);

    const silverDye = mat.unit_dyes[3] || null;
    for (let w = 0; w < SPECTRAL_BANDS; w++) {
      const bOff = 28 + w * 4;
      f[bOff + 0] = mat.base_mask[w];
      f[bOff + 1] = viewLamp[w];
      f[bOff + 2] = silverDye ? silverDye[w] : 0.0;
      const dOff = 28 + 81 * 4 + w * 4;
      f[dOff + 0] = mat.unit_dyes[0][w];
      f[dOff + 1] = mat.unit_dyes[1][w];
      f[dOff + 2] = mat.unit_dyes[2][w];
      const cOff = 28 + 162 * 4 + w * 4;
      f[cOff + 0] = sh.cie_x[w];
      f[cOff + 1] = sh.cie_y[w];
      f[cOff + 2] = sh.cie_z[w];
    }

    const ubo = this._makeBuffer(new Uint8Array(ab), GPUBufferUsage.UNIFORM, "PrintToXyzUbo");
    const outBuf = this.device.createBuffer({
      label: "PrintToXyzStage",
      size: dim * dim * dim * 16,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC,
    });
    const tex = this.device.createTexture({
      label: `PrintToXYZ_${key}`,
      dimension: "3d",
      size: [dim, dim, dim],
      format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
    });

    try {
      await this._submitChecked((enc) => {
        this._dispatchCompute(enc, "build_print_to_xyz_lut", { buffers: [ubo, outBuf] }, dim, dim, dim, 4, 4, 4);
        this._copyPackedBufferToTex3D(enc, outBuf, tex, dim, dim, dim);
      }, `buildPrintToXYZLUT:${key}`);
    } catch (err) {
      tex.destroy();
      throw err;
    } finally {
      ubo.destroy();
      outBuf.destroy();
    }

    this.lutCache.set(key, tex);
    return tex;
  }

  _ensureScratch(width, height, isMono, outFormat) {
    if (
      this.scratch &&
      this.scratch.width === width &&
      this.scratch.height === height &&
      this.scratch.isMono === isMono &&
      this.scratch.outFormat === outFormat
    ) {
      return this.scratch;
    }
    this._destroyScratch();

    const d = this.device;
    const tex2d = (w, h, format, usage, label) =>
      d.createTexture({ label, dimension: "2d", size: [w, h, 1], format, usage });

    const haloChain = [];
    let hw = width;
    let hh = height;
    while (Math.max(hw, hh) > 512 && hw >= 32 && hh >= 32) {
      const nw = Math.max(Math.ceil(hw / 2), 16);
      const nh = Math.max(Math.ceil(hh / 2), 16);
      haloChain.push({
        srcW: hw,
        srcH: hh,
        dstW: nw,
        dstH: nh,
        tex: tex2d(nw, nh, "rgba16float", GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, "VogelHaloLvl"),
      });
      hw = nw;
      hh = nh;
    }
    if (haloChain.length === 0) {
      const nw = Math.max(Math.ceil(width / 2), 1);
      const nh = Math.max(Math.ceil(height / 2), 1);
      haloChain.push({
        srcW: width,
        srcH: height,
        dstW: nw,
        dstH: nh,
        tex: tex2d(nw, nh, "rgba16float", GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, "VogelHaloLvl"),
      });
      hw = nw;
      hh = nh;
    }

    const storageTex = GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING;
    this.scratch = {
      width,
      height,
      isMono,
      outFormat,
      haloW: hw,
      haloH: hh,
      haloChain,
      texScene: tex2d(width, height, "rgba32float", GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST, "VogelScene"),
      texExp: tex2d(width, height, "rgba16float", storageTex, "VogelExp"),
      texTmpA: tex2d(width, height, "rgba16float", storageTex, "VogelTmpA"),
      texTmpB: tex2d(width, height, "rgba16float", storageTex, "VogelTmpB"),
      texHaloTmp: tex2d(hw, hh, "rgba16float", storageTex, "VogelHaloTmp"),
      texDev: tex2d(width, height, isMono ? "r32float" : "rgba16uint", storageTex, "VogelDev"),
      texOut: tex2d(width, height, outFormat, GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC, "VogelOut"),
    };
    return this.scratch;
  }

  _destroyScratch() {
    if (!this.scratch) return;
    const s = this.scratch;
    for (const lvl of s.haloChain) lvl.tex.destroy();
    for (const t of [s.texScene, s.texExp, s.texTmpA, s.texTmpB, s.texHaloTmp, s.texDev, s.texOut]) {
      t?.destroy();
    }
    this.scratch = null;
  }

  _resolveMedium(stock, mediumId) {
    if (mediumId === "negative") {
      return { kind: "direct", id: null };
    }
    const prints = this.catalog.prints;
    const papers = this.catalog.papers;

    if (!mediumId) {
      if (stock.polarity === 1) return { kind: "direct", id: null };
      if (stock.is_mono) return { kind: "digital", id: null };
      if (stock.id === "phoenix200") return { kind: "digital", id: null };
      if (
        (stock.id === "eterna500" || stock.id === "eternavivid500" || stock.id === "reala500d" || stock.id === "f64d") &&
        prints["eterna-cp"]
      ) {
        return { kind: "print", id: "eterna-cp" };
      }
      if ((stock.id === "cinestill800t" || stock.id === "cinestill400d") && papers["ektacolor-edge"]) {
        return { kind: "paper", id: "ektacolor-edge" };
      }
      if (CINE_NEGATIVES.has(stock.id) && prints.vision2383) {
        return { kind: "print", id: "vision2383" };
      }
      if (papers["ektacolor-edge"]) return { kind: "paper", id: "ektacolor-edge" };
      return { kind: "digital", id: null };
    }

    if (mediumId === "screen" || mediumId === "lab-scan" || mediumId === "telecine" || mediumId === "cineon-log") {
      return stock.polarity === 1 ? { kind: "direct", id: null } : { kind: "digital", id: null };
    }

    const printAliases = {
      "vision-2383": "vision2383",
      vision2383: "vision2383",
      "vision-2393": "vision2393",
      vision2393: "vision2393",
      "eterna-cp": "eterna-cp",
      "eterna-cp-3521xd": "eterna-cp-3521xd",
      "exr-5386": "exr-5386",
      "agfa-cp30": "agfa-cp30",
    };
    if (printAliases[mediumId]) {
      const pid = printAliases[mediumId];
      if (!prints[pid]) {
        throw new Error(`Vogel WebGPU: print stock '${pid}' not found in catalog (no fallback).`);
      }
      return { kind: "print", id: pid };
    }

    if (papers[mediumId]) {
      return stock.is_mono ? { kind: "digital", id: null } : { kind: "paper", id: mediumId };
    }

    throw new Error(`Vogel WebGPU: unsupported medium '${mediumId}' (no fallback).`);
  }

  async _readSourceLinearRec2020(source, x, y, w, h) {
    const raw = await source.read(x, y, w, h);
    if (raw instanceof Float32Array && raw.length >= w * h * 4) {
      return raw.length === w * h * 4 ? raw : raw.subarray(0, w * h * 4);
    }
    const out = new Float32Array(w * h * 4);
    const n = w * h;
    for (let i = 0; i < n; i++) {
      const [r, g, b] = decodeRGBA(raw[i * 4], raw[i * 4 + 1], raw[i * 4 + 2]);
      out[i * 4 + 0] = r;
      out[i * 4 + 1] = g;
      out[i * 4 + 2] = b;
      out[i * 4 + 3] = 1.0;
    }
    return out;
  }

  async _developNoFilm(source, controls, output, region) {
    const t0 = performance.now();
    const { x, y, width, height } = region;
    const lin = await this._readSourceLinearRec2020(source, x, y, width, height);
    const evGain = Math.pow(2, controls.ev ?? controls.exposure ?? 0);
    const wb = whiteBalanceGains(controls.temperature, controls.tint);
    const bitDepth = output.bitDepth === 16 ? 16 : 8;
    const isP3 = output.colorSpace === "display-p3";
    const pixels = bitDepth === 16
      ? new Uint16Array(width * height * 4)
      : new Uint8ClampedArray(width * height * 4);
    const scale = bitDepth === 16 ? 65535 : 255;

    for (let i = 0; i < width * height; i++) {
      const r = lin[i * 4 + 0] * evGain * wb[0];
      const g = lin[i * 4 + 1] * evGain * wb[1];
      const b = lin[i * 4 + 2] * evGain * wb[2];
      let dr, dg, db;
      if (isP3) {
        dr = 1.343578253 * r - 0.282179671 * g - 0.061398582 * b;
        dg = -0.065297453 * r + 1.075787916 * g - 0.010490463 * b;
        db = 0.002821787 * r - 0.019598495 * g + 1.016776707 * b;
      } else {
        dr = 1.660491002 * r - 0.587641139 * g - 0.072849863 * b;
        dg = -0.124550475 * r + 1.132899897 * g - 0.008349422 * b;
        db = -0.018150763 * r - 0.100578898 * g + 1.118729661 * b;
      }
      pixels[i * 4 + 0] = Math.round(linearToSrgb(dr) * scale);
      pixels[i * 4 + 1] = Math.round(linearToSrgb(dg) * scale);
      pixels[i * 4 + 2] = Math.round(linearToSrgb(db) * scale);
      pixels[i * 4 + 3] = scale;
    }
    return { pixels, width, height, elapsed: performance.now() - t0 };
  }

  async develop({
    source,
    stockId,
    mediumId,
    digitalReference = "auto-levels",
    formatId,
    controls,
    output = {},
    report = () => {},
    stale = () => false,
  }) {
    this._checkDeviceHealth();
    const region = output.region || { x: 0, y: 0, width: source.width, height: source.height };

    if (!stockId) {
      return this._developNoFilm(source, controls, output, region);
    }

    const stock = this.catalog.stocks[stockId];
    if (!stock) {
      throw new Error(
        `Vogel WebGPU: film stock '${stockId}' is not present in catalog (no fallback to CPU).`,
      );
    }
    const medium = this._resolveMedium(stock, mediumId);

    const t0 = performance.now();
    report("Developing on Vogel WebGPU");

    const { x: roiX, y: roiY, width, height } = region;
    const maxDim = Math.min(this.device.limits.maxTextureDimension2D || 8192, 16384);
    if (width > maxDim || height > maxDim) {
      throw new Error(
        `Vogel WebGPU: frame ${width}x${height} exceeds GPU maxTextureDimension2D (${maxDim}) (no fallback).`,
      );
    }

    const sceneF32 = await this._readSourceLinearRec2020(source, roiX, roiY, width, height);
    if (stale()) return null;

    const bitDepth = output.bitDepth === 16 ? 16 : 8;
    const outFormat = bitDepth === 16 ? "rgba16float" : "rgba8unorm";
    const gamutMode = output.colorSpace === "display-p3" ? 1 : 0;
    const isMono = !!stock.is_mono;

    const texExpLut = await this._getOrBuildExposureLut(stock);

    const isCineonLog = mediumId === "cineon-log" && stock.polarity === 0;
    const profile = controls.profile || {};
    const pushStops = Number.isFinite(profile.push) ? profile.push : (controls.push ?? 0);
    const expiredYears = clamp(profile.expired ?? controls.expired ?? 0, 0, 100);
    const shutterSec = Number(profile.shutter ?? controls.shutter ?? 0) || 0;
    const printCorrection = isCineonLog ? 0 : clamp(profile.printCorrection ?? controls.printCorrection ?? 0, 0, 1);

    const curveShift = [0, 0, 0];
    const curveFog = [0, 0, 0];
    let expiredGrainMult = 1.0;
    if (expiredYears > 0) {
      const decades = expiredYears / 10;
      const w = [0.7, 1.0, 1.3];
      let fogSum = 0;
      for (let c = 0; c < 3; c++) {
        const lost = decades * w[c];
        const fog = 0.08 * lost;
        curveShift[c] += lost * LOG10_2;
        curveFog[c] += fog;
        fogSum += fog;
      }
      expiredGrainMult = 1.0 + fogSum / 3.0;
    }
    if (shutterSec > 1) {
      const decades = Math.log10(Math.min(shutterSec, 3600));
      const rw = isMono ? [1, 1, 1] : [1.2, 0.8, 1.0];
      for (let c = 0; c < 3; c++) curveShift[c] += 0.33 * decades * rw[c] * LOG10_2;
    }

    const tempBuffers = [];
    const mkUbo = (ab, label) => {
      const b = this._makeBuffer(new Uint8Array(ab), GPUBufferUsage.UNIFORM, label);
      tempBuffers.push(b);
      return b;
    };

    const hasCustomCurve =
      Math.abs(pushStops) > 1e-4 ||
      expiredYears > 0 ||
      shutterSec > 1 ||
      printCorrection > 1e-4;
    let bufHd;
    if (hasCustomCurve) {
      const hdData = buildEffectiveHdCurveFloat4(stock, { pushStops, curveShift, curveFog, printCorrection });
      bufHd = this._makeBuffer(hdData, GPUBufferUsage.STORAGE, `HD_dyn_${stock.id}`);
      tempBuffers.push(bufHd);
    } else {
      bufHd = this._getOrBuildHdBuffer(`stock:${stock.id}`, stock.hd_256);
    }

    const sh = this.catalog.shared;
    let lutFilmToRecv = null;
    let lutPrintToXyz = null;
    let bufPrintHd = null;
    let printOrPaper = null;
    let silverRecvAttn = stock.silver_recv_attn;
    let paperMidLogH = 0.0;

    const isDigitalScreen =
      medium.kind === "digital" ||
      (medium.kind === "direct" && stock.polarity === 1 && mediumId !== "negative");
    const effectiveDigitalMediumId = (mediumId === "cineon-log" && stock.polarity === 1) ? "screen" : mediumId;
    const digitalStyleCode = isDigitalScreen
      ? resolveDigitalStyleCode(effectiveDigitalMediumId, digitalReference)
      : 0;

    // Resolve enlarger Callier blend, optical printer lamp, and print viewing light.
    const callierBlend = medium.kind === "paper" && (profile.enlarger === "condenser" || controls.enlarger === "condenser") ? 1.0 : 0.0;
    const printerEnabled = medium.kind === "paper" && !!(profile.printerEnabled ?? controls.printerEnabled);
    const enlargerKelvin = printerEnabled
      ? clamp(Number(profile.printerLamp ?? controls.printerLamp ?? 3200), 2000, 10000)
      : 3200;
    const enlargerLamp = enlargerKelvin === 3200 ? sh.t3200 : planckianSpectrum(enlargerKelvin);

    const printLightSel = profile.printLight ?? controls.printLight ?? "reference";
    const resolveViewLamp = (defaultLamp, defaultTag) => {
      if (printLightSel === "d50" || printLightSel === 5003) return { lamp: sh.d50, tag: "d50" };
      if (printLightSel === "d65" || printLightSel === 6504) return { lamp: sh.d65, tag: "d65" };
      if (printLightSel === "tungsten" || printLightSel === 2856) return { lamp: planckianSpectrum(2856), tag: "2856" };
      if (typeof printLightSel === "number" && printLightSel >= 1000) {
        const k = Math.round(clamp(printLightSel, 1000, 25000));
        return { lamp: planckianSpectrum(k), tag: String(k) };
      }
      return { lamp: defaultLamp, tag: defaultTag };
    };

    const negViewing = profile.negativeViewing ?? controls.negativeViewing ?? "light-box";
    if (medium.kind === "direct") {
      let normClearBase = stock.polarity === 1 && digitalStyleCode !== 1;
      let directLamp = sh.d65;
      let directTag = "d65";
      if (mediumId === "negative") {
        normClearBase = negViewing === "scanner";
        if (!normClearBase) {
          directLamp = sh.d50;
          directTag = "d50";
        }
      }
      lutPrintToXyz = await this._getOrBuildPrintToXyzLut(
        `direct:${stock.id}:${normClearBase ? 1 : 0}:${directTag}`,
        stock,
        directLamp,
        { normalizeClearBase: normClearBase },
      );
    } else if (medium.kind === "digital") {
      if (isCineonLog) {
        const recvSens = sh.telecine_rp180;
        const eqEnergy = new Array(SPECTRAL_BANDS).fill(1.0);
        lutFilmToRecv = await this._getOrBuildFilmToReceiverLut(
          `cineon:${stock.id}`,
          stock,
          recvSens,
          eqEnergy,
          [0, 0, 0],
          0.0,
        );
        silverRecvAttn = stock.cineon_silver_recv_attn || computeSilverRecvAttn(stock, recvSens, eqEnergy);
      } else {
        const recvSens = stock.polarity === 1 ? sh.status_a : sh.status_m;
        lutFilmToRecv = await this._getOrBuildFilmToReceiverLut(
          `dig:${stock.id}`,
          stock,
          recvSens,
          sh.d65,
          [0, 0, 0],
          0.0,
        );
      }
    } else if (medium.kind === "print") {
      printOrPaper = this.catalog.prints[medium.id];
      const baseTiming = computeSourceToPrintTiming(stock, printOrPaper.sens, sh.t3200, 0.0);
      lutFilmToRecv = await this._getOrBuildFilmToReceiverLut(
        `pr_f2r:${stock.id}:${printOrPaper.id}`,
        stock,
        printOrPaper.sens,
        sh.t3200,
        baseTiming,
        0.0,
      );
      const vl = resolveViewLamp(sh.xenon5400, "xenon");
      lutPrintToXyz = await this._getOrBuildPrintToXyzLut(
        `pr_xyz:${printOrPaper.id}:${vl.tag}`,
        printOrPaper,
        vl.lamp,
        { adaptToLad: !!printOrPaper.has_lad_aim && vl.tag === "xenon" },
      );
      bufPrintHd = this._getOrBuildHdBuffer(`print:${printOrPaper.id}`, printOrPaper.hd_256);
      silverRecvAttn = computeSilverRecvAttn(stock, printOrPaper.sens, sh.t3200);
    } else if (medium.kind === "paper") {
      printOrPaper = this.catalog.papers[medium.id];
      const vl = resolveViewLamp(sh.d50, "d50");
      const ra4Timing = computeSourceToRa4Timing(
        stock,
        printOrPaper,
        enlargerLamp,
        vl.lamp,
        callierBlend,
        sh,
      );
      paperMidLogH = ra4Timing.paperMidLogH;
      lutFilmToRecv = await this._getOrBuildFilmToReceiverLut(
        `pp_f2r:${stock.id}:${printOrPaper.id}:${enlargerKelvin}:${callierBlend}:${vl.tag}`,
        stock,
        printOrPaper.sens,
        enlargerLamp,
        ra4Timing.offset,
        callierBlend,
      );
      lutPrintToXyz = await this._getOrBuildPrintToXyzLut(
        `pp_xyz:${printOrPaper.id}:${vl.tag}:${printOrPaper.curves_are_status_a ? 1 : 0}`,
        printOrPaper,
        vl.lamp,
        { normalizeClearBase: false, unmixStatusA: !!printOrPaper.curves_are_status_a },
      );
      bufPrintHd = this._getOrBuildHdBuffer(`paper:${printOrPaper.id}`, printOrPaper.hd_256);
      silverRecvAttn = computeSilverRecvAttn(stock, printOrPaper.sens, enlargerLamp);
    }

    if (stale()) {
      for (const b of tempBuffers) b.destroy();
      return null;
    }

    const s = this._ensureScratch(width, height, isMono, outFormat);
    this.device.queue.writeTexture(
      { texture: s.texScene },
      sceneF32,
      { bytesPerRow: width * 16, rowsPerImage: height },
      [width, height, 1],
    );

    const gauge = (formatId && FORMAT_GAUGES[formatId]) || [stock.gauge_w || 36.0, stock.gauge_h || 24.0];
    const fullW = source.width;
    const fullH = source.height;
    const edge = controls.unexposedEdge || null;
    // W15: Derive square pixel pitch from picture short edge and format short edge * frameCoverage
    // (matching Options.pixelsPerMM in native hosts).
    const frameCoverage = clamp(Number(controls.frameCoverage ?? 1.0), 0.05, 1.0);
    const shortMMBase = Math.max(Math.min(gauge[0], gauge[1]) * frameCoverage, 1.0);
    let pxPerMM = Math.min(fullW, fullH) / shortMMBase;
    let pxPerMMX = pxPerMM;
    let pxPerMMY = pxPerMM;
    let gateRectFull = [0, 0, fullW, fullH];
    let gateRadiusPx = -1.0;
    let gateCornerPx = 0.0;
    let carrierRectFull = [0, 0, 0, 0];
    let carrierCornerPx = 0.0;
    let carrierShadowPx = -1.0;
    let carrierFilingPx = 0.0;
    let carrierCellPx = 1.0;
    if (edge) {
      const eLeft = Math.max(0, Number(edge.left) || 0);
      const eRight = Math.max(0, Number(edge.right) || 0);
      const eTop = Math.max(0, Number(edge.top) || 0);
      const eBottom = Math.max(0, Number(edge.bottom) || 0);
      const eCarrier = Math.max(0, Number(edge.carrier) || 0);
      const innerW = Math.max(1, fullW - eLeft - eRight);
      const innerH = Math.max(1, fullH - eTop - eBottom);
      const shortPx = Math.min(innerW, innerH);
      pxPerMM = shortPx / shortMMBase;
      pxPerMMX = pxPerMM;
      pxPerMMY = pxPerMM;
      gateRectFull = [eLeft, eTop, fullW - eRight, fullH - eBottom];
      const fNum = Number.isFinite(edge.fNumber) && edge.fNumber > 0 ? edge.fNumber : 2.0;
      const cone = 0.15 / (2.0 * fNum);
      const fringe = Math.sqrt(0.00055 * 0.15) / 2.0;
      gateRadiusPx = Math.sqrt(cone * cone + fringe * fringe) * pxPerMM;
      gateCornerPx = Math.min(0.15 * pxPerMM, shortPx / 2.0);
      if (eCarrier > 0) {
        const narrowest = Math.min(eLeft, eRight, eTop, eBottom) - eCarrier;
        carrierRectFull = [eCarrier, eCarrier, fullW - eCarrier, fullH - eCarrier];
        carrierCornerPx = Math.min(0.3 * pxPerMM, Math.max(narrowest, 0));
        carrierShadowPx = 0.15 * pxPerMM;
        carrierFilingPx = Math.min(0.025 * pxPerMM, Math.max(narrowest, 0) / 4.0);
        carrierCellPx = Math.max(2.0 * pxPerMM, 1.0);
      }
    }
    const gateRectLocal = [
      gateRectFull[0] - roiX,
      gateRectFull[1] - roiY,
      gateRectFull[2] - roiX,
      gateRectFull[3] - roiY,
    ];

    // Scene light + white balance + lens filter spectral gains
    const baseTemp = Number.isFinite(controls.temperature) ? controls.temperature : 6504;
    const effTemp = Number.isFinite(controls.sceneKelvin) && controls.sceneKelvin > 0
      ? clamp(1e6 / Math.max(1e6 / 25000, 1e6 / controls.sceneKelvin + (1e6 / baseTemp - 1e6 / 6504)), 1000, 25000)
      : baseTemp;
    const wbRaw = whiteBalanceGains(effTemp, controls.tint);
    const filtG = lensFilterGains(controls.filters, controls.filterMetering);
    const wb = [wbRaw[0] * filtG[0], wbRaw[1] * filtG[1], wbRaw[2] * filtG[2]];

    const exposureEv = controls.ev ?? controls.exposure ?? 0;
    const baseGrainScale = clamp(controls.grain ?? 1.0, 0, 3);
    const haloScaleRaw = profile.halation !== undefined
      ? (profile.halation <= -6 ? 0 : Math.pow(2, profile.halation))
      : (controls.halation ?? 1.0);
    const haloScale = clamp(haloScaleRaw, 0, 3);
    const dirScale = clamp(profile.couplers ?? controls.couplers ?? 1.0, 0, 3);
    const bleachBypass = clamp(profile.bleach ?? controls.bleachBypass ?? 0.0, 0, 1);
    const seed = (controls.seed ?? 0x46494c4d) >>> 0;
    const cameraPreflash = clamp(controls.cameraPreflash ?? profile.cameraPreflash ?? 0, 0, 0.25);
    const hdrHeadroom = Math.max(controls.sceneHeadroom ?? 1.0, 1.0);
    const hdrRange = clamp(profile.hdrRange ?? controls.hdrRange ?? 1.0, 0, 1.0);
    const hdrRollOff = clamp(profile.hdrRollOff ?? controls.hdrRollOff ?? 1.0, 0, 2.0);

    // W14: Pre-emulsion creative scene shaping (highlights, shadows, saturation, vibrance).
    const sceneHighlights = clamp(Number.isFinite(controls.highlights) ? controls.highlights : 0, -1, 1);
    const sceneShadows = clamp(Number.isFinite(controls.shadows) ? controls.shadows : 0, -1, 1);
    const sceneSatOffset = clamp((Number.isFinite(controls.saturation) ? controls.saturation : 1) - 1.0, -1, 1);
    const sceneVibrance = clamp(Number.isFinite(controls.vibrance) ? controls.vibrance : 0, -1, 1);

    // 1. UpstreamExposeParamsGPU (112 B)
    const upAb = new ArrayBuffer(112);
    const upU = new Uint32Array(upAb);
    const upF = new Float32Array(upAb);
    upU[0] = width;
    upU[1] = height;
    upU[2] = 97;
    upU[3] = 0;
    upU[4] = 0;
    upU[5] = width;
    upU[6] = height;
    upF[7] = Math.pow(2, exposureEv);
    upU[8] = 1;
    upF[9] = wb[0];
    upF[10] = wb[1];
    upF[11] = wb[2];
    upF[12] = cameraPreflash;
    upF[13] = hdrHeadroom;
    upF[14] = hdrRange;
    upF[15] = hdrRollOff;
    upF.set(gateRectLocal, 16);
    upF.set([gateRadiusPx, gateCornerPx, 0, 0], 20);
    upF.set([sceneHighlights, sceneShadows, sceneSatOffset, sceneVibrance], 24);
    const uboUp = mkUbo(upAb, "UpUbo");

    // 2. Halation pyramid downsample + blur (including haze, base thickness, anti-halation, pressure plate, spectrum, colour)
    const dsUbos = s.haloChain.map((lvl) => {
      const ab = new ArrayBuffer(16);
      new Uint32Array(ab).set([lvl.srcW, lvl.srcH, lvl.dstW, lvl.dstH]);
      return mkUbo(ab, "DsUbo");
    });

    const mkBlur = (bw, bh, dx, dy, sR, sG, sB, rad, lbl) => {
      const ab = new ArrayBuffer(48);
      const u = new Uint32Array(ab);
      const i = new Int32Array(ab);
      const f = new Float32Array(ab);
      u[0] = bw;
      u[1] = bh;
      i[2] = dx;
      i[3] = dy;
      f[4] = sR;
      f[5] = sG;
      f[6] = sB;
      i[8] = rad;
      return mkUbo(ab, lbl);
    };

    const haloActive = haloScale > 0 && stock.halo_mm && stock.halo_mm.length > 0;
    const haloScaleFactor = s.haloW / Math.max(width, 1);
    const haloHazeUM = Number(profile.halationHaze ?? controls.halationHaze ?? 0) || 0;
    const baseThick = clamp(Number(profile.baseThickness ?? controls.baseThickness ?? 1.0), 0.25, 4.0);
    const haloSigMm = haloActive ? (haloHazeUM > 0 ? haloHazeUM * 0.001 : stock.halo_mm[0]) * baseThick : 0;
    const haloSigPx = haloSigMm * pxPerMM * haloScaleFactor;
    const haloRad = haloActive ? clampCeil(3.0 * haloSigPx, 0, 64) : 0;
    const uboHaloH = mkBlur(s.haloW, s.haloH, 1, 0, haloSigPx, haloSigPx, haloSigPx, haloRad, "HaloH");
    const uboHaloV = mkBlur(s.haloW, s.haloH, 0, 1, haloSigPx, haloSigPx, haloSigPx, haloRad, "HaloV");

    const haloW = [0, 0, 0, 0];
    const baseHaloRgb =
      Array.isArray(stock.halo_strength_rgb) && stock.halo_strength_rgb.length >= 3
        ? stock.halo_strength_rgb
        : stock.halo_weights && stock.halo_weights.length > 0
          ? [stock.halo_weights[0], stock.halo_weights[1] ?? stock.halo_weights[0] * 0.25, stock.halo_weights[2] ?? stock.halo_weights[0] * 0.08]
          : null;
    if (haloActive && baseHaloRgb) {
      // Phase 1 parity: use per-channel returned-to-direct ratio r_c directly and convert
      // to normalized blend weight w_c = r_c / (1 + r_c) capped at 0.85 (matching gpu_params.hpp).
      const ahScale = clamp(Number(profile.antiHalation ?? controls.antiHalation ?? 1.0), 0, 2);
      const ahMult = Math.exp((1.0 - ahScale) * 0.8);
      const plateMult = 1.0 + 0.8 * clamp(Number(profile.pressurePlate ?? controls.pressurePlate ?? 0), 0, 1);
      const retOverride = profile.halationReturn ?? controls.halationReturn;
      let rR = Math.max(baseHaloRgb[0], 0);
      let rG = Math.max(baseHaloRgb[1], 0);
      let rB = Math.max(baseHaloRgb[2], 0);
      if (Number.isFinite(retOverride) && retOverride >= 0) {
        if (rR > 1e-6) {
          const sRatio = retOverride / rR;
          rR *= sRatio;
          rG *= sRatio;
          rB *= sRatio;
        } else {
          rR = retOverride;
          rG = retOverride * 0.13;
          rB = retOverride * 0.03;
        }
      }
      const effMult = haloScale * ahMult * plateMult;
      rR *= effMult;
      rG *= effMult;
      rB *= effMult;
      const sc = clamp(Number(profile.halationColour ?? controls.halationColour ?? 0), 0, 1);
      rG += sc * (rR - rG);
      rB += sc * (rR - rB);
      const hSpec = profile.halationSpectrum ?? controls.halationSpectrum;
      if (Array.isArray(hSpec) && hSpec.length === 7) {
        rR *= Math.pow(2, 0.25 * hSpec[4] + 0.50 * hSpec[5] + 0.25 * hSpec[6]);
        rG *= Math.pow(2, 0.25 * hSpec[2] + 0.50 * hSpec[3] + 0.25 * hSpec[4]);
        rB *= Math.pow(2, 0.25 * hSpec[0] + 0.50 * hSpec[1] + 0.25 * hSpec[2]);
      }
      haloW[0] = clamp(rR / (1.0 + rR), 0, 0.85);
      haloW[1] = clamp(rG / (1.0 + rG), 0, 0.85);
      haloW[2] = clamp(rB / (1.0 + rB), 0, 0.85);
    }

    const mtfR = stock.mtf_sigma_mm[0] * pxPerMM;
    const mtfG = stock.mtf_sigma_mm[1] * pxPerMM;
    const mtfB = stock.mtf_sigma_mm[2] * pxPerMM;
    const mtfRad = clampCeil(3.0 * Math.max(mtfR, mtfG, mtfB), 0, 48);
    const uboMtfH = mkBlur(width, height, 1, 0, mtfR, mtfG, mtfB, mtfRad, "MtfH");
    const uboMtfV = mkBlur(width, height, 0, 1, mtfR, mtfG, mtfB, mtfRad, "MtfV");

    const fringeAmt = clamp(Number(profile.chromaticFringeAmount ?? controls.chromaticFringeAmount ?? 0), 0, 1);
    const fringeRadMM = (Number(profile.chromaticFringeRadius ?? controls.chromaticFringeRadius ?? 0) || 0) * 0.001;
    let adjMM = stock.adjacency_mm;
    if (fringeAmt > 1e-4 && fringeRadMM > adjMM) {
      adjMM += fringeAmt * (fringeRadMM - adjMM);
    }
    const dirSig = dirScale > 0 ? adjMM * pxPerMM : 0;
    const dirRad = dirScale > 0 ? clampCeil(3.0 * dirSig, 0, 48) : 0;
    const uboDirH = mkBlur(width, height, 1, 0, dirSig, dirSig, dirSig, dirRad, "DirH");
    const uboDirV = mkBlur(width, height, 0, 1, dirSig, dirSig, dirSig, dirRad, "DirV");

    const dmaxInv = [
      1 / Math.max(stock.d_max[0], 1e-4),
      1 / Math.max(stock.d_max[1], 1e-4),
      1 / Math.max(stock.d_max[2], 1e-4),
      0,
    ];

    // Extended grain, mottle, and FilmGrain.Look controls
    const mottleMenuMap = { none: 0, light: 0.2, moderate: 0.45, heavy: 0.7, maximum: 0.9 };
    const mottleChoice = profile.grainMottle ?? controls.grainMottle;
    const effMottleShare =
      typeof mottleChoice === "number"
        ? clamp(mottleChoice, 0, 0.9)
        : Object.hasOwn(mottleMenuMap, mottleChoice)
          ? mottleMenuMap[mottleChoice]
          : stock.grain_mottle_share;
    const effMotRatio =
      typeof mottleChoice === "number" || Object.hasOwn(mottleMenuMap, mottleChoice)
        ? 8.0
        : Math.max(stock.grain_mottle_ratio || 4.0, 1.0);

    let effGrainScale = baseGrainScale * expiredGrainMult;
    let clumpMM = stock.grain_clump_mm;
    let rho = clamp(stock.grain_luma_corr ?? 0.6, 0, 0.999);
    const gwScale = [1, 1, 1];
    if ((profile.grainModel ?? controls.grainModel) === "film") {
      const fgSize = clamp(Number(profile.filmGrainSize ?? controls.filmGrainSize ?? 1.0), 0.5, 4.0);
      const fgSoft = clamp(Number(profile.filmScanSoftness ?? controls.filmScanSoftness ?? 1.0), 0.5, 4.0);
      const fgCol = clamp(Number(profile.filmColourGrain ?? controls.filmColourGrain ?? 1.0), 0.0, 1.0);
      effGrainScale = (baseGrainScale / fgSize) * expiredGrainMult;
      clumpMM = stock.grain_clump_mm * fgSize * fgSoft;
      rho = clamp(1.0 - fgCol, 0, 0.999);
      gwScale[0] = Math.max(Number(profile.filmRedLayer ?? controls.filmRedLayer ?? 1.0), 0);
      gwScale[1] = Math.max(Number(profile.filmGreenLayer ?? controls.filmGreenLayer ?? 1.0), 0);
      gwScale[2] = Math.max(Number(profile.filmBlueLayer ?? controls.filmBlueLayer ?? 1.0), 0);
    }

    let uboPreDir = null;
    let uboFin = null;
    const rmsBase = stock.grain_rms_48um * effGrainScale;

    if (isMono) {
      // DevelopFinalizeMonoParamsGPU (144 B)
      const ab = new ArrayBuffer(144);
      const u = new Uint32Array(ab);
      const f = new Float32Array(ab);
      u[0] = width;
      u[1] = height;
      u[2] = fullW;
      u[3] = fullH;
      u[4] = roiX;
      u[5] = roiY;
      u[6] = 0;
      u[7] = 0;
      u[8] = s.haloW;
      u[9] = s.haloH;
      u[10] = 256;
      u[11] = seed;
      f[12] = stock.hd_logh_min;
      f[13] = stock.hd_logh_max;
      f[14] = haloW[0];
      f[15] = rmsBase;
      f.set([pxPerMMX, pxPerMMY, clumpMM, rmsBase > 0 ? 1.0 : 0.0], 16);
      f.set([effMottleShare, effMotRatio, 0.5, 0.0], 20);
      f.set(carrierRectFull, 28);
      f.set([carrierCornerPx, carrierShadowPx, carrierFilingPx, carrierCellPx], 32);
      uboFin = mkUbo(ab, "MonoFinUbo");
    } else {
      // DevelopPreDirParamsGPU (112 B)
      const pdAb = new ArrayBuffer(112);
      const pdU = new Uint32Array(pdAb);
      const pdF = new Float32Array(pdAb);
      pdU[0] = width;
      pdU[1] = height;
      pdU[2] = fullW;
      pdU[3] = fullH;
      pdU[4] = roiX;
      pdU[5] = roiY;
      pdU[6] = s.haloW;
      pdU[7] = s.haloH;
      pdU[8] = 256;
      pdU[9] = stock.polarity;
      pdF[10] = stock.hd_logh_min;
      pdF[11] = stock.hd_logh_max;
      pdF.set(haloW, 12);
      pdF.set(dmaxInv, 16);
      pdF.set([stock.dir_kappa[0], stock.dir_kappa[1], stock.dir_kappa[2], 0], 20);
      pdF.set([stock.dir_gamma[0], stock.dir_gamma[1], stock.dir_gamma[2], 0], 24);
      uboPreDir = mkUbo(pdAb, "PreDirUbo");

      // DevelopFinalizeU16ParamsGPU (272 B)
      const dfAb = new ArrayBuffer(272);
      const dfU = new Uint32Array(dfAb);
      const dfF = new Float32Array(dfAb);
      dfU[0] = width;
      dfU[1] = height;
      dfU[2] = fullW;
      dfU[3] = fullH;
      dfU[4] = roiX;
      dfU[5] = roiY;
      dfU[6] = 0;
      dfU[7] = 0;
      dfU[8] = s.haloW;
      dfU[9] = s.haloH;
      dfU[10] = 256;
      dfU[11] = stock.polarity;
      dfF[12] = stock.hd_logh_min;
      dfF[13] = stock.hd_logh_max;
      dfF[14] = bleachBypass;
      dfU[15] = seed;
      dfF.set(haloW, 16);
      dfF.set(dmaxInv, 20);
      dfF.set([stock.dir_kappa[0], stock.dir_kappa[1], stock.dir_kappa[2], 0], 24);
      if (dirScale > 0) {
        const m = stock.dir_matrix;
        const selfS = clamp(Number(profile.couplerSelf ?? controls.couplerSelf ?? 1.0), 0, 3);
        const reachS = clamp(Number(profile.couplerReach ?? controls.couplerReach ?? 1.0), 0, 3);
        const rgS = clamp(Number(profile.couplerRedGreen ?? controls.couplerRedGreen ?? 1.0), 0, 3);
        const gbS = clamp(Number(profile.couplerGreenBlue ?? controls.couplerGreenBlue ?? 1.0), 0, 3);
        const rbS = Math.sqrt(rgS * gbS);
        dfF.set([m[0] * dirScale * selfS, m[1] * dirScale * reachS * rgS, m[2] * dirScale * reachS * rbS, 0], 28);
        dfF.set([m[3] * dirScale * reachS * rgS, m[4] * dirScale * selfS, m[5] * dirScale * reachS * gbS, 0], 32);
        dfF.set([m[6] * dirScale * reachS * rbS, m[7] * dirScale * reachS * gbS, m[8] * dirScale * selfS, 0], 36);
      }
      const gw = stock.grain_layer_weights;
      dfF.set([rmsBase * gw[0] * gwScale[0], rmsBase * gw[1] * gwScale[1], rmsBase * gw[2] * gwScale[2], rmsBase > 0 ? 1.0 : 0.0], 40);
      dfF.set([pxPerMMX, pxPerMMY, clumpMM, rho], 44);
      dfF.set([effMottleShare, effMotRatio, 0.5, 0.0], 48);
      dfF.set([stock.dir_gamma[0], stock.dir_gamma[1], stock.dir_gamma[2], 0], 56);
      dfF.set(carrierRectFull, 60);
      dfF.set([carrierCornerPx, carrierShadowPx, carrierFilingPx, carrierCellPx], 64);
      uboFin = mkUbo(dfAb, "ColorFinUbo");
    }

    // 3. Medium + OutputGrade + Display UBO
    let deliverStem = "";
    let uboDeliver = null;
    const screenEv = profile.screenExposure ?? controls.screenExposure ?? 0;
    const rawGrade = clamp(profile.screenGrade ?? controls.screenGrade ?? 2.0, 0.0, 5.0);
    const screenCMY = [
      profile.screenCyan ?? controls.screenCyan ?? controls.screenCMY?.[0] ?? 0,
      profile.screenMagenta ?? controls.screenMagenta ?? controls.screenCMY?.[1] ?? 0,
      profile.screenYellow ?? controls.screenYellow ?? controls.screenCMY?.[2] ?? 0,
    ];
    let shadowDetail = clamp(Number(profile.shadowDetail ?? controls.shadowDetail ?? 0), 0, 1);
    let highlightDetail = clamp(Number(profile.highlightDetail ?? controls.highlightDetail ?? 0), 0, 1);
    let labContrastDelta = 0;
    let labSatDelta = 0;
    if (mediumId === "lab-scan") {
      const dodging = clamp(Number(profile.labScanDodging ?? controls.labScanDodging ?? 1.0), 0, 2);
      const look = clamp(Number(profile.labScanLook ?? controls.labScanLook ?? 1.0), 0, 1);
      shadowDetail = clamp(shadowDetail + (dodging - 1.0) * 0.25, 0, 1);
      highlightDetail = clamp(highlightDetail + (dodging - 1.0) * 0.15, 0, 1);
      labContrastDelta = (look - 1.0) * 0.14;
      if (!isMono) labSatDelta = (look - 1.0) * 0.12;
    }
    const surfaceReflMap = { clean: 0, glossy: 0.004, lustre: 0.010, matte: 0.022 };
    const printSurface = profile.printSurface ?? controls.printSurface ?? "clean";
    const viewingFlare = medium.kind === "paper" ? (surfaceReflMap[printSurface] ?? 0) : 0;
    const printerPreflash = clamp(Number(profile.printerPreflash ?? controls.printerPreflash ?? 0), 0, 0.10);

    const autoMeter =
      digitalStyleCode === 3
        ? meterDigitalAutoLevels(
            sceneF32,
            width,
            height,
            stock,
            sh,
            exposureEv,
            wb,
            gateRadiusPx >= 0 ? gateRectLocal : null,
          )
        : { shift: [0, 0, 0], positiveLiftEv: 0 };
    const displayInfo = {
      gamutMode,
      transferMode: 0, // sRGB transfer
      ditherBits: bitDepth === 8 ? 8 : 0,
      originX: roiX,
      originY: roiY,
    };

    if (medium.kind === "direct") {
      deliverStem = isMono ? "fused_direct_view_mono_frag" : "fused_direct_view_frag";
      const ab = new ArrayBuffer(256);
      const u = new Uint32Array(ab);
      const f = new Float32Array(ab);
      u[0] = width;
      u[1] = height;
      u[2] = 33;
      u[3] = 0;
      f.set([stock.d_max[0], stock.d_max[1], stock.d_max[2], mediumId === "negative" ? 0.0 : shadowDetail], 4);
      f.set([stock.silver_xyz_attn[0], stock.silver_xyz_attn[1], stock.silver_xyz_attn[2], 0], 8);
      const effectiveGainEv = screenEv + autoMeter.positiveLiftEv;
      f.set([Math.pow(2, effectiveGainEv), viewingFlare, isMono ? 1.0 : 0.0, mediumId === "negative" ? 0.0 : highlightDetail], 12);
      writeOutputGrade(u, f, 64, controls, labContrastDelta, labSatDelta);
      writeDisplayParams(u, f, 224, displayInfo);
      uboDeliver = mkUbo(ab, "DirectViewUbo");
    } else if (medium.kind === "digital") {
      deliverStem = isMono ? "fused_digital_mono_frag" : "fused_digital_frag";
      const ab = new ArrayBuffer(608);
      const u = new Uint32Array(ab);
      const f = new Float32Array(ab);
      u[0] = width;
      u[1] = height;
      u[2] = 33;
      u[3] = stock.polarity;
      f.set([stock.d_max[0], stock.d_max[1], stock.d_max[2], isMono ? 1.0 : 0.0], 4);
      if (isCineonLog) {
        const baseAnchor = stock.cineon_anchor_log_h || stock.digital_anchor_log_h;
        let anchor = [baseAnchor[0], baseAnchor[1], baseAnchor[2]];
        if (hasCustomCurve) {
          const pushGamma = Math.pow(2, clamp(pushStops, -2, 3) * 0.14);
          const pushSpeedLogH = clamp(pushStops, -2, 3) * 0.16 * LOG10_2;
          const lo = stock.hd_logh_min;
          const mgD = [0, 0, 0];
          for (let c = 0; c < 3; c++) {
            const ch = isMono ? 0 : c;
            const raw = evalHdCurve(stock, ch, -curveShift[ch] + pushSpeedLogH);
            const d0 = evalHdCurve(stock, ch, lo);
            mgD[c] = (pushStops !== 0 ? d0 + (raw - d0) * pushGamma : raw) + curveFog[ch];
          }
          const recvSens = sh.telecine_rp180;
          for (let c = 0; c < 3; c++) {
            let e = 0;
            for (let w = 0; w < SPECTRAL_BANDS; w++) {
              let D = stock.base_mask[w];
              if (isMono) {
                D += mgD[0] * stock.unit_dyes[0][w];
              } else {
                D += mgD[0] * stock.unit_dyes[0][w] + mgD[1] * stock.unit_dyes[1][w] + mgD[2] * stock.unit_dyes[2][w];
              }
              e += Math.exp(-D * LN10) * recvSens[c][w];
            }
            anchor[c] = Math.log10(Math.max(e, 1e-12));
          }
        }
        if (bleachBypass > 0 && !isMono && stock.midgrey_d) {
          const midSilver = bleachBypass * (0.2126 * stock.midgrey_d[0] + 0.7152 * stock.midgrey_d[1] + 0.0722 * stock.midgrey_d[2]);
          for (let c = 0; c < 3; c++) anchor[c] -= midSilver * silverRecvAttn[c];
        }
        f.set([anchor[0], anchor[1], anchor[2], 1.0], 8);
        f.set([silverRecvAttn[0], silverRecvAttn[1], silverRecvAttn[2], 0], 12);
        f.set([0, 0, 0, 0], 16);
        f.set([1.0, 0.0, 0.0, 0.0], 20);
        f.set([0.0, 0.0, 0.0, 4], 24);
        f.set([1, 0, 0, 0], 28);
        f.set([0, 1, 0, 0], 32);
        f.set([0, 0, 1, 0], 36);
        writeOutputGrade(u, f, 416, {}, 0, 0);
        writeDisplayParams(u, f, 576, { gamutMode: 2, transferMode: 2, ditherBits: 0, originX: roiX, originY: roiY });
      } else {
        f.set([
          stock.digital_anchor_log_h[0],
          stock.digital_anchor_log_h[1],
          stock.digital_anchor_log_h[2],
          stock.digital_gamma,
        ], 8);
        f.set([silverRecvAttn[0], silverRecvAttn[1], silverRecvAttn[2], 0], 12);
        if (digitalStyleCode === 0) {
          f.set([screenCMY[0], screenCMY[1], screenCMY[2], screenEv], 16);
          f.set([Math.max(0.25, rawGrade * 0.5), 0.65, 0.15, 0.0], 20);
        } else {
          f.set([
            screenCMY[0] * 0.30 + autoMeter.shift[0],
            screenCMY[1] * 0.30 + autoMeter.shift[1],
            screenCMY[2] * 0.30 + autoMeter.shift[2],
            screenEv,
          ], 16);
          f.set([rawGrade, 0.65, 0.15, 0.0], 20);
        }
        f.set([0.0, 0.0, 0.0, digitalStyleCode], 24);
        if (isMono) {
          f.set([1, 0, 0, shadowDetail], 28);
          f.set([0, 1, 0, highlightDetail], 32);
          f.set([0, 0, 1, 0], 36);
        } else {
          // Calibrated Display P3 receiver -> working linear Rec.2020 (matches render_graph.cpp)
          f.set([0.753833, 0.1985974, 0.0475696, shadowDetail], 28);
          f.set([0.0457438, 0.9417772, 0.0124789, highlightDetail], 32);
          f.set([-0.0012103, 0.0176017, 0.9836086, 0], 36);
        }
        writeOutputGrade(u, f, 416, controls, labContrastDelta, labSatDelta);
        writeDisplayParams(u, f, 576, displayInfo);
      }
      uboDeliver = mkUbo(ab, "DigitalOutUbo");
    } else {
      deliverStem = isMono ? "fused_print_display_mono_frag" : "fused_print_display_frag";
      const ab = new ArrayBuffer(560);
      const u = new Uint32Array(ab);
      const f = new Float32Array(ab);
      u[0] = width;
      u[1] = height;
      u[2] = 33;
      u[3] = 256;
      f[4] = printOrPaper.hd_logh_min;
      f[5] = printOrPaper.hd_logh_max;
      u[6] = 0;
      f[7] = 0.0;
      f.set([stock.d_max[0], stock.d_max[1], stock.d_max[2], 0], 8);
      f.set([printOrPaper.d_max[0], printOrPaper.d_max[1], printOrPaper.d_max[2], 0], 12);
      f.set([silverRecvAttn[0], silverRecvAttn[1], silverRecvAttn[2], paperMidLogH], 16);

      const printerEv = printerEnabled ? (Number(profile.printerExposure ?? controls.printerExposure ?? 0) || 0) : 0;
      const evLogH = (screenEv + printerEv) * LOG10_2;
      if (medium.kind === "print") {
        const pR = profile.printerRed ?? controls.printerRed ?? controls.printerLights?.[0] ?? 25;
        const pG = profile.printerGreen ?? controls.printerGreen ?? controls.printerLights?.[1] ?? 25;
        const pB = profile.printerBlue ?? controls.printerBlue ?? controls.printerLights?.[2] ?? 25;
        f.set([(pR - 25) * 0.025 + evLogH, (pG - 25) * 0.025 + evLogH, (pB - 25) * 0.025 + evLogH, printerPreflash], 20);
      } else if (printerEnabled) {
        const pM = clamp(Number(profile.printerMagenta ?? controls.printerMagenta ?? 0.4), 0, 1.2);
        const pY = clamp(Number(profile.printerYellow ?? controls.printerYellow ?? 0.5), 0, 1.2);
        f.set([evLogH, evLogH - (pM - 0.4), evLogH - (pY - 0.5), printerPreflash], 20);
      } else {
        // W18: screenCMY belongs only to Digital Reference / Lab Scan, never reflection color paper.
        f.set([evLogH, evLogH, evLogH, printerPreflash], 20);
      }
      const printPosWorking =
        printOrPaper.hd_256 &&
        printOrPaper.hd_256[0] &&
        printOrPaper.hd_256[0][255] < printOrPaper.hd_256[0][0];
      f.set([viewingFlare, shadowDetail, highlightDetail, printPosWorking ? -1.0 : 1.0], 24);
      writeOutputGrade(u, f, 368, controls, labContrastDelta, labSatDelta);
      writeDisplayParams(u, f, 528, displayInfo);
      uboDeliver = mkUbo(ab, "PrintDispUbo");
    }

    try {
      await this._submitChecked((enc) => {
        this._dispatchCompute(enc, "upstream_expose", {
          buffers: [uboUp],
          textures: [s.texScene, texExpLut, s.texExp],
        }, width, height);

        // Halation pyramid
        let prevTex = s.texExp;
        for (let i = 0; i < s.haloChain.length; i++) {
          const lvl = s.haloChain[i];
          this._dispatchCompute(enc, "pyramid_downsample", {
            buffers: [dsUbos[i]],
            textures: [prevTex, lvl.tex],
          }, lvl.dstW, lvl.dstH);
          prevTex = lvl.tex;
        }
        const haloTex = prevTex;
        if (haloRad > 0) {
          this._dispatchCompute(enc, "separable_blur_h16", {
            buffers: [uboHaloH],
            textures: [haloTex, s.texHaloTmp],
          }, s.haloW, s.haloH, 1, 128, 1, 1);
          this._dispatchCompute(enc, "separable_blur_v16", {
            buffers: [uboHaloV],
            textures: [s.texHaloTmp, haloTex],
          }, s.haloW, s.haloH, 1, 4, 64, 1);
        }

        // Emulsion MTF
        let mtfSrc = s.texExp;
        if (mtfRad > 0) {
          this._dispatchCompute(enc, "separable_blur_h16", {
            buffers: [uboMtfH],
            textures: [s.texExp, s.texTmpA],
          }, width, height, 1, 128, 1, 1);
          this._dispatchCompute(enc, "separable_blur_v16", {
            buffers: [uboMtfV],
            textures: [s.texTmpA, s.texTmpB],
          }, width, height, 1, 4, 64, 1);
          mtfSrc = s.texTmpB;
        }

        if (isMono) {
          this._dispatchCompute(enc, "develop_finalize_mono_r32f", {
            buffers: [uboFin, bufHd],
            textures: [mtfSrc, haloTex, s.texDev],
          }, width, height);
        } else {
          this._dispatchCompute(enc, "develop_pre_dir", {
            buffers: [uboPreDir, bufHd],
            textures: [mtfSrc, haloTex, s.texTmpA],
          }, width, height);
          let dirSrc = s.texTmpA;
          if (dirRad > 0) {
            const scratchTex = mtfSrc === s.texTmpB ? s.texExp : s.texTmpB;
            this._dispatchCompute(enc, "separable_blur_h16", {
              buffers: [uboDirH],
              textures: [s.texTmpA, scratchTex],
            }, width, height, 1, 128, 1, 1);
            this._dispatchCompute(enc, "separable_blur_v16", {
              buffers: [uboDirV],
              textures: [scratchTex, s.texTmpA],
            }, width, height, 1, 4, 64, 1);
          }
          this._dispatchCompute(enc, "develop_finalize_u16", {
            buffers: [uboFin, bufHd],
            textures: [mtfSrc, haloTex, dirSrc, s.texDev],
          }, width, height);
        }

        // Fused Medium + OutputGrade + Display Delivery
        if (medium.kind === "direct") {
          this._drawFullscreen(enc, deliverStem, s.texOut, outFormat, {
            buffers: [uboDeliver],
            textures: [s.texDev, lutPrintToXyz],
          });
        } else if (medium.kind === "digital") {
          this._drawFullscreen(enc, deliverStem, s.texOut, outFormat, {
            buffers: [uboDeliver],
            textures: [s.texDev, lutFilmToRecv],
          });
        } else {
          this._drawFullscreen(enc, deliverStem, s.texOut, outFormat, {
            buffers: [uboDeliver, bufPrintHd],
            textures: [s.texDev, lutFilmToRecv, lutPrintToXyz],
          });
        }
      }, `develop:${stock.id}`);
    } finally {
      for (const b of tempBuffers) b.destroy();
    }

    if (stale()) return null;

    // Readback final texture to Uint8ClampedArray (8-bit) or Uint16Array (16-bit)
    const bpp = bitDepth === 16 ? 8 : 4;
    const unalignedBpr = width * bpp;
    const alignedBpr = Math.ceil(unalignedBpr / 256) * 256;
    const readBuf = this.device.createBuffer({
      label: "VogelReadback",
      size: alignedBpr * height,
      usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
    });
    try {
      await this._submitChecked((enc) => {
        enc.copyTextureToBuffer(
          { texture: s.texOut },
          { buffer: readBuf, bytesPerRow: alignedBpr, rowsPerImage: height },
          { width, height, depthOrArrayLayers: 1 },
        );
      }, "readback");

      await readBuf.mapAsync(GPUMapMode.READ);
      const mapped = new Uint8Array(readBuf.getMappedRange());
      let pixels;
      if (bitDepth === 8) {
        pixels = new Uint8ClampedArray(width * height * 4);
        for (let row = 0; row < height; row++) {
          pixels.set(
            mapped.subarray(row * alignedBpr, row * alignedBpr + unalignedBpr),
            row * unalignedBpr,
          );
        }
      } else {
        pixels = new Uint16Array(width * height * 4);
        const dv = new DataView(mapped.buffer, mapped.byteOffset, mapped.byteLength);
        for (let row = 0; row < height; row++) {
          const rowByte = row * alignedBpr;
          const outBase = row * width * 4;
          for (let i = 0; i < width * 4; i++) {
            const f16 = dv.getUint16(rowByte + i * 2, true);
            const val = clamp(float16ToFloat32(f16), 0, 1);
            pixels[outBase + i] = Math.round(val * 65535);
          }
        }
      }
      readBuf.unmap();
      return { pixels, width, height, elapsed: performance.now() - t0 };
    } finally {
      readBuf.destroy();
    }
  }

  dispose() {
    this.disposed = true;
    this.device.removeEventListener("uncapturederror", this._onUncapturedError);
    this._destroyScratch();
    for (const tex of this.lutCache.values()) tex.destroy();
    for (const buf of this.hdBufferCache.values()) buf.destroy();
    this.lutCache.clear();
    this.hdBufferCache.clear();
    this.device.destroy();
  }
}
