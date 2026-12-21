// Client facade for the dedicated Vogel WebGPU worker (`vogel-worker.js`), with automatic
// main-thread VogelWebGpuDeveloper fallback when a browser lacks Worker WebGPU or OffscreenCanvas
// presentation support. Strictly Slang/Vogel WebGPU only — zero Halide fallback.

import { assetUrl, decodeRGBA } from "./engine.js";
import { whiteBalanceGains } from "./color-controls.js";
import { cameraHighlightRollOff } from "./camera-brightness.js";
import {
  VogelWebGpuDeveloper,
  applyPrintHdrLinearP3,
  hashSampledBuffer,
  resolvePrintHdrSpec,
} from "./vogel-webgpu-developer.js";

const SRGB_LUT_SIZE = 4096;
const SRGB_LUT_8 = new Uint8Array(SRGB_LUT_SIZE + 1);
for (let i = 0; i <= SRGB_LUT_SIZE; i++) {
  const c = i / SRGB_LUT_SIZE;
  const s = c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
  SRGB_LUT_8[i] = Math.round(s * 255);
}

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

function linearToSrgb(v) {
  const c = clamp(v, 0, 1);
  return c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
}

// Fast main-thread Normal / Original linear Rec.2020 -> display sRGB/P3 transform using a
// 4096-entry sRGB LUT (~10x faster than Math.pow; zero worker transfer needed).
export async function developNoFilmFast(source, controls = {}, output = {}, region = null) {
  const t0 = performance.now();
  const rect = region || output.region || { x: 0, y: 0, width: source.width, height: source.height };
  const { x, y, width, height } = rect;
  const raw = await source.read(x, y, width, height);
  const lin = raw instanceof Float32Array ? raw : decodeRGBA(raw);
  const evGain = Math.pow(2, controls.ev ?? controls.exposure ?? 0);
  const wb = whiteBalanceGains(controls.temperature, controls.tint);
  const gR = evGain * wb[0];
  const gG = evGain * wb[1];
  const gB = evGain * wb[2];
  const bitDepth = output.bitDepth === 16 ? 16 : 8;
  const isP3 = output.colorSpace === "display-p3";
  const rollOff = output.cameraHighlightRollOff === true;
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
      let dr = m0 * r + m1 * g + m2 * b;
      let dg = m3 * r + m4 * g + m5 * b;
      let db = m6 * r + m7 * g + m8 * b;
      if (rollOff) {
        [dr, dg, db] = cameraHighlightRollOff(dr, dg, db);
      }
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
    let dr = m0 * r + m1 * g + m2 * b;
    let dg = m3 * r + m4 * g + m5 * b;
    let db = m6 * r + m7 * g + m8 * b;
    if (rollOff) {
      [dr, dg, db] = cameraHighlightRollOff(dr, dg, db);
    }
    pixels[p] = Math.round(linearToSrgb(dr) * 65535);
    pixels[p + 1] = Math.round(linearToSrgb(dg) * 65535);
    pixels[p + 2] = Math.round(linearToSrgb(db) * 65535);
    pixels[p + 3] = 65535;
  }
  return { pixels, width, height, elapsed: performance.now() - t0 };
}

async function computeNoFilmLinearP3(source, controls, region, hdrSpec, rollOff = false) {
  const { x, y, width, height } = region;
  const raw = await source.read(x, y, width, height);
  const lin = raw instanceof Float32Array ? raw : decodeRGBA(raw);
  const evGain = Math.pow(2, controls.ev ?? controls.exposure ?? 0);
  const wb = whiteBalanceGains(controls.temperature, controls.tint);
  const gR = evGain * wb[0];
  const gG = evGain * wb[1];
  const gB = evGain * wb[2];
  const nPix = width * height;
  const linP3 = new Float32Array(nPix * 4);
  const applySdrRollOff = rollOff && !hdrSpec.enabled;
  for (let i = 0, p = 0; i < nPix; i++, p += 4) {
    const r = lin[p] * gR;
    const g = lin[p + 1] * gG;
    const b = lin[p + 2] * gB;
    let dr = 1.34357825 * r - 0.28217967 * g - 0.06139858 * b;
    let dg = -0.06529745 * r + 1.07578792 * g - 0.01049046 * b;
    let db = 0.00282179 * r - 0.01959850 * g + 1.01677671 * b;
    if (applySdrRollOff) {
      [dr, dg, db] = cameraHighlightRollOff(dr, dg, db);
    }
    linP3[p] = dr;
    linP3[p + 1] = dg;
    linP3[p + 2] = db;
    linP3[p + 3] = 1.0;
  }
  if (hdrSpec.enabled) {
    applyPrintHdrLinearP3(linP3, width, height, hdrSpec);
  }
  return linP3;
}

