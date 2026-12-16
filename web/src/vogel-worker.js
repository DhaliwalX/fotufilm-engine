// Dedicated WebGPU worker for the single-source Slang/Vogel engine (`vogel.wasm`).
// Runs all WebGPU shader compilation, compute/render passes, and readbacks off the browser's
// main UI thread so Flutter's 120fps event/animation loop stays completely unblocked.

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
