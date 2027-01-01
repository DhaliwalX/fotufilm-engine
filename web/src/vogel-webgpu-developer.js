// Thin WebGPU host adapter for the single-source C++ Vogel GPU film simulation engine.
// Runs the exact C++ FilmAssets + FilmGraph + EmulsionGrainEngine + FilmSession + FilmCAPI
// compiled to WebAssembly (`vogel/vogel.wasm`) over WebGPU Core Baseline (`requiredFeatures: []`),
// using the exact binary `vogel/full_catalog.ffpack` and compiled Slang WGSL shaders.
//
// Zero duplicated film science in JS: every spectral curve, LUT, halation kernel, DIR model,
// physical micro-emulsion crystal grain simulation, and delivery medium executes from the same
// C++ and Slang source code as macOS, iOS, and DaVinci Resolve OFX.
//
// Strict no-fallback contract: missing WebGPU support, device loss, shader/validation/OOM errors,
// or unsupported media throw explicit Errors rather than silently falling back to Halide WASM/CPU.

import { assetUrl, decodeRGBA } from "./engine.js";
import { whiteBalanceGains, packedGrade } from "./color-controls.js";
import { WebGpuPhotoPresenter } from "./vogel-webgpu-presenter.js";

const LOG10_2 = Math.LOG10E * Math.LN2;

// Must match ParamSlot in film-engine/src/wasm/vogel_wasm.cpp.
const SLOT = {
  MEDIUM: 0,
  EXPOSURE_EV: 1,
  PUSH_PULL_STOPS: 2,
  ENABLE_MTF: 3,
  ENABLE_HALATION: 4,
  ENABLE_DIR: 5,
  ENABLE_GRAIN: 6,
  BLEACH_BYPASS: 7,
  FRAME_SEED: 8,
  PRINT_EXPOSURE_EV: 9,
  PRINTER_LIGHTS_R: 10,
  PRINTER_LIGHTS_G: 11,
  PRINTER_LIGHTS_B: 12,
  DICHROIC_C: 13,
  DICHROIC_M: 14,
  DICHROIC_Y: 15,
  DIGITAL_PAPER_GRADE: 16,
  AUTO_EXPOSE: 17,
  ENABLE_OUTPUT_GRADE: 18,
  GRADE_CONTRAST: 19,
  GRADE_SATURATION: 20,
  DISPLAY_GAMUT: 21,
  DISPLAY_TRANSFER: 22,
  DISPLAY_DITHER_BITS: 23,
  GATE_WIDTH_MM: 24,
  GATE_HEIGHT_MM: 25,
  WB_R: 26,
  WB_G: 27,
  WB_B: 28,
  GRAIN_SCALE: 29,
  HALATION_SCALE: 30,
  DIR_SCALE: 31,
  DIGITAL_REF_STYLE: 32,
  CAMERA_PREFLASH: 33,
  HDR_HEADROOM: 34,
  HDR_RANGE: 35,
  HDR_ROLLOFF: 36,
  GRAIN_MOTTLE_SHARE: 37,
  GRAIN_MOTTLE_RATIO: 38,
  GRAIN_SIZE_SCALE: 39,
  GRAIN_LUMA_CORR: 40,
  GRAIN_LAYER_R: 41,
  GRAIN_LAYER_G: 42,
  GRAIN_LAYER_B: 43,
  GRAIN_SOFTNESS: 44,
  GRAIN_COLOUR_SCALE: 45,
  HALATION_RETURN_RATIO: 46,
  HALATION_SOURCE_COLOUR: 47,
  HALATION_HAZE_MM: 48,
  HALATION_RGB_R: 49,
  HALATION_RGB_G: 50,
  HALATION_RGB_B: 51,
  ANTI_HALATION_SCALE: 52,
  BASE_THICKNESS_SCALE: 53,
  PRESSURE_PLATE_REFL: 54,
  COUPLER_SELF_SCALE: 55,
  COUPLER_REACH_SCALE: 56,
  COUPLER_RG_SCALE: 57,
  COUPLER_GB_SCALE: 58,
  CHROMATIC_FRINGE_AMT: 59,
  CHROMATIC_FRINGE_MM: 60,
  CURVE_SHIFT_R: 61,
  CURVE_SHIFT_G: 62,
  CURVE_SHIFT_B: 63,
  CURVE_FOG_R: 64,
  CURVE_FOG_G: 65,
  CURVE_FOG_B: 66,
  PRINT_CORRECTION: 67,
  CALLIER_BLEND: 68,
  ENLARGER_KELVIN: 69,
  PRINT_VIEWING_KELVIN: 70,
  PRINT_PREFLASH: 71,
  VIEWING_FLARE: 72,
  SHADOW_DETAIL: 73,
  HIGHLIGHT_DETAIL: 74,
  NEG_VIEWING_MODE: 75,
  GRADE_MODE: 76,
  GRADE_LIFT_R: 77,
  GRADE_LIFT_G: 78,
  GRADE_LIFT_B: 79,
  GRADE_GAMMA_R: 80,
  GRADE_GAMMA_G: 81,
  GRADE_GAMMA_B: 82,
  GRADE_GAIN_R: 83,
  GRADE_GAIN_G: 84,
  GRADE_GAIN_B: 85,
  GATE_RECT_L: 86,
  GATE_RECT_T: 87,
  GATE_RECT_R: 88,
  GATE_RECT_B: 89,
  GATE_RADIUS_PX: 90,
  GATE_CORNER_PX: 91,
  CARRIER_RECT_L: 92,
  CARRIER_RECT_T: 93,
  CARRIER_RECT_R: 94,
  CARRIER_RECT_B: 95,
  CARRIER_CORNER_PX: 96,
  CARRIER_SHADOW_PX: 97,
  CARRIER_FILING_PX: 98,
  CARRIER_CELL_PX: 99,
  SCENE_HIGHLIGHTS: 100,
  SCENE_SHADOWS: 101,
  SCENE_SAT_OFFSET: 102,
  SCENE_VIBRANCE: 103,
  VC_MAGENTA: 104,
  VC_YELLOW: 105,
  PRINTER_PROFILE_ENABLED: 106,
  PRINTER_MAGENTA: 107,
  PRINTER_YELLOW: 108,
  PAPER_USE_SUBSTRATE: 109,
  LAB_SCAN_LOOK: 110,
  LAB_SCAN_SCALE_R: 111,
  LAB_SCAN_SCALE_G: 112,
  LAB_SCAN_SCALE_B: 113,
  LAB_SCAN_SHIFT_R: 114,
  LAB_SCAN_SHIFT_G: 115,
  LAB_SCAN_SHIFT_B: 116,
  RECEIVER_BANDS_R: 117,
  RECEIVER_BANDS_G: 118,
  RECEIVER_BANDS_B: 119,
  DISPLAY_SHOULDER_KNEE: 120,
  PRODUCER: 121,
  SCANNER_TIER: 122,
  SCANNER_ANCHOR_MODE: 123,
  SCANNER_CLEAR_R: 124,
  SCANNER_CLEAR_G: 125,
  SCANNER_CLEAR_B: 126,
  SCANNER_FLARE_R: 127,
  SCANNER_FLARE_G: 128,
  SCANNER_FLARE_B: 129,
  SCANNER_SEPARATION: 130,
  SCANNER_FORCE_LINEAR: 131,
  SCANNER_UNIFORM_SEP: 132,
  SCANNER_UNMIX_SCALE: 133,
  SCANNER_GAINS_R: 134,
  SCANNER_GAINS_G: 135,
  SCANNER_GAINS_B: 136,
  SCANNER_PEAKS_R: 137,
  SCANNER_PEAKS_G: 138,
  SCANNER_PEAKS_B: 139,
  SCANNER_BALANCE_MAX_D: 140,
  SCANNER_USE_BOUNDS: 141,
  SCANNER_MIN_R: 142,
  SCANNER_MIN_G: 143,
  SCANNER_MIN_B: 144,
  SCANNER_MAX_R: 145,
  SCANNER_MAX_G: 146,
  SCANNER_MAX_B: 147,
  SCANNER_OPAQUE_D: 148,
  DIGITAL_BASE_READ: 149,
  DIGITAL_AUTO_SHIFT_R: 150,
  DIGITAL_AUTO_SHIFT_G: 151,
  DIGITAL_AUTO_SHIFT_B: 152,
  DIGITAL_HAS_EXT_AUTO: 153,
  SCANNER_CHROMA_DENOISE: 154,
  SCANNER_LUMA_DENOISE: 155,
  SCANNER_DENOISE_DETAIL: 156,
  SCANNER_DENOISE_SIZE: 157,
  PRINT_TONE_MODE: 158,
  PRINT_TONE_MIDTONE_BIAS_EV: 159,
  PRINT_TONE_SHOULDER_PROTECT: 160,
  PRINT_TONE_SHADOW_OPEN: 161,
  PRINT_TONE_BPC_MODE: 162,
  PRINT_USER_TRIM_EV: 163,
  METER_RECT_X: 164,
  METER_RECT_Y: 165,
  METER_RECT_W: 166,
  METER_RECT_H: 167,
  DELIVERY_INTENT: 168,
  DELIVERY_LIMIT_GAMUT: 169,
  DELIVERY_FLAGS: 170,
  DELIVERY_CODE_LO: 171,
  DELIVERY_CODE_HI: 172,
  PRINT_FINISH_ENABLE: 173,
  PRINT_FINISH_GAIN_R: 174,
  PRINT_FINISH_GAIN_G: 175,
  PRINT_FINISH_GAIN_B: 176,
  PRINT_FINISH_HIGHLIGHTS: 177,
  PRINT_FINISH_SHADOWS: 178,
  PRINT_FINISH_SATURATION: 179,
  PRINT_FINISH_VIBRANCE: 180,
  METER_RECT_EXPLICIT: 181,
  PRINT_HDR_HEADROOM_STOPS: 182,
  PRINT_HDR_SHOULDER: 183,
  PRINT_HDR_SPECULAR_EXPAND: 184,
  PRINT_HDR_HIGHLIGHT_CHROMA: 185,
  EMULSION_GLOW_SCALE: 186,
  OUTPUT_SOFTNESS_SCALE: 187,
  LENS_OPTICS_PRESET: 188,
  BASE_THICKNESS_UM_OVERRIDE: 189,
  BASE_REFRACTIVE_INDEX_OVERRIDE: 190,
  BASE_SUPPORT_MODE: 191,
  COUNT: 192,
};

const MEDIUM_DIRECT = 0;
const MEDIUM_DIGITAL = 1;
const MEDIUM_PRINT = 2;
const MEDIUM_PAPER_COLOR = 3;
const MEDIUM_PAPER_VC = 4;
const MEDIUM_LAB_SCAN = 5;
const MEDIUM_TELECINE = 6;
// Picture stops per stop of printing light on a paper or print film, about three.
const PRINT_CONTRAST = 3;

const CINE_NEGATIVES = new Set([
  "vision500t",
  "vision200t",
  "vision250d",
  "vision50d",
  "vision500t5279",
  "vision2500t5218",
  "vision2expression500t",
  "exr100t",
  "eterna500",
  "eternavivid500",
  "eternavivid160",
  "reala500d",
  "f64d",
  "f250",
  "verita200d",
  "cinestill800t",
  "cinestill400d",
]);

const PRINT_ALIASES = {
  "vision-2383": "vision2383",
  vision2383: "vision2383",
  "vision-2393": "vision2393",
  vision2393: "vision2393",
  "eterna-cp": "eterna-cp",
  "eterna-cp-3521xd": "eterna-cp-3521xd",
  "exr-5386": "exr-5386",
  "agfa-cp30": "agfa-cp30",
  "kodak-2302": "kodak-2302",
};

const FORMAT_GAUGES = {
  "8mm": [4.88, 3.68],
  super8: [5.79, 4.01],
  "16mm": [12.5, 7.4],
  standard16: [10.26, 7.49],
  academy35: [21.95, 16.0],
  super35: [24.9, 18.7],
  "65mm": [52.48, 23.01],
  "35mm": [36.0, 24.0],
  "120": [56.0, 56.0],
  "4x5": [120.0, 95.0],
  instaxmini: [62.0, 46.0],
  instaxsquare: [62.0, 62.0],
  instaxwide: [99.0, 62.0],
};

// Physical support properties per gauge (matches FilmFormat.swift): [thicknessUM, refractiveIndex, frameHeightMM]
const FORMAT_BASES = {
  "8mm": [135.0, 1.48, 3.68],
  super8: [135.0, 1.48, 4.0],
  "16mm": [135.0, 1.48, 7.4],
  standard16: [135.0, 1.48, 7.49],
  academy35: [135.0, 1.48, 16.0],
  super35: [135.0, 1.48, 18.7],
  "65mm": [135.0, 1.48, 23.01],
  "35mm": [130.0, 1.48, 24.0],
  "120": [100.0, 1.48, 56.0],
  "4x5": [190.0, 1.61, 95.0],
};

/**
 * Resolves physical base-support overrides for slots 189..191 (matches FilmFormat.vogelSupportOverrides).
 * Returns [thicknessUM, refractiveIndex, supportMode] where all zeros keep the stock's native support.
 */
export function resolveVogelFormatSupport(formatId, stock, explicitMode = null) {
  const stockId = stock?.id || "";
  if (stock?.is_instant || stockId.startsWith("instax") || (formatId && formatId.startsWith("instax"))) {
    return [0.0, 0.0, 0];
  }
  const modeOverride = Number.isInteger(explicitMode) && explicitMode >= 0 && explicitMode <= 2
    ? explicitMode
    : null;
  const chosen = formatId ? FORMAT_BASES[formatId] : null;
  if (!chosen) {
    return [0.0, 0.0, modeOverride ?? 0];
  }
  // Infer stock native base from its declared gauge (defaulting to 35mm still, or Super35 for cine stocks)
  let nativeBase = CINE_NEGATIVES.has(stockId) ? FORMAT_BASES.super35 : FORMAT_BASES["35mm"];
  if (stock && Number.isFinite(stock.gauge_h) && stock.gauge_h > 0) {
    if (stock.gauge_h >= 80) nativeBase = FORMAT_BASES["4x5"];
    else if (stock.gauge_h >= 45) nativeBase = FORMAT_BASES["120"];
    else if (stock.gauge_h < 23.5) nativeBase = FORMAT_BASES.super35;
    else nativeBase = FORMAT_BASES["35mm"];
  }
  const sameBase = Math.abs(chosen[0] - nativeBase[0]) < 1e-3 && Math.abs(chosen[1] - nativeBase[1]) < 1e-3;
  if (sameBase) {
    return [0.0, 0.0, modeOverride ?? 0];
  }
  let supportMode = 0;
  if (stock?.is_mono) {
    if (chosen[2] >= 50.0) supportMode = 1;
    else if (chosen[2] <= 25.0) supportMode = 2;
  }
  return [chosen[0], chosen[1], modeOverride ?? supportMode];
}

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

const SRGB_SLOPE_AT_WHITE = 1.055 / 2.4;
const P3_TO_SRGB = [
  1.2249401, -0.2249404, 0.0,
  -0.0420569, 1.0420571, 0.0,
  -0.0196376, -0.0786361, 1.0982735,
];

// 4096-entry linear -> sRGB LUT: ~10x faster than Math.pow(c, 1/2.4) in JS for Normal / original frames.
const SRGB_LUT_SIZE = 4096;
const SRGB_LUT_8 = new Uint8Array(SRGB_LUT_SIZE + 1);
for (let i = 0; i <= SRGB_LUT_SIZE; i++) {
  const c = i / SRGB_LUT_SIZE;
  const s = c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
  SRGB_LUT_8[i] = Math.round(s * 255);
}

function linearToSrgb(v) {
  const c = clamp(v, 0, 1);
  return c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
}