class WorkerVogelDeveloper {
  constructor(worker, backend, backendName, presenterCapabilities) {
    this.worker = worker;
    this.backend = backend;
    this.backendName = backendName;
    this.presenterCapabilities = presenterCapabilities || {
      canPresentOffscreen: false,
      supportsExtendedToneMapping: false,
      extendedColorSpace: null,
      supportsDisplayP3: false,
      preferredFormat: "bgra8unorm",
    };
    this.disposed = false;
    this._serial = 0;
    this._pending = new Map();
    this._sourceHashes = new WeakMap();
    this._uploadedKeys = new Set();
    this._lastLinearKey = [null, null];

    worker.onmessage = ({ data }) => {
      const req = this._pending.get(data.id);
      if (!req) return;
      this._pending.delete(data.id);
      if (data.error) req.reject(new Error(data.error));
      else req.resolve(data);
    };
    worker.onerror = (event) => {
      const msg = event?.message || "Vogel WebGPU worker failed.";
      for (const req of this._pending.values()) req.reject(new Error(msg));
      this._pending.clear();
    };
  }

  _call(payload, transfer = []) {
    if (this.disposed) return Promise.reject(new Error("Vogel WebGPU worker is disposed."));
    return new Promise((resolve, reject) => {
      const id = ++this._serial;
      this._pending.set(id, { resolve, reject });
      this.worker.postMessage({ id, ...payload }, transfer);
    });
  }

  async unmixPoint(stockId, resp243, rawNeutral3) {
    const reply = await this._call({
      kind: "unmixPoint",
      stockId,
      resp243,
      rawNeutral3,
    });
    return reply.result ?? null;
  }

  async attachLayerCanvas(layer, htmlCanvas, token = 0) {
    if (!htmlCanvas || typeof htmlCanvas.transferControlToOffscreen !== "function") {
      return false;
    }
    if (htmlCanvas.__fotuTransferred) return true;
    htmlCanvas.__fotuTransferred = true;
    const offscreen = htmlCanvas.transferControlToOffscreen();
    const reply = await this._call(
      { kind: "attachCanvas", layer, canvas: offscreen, token },
      [offscreen],
    );
    return !!reply.ok;
  }

  async detachLayerCanvas(layer, token = 0) {
    await this._call({ kind: "detachCanvas", layer, token });
  }

  async presenterShow(frameId, originalId = 0) {
    const reply = await this._call({ kind: "presenterShow", frameId, originalId });
    return reply.result ?? null;
  }

  async presenterStage(frameId, originalId = 0) {
    const reply = await this._call({ kind: "presenterStage", frameId, originalId });
    return reply.result ?? null;
  }

  async presenterCommitStaged(layer, frameId = 0) {
    const reply = await this._call({ kind: "presenterCommitStaged", layer, frameId });
    return !!reply.ok;
  }

  async presenterSetComparing(comparing, durationMs = 0) {
    await this._call({ kind: "presenterSetComparing", comparing: !!comparing, durationMs });
  }

  async presenterClear(layer) {
    if (layer === "preview") this._lastLinearKey[0] = null;
    else if (layer === "detail") this._lastLinearKey[1] = null;
    await this._call({ kind: "presenterClear", layer });
  }

