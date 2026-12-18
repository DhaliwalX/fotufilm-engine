// Dedicated WebGPU worker for the single-source Slang/Vogel engine (`vogel.wasm`).
// Runs all WebGPU shader compilation, compute/render passes, HDR compositing, 384-bin GPU
// histograms, and OffscreenCanvas EDR presentation off the main UI thread so Flutter's
// 120fps event/animation loop stays completely unblocked.

import { VogelWebGpuDeveloper } from "./vogel-webgpu-developer.js";
import { relatedAssetUrl } from "./runtime-assets.js";

let dev = null;

self.onmessage = async ({ data }) => {
  const { id, kind } = data;
  try {
    if (kind === "init") {
      const base = data.vogelBase;
      const urlFor = (rel) => relatedAssetUrl(rel.replace(/^vogel\//, ""), base);
      dev = await VogelWebGpuDeveloper.create(urlFor);
      self.postMessage({
        id,
        backend: dev.backend,
        backendName: dev.backendName,
        presenterCapabilities: dev.presenterCapabilities,
      });
      return;
    }

    if (kind === "dispose") {
      dev?.dispose();
      dev = null;
      self.postMessage({ id, ok: true });
      return;
    }

    if (!dev) {
      throw new Error("Vogel WebGPU worker is not initialized.");
    }

    if (kind === "unmixPoint") {
      const result = dev.unmixPoint(data.stockId, data.resp243, data.rawNeutral3);
      self.postMessage({ id, result });
      return;
    }

    if (kind === "attachCanvas") {
      const ok = await dev.attachLayerCanvas(data.layer, data.canvas, data.token || 0);
      self.postMessage({ id, ok });
      return;
    }

    if (kind === "detachCanvas") {
      await dev.detachLayerCanvas(data.layer, data.token || 0);
      self.postMessage({ id, ok: true });
      return;
    }

    if (kind === "presenterShow") {
      const result = await dev.presenterShow(data.frameId, data.originalId || 0);
      self.postMessage({ id, result });
      return;
    }

    if (kind === "presenterStage") {
      const result = await dev.presenterStage(data.frameId, data.originalId || 0);
      self.postMessage({ id, result });
      return;
    }

    if (kind === "presenterCommitStaged") {
      const ok = await dev.presenterCommitStaged(data.layer, data.frameId || 0);
      self.postMessage({ id, ok });
      return;
    }

    if (kind === "presenterSetComparing") {
      await dev.presenterSetComparing(!!data.comparing, data.durationMs || 0);
      self.postMessage({ id, ok: true });
      return;
    }

    if (kind === "presenterClear") {
      await dev.presenterClear(data.layer);
      self.postMessage({ id, ok: true });
      return;
    }

    if (kind === "presenterDescribe") {
      const result = await dev.presenterDescribe();
      self.postMessage({ id, result });
      return;
    }

    if (kind === "presentRgba8") {
      const result = dev.presentRgba8(data);
      self.postMessage({ id, result });
      return;
    }

    if (kind === "hdrHistogram") {
      const result = await dev.computeHdrHistogram({
        slot: data.slot ?? 0,
        displayHeadroomStops: data.displayHeadroomStops ?? null,
      });
      if (!result) {
        self.postMessage({ id, result: null });
        return;
      }
      const transfer = result.bins?.buffer ? [result.bins.buffer] : [];
      self.postMessage({ id, result }, transfer);
      return;
    }

    if (kind === "presentDevelop") {
      const { width, height, hashLo, hashHi, pixels: uploadedPixels, presentLayer, linearKey } = data;
      const slot = presentLayer === "detail" ? 1 : 0;
      const region = data.output?.region || { x: 0, y: 0, width, height };
      const cached = dev._hdrMasterState?.[slot];
      const masterCached =
        !!linearKey &&
        !!cached &&
        cached.linearKey === linearKey &&
        cached.width === region.width &&
        cached.height === region.height;

      if (!masterCached) {
        if (!data.stockId) {
          if (!data.noFilmLinearP3) {
            self.postMessage({ id, needUpload: true });
            return;
          }
        } else if (uploadedPixels) {
          dev.uploadSourceBuffer(uploadedPixels, width, height, hashLo, hashHi);
        } else if (!dev.selectUploadedSource(width, height, hashLo, hashHi)) {
          self.postMessage({ id, needUpload: true });
          return;
        }
      }

      const virtualSource = {
        width,
        height,
        _preloaded: { hashLo, hashHi },
        read() {
          throw new Error("Vogel WebGPU worker: source buffer missing from GPU cache.");
        },
      };
      const result = await dev.presentDevelop({
        source: virtualSource,
        stockId: data.stockId,
        mediumId: data.mediumId,
        digitalReference: data.digitalReference,
        formatId: data.formatId,
        controls: data.controls,
        output: data.output,
        presentLayer,
        linearKey,
        hdrInspect: data.hdrInspect,
        displayHeadroomStops: data.displayHeadroomStops,
        clampOuterQuad: data.clampOuterQuad,
        originalRgba8: data.originalRgba8,
        originalWidth: data.originalWidth,
        originalHeight: data.originalHeight,
        noFilmLinearP3: data.noFilmLinearP3,
      });
      self.postMessage({ id, result });
      return;
    }

    if (kind === "develop") {
      const { width, height, hashLo, hashHi, pixels: uploadedPixels } = data;
      if (uploadedPixels) {
        dev.uploadSourceBuffer(uploadedPixels, width, height, hashLo, hashHi);
      } else if (!dev.selectUploadedSource(width, height, hashLo, hashHi)) {
        // Evicted from the 4-slot GPU LRU cache; ask the client to send the source once.
        self.postMessage({ id, needUpload: true });
        return;
      }

      const virtualSource = {
        width,
        height,
        _preloaded: { hashLo, hashHi },
        read() {
          throw new Error("Vogel WebGPU worker: source buffer missing from GPU cache.");
        },
      };
      const result = await dev.develop({
        source: virtualSource,
        stockId: data.stockId,
        mediumId: data.mediumId,
        digitalReference: data.digitalReference,
        formatId: data.formatId,
        controls: data.controls,
        output: data.output,
      });
      if (!result) {
        self.postMessage({ id, result: null });
        return;
      }
      const transfer = result.pixels?.buffer ? [result.pixels.buffer] : [];
      self.postMessage({ id, result }, transfer);
      return;
    }

    throw new Error(`Unknown Vogel worker message kind '${kind}'.`);
  } catch (error) {
    self.postMessage({ id, error: error?.message || String(error) });
  }
};
