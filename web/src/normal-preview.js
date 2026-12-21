import { preferredCanvasColorSpace } from "./canvas-color.js";
import { developNoFilmFast } from "./vogel-worker-client.js";

// Import placeholders use the fast linear Rec.2020 -> display LUT transform directly
// (no legacy Halide worker or separate WASM heap).
export async function developImportPreview(
  source,
  controls,
  { signal, cameraHighlightRollOff = false } = {},
) {
  if (signal?.aborted)
    throw new DOMException("Import cancelled.", "AbortError");
  const colorSpace = preferredCanvasColorSpace();
  const result = await developNoFilmFast(source, controls || {}, {
    colorSpace,
    cameraHighlightRollOff,
  });
  if (!result || signal?.aborted)
    throw new DOMException("Import cancelled.", "AbortError");
  return { ...result, colorSpace };
}