  async presenterDescribe() {
    const reply = await this._call({ kind: "presenterDescribe" });
    return reply.result ?? null;
  }

  async presentRgba8({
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
    if (layer === "preview") this._lastLinearKey[0] = null;
    const copy = new Uint8Array(rgba8.buffer, rgba8.byteOffset, rgba8.byteLength).slice();
    const transfer = [copy.buffer];
    let origCopy = null;
    if (originalRgba8 && originalWidth > 0 && originalHeight > 0) {
      origCopy = new Uint8Array(
        originalRgba8.buffer,
        originalRgba8.byteOffset,
        originalRgba8.byteLength,
      ).slice();
      transfer.push(origCopy.buffer);
    }
    const reply = await this._call(
      {
        kind: "presentRgba8",
        layer,
        rgba8: copy,
        width,
        height,
        colorSpace,
        originalRgba8: origCopy,
        originalWidth,
        originalHeight,
        hdrActive,
        targetHeadroomStops,
        displayHeadroomStops,
      },
      transfer,
    );
    return reply.result;
  }

  async computeHdrHistogram({ slot = 0, displayHeadroomStops = null } = {}) {
    const reply = await this._call({
      kind: "hdrHistogram",
      slot,
      displayHeadroomStops,
    });
    return reply.result ?? null;
  }

  async presentDevelop({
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
    report = () => {},
    stale = () => false,
  }) {
    const slot = presentLayer === "detail" ? 1 : 0;
    const fullW = source.width;
    const fullH = source.height;
    const region = output.region || { x: 0, y: 0, width: fullW, height: fullH };
    const cleanOutput = {
      bitDepth: 8,
      colorSpace: "display-p3",
      region: output.region || null,
    };

    const prepareOriginal = () => {
      if (!originalRgba8 || originalWidth <= 0 || originalHeight <= 0) return { buf: null, tr: [] };
      const c = new Uint8Array(
        originalRgba8.buffer,
        originalRgba8.byteOffset,
        originalRgba8.byteLength,
      ).slice();
      return { buf: c, tr: [c.buffer] };
    };

    const expectCacheHit = !!linearKey && this._lastLinearKey[slot] === linearKey;

    if (!stockId) {
      const hdrSpec = resolvePrintHdrSpec({
        controls,
        stockId: null,
        stockInfo: null,
        mediumId,
        digitalReference,
      });
      const sendNoFilm = async (linP3) => {
        const orig = prepareOriginal();
        const transfer = [...orig.tr];
        if (linP3) transfer.push(linP3.buffer);
        return this._call(
          {
            kind: "presentDevelop",
            width: fullW,
            height: fullH,
            hashLo: 0,
            hashHi: 0,
            pixels: null,
            noFilmLinearP3: linP3,
            stockId: null,
            mediumId,
            digitalReference,
            formatId,
            controls,
            output: cleanOutput,
            presentLayer,
            linearKey,
            hdrInspect,
            displayHeadroomStops,
            clampOuterQuad,
            originalRgba8: orig.buf,
            originalWidth,
            originalHeight,
          },
          transfer,
        );
      };
      const rollOff = output?.cameraHighlightRollOff === true;
      let reply = await sendNoFilm(
        expectCacheHit
          ? null
          : await computeNoFilmLinearP3(source, controls, region, hdrSpec, rollOff),
      );
      if (stale()) return null;
      if (reply.needUpload) {
        const freshLin = await computeNoFilmLinearP3(
          source,
          controls,
          region,
          hdrSpec,
          rollOff,
        );
        if (stale()) return null;
        reply = await sendNoFilm(freshLin);
        if (stale()) return null;
      }
      this._lastLinearKey[slot] = linearKey;
      return reply.result;
    }

    report(
      controls?.negativeVogel
        ? "Printing scanned negative on Vogel WebGPU"
        : "Developing on Vogel WebGPU",
    );

    let meta = this._sourceHashes.get(source);
    let rawFull = null;
    if (!expectCacheHit && (!meta || meta.w !== fullW || meta.h !== fullH)) {
      rawFull = await source.read(0, 0, fullW, fullH);
      if (stale()) return null;
      const [hashLo, hashHi] = hashSampledBuffer(rawFull, fullW, fullH);
      meta = { w: fullW, h: fullH, hashLo, hashHi, key: `${fullW}x${fullH}:${hashLo}:${hashHi}` };
      this._sourceHashes.set(source, meta);
    }

    const sendPresent = async (pixels) => {
      const orig = prepareOriginal();
      const transfer = [...orig.tr];
      let uploadBuf = null;
      if (pixels) {
        uploadBuf = pixels.slice();
        transfer.push(uploadBuf.buffer);
      }
      return this._call(
        {
          kind: "presentDevelop",
          width: fullW,
          height: fullH,
          hashLo: meta?.hashLo ?? 0,
          hashHi: meta?.hashHi ?? 0,
          pixels: uploadBuf,
          noFilmLinearP3: null,
          stockId,
          mediumId,
          digitalReference,
          formatId,
          controls,
          output: cleanOutput,
          presentLayer,
          linearKey,
          hdrInspect,
          displayHeadroomStops,
          clampOuterQuad,
          originalRgba8: orig.buf,
          originalWidth,
          originalHeight,
        },
        transfer,
      );
    };

    const alreadyUploaded = expectCacheHit || (meta && this._uploadedKeys.has(meta.key));
    let reply = await sendPresent(
      alreadyUploaded ? null : (rawFull ?? (await source.read(0, 0, fullW, fullH))),
    );
    if (stale()) return null;

    if (reply.needUpload) {
      if (meta) this._uploadedKeys.delete(meta.key);
      if (!meta || meta.w !== fullW || meta.h !== fullH) {
        rawFull = await source.read(0, 0, fullW, fullH);
        if (stale()) return null;
        const [hashLo, hashHi] = hashSampledBuffer(rawFull, fullW, fullH);
        meta = { w: fullW, h: fullH, hashLo, hashHi, key: `${fullW}x${fullH}:${hashLo}:${hashHi}` };
        this._sourceHashes.set(source, meta);
      }
      const fresh = rawFull ?? (await source.read(0, 0, fullW, fullH));
      if (stale()) return null;
      reply = await sendPresent(fresh);
      if (stale()) return null;
    }

    if (meta) {
      this._uploadedKeys.add(meta.key);
      if (this._uploadedKeys.size > 4) {
        this._uploadedKeys.delete(this._uploadedKeys.keys().next().value);
      }
    }
    this._lastLinearKey[slot] = linearKey;
    return reply.result;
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
    if (!stockId) {
      return developNoFilmFast(source, controls, output);
    }
    report(controls?.negativeVogel ? "Printing scanned negative on Vogel WebGPU" : "Developing on Vogel WebGPU");

    const fullW = source.width;
    const fullH = source.height;
    let meta = this._sourceHashes.get(source);
    let rawFull = null;
    if (!meta || meta.w !== fullW || meta.h !== fullH) {
      rawFull = await source.read(0, 0, fullW, fullH);
      if (stale()) return null;
      const [hashLo, hashHi] = hashSampledBuffer(rawFull, fullW, fullH);
      meta = { w: fullW, h: fullH, hashLo, hashHi, key: `${fullW}x${fullH}:${hashLo}:${hashHi}` };
      this._sourceHashes.set(source, meta);
    }

    const sendDevelop = async (pixels) => {
      // Only send plain serializable output fields to the worker.
      const cleanOutput = {
        bitDepth: output.bitDepth === 16 ? 16 : 8,
        colorSpace: output.colorSpace || "srgb",
        region: output.region || null,
      };
      // Clone if transferring a view owned by a prepared source so source stays reusable on main thread.
      let uploadBuf = null;
      let transfer = [];
      if (pixels) {
        uploadBuf = pixels.slice();
        transfer = [uploadBuf.buffer];
      }
      return this._call(
        {
          kind: "develop",
          width: fullW,
          height: fullH,
          hashLo: meta.hashLo,
          hashHi: meta.hashHi,
          pixels: uploadBuf,
          stockId,
          mediumId,
          digitalReference,
          formatId,
          controls,
          output: cleanOutput,
        },
        transfer,
      );
    };

    const alreadyUploaded = this._uploadedKeys.has(meta.key);
    let reply = await sendDevelop(alreadyUploaded ? null : (rawFull ?? (await source.read(0, 0, fullW, fullH))));
    if (stale()) return null;

    if (reply.needUpload) {
      this._uploadedKeys.delete(meta.key);
      const fresh = rawFull ?? (await source.read(0, 0, fullW, fullH));
      if (stale()) return null;
      reply = await sendDevelop(fresh);
      if (stale()) return null;
    }

    this._uploadedKeys.add(meta.key);
    if (this._uploadedKeys.size > 4) {
      this._uploadedKeys.delete(this._uploadedKeys.keys().next().value);
    }
    return reply.result;
  }

  dispose() {
    if (this.disposed) return;
    this.disposed = true;
    for (const req of this._pending.values()) {
      req.reject(new Error("Vogel WebGPU worker disposed."));
    }
    this._pending.clear();
    this.worker.terminate();
  }
}

/// Creates the Vogel WebGPU developer, preferring a dedicated Web Worker (with OffscreenCanvas
/// HDR presentation) so Flutter's main UI thread stays 100% unblocked at 120fps, with seamless
/// fallback to main-thread Vogel WebGPU if Worker WebGPU or OffscreenCanvas is unavailable.
/// Strict no-Halide contract.
export async function createVogelDeveloper(baseUrlFn = assetUrl) {
  if (typeof navigator === "undefined" || !("gpu" in navigator) || !navigator.gpu) {
    throw new Error(
      "Vogel WebGPU: navigator.gpu is unavailable in this browser (no fallback to CPU).",
    );
  }
  const canTransferCanvas =
    typeof HTMLCanvasElement === "undefined" ||
    typeof HTMLCanvasElement.prototype.transferControlToOffscreen === "function";

  if (typeof Worker !== "undefined" && canTransferCanvas) {
    let worker = null;
    try {
      worker = new Worker(new URL("./vogel-worker.js", import.meta.url), { type: "module" });
      const vogelBase = baseUrlFn("vogel/");
      const info = await new Promise((resolve, reject) => {
        const onMessage = ({ data }) => {
          worker.removeEventListener("message", onMessage);
          worker.removeEventListener("error", onError);
          if (data.error) reject(new Error(data.error));
          else resolve(data);
        };
        const onError = (event) => {
          worker.removeEventListener("message", onMessage);
          worker.removeEventListener("error", onError);
          reject(new Error(event?.message || "Vogel WebGPU worker failed to start."));
        };
        worker.addEventListener("message", onMessage);
        worker.addEventListener("error", onError);
        worker.postMessage({ id: 0, kind: "init", vogelBase });
      });
      if (info.presenterCapabilities?.canPresentOffscreen) {
        return new WorkerVogelDeveloper(
          worker,
          info.backend,
          info.backendName,
          info.presenterCapabilities,
        );
      }
      // Browser supports Worker WebGPU but not OffscreenCanvas WebGPU inside Worker (e.g. older
      // Safari): run on main thread so direct HDR canvas presentation works seamlessly.
      worker.terminate();
      console.warn(
        "Vogel WebGPU worker lacks OffscreenCanvas WebGPU; using main-thread Vogel WebGPU presenter.",
      );
    } catch (workerErr) {
      worker?.terminate();
      // Fall through to main-thread Vogel WebGPU (still strictly WebGPU, zero Halide fallback).
      console.warn("Vogel WebGPU worker unavailable, running Vogel WebGPU on main thread:", workerErr);
    }
  }
  return VogelWebGpuDeveloper.create(baseUrlFn);
}