function gradingEncode(linear) {
  if (linear <= 0.0031308) return linear * 12.92;
  if (linear >= 1) return 1 + (linear - 1) * SRGB_SLOPE_AT_WHITE;
  return 1.055 * Math.pow(linear, 1 / 2.4) - 0.055;
}

function gradingDecode(coded) {
  if (coded <= 0.04045) return coded / 12.92;
  if (coded >= 1) return 1 + (coded - 1) / SRGB_SLOPE_AT_WHITE;
  return Math.pow((coded + 0.055) / 1.055, 2.4);
}

function ease01(t) {
  const x = clamp(t, 0, 1);
  return x * x * (3 - 2 * x);
}

function smoothstep(edge0, edge1, x) {
  if (edge1 <= edge0) return x >= edge1 ? 1 : 0;
  return ease01((x - edge0) / (edge1 - edge0));
}

function stableGenPower(x, cap, p) {
  if (x <= 0 || cap <= 0) return 0;
  const u = x / cap;
  if (u <= 1) return x / Math.pow(1 + Math.pow(u, p), 1 / p);
  return cap / Math.pow(1 + Math.pow(1 / u, p), 1 / p);
}

// Exact parity with HDRFilmicDelivery.applyPrintHDR (HDRStillEncoding.swift) for No Film HDR.
export function applyPrintHdrLinearP3(
  linP3,
  width,
  height,
  { headroom = 3.0, shoulder = 0.5, specularExpansion = 0.0, highlightChroma = 0.65 } = {},
) {
  const nPix = width * height;
  if (nPix <= 0 || linP3.length < nPix * 4) return;
  const stops = clamp(headroom, 0.5, 4.0);
  const peakW = Math.pow(2, stops);
  const sh = clamp(shoulder, 0, 1);
  const specExp = clamp(specularExpansion, -1, 2);
  const chroma = clamp(highlightChroma, 0, 1);
  const knee = Math.max(0.85, 1.0 + (peakW - 1.0) * (0.42 - 0.30 * sh));
  const cap = Math.max(peakW - knee, 0.05);
  const power = 3.2 - 1.7 * sh;
  const gammaSpec = Math.pow(2, 0.35 * specExp);
  const rampSpan = clamp(stops * 0.75, 0.8, 2.0);
  const doSpec = Math.abs(specExp) > 1e-4;
  const doChroma = chroma < 0.999;

  for (let i = 0, p = 0; i < nPix; i++, p += 4) {
    let r = Number.isFinite(linP3[p]) ? linP3[p] : 0;
    let g = Number.isFinite(linP3[p + 1]) ? linP3[p + 1] : 0;
    let b = Number.isFinite(linP3[p + 2]) ? linP3[p + 2] : 0;

    if (doSpec) {
      const lum = Math.max(0.2289746 * r + 0.6917385 * g + 0.0792869 * b, 0);
      if (lum > 0.18) {
        const w = smoothstep(0.18, 0.90, lum);
        const expanded = 0.18 * Math.pow(lum / 0.18, gammaSpec);
        const gain = 1 + w * (expanded / Math.max(lum, 1e-6) - 1);
        r *= gain;
        g *= gain;
        b *= gain;
      }
    }

    // Soft gamut compression for negative Display P3 channels (matches HDRFilmicDelivery.softGamutCompress)
    const peak = Math.max(r, g, b);
    if (peak > 1e-6 && (r < 0 || g < 0 || b < 0)) {
      const dr = (peak - r) / peak;
      const dg = (peak - g) / peak;
      const db = (peak - b) / peak;
      const comp = (d) => (d <= 0.815 ? d : 0.815 + 0.185 * Math.tanh((d - 0.815) / 0.185));
      r = Math.max(peak * (1 - comp(dr)), 0);
      g = Math.max(peak * (1 - comp(dg)), 0);
      b = Math.max(peak * (1 - comp(db)), 0);
    }

    let or = r <= knee ? Math.max(r, 0) : knee + stableGenPower(r - knee, cap, power);
    let og = g <= knee ? Math.max(g, 0) : knee + stableGenPower(g - knee, cap, power);
    let ob = b <= knee ? Math.max(b, 0) : knee + stableGenPower(b - knee, cap, power);

    if (doChroma) {
      const lum = Math.max(0.2289746 * or + 0.6917385 * og + 0.0792869 * ob, 0);
      if (lum > 0.90) {
        const stopsAbove = Math.log2(Math.max(lum, 0.90) / 0.90);
        const hiMask = smoothstep(0, rampSpan, stopsAbove);
        const keep = 1 - (1 - chroma) * hiMask;
        or = lum + (or - lum) * keep;
        og = lum + (og - lum) * keep;
        ob = lum + (ob - lum) * keep;
      }
    }

    linP3[p] = Math.max(or, 0);
    linP3[p + 1] = Math.max(og, 0);
    linP3[p + 2] = Math.max(ob, 0);
    linP3[p + 3] = 1;
  }
}

export function resolvePrintHdrSpec({ controls = {}, stockId = null, stockInfo = null, mediumId = null, digitalReference = null }) {
  const profile = controls.profile || {};
  const isNegativeView = mediumId === "negative";
  const isCineonLog =
    (mediumId === "cineon-log" || digitalReference === "cineon-log" || digitalReference === "cineonLog") &&
    (!stockInfo || stockInfo.polarity === 0);
  const supportsPrintHDR = !isNegativeView && !isCineonLog;
  const enabled = !!(profile.printHdrEnabled ?? controls.printHdrEnabled) && supportsPrintHDR;
  const isDirectSlide =
    !!stockInfo &&
    stockInfo.polarity === 1 &&
    !controls.isReflectionPrint &&
    (!mediumId || mediumId === "screen" || mediumId === "lab-scan" || mediumId === "telecine");
  const deliversHDR = !stockId ? true : enabled || isDirectSlide;
  const headroomRaw = Number(profile.printHdrHeadroom ?? controls.printHdrHeadroom ?? 3.0);
  const shoulderRaw = Number(profile.printHdrShoulder ?? controls.printHdrShoulder ?? 0.5);
  const specRaw = Number(profile.printHdrSpecularExpansion ?? controls.printHdrSpecularExpansion ?? 0.0);
  const chromaRaw = Number(profile.printHdrHighlightChroma ?? controls.printHdrHighlightChroma ?? 0.65);
  const rollRaw = Number(profile.printHdrSdrRollOff ?? controls.printHdrSdrRollOff ?? 0.5);
  const trimRaw = Number(profile.printHdrSdrTrim ?? controls.printHdrSdrTrim ?? 0.0);
  return {
    enabled,
    deliversHDR,
    supportsPrintHDR,
    isCineonLog,
    headroom: clamp(Number.isFinite(headroomRaw) ? headroomRaw : 3.0, 0.5, 4.0),
    shoulder: clamp(Number.isFinite(shoulderRaw) ? shoulderRaw : 0.5, 0.0, 1.0),
    specularExpansion: clamp(Number.isFinite(specRaw) ? specRaw : 0.0, -1.0, 2.0),
    highlightChroma: clamp(Number.isFinite(chromaRaw) ? chromaRaw : 0.65, 0.0, 1.0),
    sdrRollOff: clamp(Number.isFinite(rollRaw) ? rollRaw : 0.5, 0.0, 1.0),
    sdrTrimEV: clamp(Number.isFinite(trimRaw) ? trimRaw : 0.0, -1.0, 1.0),
  };
}

// Exact CPU parity 384-bin histogram fallback for RGBA8 frames (e.g. framed print / selective).
export function computeHdrHistogramFromRgba8(
  rgba8,
  width,
  height,
  { targetHeadroomStops = 3.0, displayHeadroomStops = 0.0, hdrActive = false } = {},
) {
  const totalUints = 4 * 384 + 5 * 256;
  const packed = new Uint32Array(totalUints);
  const stride = Math.max(1, Math.ceil(Math.max(width, height) / 384));
  const kr = 0.2289746, kg = 0.6917385, kb = 0.0792869;
  const inv2Kb = 1 / (2 * (1 - kb));
  const inv2Kr = 1 / (2 * (1 - kr));
  let validCount = 0;
  let shR = 0, shG = 0, shB = 0;
  let sdrR = 0, sdrG = 0, sdrB = 0;
  let peak = 0;

  for (let y = 0; y < height; y += stride) {
    for (let x = 0; x < width; x += stride) {
      const i = (y * width + x) * 4;
      if (rgba8[i + 3] === 0) continue;
      const sr = rgba8[i] / 255;
      const sg = rgba8[i + 1] / 255;
      const sb = rgba8[i + 2] / 255;
      const r = sr <= 0.04045 ? sr / 12.92 : Math.pow((sr + 0.055) / 1.055, 2.4);
      const g = sg <= 0.04045 ? sg / 12.92 : Math.pow((sg + 0.055) / 1.055, 2.4);
      const b = sb <= 0.04045 ? sb / 12.92 : Math.pow((sb + 0.055) / 1.055, 2.4);
      const lum = kr * r + kg * g + kb * b;
      const sLum = lum <= 0.0031308 ? lum * 12.92 : 1.055 * Math.pow(Math.min(lum, 1), 1 / 2.4) - 0.055;
      packed[rgba8[i]]++;
      packed[384 + rgba8[i + 1]]++;
      packed[768 + rgba8[i + 2]]++;
      packed[1152 + Math.min(255, Math.max(0, Math.floor(sLum * 256)))]++;

      const sy = kr * sr + kg * sg + kb * sb;
      const cb = Math.min(1, Math.max(0, 0.5 + (sb - sy) * inv2Kb));
      const cr = Math.min(1, Math.max(0, 0.5 + (sr - sy) * inv2Kr));
      packed[1536 + Math.min(255, Math.floor(cb * 255 + 0.5))]++;
      packed[1792 + Math.min(255, Math.floor(cr * 255 + 0.5))]++;

      const l = Math.cbrt(Math.max(0.481395 * r + 0.462121 * g + 0.056484 * b, 0));
      const m = Math.cbrt(Math.max(0.228829 * r + 0.653226 * g + 0.117945 * b, 0));
      const s = Math.cbrt(Math.max(0.084809 * r + 0.392282 * g + 0.522909 * b, 0));
      const okL = 0.21045426 * l + 0.79361778 * m - 0.00407204 * s;
      const okA = 1.97799853 * l - 2.42859224 * m + 0.45059371 * s;
      const okB = 0.02590404 * l + 0.78277171 * m - 0.80867576 * s;
      packed[2048 + Math.min(255, Math.max(0, Math.floor(okL * 255 + 0.5)))]++;
      packed[2304 + (Math.abs(okA) < 1e-6 ? 128 : Math.min(255, Math.max(0, Math.floor((okA / 0.8 + 0.5) * 255 + 0.5))))]++;
      packed[2560 + (Math.abs(okB) < 1e-6 ? 128 : Math.min(255, Math.max(0, Math.floor((okB / 0.8 + 0.5) * 255 + 0.5))))]++;

      if (r <= 0.0005) shR++;
      if (g <= 0.0005) shG++;
      if (b <= 0.0005) shB++;
      if (r >= 0.996) sdrR++;
      if (g >= 0.996) sdrG++;
      if (b >= 0.996) sdrB++;
      const chMax = Math.max(r, g, b);
      if (chMax > peak) peak = chMax;
      validCount++;
    }
  }
  const bins = new Uint8Array(packed.buffer);
  return {
    json: {
      count: validCount,
      sdrBins: 256,
      hdrBins: 128,
      hdrMaxStops: 4.0,
      hdrActive: !!hdrActive,
      peakLinear: peak,
      peakStops: Math.max(0, Math.log2(Math.max(peak, 1))),
      targetHeadroomStops,
      displayHeadroomStops,
      hdrPixelCount: 0,
      shadowClip: [shR, shG, shB],
      sdrClip: [sdrR, sdrG, sdrB],
      hdrTargetClip: [0, 0, 0],
      displayClip: [0, 0, 0],
    },
    bins,
  };
}

// Exact mirror of PrintFinish.swift on display-linear Display P3.
function applyPrintFinishP3(r, g, b, gains, highlights, shadows, saturation, vibrance) {
  let lr = r * gains[0];
  let lg = g * gains[1];
  let lb = b * gains[2];
  const y = 0.2289746 * lr + 0.6917385 * lg + 0.0792869 * lb;
  if (y > 1e-6) {
    const stops = Math.log2(y / 0.18);
    const moved =
      highlights * 0.75 * ease01(stops / 3.0) +
      shadows * 0.75 * ease01(-stops / 4.0);
    const mult = Math.pow(2, moved);
    lr *= mult;
    lg *= mult;
    lb *= mult;
  }
  const luma = 0.2289746 * lr + 0.6917385 * lg + 0.0792869 * lb;
  const peak = Math.max(lr, lg, lb);
  const valley = Math.min(lr, lg, lb);
  const colourfulness = clamp((peak - valley) / Math.max(peak, 1e-6), 0, 1);
  const chroma = saturation * (1 + vibrance * (1 - colourfulness));
  return [
    luma + chroma * (lr - luma),
    luma + chroma * (lg - luma),
    luma + chroma * (lb - luma),
  ];
}

// Exact mirror of ColorGrade.swift:apply on display-linear Display P3.
function applyColorGradeChannel(v, lift, gain, invGamma, encoded) {
  const working = encoded ? gradingEncode(v) : v;
  const lifted = working * (gain - lift) + lift;
  const graded = invGamma === 1 ? lifted : Math.pow(Math.max(lifted, 0), invGamma);
  return encoded ? gradingDecode(graded) : graded;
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

function resolveDigitalStyleCode(mediumId, digitalReference) {
  if (mediumId === "cineon-log") return 4;
  if (mediumId === "lab-scan") return 3;
  if (mediumId === "telecine") return 2;
  if (digitalReference === "reference-exposure") return 1;
  if (digitalReference === "graded-print") return 2;
  return 3; // auto-levels default
}

export function hashSampledBuffer(buf, w, h) {
  let lo = (0x811c9dc5 ^ (w * 2654435761)) >>> 0;
  let hi = (0x9e3779b9 ^ (h * 2246822519)) >>> 0;
  const u8 = buf instanceof Uint8Array || buf instanceof Uint8ClampedArray
    ? buf
    : new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  const len = u8.byteLength;
  const step = Math.max(1, Math.floor(len / 96));
  for (let i = 0; i < len; i += step) {
    const v = u8[i];
    lo = Math.imul(lo ^ v, 16777619) >>> 0;
    hi = Math.imul(hi ^ (v + (i & 255)), 2246822519) >>> 0;
  }
  lo = Math.imul(lo ^ len, 16777619) >>> 0;
  return [lo >>> 0, hi >>> 0];
}

export class VogelWebGpuDeveloper {
  constructor(device, adapterInfo, mod, engineHandle) {
    this.backend = "vogel-webgpu";
    this.backendName = adapterInfo ? `Vogel/WebGPU (${adapterInfo})` : "Vogel/WebGPU";
    this.device = device;
    this.mod = mod;
    this.handle = engineHandle;
    this.deviceLostMessage = null;
    this.uncapturedErrorMessage = null;
    this.disposed = false;
    this._stockCache = new Map();
    this._sourceMeta = new WeakMap();
    this._renderQueue = Promise.resolve();
    this._hasNativeSelectInput = typeof mod._vogel_select_input === "function";
    this._hasGpuHdrExports = typeof mod._vogel_render_still_gpu === "function";
    this.presenter = new WebGpuPhotoPresenter(device);
    this._hdrMasterState = [null, null];
    this._lastCpuRgbaPreview = null;

    // Persistent WASM scratch buffers: zero per-frame _malloc/_free churn during 120fps drags.
    this._slotPtr = mod._malloc(SLOT.COUNT * 8);
    this._respPtr = mod._malloc(243 * 4);
    this._unmixPtr = mod._malloc(9 * 4);
    this._balPtr = mod._malloc(195 * 4);
    this._camSsfPtr = mod._malloc(243 * 4);
    this._camMatPtr = mod._malloc(9 * 4);
    this._strPtr = mod._malloc(256);
    this._strCap = 256;
    this._histBinsPtr = mod._malloc(2816 * 4);
    this._histMetaPtr = mod._malloc(16 * 8);
    this._outPtr = 0;
    this._outCap = 0;
    this._slotsBuf = new Float64Array(SLOT.COUNT);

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

    try {
      const mjsUrl = baseUrlFn("vogel/vogel.mjs");
      const packUrl = baseUrlFn("vogel/full_catalog.ffpack");
      const priorUrl = baseUrlFn("vogel/rec2020-reflectance-prior.coeff");
      const bundleUrl = baseUrlFn("vogel/shaders/wgsl-bundle.json");

      // Single-request WGSL bundle (1 HTTP fetch instead of 51) with automatic fallback to
      // manifest + individual .wgsl files for older staged asset directories.
      const [createModule, packResp, priorResp, bundleResp] = await Promise.all([
        import(/* @vite-ignore */ mjsUrl).then((m) => m.default),
        fetch(packUrl),
        fetch(priorUrl),
        fetch(bundleUrl).catch(() => null),
      ]);
      if (!packResp.ok) throw new Error(`HTTP ${packResp.status} loading ${packUrl}`);
      if (!priorResp.ok) throw new Error(`HTTP ${priorResp.status} loading ${priorUrl}`);

      const wgslSources = new Map();
      const loadWgsl = async () => {
        if (bundleResp && bundleResp.ok) {
          const bundle = await bundleResp.json();
          for (const [stem, code] of Object.entries(bundle)) {
            if (typeof code === "string") wgslSources.set(stem, code);
          }
          if (wgslSources.size > 0) return;
        }
        const manifestUrl = baseUrlFn("vogel/shaders/manifest.json");
        const manifestResp = await fetch(manifestUrl);
        if (!manifestResp.ok) throw new Error(`HTTP ${manifestResp.status} loading ${manifestUrl}`);
        const manifest = await manifestResp.json();
        const stems = new Set();
        for (const entry of manifest.entries || manifest.shaders || []) {
          if (entry?.output_stem) stems.add(entry.output_stem);
          else if (entry?.stem) stems.add(entry.stem);
          else if (typeof entry === "string") stems.add(entry);
        }
        if (stems.size === 0) {
          throw new Error("Vogel WebGPU: shader manifest contains no WGSL entries");
        }
        await Promise.all(
          Array.from(stems).map(async (stem) => {
            const url = baseUrlFn(`vogel/shaders/wgsl/${stem}.wgsl`);
            const resp = await fetch(url);
            if (!resp.ok) {
              throw new Error(`Vogel WebGPU: failed to fetch WGSL shader '${stem}' (HTTP ${resp.status})`);
            }
            wgslSources.set(stem, await resp.text());
          }),
        );
      };

      const [packBytes, priorBytes, mod] = await Promise.all([
        packResp.arrayBuffer().then((ab) => new Uint8Array(ab)),
        priorResp.arrayBuffer().then((ab) => new Uint8Array(ab)),
        createModule({ locateFile: (name) => baseUrlFn(`vogel/${name}`) }),
        loadWgsl(),
      ]);

      // Shader modules compile lazily on first pipeline creation inside webgpu_backend.cpp
      // (avoiding 51 eager getCompilationInfo IPC round-trips at startup).
      const modules = new Map();
      const uboAlign = Math.max(
        device.limits?.minUniformBufferOffsetAlignment || 256,
        device.limits?.minStorageBufferOffsetAlignment || 256,
        256,
      );

      mod._vogelGpu = {
        device,
        deviceName: info || "WebGPU",
        wgslSources,
        modules,
        computePipelines: new Map(),
        computeByKey: new Map(),
        renderPipelines: new Map(),
        renderByKey: new Map(),
        textures: new Map(),
        buffers: new Map(),
        samplers: new Map(),
        nextId: 1,
        enc: null,
        uboAlign,
        uboArenaSize: 2 * 1024 * 1024,
        uboArena: null,
        uboArenaCap: 0,
        uboOffset: 0,
        retiredUbos: [],
        texReadbackStaging: null,
        bufReadbackStaging: null,
        hadError: false,
        lastError: "",
        submitStartMs: 0,
      };

      const packPtr = mod._malloc(packBytes.byteLength);
      if (!packPtr) throw new Error("Vogel WebGPU: WASM allocation failed for AssetPack");
      let handle = 0;
      try {
        mod.HEAPU8.set(packBytes, packPtr);
        handle = mod._vogel_create(packPtr, packBytes.byteLength);
      } finally {
        mod._free(packPtr);
      }
      if (!handle) {
        const msg = mod.UTF8ToString(mod._vogel_last_error());
        throw new Error(`Vogel WebGPU: engine init failed: ${msg || "unknown error"}`);
      }

      const priorPtr = mod._malloc(priorBytes.byteLength);
      if (!priorPtr) {
        mod._vogel_destroy(handle);
        throw new Error("Vogel WebGPU: WASM allocation failed for reflectance prior");
      }
      let priorOk = 0;
      try {
        mod.HEAPU8.set(priorBytes, priorPtr);
        priorOk = mod._vogel_load_reflectance_prior(handle, priorPtr, priorBytes.byteLength);
      } finally {
        mod._free(priorPtr);
      }
      if (!priorOk) {
        const msg = mod.UTF8ToString(mod._vogel_last_error());
        mod._vogel_destroy(handle);
        throw new Error(`Vogel WebGPU: reflectance prior load failed: ${msg || "unknown error"}`);
      }

      return new VogelWebGpuDeveloper(device, info, mod, handle);
    } catch (err) {
      device.destroy();
      throw err;
    }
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

  _withCString(str, fn) {
    const s = str || "";
    const len = this.mod.lengthBytesUTF8(s) + 1;
    const ptr = this.mod._malloc(len);
    if (!ptr) throw new Error("Vogel WebGPU: WASM malloc failed");
    try {
      this.mod.stringToUTF8(s, ptr, len);
      return fn(ptr);
    } finally {
      this.mod._free(ptr);
    }
  }

  _queryStock(stockId) {
    if (this._stockCache.has(stockId)) return this._stockCache.get(stockId);
    const infoPtr = this.mod._malloc(20);
    try {
      const found = this._withCString(stockId, (sPtr) =>
        this.mod._vogel_stock_query(this.handle, sPtr, infoPtr),
      );
      if (!found) return null;
      const base = infoPtr >> 2;
      const info = {
        id: stockId,
        polarity: this.mod.HEAP32[base + 0],
        is_mono: this.mod.HEAP32[base + 1] !== 0,
        gauge_w: this.mod.HEAP32[base + 2] / 100.0,
        gauge_h: this.mod.HEAP32[base + 3] / 100.0,
        ref_kelvin: this.mod.HEAP32[base + 4] || 6504,
      };
      this._stockCache.set(stockId, info);
      return info;
    } finally {
      this.mod._free(infoPtr);
    }
  }

  _hasPrint(id) {
    return this._withCString(id, (p) => this.mod._vogel_has_print(this.handle, p) !== 0);
  }

  _hasPaper(id) {
    return this._withCString(id, (p) => this.mod._vogel_has_paper(this.handle, p) !== 0);
  }

  _hasVcPaper(id) {
    return this._withCString(id, (p) => this.mod._vogel_has_vc_paper(this.handle, p) !== 0);
  }

  unmixPoint(stockId, resp243, rawNeutral3) {
    this._checkDeviceHealth();
    if (!stockId || !Array.isArray(resp243) || resp243.length !== 243 ||
        !Array.isArray(rawNeutral3) || rawNeutral3.length !== 3) {
      return null;
    }
    const respPtr = this.mod._malloc(243 * 4);
    const rawPtr = this.mod._malloc(3 * 4);
    const outPtr = this.mod._malloc(3 * 4);
    if (!respPtr || !rawPtr || !outPtr) {
      if (respPtr) this.mod._free(respPtr);
      if (rawPtr) this.mod._free(rawPtr);
      if (outPtr) this.mod._free(outPtr);
      throw new Error("Vogel WebGPU: WASM out of memory for scanner unmix point");
    }
    try {
      this.mod.HEAPF32.set(resp243, respPtr >> 2);
      this.mod.HEAPF32.set(rawNeutral3, rawPtr >> 2);
      const ok = this._withCString(stockId, (sPtr) =>
        this.mod._vogel_scanner_unmix_point(this.handle, sPtr, respPtr, rawPtr, outPtr),
      );
      if (!ok) return null;
      const base = outPtr >> 2;
      return [
        this.mod.HEAPF32[base + 0],
        this.mod.HEAPF32[base + 1],
        this.mod.HEAPF32[base + 2],
      ];
    } finally {
      this.mod._free(respPtr);
      this.mod._free(rawPtr);
      this.mod._free(outPtr);
    }
  }

  _resolveMedium(stock, mediumId) {
    if (mediumId === "negative") return { kind: MEDIUM_DIRECT, id: "" };

    if (!mediumId) {
      if (stock.polarity === 1) return { kind: MEDIUM_DIRECT, id: "" };
      if (stock.id === "phoenix200") return { kind: MEDIUM_DIGITAL, id: "" };
      if (stock.id === "doublex5222" && this._hasPrint("kodak-2302")) {
        return { kind: MEDIUM_PRINT, id: "kodak-2302" };
      }
      if (stock.is_mono) {
        if (this._hasVcPaper("vc_bw_multigrade")) {
          return { kind: MEDIUM_PAPER_VC, id: "vc_bw_multigrade" };
        }
        return { kind: MEDIUM_DIGITAL, id: "" };
      }
      if (
        (stock.id === "eterna500" || stock.id === "eternavivid500" || stock.id === "eternavivid160" || stock.id === "reala500d" || stock.id === "f64d" || stock.id === "f250") &&
        this._hasPrint("eterna-cp")
      ) {
        return { kind: MEDIUM_PRINT, id: "eterna-cp" };
      }
      if ((stock.id === "cinestill800t" || stock.id === "cinestill400d") && this._hasPaper("ektacolor-edge")) {
        return { kind: MEDIUM_PAPER_COLOR, id: "ektacolor-edge" };
      }
      if (stock.id === "exr100t" && this._hasPrint("exr-5386")) {
        return { kind: MEDIUM_PRINT, id: "exr-5386" };
      }
      if (CINE_NEGATIVES.has(stock.id) && this._hasPrint("vision2383")) {
        return { kind: MEDIUM_PRINT, id: "vision2383" };
      }
      if (this._hasPaper("ektacolor-edge")) return { kind: MEDIUM_PAPER_COLOR, id: "ektacolor-edge" };
      return { kind: MEDIUM_DIGITAL, id: "" };
    }

    if (mediumId === "lab-scan") {
      return stock.polarity === 1 ? { kind: MEDIUM_DIRECT, id: "" } : { kind: MEDIUM_LAB_SCAN, id: "" };
    }

    if (mediumId === "telecine") {
      return stock.polarity === 1 ? { kind: MEDIUM_DIRECT, id: "" } : { kind: MEDIUM_TELECINE, id: "" };
    }

    if (mediumId === "screen" || mediumId === "cineon-log") {
      return stock.polarity === 1 ? { kind: MEDIUM_DIRECT, id: "" } : { kind: MEDIUM_DIGITAL, id: "" };
    }

    if (PRINT_ALIASES[mediumId]) {
      const pid = PRINT_ALIASES[mediumId];
      if (!this._hasPrint(pid)) {
        throw new Error(`Vogel WebGPU: print stock '${pid}' not found in AssetPack (no fallback).`);
      }
      return { kind: MEDIUM_PRINT, id: pid };
    }

    if (this._hasPaper(mediumId)) {
      if (stock.is_mono) {
        if (this._hasVcPaper("vc_bw_multigrade")) {
          return { kind: MEDIUM_PAPER_VC, id: "vc_bw_multigrade" };
        }
        return { kind: MEDIUM_DIGITAL, id: "" };
      }
      return { kind: MEDIUM_PAPER_COLOR, id: mediumId };
    }

    if (this._hasVcPaper(mediumId)) {
      return { kind: MEDIUM_PAPER_VC, id: mediumId };
    }

    throw new Error(`Vogel WebGPU: unsupported medium '${mediumId}' (no fallback).`);
  }

  async _developNoFilm(source, controls, output, region) {
    const t0 = performance.now();
    const { x, y, width, height } = region;
    const raw = await source.read(x, y, width, height);
    const lin = raw instanceof Float32Array ? raw : decodeRGBA(raw);
    const evGain = Math.pow(2, controls.ev ?? controls.exposure ?? 0);
    const wb = whiteBalanceGains(controls.temperature, controls.tint);
    const gR = evGain * wb[0];
    const gG = evGain * wb[1];
    const gB = evGain * wb[2];
    const bitDepth = output.bitDepth === 16 ? 16 : 8;
    const isP3 = output.colorSpace === "display-p3";
    const nPix = width * height;
    const m0 = isP3 ? 1.34357825 : 1.66049100;
    const m1 = isP3 ? -0.28217967 : -0.58764114;
    const m2 = isP3 ? -0.06139858 : -0.07284986;
    const m3 = isP3 ? -0.06529745 : -0.12455047;
    const m4 = isP3 ? 1.07578792 : 1.13289990;
    const m5 = isP3 ? -0.01049046 : -0.00834942;
    const m6 = isP3 ? 0.00282179 : -0.01815076;
    const m7 = isP3 ? -0.01959850 : -0.10057890;
    const m8 = isP3 ? 1.01677671 : 1.11872966;

    if (bitDepth === 8) {
      const pixels = new Uint8ClampedArray(nPix * 4);
      const lut = SRGB_LUT_8;
      const scale = SRGB_LUT_SIZE;
      for (let i = 0, p = 0; i < nPix; i++, p += 4) {
        const r = lin[p] * gR;
        const g = lin[p + 1] * gG;
        const b = lin[p + 2] * gB;
        const dr = m0 * r + m1 * g + m2 * b;
        const dg = m3 * r + m4 * g + m5 * b;
        const db = m6 * r + m7 * g + m8 * b;
        pixels[p] = lut[dr <= 0 ? 0 : dr >= 1 ? scale : (dr * scale + 0.5) | 0];
        pixels[p + 1] = lut[dg <= 0 ? 0 : dg >= 1 ? scale : (dg * scale + 0.5) | 0];
        pixels[p + 2] = lut[db <= 0 ? 0 : db >= 1 ? scale : (db * scale + 0.5) | 0];
        pixels[p + 3] = 255;
      }
      return { pixels, width, height, elapsed: performance.now() - t0 };
    }

    const pixels = new Uint16Array(nPix * 4);
    for (let i = 0, p = 0; i < nPix; i++, p += 4) {
      const r = lin[p] * gR;
      const g = lin[p + 1] * gG;
      const b = lin[p + 2] * gB;
      const dr = m0 * r + m1 * g + m2 * b;
      const dg = m3 * r + m4 * g + m5 * b;
      const db = m6 * r + m7 * g + m8 * b;
      pixels[p] = Math.round(linearToSrgb(dr) * 65535);
      pixels[p + 1] = Math.round(linearToSrgb(dg) * 65535);
      pixels[p + 2] = Math.round(linearToSrgb(db) * 65535);
      pixels[p + 3] = 65535;
    }
    return { pixels, width, height, elapsed: performance.now() - t0 };
  }

  /// Fast check + selection of an already-uploaded source on the GPU (zero read/upload when hit).
  selectUploadedSource(width, height, hashLo, hashHi) {
    if (!this._hasNativeSelectInput) return false;
    return this.mod._vogel_select_input(this.handle, width, height, hashLo, hashHi) !== 0;
  }

  /// Explicitly upload a raw pixel buffer (used by the WebGPU worker on cache miss).
  uploadSourceBuffer(rawFull, fullW, fullH, hashLo, hashHi) {
    if (this._hasNativeSelectInput &&
        this.mod._vogel_select_input(this.handle, fullW, fullH, hashLo, hashHi) !== 0) {
      return;
    }
    const isF32 = rawFull instanceof Float32Array;
    const byteLen = isF32 ? fullW * fullH * 16 : fullW * fullH * 4;
    const inPtr = this.mod._malloc(byteLen);
    if (!inPtr) throw new Error("Vogel WebGPU: WASM out of memory uploading source frame");
    let okUp = 0;
    try {
      if (isF32) {
        this.mod.HEAPF32.set(rawFull.subarray(0, fullW * fullH * 4), inPtr >> 2);
        okUp = this.mod._vogel_set_input_rgba32f(this.handle, inPtr, fullW, fullH, hashLo, hashHi);
      } else {
        this.mod.HEAPU8.set(rawFull.subarray(0, byteLen), inPtr);
        okUp = this.mod._vogel_set_input_rgba8(this.handle, inPtr, fullW, fullH, hashLo, hashHi);
      }
    } finally {
      this.mod._free(inPtr);
    }
    if (!okUp) {
      throw new Error(`Vogel WebGPU: ${this.mod.UTF8ToString(this.mod._vogel_last_error())}`);
    }
  }

  develop(args) {
    // Serialize Asyncify calls on this single WASM instance so concurrent renders never overlap.
    const next = this._renderQueue.then(() => this._developSerialized(args));
    this._renderQueue = next.catch(() => {});
    return next;
  }

  async _developSerialized({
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

    const scanPlan = controls.negativeVogel || null;
    const isGenericC41 = stockId === "generic-c41";
    const isGenericBW = stockId === "generic-bw";
    const stock = (isGenericC41 || isGenericBW)
      ? { id: stockId, polarity: 0, is_mono: isGenericBW, is_instant: false, is_cinema: false }
      : this._queryStock(stockId);
    if (!stock) {
      throw new Error(
        `Vogel WebGPU: film stock '${stockId}' is not present in AssetPack (no fallback to CPU).`,
      );
    }
    const effectiveMediumId = scanPlan ? scanPlan.paper : mediumId;
    const medium = this._resolveMedium(stock, effectiveMediumId);

    const t0 = performance.now();
    report(scanPlan ? "Printing scanned negative on Vogel WebGPU" : "Developing on Vogel WebGPU");

    const fullW = source.width;
    const fullH = source.height;
    const { x: roiX, y: roiY, width, height } = region;
    const maxDim = Math.min(this.device.limits.maxTextureDimension2D || 8192, 16384);
    if (fullW > maxDim || fullH > maxDim) {
      throw new Error(
        `Vogel WebGPU: frame ${fullW}x${fullH} exceeds GPU maxTextureDimension2D (${maxDim}) (no fallback).`,
      );
    }

    // Check if this source is already resident on the GPU (C++ 4-slot LRU cache!) BEFORE
    // calling source.read() — eliminates pixel reads, allocations, hashing, and texture uploads
    // across all slider drags and drag <-> settle transitions!
    let rawFull = null;
    const known = this._sourceMeta.get(source);
    let selected = false;
    if (known && known.w === fullW && known.h === fullH &&
        this._hasNativeSelectInput &&
        this.mod._vogel_select_input(this.handle, fullW, fullH, known.hashLo, known.hashHi) !== 0) {
      selected = true;
    } else if (source._preloaded &&
               this._hasNativeSelectInput &&
               this.mod._vogel_select_input(
                 this.handle, fullW, fullH, source._preloaded.hashLo, source._preloaded.hashHi,
               ) !== 0) {
      selected = true;
    }
    if (!selected) {
      rawFull = await source.read(0, 0, fullW, fullH);
      if (stale()) return null;
      const [hashLo, hashHi] = source._preloaded
        ? [source._preloaded.hashLo, source._preloaded.hashHi]
        : hashSampledBuffer(rawFull, fullW, fullH);
      this.uploadSourceBuffer(rawFull, fullW, fullH, hashLo, hashHi);
      this._sourceMeta.set(source, { w: fullW, h: fullH, hashLo, hashHi });
    }

    const isMono = stock.is_mono;
    const isCineonLog = effectiveMediumId === "cineon-log" && stock.polarity === 0;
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

    // Physical gate gauge + unexposed edge / enlarger carrier geometry (matches HostDeveloper+Vogel.swift).
    const gauge = (formatId && FORMAT_GAUGES[formatId]) || [stock.gauge_w || 36.0, stock.gauge_h || 24.0];
    const frameCoverage = clamp(Number(controls.frameCoverage ?? 1.0), 0.05, 1.0);
    const shortMMBase = Math.max(Math.min(gauge[0], gauge[1]) * frameCoverage, 1.0);
    const edge = controls.unexposedEdge || null;
    let innerW = fullW;
    let innerH = fullH;
    let gateRect = [0, 0, fullW, fullH];
    let gateRadiusPx = -1.0;
    let gateCornerPx = 0.0;
    let carrierRect = [0, 0, 0, 0];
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
      innerW = Math.max(1, fullW - eLeft - eRight);
      innerH = Math.max(1, fullH - eTop - eBottom);
      const shortPx = Math.min(innerW, innerH);
      const pxPerMM = shortPx / shortMMBase;
      gateRect = [eLeft, eTop, fullW - eRight, fullH - eBottom];
      const fNum = Number.isFinite(edge.fNumber) && edge.fNumber > 0 ? edge.fNumber : 2.0;
      const cone = 0.15 / (2.0 * fNum);
      const fringe = Math.sqrt(0.00055 * 0.15) / 2.0;
      gateRadiusPx = Math.sqrt(cone * cone + fringe * fringe) * pxPerMM;
      gateCornerPx = Math.min(0.15 * pxPerMM, shortPx / 2.0);
      if (eCarrier > 0) {
        const narrowest = Math.min(eLeft, eRight, eTop, eBottom) - eCarrier;
        carrierRect = [eCarrier, eCarrier, fullW - eCarrier, fullH - eCarrier];
        carrierCornerPx = Math.min(0.3 * pxPerMM, Math.max(narrowest, 0));
        carrierShadowPx = 0.15 * pxPerMM;
        carrierFilingPx = Math.min(0.025 * pxPerMM, Math.max(narrowest, 0) / 4.0);
        carrierCellPx = Math.max(2.0 * pxPerMM, 1.0);
      }
    }
    const effPxPerMM = Math.min(innerW, innerH) / shortMMBase;
    const gateWmm = fullW / effPxPerMM;
    const gateHmm = fullH / effPxPerMM;

    // Scene light + white balance + lens filter spectral gains (matches HostDeveloper+Vogel.swift)
    const baseTemp = Number.isFinite(controls.temperature) ? controls.temperature : 6504;
    const wbUser = whiteBalanceGains(baseTemp, controls.tint);
    let sceneGain = [1, 1, 1];
    if (Number.isFinite(controls.sceneKelvin) && controls.sceneKelvin > 0) {
      const refK = clamp(stock.ref_kelvin || 6504, 1000, 25000);
      const sceneK = clamp(controls.sceneKelvin, 1000, 25000);
      const gRef = whiteBalanceGains(refK, 0);
      const gScene = whiteBalanceGains(sceneK, 0);
      sceneGain = [
        gRef[0] / Math.max(gScene[0], 1e-6),
        gRef[1] / Math.max(gScene[1], 1e-6),
        gRef[2] / Math.max(gScene[2], 1e-6),
      ];
    }
    const filtG = lensFilterGains(controls.filters, controls.filterMetering);
    const wb = [
      wbUser[0] * sceneGain[0] * filtG[0],
      wbUser[1] * sceneGain[1] * filtG[1],
      wbUser[2] * sceneGain[2] * filtG[2],
    ];

    const exposureEv = controls.ev ?? controls.exposure ?? 0;
    const effGrainScale = clamp((controls.grain ?? 1.0) * expiredGrainMult, 0, 3);
    const haloScaleRaw =
      profile.halation !== undefined
        ? profile.halation <= -6
          ? 0
          : Math.pow(2, profile.halation)
        : (controls.halation ?? 1.0);
    const haloScale = clamp(haloScaleRaw, 0, 3);
    const dirScale = clamp(profile.couplers ?? controls.couplers ?? 1.0, 0, 3);
    const bleachBypass = clamp(profile.bleach ?? controls.bleachBypass ?? 0.0, 0, 1);
    const seed = (controls.seed ?? 0x46494c4d) >>> 0;

    // Extended physical micro-emulsion grain controls
    const mottleMenuMap = { none: 0, light: 0.2, moderate: 0.45, heavy: 0.7, maximum: 0.9 };
    const mottleChoice = profile.grainMottle ?? controls.grainMottle;
    const mottleShareOverride =
      typeof mottleChoice === "number"
        ? clamp(mottleChoice, 0, 0.9)
        : Object.hasOwn(mottleMenuMap, mottleChoice)
          ? mottleMenuMap[mottleChoice]
          : -1.0;
    const mottleRatioOverride = mottleShareOverride >= 0 ? 8.0 : 0.0;
    const grainSizeScale = clamp(Number(profile.filmGrainSize ?? controls.filmGrainSize ?? 1.0), 0.25, 8.0);
    const grainSoftness = clamp(Number(profile.filmScanSoftness ?? controls.filmScanSoftness ?? 1.0), 0.0, 3.0);
    const grainColourScale = clamp(Number(profile.filmColourGrain ?? controls.filmColourGrain ?? 1.0), 0.0, 1.0);
    const gwScale = [
      clamp(Number(profile.filmRedLayer ?? controls.filmRedLayer ?? 1.0), 0, 3),
      clamp(Number(profile.filmGreenLayer ?? controls.filmGreenLayer ?? 1.0), 0, 3),
      clamp(Number(profile.filmBlueLayer ?? controls.filmBlueLayer ?? 1.0), 0, 3),
    ];

    // Halation spectrum gain & overrides
    const haloRgbGain = [1, 1, 1];
    const hSpec = profile.halationSpectrum ?? controls.halationSpectrum;
    if (Array.isArray(hSpec) && hSpec.length === 7) {
      haloRgbGain[0] = clamp(Math.pow(2, 0.25 * hSpec[4] + 0.50 * hSpec[5] + 0.25 * hSpec[6]), 0, 4);
      haloRgbGain[1] = clamp(Math.pow(2, 0.25 * hSpec[2] + 0.50 * hSpec[3] + 0.25 * hSpec[4]), 0, 4);
      haloRgbGain[2] = clamp(Math.pow(2, 0.25 * hSpec[0] + 0.50 * hSpec[1] + 0.25 * hSpec[2]), 0, 4);
    }
    const retOverride = profile.halationReturn ?? controls.halationReturn;
    const halationReturnRatio = Number.isFinite(retOverride) && retOverride >= 0 ? clamp(retOverride, 0, 1) : -1.0;

    // Medium / print / paper / viewing controls
    const isDigitalScreen =
      medium.kind === MEDIUM_DIGITAL ||
      (medium.kind === MEDIUM_DIRECT && stock.polarity === 1 && mediumId !== "negative");
    const effectiveDigitalMediumId = mediumId === "cineon-log" && stock.polarity === 1 ? "screen" : mediumId;
    const digitalStyleCode = isDigitalScreen
      ? resolveDigitalStyleCode(effectiveDigitalMediumId, digitalReference)
      : 0;
    // Print Exposure, the print's own exposure in stops of mid-grey (PrintExposure in the Swift
    // engine): on a screen conversion it joins Scan Exposure; an enlarged paper and a release
    // print take it as printing light below.
    const printEv =
      clamp(Number(profile.printExposure ?? controls.printExposure ?? 0) || 0, -6, 6);
    const printScreenEv =
      isDigitalScreen || medium.kind === MEDIUM_DIGITAL || medium.kind === MEDIUM_LAB_SCAN
        ? printEv
        : 0;
    const screenEv =
      (Number(profile.screenExposure ?? controls.screenExposure ?? 0) || 0) + printScreenEv;
    const rawGrade = clamp(profile.screenGrade ?? controls.screenGrade ?? 2.0, 0.0, 5.0);
    // Print Colour, the print's own colour in CC as the print looks (PrintColour in the Swift
    // engine): a CC is 0.01 log exposure of its record's printing light, more light making more
    // dye on a negative-working medium. A full step of the screen conversion's keys is 30 CC, a
    // release printer's point 2.5, and an enlarged colour paper takes it on the printer's
    // magenta and yellow filters, red on its exposure. A black-and-white print has none.
    const printCC = stock.is_mono
      ? [0, 0, 0]
      : ["printCyan", "printMagenta", "printYellow"].map((key) =>
          clamp(Number(profile[key] ?? controls[key] ?? 0) || 0, -30, 30));
    const colourLight = printCC.map((cc) => cc * 0.01 * (stock.polarity === 1 ? -1 : 1));
    const screenKeys =
      medium.kind === MEDIUM_DIGITAL && stock.polarity === 0 ? printCC.map((cc) => cc / 30) : [0, 0, 0];
    const screenCMY = [
      profile.screenCyan ?? controls.screenCyan ?? controls.screenCMY?.[0] ?? 0,
      profile.screenMagenta ?? controls.screenMagenta ?? controls.screenCMY?.[1] ?? 0,
      profile.screenYellow ?? controls.screenYellow ?? controls.screenCMY?.[2] ?? 0,
    ].map((own, channel) => clamp((Number(own) || 0) + screenKeys[channel], -1, 1));
    const shadowDetail = clamp(Number(profile.shadowDetail ?? controls.shadowDetail ?? 0), 0, 1);
    const highlightDetail = clamp(Number(profile.highlightDetail ?? controls.highlightDetail ?? 0), 0, 1);
    const labScanLook = medium.kind === MEDIUM_LAB_SCAN
      ? clamp(Number(profile.labScanLook ?? controls.labScanLook ?? 1.0), 0, 1)
      : 1.0;

    const isEnlarged = medium.kind === MEDIUM_PAPER_COLOR || medium.kind === MEDIUM_PAPER_VC;
    const surfaceReflMap = { clean: 0, glossy: 0.004, lustre: 0.010, matte: 0.022 };
    const printSurface = profile.printSurface ?? controls.printSurface ?? "clean";
    const viewingFlare = isEnlarged ? (surfaceReflMap[printSurface] ?? 0) : 0;
    const paperUseSubstrate = isEnlarged && printSurface !== "clean" ? 1 : 0;
    const callierBlend =
      isEnlarged && (profile.enlarger === "condenser" || controls.enlarger === "condenser")
        ? 1.0
        : 0.0;
    const printerEnabled = isEnlarged && !!(profile.printerEnabled ?? controls.printerEnabled);
    // Print Colour puts a colour paper under the printer's reference setup.
    const colourOnPrinter =
      medium.kind === MEDIUM_PAPER_COLOR && colourLight.some((light) => light !== 0);
    const enlargerKelvin = printerEnabled
      ? clamp(Number(profile.printerLamp ?? controls.printerLamp ?? 3200), 2000, 10000)
      : 3200;
    // Less light prints a negative lighter: a stop of mid-grey is about a third of a stop of
    // printing light through a paper or print film of contrast three (NegativeScanPrint
    // .paperContrast), which the Swift engine solves on each paper's own curves.
    const printLightStops = -printEv / PRINT_CONTRAST;
    const effPrintExposureEV =
      screenEv +
      (printerEnabled ? (Number(profile.printerExposure ?? controls.printerExposure ?? 0) || 0) : 0) +
      (isEnlarged ? printLightStops : 0) +
      (colourOnPrinter ? colourLight[0] / Math.log10(2) : 0);
    // A release printer takes it on all three lights alike, a point being 0.025 log exposure.
    const printLightPoints =
      medium.kind === MEDIUM_PRINT ? (printLightStops * Math.log10(2)) / 0.025 : 0;
    const untimedLights = [
      Number(profile.printerRed ?? controls.printerRed ?? 25),
      Number(profile.printerGreen ?? controls.printerGreen ?? 25),
      Number(profile.printerBlue ?? controls.printerBlue ?? 25),
    ].map((light, channel) =>
      medium.kind === MEDIUM_PRINT ? light + colourLight[channel] / 0.025 : light);
    const printerLights = untimedLights.map((light) => clamp(light + printLightPoints, 1, 50));
    const effectiveCMY = medium.kind === MEDIUM_DIGITAL ? screenCMY : [0, 0, 0];
    let vcMagenta = 0;
    let vcYellow = 0;
    let printerProfileEnabled = 0;
    let printerMagenta = 0.4;
    let printerYellow = 0.5;
    if (printerEnabled || colourOnPrinter) {
      const pM = printerEnabled ? Number(profile.printerMagenta ?? controls.printerMagenta ?? 0.4) : 0.4;
      const pY = printerEnabled ? Number(profile.printerYellow ?? controls.printerYellow ?? 0.5) : 0.5;
      if (medium.kind === MEDIUM_PAPER_COLOR) {
        printerProfileEnabled = 1;
        printerMagenta = clamp(
          (Number.isFinite(pM) ? pM : 0.4) + colourLight[0] - colourLight[1], 0, 1.2);
        printerYellow = clamp(
          (Number.isFinite(pY) ? pY : 0.5) + colourLight[0] - colourLight[2], 0, 1.2);
      } else if (medium.kind === MEDIUM_PAPER_VC) {
        vcMagenta = Number.isFinite(pM) ? clamp(pM, 0, 1.2) : 0;
        vcYellow = Number.isFinite(pY) ? clamp(pY, 0, 1.2) : 0;
      }
    }
    const printLightSel = profile.printLight ?? controls.printLight ?? "reference";
    let printViewingKelvin = 0;
    if (printLightSel === "d50" || printLightSel === 5003) printViewingKelvin = 5003;
    else if (printLightSel === "d65" || printLightSel === 6504) printViewingKelvin = 6504;
    else if (printLightSel === "tungsten" || printLightSel === 2856) printViewingKelvin = 2856;
    else if (typeof printLightSel === "number" && printLightSel >= 1000) {
      printViewingKelvin = clamp(printLightSel, 1000, 25000);
    }
    const negViewing = profile.negativeViewing ?? controls.negativeViewing ?? "light-box";
    const negViewingMode = mediumId === "negative" ? (negViewing === "scanner" ? 2 : 1) : 0;

    // Output grade (ColorGrade + Lab Scan look)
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
      ? (controls.gradeSpace === true || controls.gradeSpace === "encoded" ? 2 : 1)
      : 0;
    const enableOutputGrade = !isCineonLog && hasColorGrade;

    // Pack flat double slots -> C++ ff_graph_desc_t (reuses persistent Float64Array).
    const slots = this._slotsBuf;
    slots.fill(0);
    slots[SLOT.MEDIUM] = medium.kind;
    slots[SLOT.EXPOSURE_EV] = exposureEv;
    slots[SLOT.PUSH_PULL_STOPS] = pushStops;
    slots[SLOT.ENABLE_MTF] = 1;
    slots[SLOT.ENABLE_HALATION] = haloScale > 0 ? 1 : 0;
    slots[SLOT.ENABLE_DIR] = dirScale > 0 ? 1 : 0;
    slots[SLOT.ENABLE_GRAIN] = effGrainScale > 0 ? 1 : 0;
    slots[SLOT.BLEACH_BYPASS] = bleachBypass;
    slots[SLOT.FRAME_SEED] = seed;
    slots[SLOT.PRINT_EXPOSURE_EV] = effPrintExposureEV;
    slots[SLOT.PRINTER_LIGHTS_R] = printerLights[0];
    slots[SLOT.PRINTER_LIGHTS_G] = printerLights[1];
    slots[SLOT.PRINTER_LIGHTS_B] = printerLights[2];
    slots[SLOT.DICHROIC_C] = effectiveCMY[0];
    slots[SLOT.DICHROIC_M] = effectiveCMY[1];
    slots[SLOT.DICHROIC_Y] = effectiveCMY[2];
    slots[SLOT.DIGITAL_PAPER_GRADE] = rawGrade;
    slots[SLOT.AUTO_EXPOSE] = digitalStyleCode === 3 ? 1 : 0;
    slots[SLOT.ENABLE_OUTPUT_GRADE] = enableOutputGrade ? 1 : 0;
    slots[SLOT.GRADE_CONTRAST] = 0;
    slots[SLOT.GRADE_SATURATION] = 0;
    slots[SLOT.DISPLAY_GAMUT] = isCineonLog ? 2 : output.colorSpace === "display-p3" ? 1 : 0;
    slots[SLOT.DISPLAY_TRANSFER] = isCineonLog ? 1 : 0; // Linear for Cineon Log, sRGB otherwise
    slots[SLOT.DISPLAY_DITHER_BITS] = 0;
    slots[SLOT.GATE_WIDTH_MM] = gateWmm;
    slots[SLOT.GATE_HEIGHT_MM] = gateHmm;
    slots[SLOT.WB_R] = wb[0];
    slots[SLOT.WB_G] = wb[1];
    slots[SLOT.WB_B] = wb[2];
    slots[SLOT.GRAIN_SCALE] = effGrainScale;
    slots[SLOT.HALATION_SCALE] = haloScale;
    slots[SLOT.DIR_SCALE] = dirScale;
    slots[SLOT.DIGITAL_REF_STYLE] = digitalStyleCode;
    slots[SLOT.CAMERA_PREFLASH] = clamp(controls.cameraPreflash ?? profile.cameraPreflash ?? 0, 0, 0.25);
    slots[SLOT.HDR_HEADROOM] = Math.max(controls.sceneHeadroom ?? 1.0, 1.0);
    slots[SLOT.HDR_RANGE] = clamp(profile.hdrRange ?? controls.hdrRange ?? 1.0, 0, 1.0);
    slots[SLOT.HDR_ROLLOFF] = clamp(profile.hdrRollOff ?? controls.hdrRollOff ?? 1.0, 0, 2.0);
    slots[SLOT.GRAIN_MOTTLE_SHARE] = mottleShareOverride;
    slots[SLOT.GRAIN_MOTTLE_RATIO] = mottleRatioOverride;
    slots[SLOT.GRAIN_SIZE_SCALE] = grainSizeScale;
    slots[SLOT.GRAIN_LUMA_CORR] = -1.0;
    slots[SLOT.GRAIN_LAYER_R] = gwScale[0];
    slots[SLOT.GRAIN_LAYER_G] = gwScale[1];
    slots[SLOT.GRAIN_LAYER_B] = gwScale[2];
    slots[SLOT.GRAIN_SOFTNESS] = grainSoftness;
    slots[SLOT.GRAIN_COLOUR_SCALE] = grainColourScale;
    slots[SLOT.HALATION_RETURN_RATIO] = halationReturnRatio;
    slots[SLOT.HALATION_SOURCE_COLOUR] = clamp(Number(profile.halationColour ?? controls.halationColour ?? 0), 0, 1);
    slots[SLOT.HALATION_HAZE_MM] = (Number(profile.halationHaze ?? controls.halationHaze ?? 0) || 0) * 0.001;
    slots[SLOT.HALATION_RGB_R] = haloRgbGain[0];
    slots[SLOT.HALATION_RGB_G] = haloRgbGain[1];
    slots[SLOT.HALATION_RGB_B] = haloRgbGain[2];
    slots[SLOT.ANTI_HALATION_SCALE] = clamp(Number(profile.antiHalation ?? controls.antiHalation ?? 1.0), 0, 2);
    slots[SLOT.BASE_THICKNESS_SCALE] = clamp(Number(profile.baseThickness ?? controls.baseThickness ?? 1.0), 0.25, 4);
    slots[SLOT.PRESSURE_PLATE_REFL] = clamp(Number(profile.pressurePlate ?? controls.pressurePlate ?? 0), 0, 1);
    slots[SLOT.COUPLER_SELF_SCALE] = clamp(Number(profile.couplerSelf ?? controls.couplerSelf ?? 1.0), 0, 3);
    slots[SLOT.COUPLER_REACH_SCALE] = clamp(Number(profile.couplerReach ?? controls.couplerReach ?? 1.0), 0, 3);
    slots[SLOT.COUPLER_RG_SCALE] = clamp(Number(profile.couplerRedGreen ?? controls.couplerRedGreen ?? 1.0), 0, 3);
    slots[SLOT.COUPLER_GB_SCALE] = clamp(Number(profile.couplerGreenBlue ?? controls.couplerGreenBlue ?? 1.0), 0, 3);
    slots[SLOT.CHROMATIC_FRINGE_AMT] = clamp(Number(profile.chromaticFringeAmount ?? controls.chromaticFringeAmount ?? 0), 0, 1);
    slots[SLOT.CHROMATIC_FRINGE_MM] = (Number(profile.chromaticFringeRadius ?? controls.chromaticFringeRadius ?? 100) || 0) * 0.001;
    slots[SLOT.CURVE_SHIFT_R] = curveShift[0];
    slots[SLOT.CURVE_SHIFT_G] = curveShift[1];
    slots[SLOT.CURVE_SHIFT_B] = curveShift[2];
    slots[SLOT.CURVE_FOG_R] = curveFog[0];
    slots[SLOT.CURVE_FOG_G] = curveFog[1];
    slots[SLOT.CURVE_FOG_B] = curveFog[2];
    slots[SLOT.PRINT_CORRECTION] = printCorrection;
    slots[SLOT.CALLIER_BLEND] = callierBlend;
    slots[SLOT.ENLARGER_KELVIN] = enlargerKelvin;
    slots[SLOT.PRINT_VIEWING_KELVIN] = printViewingKelvin;
    slots[SLOT.PRINT_PREFLASH] = clamp(Number(profile.printerPreflash ?? controls.printerPreflash ?? 0), 0, 0.10);
    slots[SLOT.VIEWING_FLARE] = viewingFlare;
    slots[SLOT.SHADOW_DETAIL] = shadowDetail;
    slots[SLOT.HIGHLIGHT_DETAIL] = highlightDetail;
    slots[SLOT.NEG_VIEWING_MODE] = negViewingMode;
    slots[SLOT.GRADE_MODE] = gradeMode;
    slots[SLOT.GRADE_LIFT_R] = hasColorGrade ? pg[0] : 0;
    slots[SLOT.GRADE_LIFT_G] = hasColorGrade ? pg[1] : 0;
    slots[SLOT.GRADE_LIFT_B] = hasColorGrade ? pg[2] : 0;
    slots[SLOT.GRADE_GAMMA_R] = hasColorGrade ? pg[6] : 1;
    slots[SLOT.GRADE_GAMMA_G] = hasColorGrade ? pg[7] : 1;
    slots[SLOT.GRADE_GAMMA_B] = hasColorGrade ? pg[8] : 1;
    slots[SLOT.GRADE_GAIN_R] = hasColorGrade ? pg[3] : 1;
    slots[SLOT.GRADE_GAIN_G] = hasColorGrade ? pg[4] : 1;
    slots[SLOT.GRADE_GAIN_B] = hasColorGrade ? pg[5] : 1;
    slots[SLOT.GATE_RECT_L] = gateRect[0];
    slots[SLOT.GATE_RECT_T] = gateRect[1];
    slots[SLOT.GATE_RECT_R] = gateRect[2];
    slots[SLOT.GATE_RECT_B] = gateRect[3];
    slots[SLOT.GATE_RADIUS_PX] = gateRadiusPx;
    slots[SLOT.GATE_CORNER_PX] = gateCornerPx;
    slots[SLOT.CARRIER_RECT_L] = carrierRect[0];
    slots[SLOT.CARRIER_RECT_T] = carrierRect[1];
    slots[SLOT.CARRIER_RECT_R] = carrierRect[2];
    slots[SLOT.CARRIER_RECT_B] = carrierRect[3];
    slots[SLOT.CARRIER_CORNER_PX] = carrierCornerPx;
    slots[SLOT.CARRIER_SHADOW_PX] = carrierShadowPx;
    slots[SLOT.CARRIER_FILING_PX] = carrierFilingPx;
    slots[SLOT.CARRIER_CELL_PX] = carrierCellPx;
    slots[SLOT.SCENE_HIGHLIGHTS] = clamp(Number.isFinite(controls.highlights) ? controls.highlights : 0, -1, 1);
    slots[SLOT.SCENE_SHADOWS] = clamp(Number.isFinite(controls.shadows) ? controls.shadows : 0, -1, 1);
    slots[SLOT.SCENE_SAT_OFFSET] = clamp((Number.isFinite(controls.saturation) ? controls.saturation : 1) - 1.0, -1, 1);
    slots[SLOT.SCENE_VIBRANCE] = clamp(Number.isFinite(controls.vibrance) ? controls.vibrance : 0, -1, 1);
    slots[SLOT.VC_MAGENTA] = vcMagenta;
    slots[SLOT.VC_YELLOW] = vcYellow;
    slots[SLOT.PRINTER_PROFILE_ENABLED] = printerProfileEnabled;
    slots[SLOT.PRINTER_MAGENTA] = printerMagenta;
    slots[SLOT.PRINTER_YELLOW] = printerYellow;
    slots[SLOT.PAPER_USE_SUBSTRATE] = paperUseSubstrate;
    slots[SLOT.LAB_SCAN_LOOK] = labScanLook;
    slots[SLOT.LAB_SCAN_SCALE_R] = 1.0;
    slots[SLOT.LAB_SCAN_SCALE_G] = 1.0;
    slots[SLOT.LAB_SCAN_SCALE_B] = 1.0;
    slots[SLOT.LAB_SCAN_SHIFT_R] = 0.0;
    slots[SLOT.LAB_SCAN_SHIFT_G] = 0.0;
    slots[SLOT.LAB_SCAN_SHIFT_B] = 0.0;
    const hasCustomBands =
      Number.isFinite(profile.screenRedBand) ||
      Number.isFinite(profile.screenGreenBand) ||
      Number.isFinite(profile.screenBlueBand);
    slots[SLOT.RECEIVER_BANDS_R] = hasCustomBands
      ? clamp(Number(profile.screenRedBand ?? 695), 400, 740)
      : 0.0;
    slots[SLOT.RECEIVER_BANDS_G] = hasCustomBands
      ? clamp(Number(profile.screenGreenBand ?? 550), 400, 740)
      : 0.0;
    slots[SLOT.RECEIVER_BANDS_B] = hasCustomBands
      ? clamp(Number(profile.screenBlueBand ?? 475), 400, 740)
      : 0.0;
    slots[SLOT.DISPLAY_SHOULDER_KNEE] = (!isCineonLog && stock.polarity === 1 && mediumId !== "negative") ? 0.7 : 0.0;

    const bitDepth = output.bitDepth === 16 ? 16 : 8;
    const isP3 = output.colorSpace === "display-p3";
    const supportedSlots =
      typeof this.mod._vogel_slot_count === "function" ? this.mod._vogel_slot_count() : 154;
    const supportsGpuV5 = supportedSlots >= 181;
    const hdrSpec = resolvePrintHdrSpec({
      controls,
      stockId,
      stockInfo: stock,
      mediumId: effectiveMediumId,
      digitalReference,
    });
    const linearMaster = !!output.linearMaster;
    if (linearMaster && !isCineonLog) {
      slots[SLOT.DISPLAY_GAMUT] = 1; // Display P3
      slots[SLOT.DISPLAY_TRANSFER] = 1; // Linear
      slots[SLOT.DISPLAY_DITHER_BITS] = 0;
      slots[SLOT.DISPLAY_SHOULDER_KNEE] = 0.0;
    }

    // Stage 1 print tone & Stage 2 SDR bounded delivery slots (v5+)
    slots[SLOT.PRINT_TONE_MODE] = !isCineonLog ? Number(controls.printToneMode ?? 0) : 0;
    slots[SLOT.PRINT_TONE_MIDTONE_BIAS_EV] = clamp(Number(controls.printToneMidtoneBiasEV ?? 0), -2, 2);
    slots[SLOT.PRINT_TONE_SHOULDER_PROTECT] = clamp(Number(controls.printToneShoulderProtect ?? 1), 0, 1);
    slots[SLOT.PRINT_TONE_SHADOW_OPEN] = clamp(Number(controls.printToneShadowOpen ?? 1), 0, 1);
    slots[SLOT.PRINT_TONE_BPC_MODE] = Number.isFinite(controls.printToneBpcMode) ? controls.printToneBpcMode : -1;
    slots[SLOT.PRINT_USER_TRIM_EV] = clamp(Number(controls.printUserTrimEV ?? 0), -6, 6);
    slots[SLOT.METER_RECT_X] = Number(controls.meterRectPx?.[0] ?? 0);
    slots[SLOT.METER_RECT_Y] = Number(controls.meterRectPx?.[1] ?? 0);
    slots[SLOT.METER_RECT_W] = Number(controls.meterRectPx?.[2] ?? 0);
    slots[SLOT.METER_RECT_H] = Number(controls.meterRectPx?.[3] ?? 0);
    slots[SLOT.DELIVERY_INTENT] = !isCineonLog ? Number(controls.deliveryIntent ?? 0) : 0;
    slots[SLOT.DELIVERY_LIMIT_GAMUT] = Number(controls.deliveryLimitGamut ?? 0);
    slots[SLOT.DELIVERY_FLAGS] = Number(controls.deliveryFlags ?? 0);
    slots[SLOT.DELIVERY_CODE_LO] = -1.0;
    slots[SLOT.DELIVERY_CODE_HI] = -1.0;
    slots[SLOT.PRINT_FINISH_ENABLE] = 0;
    slots[SLOT.PRINT_FINISH_GAIN_R] = 1;
    slots[SLOT.PRINT_FINISH_GAIN_G] = 1;
    slots[SLOT.PRINT_FINISH_GAIN_B] = 1;
    slots[SLOT.PRINT_FINISH_HIGHLIGHTS] = 0;
    slots[SLOT.PRINT_FINISH_SHADOWS] = 0;
    slots[SLOT.PRINT_FINISH_SATURATION] = 1;
    slots[SLOT.PRINT_FINISH_VIBRANCE] = 0;
    slots[SLOT.METER_RECT_EXPLICIT] = controls.meterRectExplicit ? 1 : 0;
    slots[SLOT.PRINT_HDR_HEADROOM_STOPS] = 0.0;
    slots[SLOT.PRINT_HDR_SHOULDER] = hdrSpec.shoulder;
    slots[SLOT.PRINT_HDR_SPECULAR_EXPAND] = hdrSpec.specularExpansion;
    slots[SLOT.PRINT_HDR_HIGHLIGHT_CHROMA] = hdrSpec.highlightChroma;
    slots[SLOT.EMULSION_GLOW_SCALE] = clamp(Number(profile.emulsionGlow ?? controls.emulsionGlow ?? 1.0), 0, 2);
    slots[SLOT.OUTPUT_SOFTNESS_SCALE] = clamp(Number(profile.outputSoftness ?? controls.outputSoftness ?? 1.0), 0, 4);
    slots[SLOT.LENS_OPTICS_PRESET] = Math.max(
      0, ["none", "modern", "classic", "vintage"].indexOf(profile.lensSoftness ?? controls.lensSoftness ?? "none"));
    const rawSupportMode = profile.baseSupportMode ?? controls.baseSupportMode;
    const explicitSupportMode = Number.isInteger(rawSupportMode) ? rawSupportMode : null;
    const [baseThickUM, baseRefrIdx, baseSupportMode] = resolveVogelFormatSupport(
      formatId, stock, explicitSupportMode,
    );
    slots[SLOT.BASE_THICKNESS_UM_OVERRIDE] = baseThickUM;
    slots[SLOT.BASE_REFRACTIVE_INDEX_OVERRIDE] = baseRefrIdx;
    slots[SLOT.BASE_SUPPORT_MODE] = baseSupportMode;
    if (Array.isArray(controls.meterRegion) && controls.meterRegion.length === 4 &&
        controls.meterRegion[2] > 0.01 && controls.meterRegion[3] > 0.01) {
      slots[SLOT.METER_RECT_X] = clamp(Number(controls.meterRegion[0]), 0, 1) * width;
      slots[SLOT.METER_RECT_Y] = clamp(Number(controls.meterRegion[1]), 0, 1) * height;
      slots[SLOT.METER_RECT_W] = clamp(Number(controls.meterRegion[2]), 0.02, 1) * width;
      slots[SLOT.METER_RECT_H] = clamp(Number(controls.meterRegion[3]), 0.02, 1) * height;
      slots[SLOT.METER_RECT_EXPLICIT] = 1;
      const meterEligible = !isCineonLog && stock.polarity === 0 &&
        (medium.kind === 1 || medium.kind === 2 || medium.kind === 3);
      if (meterEligible && slots[SLOT.PRINT_TONE_MODE] === 0) {
        slots[SLOT.PRINT_TONE_MODE] = 1;
      }
      if (meterEligible && slots[SLOT.DELIVERY_INTENT] === 0) {
        slots[SLOT.DELIVERY_INTENT] = 1;
      }
    }
    if (!scanPlan && !isCineonLog && !isMono &&
        (medium.kind === MEDIUM_PRINT || medium.kind === MEDIUM_PAPER_COLOR)) {
      if (slots[SLOT.PRINT_TONE_MODE] === 0) {
        slots[SLOT.PRINT_TONE_MODE] = 3; // PrintToneMode::Fixed (smooth optical roll-off + BPC)
      }
      if (slots[SLOT.DELIVERY_INTENT] === 0) {
        slots[SLOT.DELIVERY_INTENT] = 1; // DeliveryIntent::SDRBounded
      }
    }
    if (slots[SLOT.DELIVERY_INTENT] === 1) {
      slots[SLOT.DISPLAY_SHOULDER_KNEE] = 0.0;
    }
    // Where Stage 1 print tone times a photograph's print, Print Exposure and enlarger printer
    // exposure ride as a trim on the solved print (as Swift HostDeveloper+Vogel carries them),
    // not as raw light before the solver. A scanned negative's plan below brings its own.
    if (!scanPlan && slots[SLOT.PRINT_TONE_MODE] !== 0) {
      const printerExpEv = (isEnlarged && printerEnabled)
        ? (Number(profile.printerExposure ?? controls.printerExposure ?? 0) || 0) : 0;
      const colourExpEv = (isEnlarged && colourOnPrinter) ? (colourLight[0] / Math.log10(2)) : 0;
      const enlargedTrimEv = (stock.polarity === 1 ? 1 : -1) * (printerExpEv + colourExpEv);
      if (printEv !== 0 || enlargedTrimEv !== 0) {
        slots[SLOT.PRINT_EXPOSURE_EV] =
          effPrintExposureEV - printScreenEv - (isEnlarged ? (printLightStops + printerExpEv + colourExpEv) : 0);
        slots[SLOT.PRINTER_LIGHTS_R] = clamp(untimedLights[0], 1, 50);
        slots[SLOT.PRINTER_LIGHTS_G] = clamp(untimedLights[1], 1, 50);
        slots[SLOT.PRINTER_LIGHTS_B] = clamp(untimedLights[2], 1, 50);
        slots[SLOT.PRINT_USER_TRIM_EV] = clamp(slots[SLOT.PRINT_USER_TRIM_EV] + printEv + enlargedTrimEv, -6, 6);
      }
    }

    // Scanned-negative overrides from single-source WebNegativeVogelRequest plan
    let hasPrintFinish = false;
    let useCpuPrintFinish = false;
    let pfGains = [1, 1, 1];
    let pfHighlights = 0;
    let pfShadows = 0;
    let pfSaturation = 1;
    let pfVibrance = 0;
    let invalidBlack = null;

    if (scanPlan) {
      pfGains = scanPlan.printFinishGains || [1, 1, 1];
      pfHighlights = Number.isFinite(controls.highlights) ? clamp(controls.highlights, -1, 1) : 0;
      pfShadows = Number.isFinite(controls.shadows) ? clamp(controls.shadows, -1, 1) : 0;
      pfSaturation = Number.isFinite(controls.saturation) ? Math.max(controls.saturation, 0) : 1;
      pfVibrance = Number.isFinite(controls.vibrance) ? clamp(controls.vibrance, -1, 1) : 0;
      hasPrintFinish =
        !isCineonLog &&
        (Math.abs(pfGains[0] - 1) > 1e-5 ||
          Math.abs(pfGains[1] - 1) > 1e-5 ||
          Math.abs(pfGains[2] - 1) > 1e-5 ||
          Math.abs(pfHighlights) > 1e-5 ||
          Math.abs(pfShadows) > 1e-5 ||
          Math.abs(pfSaturation - 1) > 1e-5 ||
          Math.abs(pfVibrance) > 1e-5);

      // Native vogel.wasm caches and applies the bare-light `max_sample_rgb` mask in compiled C++
      // WASM without re-reading pixels in JS. Only run the JS fallback on legacy vogel.wasm builds.
      if (!this._hasNativeSelectInput) {
        if (!rawFull) rawFull = await source.read(0, 0, fullW, fullH);
        const linFull = rawFull instanceof Float32Array ? rawFull : decodeRGBA(rawFull);
        const flare = scanPlan.flare || [0, 0, 0];
        const maxS = scanPlan.maxSample || [1e30, 1e30, 1e30];
        if (maxS[0] < 1e29 || maxS[1] < 1e29 || maxS[2] < 1e29) {
          for (let y = 0; y < height; y++) {
            const srcRow = (roiY + y) * fullW + roiX;
            const dstRow = y * width;
            for (let x = 0; x < width; x++) {
              const si = (srcRow + x) * 4;
              const r = linFull[si + 0] - flare[0];
              const g = linFull[si + 1] - flare[1];
              const b = linFull[si + 2] - flare[2];
              if (!(r < maxS[0]) || !(g < maxS[1]) || !(b < maxS[2]) ||
                  !Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) {
                if (!invalidBlack) invalidBlack = new Uint8Array(width * height);
                invalidBlack[dstRow + x] = 1;
              }
            }
          }
        }
      }

      slots[SLOT.PRODUCER] = 1; // FF_PRODUCER_SCAN
      slots[SLOT.SCANNER_TIER] = (isGenericC41 || isGenericBW) ? 3 : 2;
      slots[SLOT.SCANNER_ANCHOR_MODE] = 0; // FilmBorderRebate
      slots[SLOT.SCANNER_CLEAR_R] = scanPlan.border[0];
      slots[SLOT.SCANNER_CLEAR_G] = scanPlan.border[1];
      slots[SLOT.SCANNER_CLEAR_B] = scanPlan.border[2];
      slots[SLOT.SCANNER_FLARE_R] = scanPlan.flare[0];
      slots[SLOT.SCANNER_FLARE_G] = scanPlan.flare[1];
      slots[SLOT.SCANNER_FLARE_B] = scanPlan.flare[2];
      slots[SLOT.SCANNER_SEPARATION] = scanPlan.separation;
      slots[SLOT.SCANNER_FORCE_LINEAR] = (!scanPlan.isMonochrome && !scanPlan.useNonlinearSpectral) ? 1 : 0;
      slots[SLOT.SCANNER_UNIFORM_SEP] = scanPlan.useNonlinearSpectral ? 1 : 0;
      slots[SLOT.SCANNER_UNMIX_SCALE] = scanPlan.unmixDensityScale;
      slots[SLOT.SCANNER_GAINS_R] = scanPlan.gains[0];
      slots[SLOT.SCANNER_GAINS_G] = scanPlan.gains[1];
      slots[SLOT.SCANNER_GAINS_B] = scanPlan.gains[2];
      slots[SLOT.SCANNER_PEAKS_R] = scanPlan.dyePeaks[0];
      slots[SLOT.SCANNER_PEAKS_G] = scanPlan.dyePeaks[1];
      slots[SLOT.SCANNER_PEAKS_B] = scanPlan.dyePeaks[2];
      slots[SLOT.SCANNER_BALANCE_MAX_D] = scanPlan.balanceMaxD;
      slots[SLOT.SCANNER_USE_BOUNDS] = 1;
      slots[SLOT.SCANNER_MIN_R] = scanPlan.minSample[0];
      slots[SLOT.SCANNER_MIN_G] = scanPlan.minSample[1];
      slots[SLOT.SCANNER_MIN_B] = scanPlan.minSample[2];
      slots[SLOT.SCANNER_MAX_R] = scanPlan.maxSample[0];
      slots[SLOT.SCANNER_MAX_G] = scanPlan.maxSample[1];
      slots[SLOT.SCANNER_MAX_B] = scanPlan.maxSample[2];
      slots[SLOT.SCANNER_OPAQUE_D] = scanPlan.opaqueDensity;
      slots[SLOT.SCANNER_CHROMA_DENOISE] = scanPlan.chromaDenoise ?? 0;
      slots[SLOT.SCANNER_LUMA_DENOISE] = scanPlan.lumaDenoise ?? 0;
      slots[SLOT.SCANNER_DENOISE_DETAIL] = scanPlan.denoiseDetail ?? 0.5;
      slots[SLOT.SCANNER_DENOISE_SIZE] = scanPlan.denoiseSize ?? 0.5;

      slots[SLOT.PRINT_EXPOSURE_EV] = scanPlan.printExposureEV;
      slots[SLOT.DICHROIC_C] = scanPlan.dichroicCMY[0];
      slots[SLOT.DICHROIC_M] = scanPlan.dichroicCMY[1];
      slots[SLOT.DICHROIC_Y] = scanPlan.dichroicCMY[2];
      slots[SLOT.PRINTER_LIGHTS_R] = scanPlan.printerLights[0];
      slots[SLOT.PRINTER_LIGHTS_G] = scanPlan.printerLights[1];
      slots[SLOT.PRINTER_LIGHTS_B] = scanPlan.printerLights[2];
      slots[SLOT.PRINT_CORRECTION] = scanPlan.printCorrection;
      slots[SLOT.PRINTER_PROFILE_ENABLED] = scanPlan.printerProfileEnabled ? 1 : 0;
      slots[SLOT.PRINTER_MAGENTA] = scanPlan.printerMagenta;
      slots[SLOT.PRINTER_YELLOW] = scanPlan.printerYellow;
      slots[SLOT.VC_MAGENTA] = scanPlan.vcMagenta;
      slots[SLOT.VC_YELLOW] = scanPlan.vcYellow;
      slots[SLOT.ENLARGER_KELVIN] = scanPlan.enlargerKelvin;
      slots[SLOT.CALLIER_BLEND] = scanPlan.callierBlend;
      slots[SLOT.PRINT_VIEWING_KELVIN] = scanPlan.printViewingKelvin;
      slots[SLOT.PRINT_PREFLASH] = scanPlan.printPreflash;
      slots[SLOT.VIEWING_FLARE] = scanPlan.viewingFlare;
      slots[SLOT.PAPER_USE_SUBSTRATE] = scanPlan.paperUseSubstrate ? 1 : 0;
      slots[SLOT.SHADOW_DETAIL] = scanPlan.shadowDetail;
      slots[SLOT.HIGHLIGHT_DETAIL] = scanPlan.highlightDetail;
      slots[SLOT.NEG_VIEWING_MODE] = scanPlan.negativeViewingMode;
      slots[SLOT.DIGITAL_REF_STYLE] = scanPlan.digitalReferenceStyle;
      slots[SLOT.DIGITAL_PAPER_GRADE] = scanPlan.digitalPaperGrade;
      slots[SLOT.LAB_SCAN_LOOK] = scanPlan.labScanLook;
      slots[SLOT.LAB_SCAN_SCALE_R] = scanPlan.labScanScale[0];
      slots[SLOT.LAB_SCAN_SCALE_G] = scanPlan.labScanScale[1];
      slots[SLOT.LAB_SCAN_SCALE_B] = scanPlan.labScanScale[2];
      slots[SLOT.LAB_SCAN_SHIFT_R] = scanPlan.labScanShift[0];
      slots[SLOT.LAB_SCAN_SHIFT_G] = scanPlan.labScanShift[1];
      slots[SLOT.LAB_SCAN_SHIFT_B] = scanPlan.labScanShift[2];
      slots[SLOT.DIGITAL_BASE_READ] = scanPlan.digitalBaseRead;
      slots[SLOT.RECEIVER_BANDS_R] = scanPlan.receiverBandsNm[0];
      slots[SLOT.RECEIVER_BANDS_G] = scanPlan.receiverBandsNm[1];
      slots[SLOT.RECEIVER_BANDS_B] = scanPlan.receiverBandsNm[2];
      slots[SLOT.DIGITAL_AUTO_SHIFT_R] = scanPlan.digitalAutoShift[0];
      slots[SLOT.DIGITAL_AUTO_SHIFT_G] = scanPlan.digitalAutoShift[1];
      slots[SLOT.DIGITAL_AUTO_SHIFT_B] = scanPlan.digitalAutoShift[2];
      slots[SLOT.DIGITAL_HAS_EXT_AUTO] = scanPlan.digitalHasExternalAuto ? 1 : 0;
      if (scanPlan.printToneMode != null && !isCineonLog) {
        slots[SLOT.PRINT_TONE_MODE] = Number(scanPlan.printToneMode);
      }
      if (scanPlan.deliveryIntent != null && !isCineonLog) {
        slots[SLOT.DELIVERY_INTENT] = Number(scanPlan.deliveryIntent);
      }
      if (scanPlan.printUserTrimEV != null) {
        slots[SLOT.PRINT_USER_TRIM_EV] = clamp(Number(scanPlan.printUserTrimEV), -6, 6);
      }
      if (slots[SLOT.PRINT_TONE_MODE] !== 0) {
        slots[SLOT.PRINT_EXPOSURE_EV] = 0.0;
        slots[SLOT.DIGITAL_HAS_EXT_AUTO] = 0;
      }
      slots[SLOT.AUTO_EXPOSE] = 0;
      slots[SLOT.DISPLAY_SHOULDER_KNEE] = 0.0;
      slots[SLOT.SCENE_HIGHLIGHTS] = 0.0;
      slots[SLOT.SCENE_SHADOWS] = 0.0;
      slots[SLOT.SCENE_SAT_OFFSET] = 0.0;
      slots[SLOT.SCENE_VIBRANCE] = 0.0;
      if (hasPrintFinish) {
        if (supportsGpuV5) {
          // Run PrintFinish -> ColorGrade -> Stage 2 delivery strictly on WebGPU!
          slots[SLOT.PRINT_FINISH_ENABLE] = 1;
          slots[SLOT.PRINT_FINISH_GAIN_R] = pfGains[0];
          slots[SLOT.PRINT_FINISH_GAIN_G] = pfGains[1];
          slots[SLOT.PRINT_FINISH_GAIN_B] = pfGains[2];
          slots[SLOT.PRINT_FINISH_HIGHLIGHTS] = pfHighlights;
          slots[SLOT.PRINT_FINISH_SHADOWS] = pfShadows;
          slots[SLOT.PRINT_FINISH_SATURATION] = pfSaturation;
          slots[SLOT.PRINT_FINISH_VIBRANCE] = pfVibrance;
        } else {
          // Fallback for pre-v5 vogel.wasm: PrintFinish runs on display-linear Display P3 in JS.
          useCpuPrintFinish = true;
          slots[SLOT.ENABLE_OUTPUT_GRADE] = 0;
          slots[SLOT.DISPLAY_GAMUT] = 1; // Display P3
          slots[SLOT.DISPLAY_TRANSFER] = 1; // Linear
        }
      }
    } else {
      slots[SLOT.PRODUCER] = 0; // FF_PRODUCER_SIMULATE
      slots[SLOT.SCANNER_TIER] = 2;
      slots[SLOT.SCANNER_ANCHOR_MODE] = 0;
      slots[SLOT.SCANNER_CLEAR_R] = 1;
      slots[SLOT.SCANNER_CLEAR_G] = 1;
      slots[SLOT.SCANNER_CLEAR_B] = 1;
      slots[SLOT.SCANNER_SEPARATION] = 1;
      slots[SLOT.SCANNER_UNMIX_SCALE] = 1;
      slots[SLOT.SCANNER_GAINS_R] = 1;
      slots[SLOT.SCANNER_GAINS_G] = 1;
      slots[SLOT.SCANNER_GAINS_B] = 1;
      slots[SLOT.SCANNER_PEAKS_R] = 1;
      slots[SLOT.SCANNER_PEAKS_G] = 1;
      slots[SLOT.SCANNER_PEAKS_B] = 1;
      slots[SLOT.SCANNER_BALANCE_MAX_D] = 4;
      slots[SLOT.SCANNER_MAX_R] = 1e30;
      slots[SLOT.SCANNER_MAX_G] = 1e30;
      slots[SLOT.SCANNER_MAX_B] = 1e30;
      slots[SLOT.SCANNER_OPAQUE_D] = 4;
      slots[SLOT.DIGITAL_BASE_READ] = 0;
      slots[SLOT.DIGITAL_HAS_EXT_AUTO] = 0;
      slots[SLOT.SCANNER_DENOISE_DETAIL] = 0.5;
      slots[SLOT.SCANNER_DENOISE_SIZE] = 0.5;
    }

    // Apply Print HDR Stage 2 delivery whenever rendering an extended-linear GPU master
    // (matches HostDeveloper+Vogel.swift:470-485). Never activate on 8-bit SDR encoded targets.
    if (linearMaster && !isCineonLog && hdrSpec.enabled) {
      slots[SLOT.DELIVERY_INTENT] = 2; // FF_DELIVERY_HDR
      slots[SLOT.PRINT_HDR_HEADROOM_STOPS] = hdrSpec.headroom;
      slots[SLOT.DISPLAY_SHOULDER_KNEE] = 0.0;
    }

    this.mod._vogel_desc_reset(this.handle);
    this._withCString(stockId, (sPtr) =>
      this._withCString(medium.id, (mPtr) =>
        this.mod._vogel_desc_set_strings(this.handle, sPtr, mPtr),
      ),
    );
    if (scanPlan) {
      const hasResp = Array.isArray(scanPlan.customResponse) && scanPlan.customResponse.length === 243;
      const hasUnmix = Array.isArray(scanPlan.customUnmix) && scanPlan.customUnmix.length === 9;
      const hasBal = Array.isArray(scanPlan.balanceLut) && scanPlan.balanceLut.length === 195;
      if (hasResp) this.mod.HEAPF32.set(scanPlan.customResponse, this._respPtr >> 2);
      if (hasUnmix) this.mod.HEAPF32.set(scanPlan.customUnmix, this._unmixPtr >> 2);
      if (hasBal) this.mod.HEAPF32.set(scanPlan.balanceLut, this._balPtr >> 2);
      this.mod._vogel_desc_set_scanner_arrays(
        this.handle,
        hasResp ? this._respPtr : 0, hasResp ? 1 : 0,
        hasUnmix ? this._unmixPtr : 0, hasUnmix ? 1 : 0,
        hasBal ? this._balPtr : 0, hasBal ? 1 : 0,
      );
    } else if (typeof this.mod._vogel_desc_set_camera_sensor === "function") {
      const camSensor = controls.cameraSensor || source.cameraSensor || null;
      const hasSsf = camSensor && (Array.isArray(camSensor.ssf) || ArrayBuffer.isView(camSensor.ssf)) && camSensor.ssf.length === 243;
      if (hasSsf) {
        const isCamLin = camSensor.inputIsCameraLinear ? 1 : 0;
        const hasMat = !isCamLin && (Array.isArray(camSensor.cameraToRec2020) || ArrayBuffer.isView(camSensor.cameraToRec2020)) && camSensor.cameraToRec2020.length === 9;
        this.mod.HEAPF32.set(camSensor.ssf, this._camSsfPtr >> 2);
        if (hasMat) this.mod.HEAPF32.set(camSensor.cameraToRec2020, this._camMatPtr >> 2);
        const capK = Number.isFinite(camSensor.captureKelvin) && camSensor.captureKelvin >= 1000 ? camSensor.captureKelvin : 0;
        this.mod._vogel_desc_set_camera_sensor(
          this.handle,
          this._camSsfPtr, 1,
          capK,
          isCamLin,
          hasMat ? this._camMatPtr : 0, hasMat ? 1 : 0,
        );
      }
    }
    const applyCount = Math.min(SLOT.COUNT, supportedSlots);
    if (
      scanPlan &&
      ((scanPlan.chromaDenoise ?? 0) > 0.001 || (scanPlan.lumaDenoise ?? 0) > 0.001) &&
      supportedSlots < 158 &&
      !this._warnedOldVogelDenoiseSlots
    ) {
      this._warnedOldVogelDenoiseSlots = true;
      console.warn(
        `Vogel WebGPU: loaded vogel.wasm supports ${supportedSlots} descriptor slots (need 158 for full negative noise controls); rebuild vogel.wasm to enable GPU denoise.`,
      );
    }
    this.mod.HEAPF64.set(slots.subarray(0, applyCount), this._slotPtr >> 3);
    this.mod._vogel_desc_apply_slots(this.handle, this._slotPtr, applyCount);

    // Zero-readback GPU presentation path: renders directly into hdr_master_surface[slot]
    // (RGBA16Float linear Display P3), composites ISO 21496-1 + overlays on GPU, and captures
    // directly into WebGpuPhotoPresenter.
    if (linearMaster && this._hasGpuHdrExports) {
      const slot = output.hdrSlot === 1 ? 1 : 0;
      const texId = await this.mod.ccall(
        "vogel_render_still_gpu",
        "number",
        ["number", "number", "number", "number", "number", "number", "number"],
        [this.handle, slot, roiX, roiY, width, height, 1],
        { async: true },
      );
      if (!texId) {
        const msg = this.mod.UTF8ToString(this.mod._vogel_last_error());
        throw new Error(`Vogel WebGPU GPU render failed (${stockId}): ${msg || "unknown error"}`);
      }
      this._checkDeviceHealth();
      if (stale()) return null;
      return {
        gpuTexId: texId,
        width,
        height,
        elapsed: performance.now() - t0,
        hdrSpec,
        isCineonLog,
      };
    }

    const renderBitDepth = useCpuPrintFinish ? 32 : bitDepth;
    const outBytes = width * height * (renderBitDepth === 32 ? 16 : renderBitDepth === 16 ? 8 : 4);
    if (outBytes > this._outCap || (this._outCap > 32 * 1024 * 1024 && outBytes < 8 * 1024 * 1024)) {
      if (this._outPtr) this.mod._free(this._outPtr);
      this._outPtr = this.mod._malloc(outBytes);
      this._outCap = this._outPtr ? outBytes : 0;
    }
    const outPtr = this._outPtr;
    if (!outPtr) throw new Error("Vogel WebGPU: WASM out of memory for output frame readback");
    {
      const ok = await this.mod.ccall(
        "vogel_render_still",
        "number",
        ["number", "number", "number", "number", "number", "number", "number"],
        [this.handle, roiX, roiY, width, height, renderBitDepth, outPtr],
        { async: true },
      );
      if (!ok) {
        const msg = this.mod.UTF8ToString(this.mod._vogel_last_error());
        throw new Error(`Vogel WebGPU render failed (${stockId}): ${msg || "unknown error"}`);
      }
      this._checkDeviceHealth();
      if (stale()) return null;

      let pixels;
      const scale = bitDepth === 16 ? 65535 : 255;
      if (renderBitDepth === 32) {
        const linP3 = this.mod.HEAPF32.subarray(outPtr >> 2, (outPtr >> 2) + width * height * 4);
        pixels = bitDepth === 16
          ? new Uint16Array(width * height * 4)
          : new Uint8ClampedArray(width * height * 4);
        const applyGradePost = hasColorGrade;
        const gradeEncoded = gradeMode === 2;
        const nPix = width * height;
        for (let i = 0; i < nPix; i++) {
          const base = i * 4;
          if (invalidBlack && invalidBlack[i]) {
            pixels[base + 0] = 0;
            pixels[base + 1] = 0;
            pixels[base + 2] = 0;
            pixels[base + 3] = scale;
            continue;
          }
          let [pr, pgVal, pb] = applyPrintFinishP3(
            linP3[base + 0],
            linP3[base + 1],
            linP3[base + 2],
            pfGains,
            pfHighlights,
            pfShadows,
            pfSaturation,
            pfVibrance,
          );
          if (applyGradePost) {
            pr = applyColorGradeChannel(pr, pg[0], pg[3], pg[6], gradeEncoded);
            pgVal = applyColorGradeChannel(pgVal, pg[1], pg[4], pg[7], gradeEncoded);
            pb = applyColorGradeChannel(pb, pg[2], pg[5], pg[8], gradeEncoded);
          }
          let dr, dg, db;
          if (isP3) {
            dr = pr;
            dg = pgVal;
            db = pb;
          } else {
            dr = P3_TO_SRGB[0] * pr + P3_TO_SRGB[1] * pgVal + P3_TO_SRGB[2] * pb;
            dg = P3_TO_SRGB[3] * pr + P3_TO_SRGB[4] * pgVal + P3_TO_SRGB[5] * pb;
            db = P3_TO_SRGB[6] * pr + P3_TO_SRGB[7] * pgVal + P3_TO_SRGB[8] * pb;
          }
          pixels[base + 0] = Math.round(linearToSrgb(dr) * scale);
          pixels[base + 1] = Math.round(linearToSrgb(dg) * scale);
          pixels[base + 2] = Math.round(linearToSrgb(db) * scale);
          pixels[base + 3] = scale;
        }
      } else if (bitDepth === 8) {
        pixels = new Uint8ClampedArray(width * height * 4);
        pixels.set(this.mod.HEAPU8.subarray(outPtr, outPtr + outBytes));
        if (invalidBlack) {
          for (let i = 0; i < invalidBlack.length; i++) {
            if (invalidBlack[i]) {
              const base = i * 4;
              pixels[base + 0] = 0;
              pixels[base + 1] = 0;
              pixels[base + 2] = 0;
              pixels[base + 3] = 255;
            }
          }
        }
      } else {
        pixels = new Uint16Array(width * height * 4);
        pixels.set(this.mod.HEAPU16.subarray(outPtr >> 1, (outPtr >> 1) + width * height * 4));
        if (invalidBlack) {
          for (let i = 0; i < invalidBlack.length; i++) {
            if (invalidBlack[i]) {
              const base = i * 4;
              pixels[base + 0] = 0;
              pixels[base + 1] = 0;
              pixels[base + 2] = 0;
              pixels[base + 3] = 65535;
            }
          }
        }
      }
      return { pixels, width, height, elapsed: performance.now() - t0 };
    }
  }

  get presenterCapabilities() {
    return this.presenter.capabilities;
  }

  async attachLayerCanvas(layer, canvas, token = 0) {
    return this.presenter.attachCanvas(layer, canvas, token);
  }

  async detachLayerCanvas(layer, token = 0) {
    this.presenter.detachCanvas(layer, token);
  }

  async presenterShow(frameId, originalId = 0) {
    return this.presenter.show(frameId, originalId);
  }

  async presenterStage(frameId, originalId = 0) {
    return this.presenter.stage(frameId, originalId);
  }

  async presenterCommitStaged(layer, frameId = 0) {
    return this.presenter.commitStaged(layer, frameId);
  }

  async presenterSetComparing(comparing, periodMs = 0) {
    this.presenter.setComparing(comparing, periodMs);
  }

  async presenterClear(layer) {
    this.clearPresentedLayer(layer);
  }

  async presenterDescribe() {
    return this.presenter.describe();
  }

  /// Uploads a pre-computed linear Display P3 Float32Array (e.g., from Worker client for No Film)
  /// into hdr_master_surface[slot] on GPU.
  _uploadLinearMasterFloat32(linP3, width, height, slot, hdrSpec, t0) {
    const byteLen = width * height * 16;
    const ptr = this.mod._malloc(byteLen);
    if (!ptr) throw new Error("Vogel WebGPU: WASM out of memory uploading linear master");
    let texId = 0;
    try {
      this.mod.HEAPF32.set(linP3.subarray(0, width * height * 4), ptr >> 2);
      texId = this.mod._vogel_upload_linear_master_f32(this.handle, slot, ptr, width, height);
    } finally {
      this.mod._free(ptr);
    }
    if (!texId) {
      const msg = this.mod.UTF8ToString(this.mod._vogel_last_error());
      throw new Error(`Vogel WebGPU: linear master upload failed: ${msg || "unknown"}`);
    }
    return {
      gpuTexId: texId,
      width,
      height,
      elapsed: performance.now() - t0,
      hdrSpec,
      isCineonLog: false,
    };
  }

  /// Computes linear Display P3 RGBA32F for No Film (with optional Print HDR delivery) and uploads
  /// into hdr_master_surface[slot] on GPU so ISO 21496-1 compositing, overlays, and GPU 384-bin
  /// histogram work identically to film stocks.
  async _uploadNoFilmLinearMaster(source, controls, region, slot, hdrSpec, stale) {
    const t0 = performance.now();
    const { x, y, width, height } = region;
    const raw = await source.read(x, y, width, height);
    if (stale()) return null;
    const lin = raw instanceof Float32Array ? raw : decodeRGBA(raw);
    const evGain = Math.pow(2, controls.ev ?? controls.exposure ?? 0);
    const wb = whiteBalanceGains(controls.temperature, controls.tint);
    const gR = evGain * wb[0];
    const gG = evGain * wb[1];
    const gB = evGain * wb[2];
    const nPix = width * height;
    const linP3 = new Float32Array(nPix * 4);
    for (let i = 0, p = 0; i < nPix; i++, p += 4) {
      const r = lin[p] * gR;
      const g = lin[p + 1] * gG;
      const b = lin[p + 2] * gB;
      linP3[p] = 1.34357825 * r - 0.28217967 * g - 0.06139858 * b;
      linP3[p + 1] = -0.06529745 * r + 1.07578792 * g - 0.01049046 * b;
      linP3[p + 2] = 0.00282179 * r - 0.01959850 * g + 1.01677671 * b;
      linP3[p + 3] = 1.0;
    }
    if (hdrSpec.enabled) {
      applyPrintHdrLinearP3(linP3, width, height, hdrSpec);
    }
    return this._uploadLinearMasterFloat32(linP3, width, height, slot, hdrSpec, t0);
  }

  /// Zero-readback GPU develop + ISO 21496-1 adaptive composite + WebGPU presenter capture.
  presentDevelop(args) {
    const next = this._renderQueue.then(() => this._presentDevelopSerialized(args));
    this._renderQueue = next.catch(() => {});
    return next;
  }

  async _presentDevelopSerialized({
    source,
    stockId,
    mediumId,
    digitalReference = "auto-levels",
    formatId,
    controls = {},
    output = {},
    presentLayer = "preview",
    linearKey = null,
    hdrInspect = null,
    displayHeadroomStops = 0.0,
    clampOuterQuad = null,
    originalRgba8 = null,
    originalWidth = 0,
    originalHeight = 0,
    noFilmLinearP3 = null,
    report = () => {},
    stale = () => false,
  }) {
    this._checkDeviceHealth();
    if (!this._hasGpuHdrExports) {
      throw new Error("Vogel WebGPU: vogel.wasm lacks GPU HDR presentation exports.");
    }
    const slot = presentLayer === "detail" ? 1 : 0;
    const region = output.region || { x: 0, y: 0, width: source.width, height: source.height };
    const { width, height } = region;
    const t0 = performance.now();

    const stockInfo =
      stockId && stockId !== "generic-c41" && stockId !== "generic-bw"
        ? this._queryStock(stockId)
        : stockId
          ? { id: stockId, polarity: 0, is_mono: stockId === "generic-bw" }
          : null;
    const scanPlan = controls.negativeVogel || null;
    const effectiveMediumId = scanPlan ? scanPlan.paper : mediumId;
    const hdrSpec = resolvePrintHdrSpec({
      controls,
      stockId,
      stockInfo,
      mediumId: effectiveMediumId,
      digitalReference,
    });

    const cached = this._hdrMasterState[slot];
    const cacheHit =
      !!linearKey &&
      !!cached &&
      cached.linearKey === linearKey &&
      cached.width === width &&
      cached.height === height;

    let devElapsed = 0;
    let masterTexId = cacheHit ? cached.gpuTexId : 0;
    let isCineonLog = cacheHit ? cached.isCineonLog : hdrSpec.isCineonLog;

    if (!cacheHit) {
      const rendered = !stockId
        ? noFilmLinearP3
          ? this._uploadLinearMasterFloat32(noFilmLinearP3, width, height, slot, hdrSpec, t0)
          : await this._uploadNoFilmLinearMaster(source, controls, region, slot, hdrSpec, stale)
        : await this._developSerialized({
            source,
            stockId,
            mediumId,
            digitalReference,
            formatId,
            controls,
            output: { ...output, linearMaster: true, hdrSlot: slot, colorSpace: "display-p3" },
            report,
            stale,
          });
      if (!rendered || stale()) return null;
      masterTexId = rendered.gpuTexId;
      devElapsed = rendered.elapsed;
      isCineonLog = rendered.isCineonLog;

      if (Array.isArray(clampOuterQuad) && clampOuterQuad.length === 8 && !isCineonLog) {
        const masterRec = this.mod._vogelGpu.textures.get(masterTexId);
        if (masterRec?.tex) {
          this.presenter.clampTextureOuterQuadInPlace(masterRec.tex, width, height, clampOuterQuad);
        }
      }
      this._hdrMasterState[slot] = {
        linearKey,
        gpuTexId: masterTexId,
        width,
        height,
        hdrActive: hdrSpec.deliversHDR,
        targetHeadroomStops: hdrSpec.headroom,
        displayHeadroomStops,
        isCineonLog,
      };
      if (slot === 0) this._lastCpuRgbaPreview = null;
    } else if (slot === 0) {
      this._hdrMasterState[0].hdrActive = hdrSpec.deliversHDR;
      this._hdrMasterState[0].targetHeadroomStops = hdrSpec.headroom;
      this._hdrMasterState[0].displayHeadroomStops = displayHeadroomStops;
    }

    const previewSDR = !!hdrInspect?.previewSDR;
    const overlayFlags =
      (hdrInspect?.hdrZoneOverlay ? 1 : 0) |
      (hdrInspect?.shadowClipOverlay ? 2 : 0) |
      (hdrInspect?.highlightClipOverlay ? 4 : 0);
    const hasAnyOverlay = previewSDR || overlayFlags !== 0;
    const hdrActive = !!hdrSpec.deliversHDR;
    const wantsExtended =
      displayHeadroomStops > 0.02 &&
      hdrActive &&
      !previewSDR &&
      !isCineonLog &&
      this.presenter.capabilities.supportsExtendedToneMapping;

    let presentTexId = masterTexId;
    if (!isCineonLog && (hdrActive || hasAnyOverlay)) {
      presentTexId = this.mod._vogel_hdr_composite_gpu(
        this.handle,
        slot,
        overlayFlags,
        previewSDR ? 1 : 0,
        0, // Keep linear Display P3; WebGpuPhotoPresenter handles Tier 1/2/3/4 swapchain OETF!
        hdrActive ? 1 : 0,
        hdrSpec.headroom,
        Math.max(0, displayHeadroomStops),
        hdrSpec.sdrTrimEV,
        hdrSpec.sdrRollOff,
      );
      if (!presentTexId) {
        const msg = this.mod.UTF8ToString(this.mod._vogel_last_error());
        throw new Error(`Vogel WebGPU HDR composite failed: ${msg || "unknown"}`);
      }
    }

    const texRec = this.mod._vogelGpu.textures.get(presentTexId);
    if (!texRec?.tex) {
      throw new Error(`Vogel WebGPU: missing texture record ${presentTexId} for presentation.`);
    }

    const frameId = this.presenter.captureTexture({
      layer: presentLayer,
      tex: texRec.tex,
      width,
      height,
      format: "rgba16float",
      isLinear: !isCineonLog,
      wantsExtended,
      colorSpace: "display-p3",
      bypassEncode: isCineonLog,
    });

    let originalId = 0;
    if (originalRgba8 && originalWidth > 0 && originalHeight > 0) {
      originalId = this.presenter.uploadRgba8Frame({
        layer: `${presentLayer}.original`,
        rgba8: originalRgba8,
        width: originalWidth,
        height: originalHeight,
        colorSpace: "display-p3",
        isLinear: false,
      });
    }

    return {
      frameId,
      originalId,
      width,
      height,
      elapsed: cacheHit ? performance.now() - t0 : devElapsed,
      hdrActive,
      targetHeadroomStops: hdrSpec.headroom,
      isExtended: wantsExtended,
      cacheHit,
    };
  }

  /// Presents an already-rendered RGBA8 frame (e.g. framed print or selective composite) on the
  /// WebGPU presenter so PresentedLayer never tears down or flashes.
  presentRgba8({
    layer = "preview",
    rgba8,
    width,
    height,
    colorSpace = "display-p3",
    originalRgba8 = null,
    originalWidth = 0,
    originalHeight = 0,
    hdrActive = false,
    targetHeadroomStops = 3.0,
    displayHeadroomStops = 0.0,
  }) {
    const frameId = this.presenter.uploadRgba8Frame({
      layer,
      rgba8,
      width,
      height,
      colorSpace,
      isLinear: false,
    });
    let originalId = 0;
    if (originalRgba8 && originalWidth > 0 && originalHeight > 0) {
      originalId = this.presenter.uploadRgba8Frame({
        layer: `${layer}.original`,
        rgba8: originalRgba8,
        width: originalWidth,
        height: originalHeight,
        colorSpace,
        isLinear: false,
      });
    }
    if (layer === "preview") {
      this._hdrMasterState[0] = null;
      this._lastCpuRgbaPreview = {
        rgba8: new Uint8Array(rgba8.buffer, rgba8.byteOffset, rgba8.byteLength).slice(),
        width,
        height,
        hdrActive,
        targetHeadroomStops,
        displayHeadroomStops,
      };
    }
    return { frameId, originalId, width, height };
  }

  /// Computes the 384-bin Lightroom SDR+HDR histogram + clipping counters directly on GPU from
  /// hdr_master_surface[0] (or CPU parity fallback when a framed/selective RGBA8 is shown).
  computeHdrHistogram({ slot = 0, displayHeadroomStops = null } = {}) {
    const next = this._renderQueue.then(() =>
      this._computeHdrHistogramSerialized({ slot, displayHeadroomStops }),
    );
    this._renderQueue = next.catch(() => {});
    return next;
  }

  async _computeHdrHistogramSerialized({ slot = 0, displayHeadroomStops = null }) {
    this._checkDeviceHealth();
    const state = this._hdrMasterState[slot];
    if (!state || !this._hasGpuHdrExports) {
      if (slot === 0 && this._lastCpuRgbaPreview) {
        const p = this._lastCpuRgbaPreview;
        return computeHdrHistogramFromRgba8(p.rgba8, p.width, p.height, {
          targetHeadroomStops: p.targetHeadroomStops,
          displayHeadroomStops:
            displayHeadroomStops != null ? displayHeadroomStops : p.displayHeadroomStops,
          hdrActive: p.hdrActive,
        });
      }
      return null;
    }
    const targetStops = state.targetHeadroomStops ?? 3.0;
    const dispStops = Math.max(
      0,
      displayHeadroomStops != null ? displayHeadroomStops : (state.displayHeadroomStops ?? 0.0),
    );
    const isHdr = state.hdrActive ? 1 : 0;
    const gamut = state.isCineonLog ? 2 : 1; // Display P3 (or Rec2020 for Cineon)
    const ok = await this.mod.ccall(
      "vogel_hdr_compute_histogram",
      "number",
      ["number", "number", "number", "number", "number", "number", "number", "number"],
      [
        this.handle,
        slot,
        gamut,
        targetStops,
        dispStops,
        isHdr,
        this._histBinsPtr,
        this._histMetaPtr,
      ],
      { async: true },
    );
    if (!ok) {
      const msg = this.mod.UTF8ToString(this.mod._vogel_last_error());
      throw new Error(`Vogel WebGPU HDR histogram failed: ${msg || "unknown"}`);
    }
    const bins = this.mod.HEAPU8.slice(this._histBinsPtr, this._histBinsPtr + 2816 * 4);
    const m = this.mod.HEAPF64.subarray(this._histMetaPtr >> 3, (this._histMetaPtr >> 3) + 16);
    const peakLinear = Number.isFinite(m[14]) ? m[14] : 0;
    return {
      json: {
        count: Math.round(m[0]),
        sdrBins: 256,
        hdrBins: 128,
        hdrMaxStops: 4.0,
        hdrActive: !!state.hdrActive,
        peakLinear,
        peakStops: Math.max(0, Math.log2(Math.max(peakLinear, 1))),
        targetHeadroomStops: targetStops,
        displayHeadroomStops: dispStops,
        hdrPixelCount: Math.round(m[13]),
        shadowClip: [Math.round(m[1]), Math.round(m[2]), Math.round(m[3])],
        sdrClip: [Math.round(m[4]), Math.round(m[5]), Math.round(m[6])],
        hdrTargetClip: [Math.round(m[7]), Math.round(m[8]), Math.round(m[9])],
        displayClip: [Math.round(m[10]), Math.round(m[11]), Math.round(m[12])],
      },
      bins,
    };
  }

  clearPresentedLayer(layer) {
    this.presenter.clear(layer);
    if (layer === "detail") {
      this._hdrMasterState[1] = null;
      this.mod._vogel_release_hdr_slot?.(this.handle, 1);
    } else if (layer === "preview") {
      this._hdrMasterState[0] = null;
      this._lastCpuRgbaPreview = null;
      this.mod._vogel_release_hdr_slot?.(this.handle, 0);
    }
  }

  dispose() {
    if (this.disposed) return;
    this.disposed = true;
    this.device.removeEventListener("uncapturederror", this._onUncapturedError);
    this.presenter?.dispose();
    if (this._slotPtr) this.mod._free(this._slotPtr);
    if (this._respPtr) this.mod._free(this._respPtr);
    if (this._unmixPtr) this.mod._free(this._unmixPtr);
    if (this._balPtr) this.mod._free(this._balPtr);
    if (this._camSsfPtr) this.mod._free(this._camSsfPtr);
    if (this._camMatPtr) this.mod._free(this._camMatPtr);
    if (this._strPtr) this.mod._free(this._strPtr);
    if (this._histBinsPtr) this.mod._free(this._histBinsPtr);
    if (this._histMetaPtr) this.mod._free(this._histMetaPtr);
    if (this._outPtr) this.mod._free(this._outPtr);
    this._slotPtr =
      this._respPtr =
      this._unmixPtr =
      this._balPtr =
      this._camSsfPtr =
      this._camMatPtr =
      this._strPtr =
      this._histBinsPtr =
      this._histMetaPtr =
      this._outPtr =
        0;
    this._outCap = 0;
    if (this.handle) {
      this.mod._vogel_destroy(this.handle);
      this.handle = 0;
    }
    this._stockCache.clear();
    this.device.destroy();
  }
}
