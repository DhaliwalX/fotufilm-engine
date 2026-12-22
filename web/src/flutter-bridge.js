// The browser engine for the Flutter editor (flutter/), answering the host calls a native host
// answers through fotufilm.h that a browser can (see `methods`) from the browser backend
// (backend/browser.js), so one Flutter UI runs on either engine. `capabilities` says what it
// offers, as the native host's capabilities do. Each answer is {json, payload?}: the payload's named byte ranges are listed
// under json.payloads, as the native host's are. Pictures come back as sRGB, which Flutter draws
// as it is.
import { DPX_TYPE } from "./dpx.js";
import { createBrowserBackend } from "./backend/browser.js";
import { defaultEdit } from "./editor-state.js";
import { loadFilmProfile } from "./film-profile.js";
import { download } from "./editor/file-download.js";
import { VIDEO_LABELS } from "./generated/controls.js";
import {
  chooseFolder,
  folderFile,
  forgetFolder,
  listFolder,
} from "./photo-library/browser-folders.js";
import { libraryThumbnail } from "./photo-library/library-thumbnails.js";
import { pictureArea } from "./negative-document.js";
import { detectAutoCrop } from "./negative-reading.js";

const backend = createBrowserBackend();
const session = backend.createSession();
const images = new Map();
let nextHandle = 1;
let stocks = null;
// Each photograph's last shown develop, which scene and film-base samples are read from.
const shown = new Map();
// Each photograph's last whole-frame (un-zoomed) develop, for print-stage sampling and metering.
const shownFull = new Map();
// Last original geometry key uploaded to each presented WebGPU layer ('preview' | 'detail').
const presentedOriginalKeys = new Map();
let nextCanvasToken = 1;
const headroomListeners = new Set();
let headroomMediaQuery = null;
// The movie export running, stopped by cancel.
let videoExport = null;
// A cancel makes every develop asked for before it stale; the renderer then answers null.
let generation = 0;

class Cancelled extends Error {}

function currentDisplayHeadroom() {
  const supportsExtended = !!session.vogelDeveloper?.presenterCapabilities?.supportsExtendedToneMapping;
  let dynamicRangeHigh = false;
  try {
    if (typeof window !== "undefined" && typeof window.matchMedia === "function") {
      dynamicRangeHigh = window.matchMedia("(dynamic-range: high)").matches;
    }
  } catch (_) {}

  let exactRatio = null;
  try {
    const raw =
      typeof window !== "undefined" ? window.screen?.highDynamicRangeHeadroom : undefined;
    if (typeof raw === "number" && Number.isFinite(raw) && raw > 1.01) {
      exactRatio = Math.min(Math.max(raw, 1.0), 64.0);
    }
  } catch (_) {}

  if (!supportsExtended) {
    return { headroom: 1.0, stops: 0.0, exact: true, hasEdr: false };
  }
  if (exactRatio != null) {
    return {
      headroom: exactRatio,
      stops: Math.log2(exactRatio),
      exact: true,
      hasEdr: true,
    };
  }
  if (dynamicRangeHigh) {
    // Display supports HDR and WebGPU swapchain supports toneMapping: { mode: 'extended' }.
    // Standard browser APIs do not expose exact live EDR nits yet, so deliver full target HDR
    // headroom (w = 1.0 up to +4 EV) directly to the OS/browser EDR compositor and flag exact=false.
    return { headroom: 16.0, stops: 4.0, exact: false, hasEdr: true };
  }
  return { headroom: 1.0, stops: 0.0, exact: true, hasEdr: false };
}

function ensureHeadroomListener() {
  if (headroomMediaQuery || typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return;
  }
  try {
    headroomMediaQuery = window.matchMedia("(dynamic-range: high)");
    const notify = () => {
      const info = currentDisplayHeadroom();
      for (const cb of headroomListeners) {
        try {
          cb(info);
        } catch (_) {}
      }
    };
    if (typeof headroomMediaQuery.addEventListener === "function") {
      headroomMediaQuery.addEventListener("change", notify);
    } else if (typeof headroomMediaQuery.addListener === "function") {
      headroomMediaQuery.addListener(notify);
    }
  } catch (_) {}
}

function measureImageHeadroom(image) {
  if (!image) return 1.0;
  if (image.linear?.data instanceof Float32Array) {
    const data = image.linear.data;
    const stride = image.linear.colors || 4;
    const totalPixels = Math.floor(data.length / stride);
    const step = Math.max(1, Math.floor(totalPixels / 16384));
    let peak = 1.0;
    for (let i = 0; i < totalPixels; i += step) {
      const p = i * stride;
      const r = data[p];
      const g = data[p + 1];
      const b = data[p + 2];
      if (Number.isFinite(r) && r > peak) peak = r;
      if (Number.isFinite(g) && g > peak) peak = g;
      if (Number.isFinite(b) && b > peak) peak = b;
    }
    return Math.min(Math.max(peak, 1.0), 64.0);
  }
  if (image.raw?.data instanceof Uint16Array) {
    const data = image.raw.data;
    const colors = image.raw.colors || 3;
    const scale = Number.isFinite(image.raw.sceneScale) && image.raw.sceneScale > 0
      ? image.raw.sceneScale
      : 1.0;
    const totalPixels = Math.floor(data.length / colors);
    const step = Math.max(1, Math.floor(totalPixels / 16384));
    let maxU16 = 0;
    for (let i = 0; i < totalPixels; i += step) {
      const p = i * colors;
      for (let c = 0; c < colors; c++) {
        if (data[p + c] > maxU16) maxU16 = data[p + c];
      }
    }
    const peak = (maxU16 / 65535) * scale;
    return Math.min(Math.max(peak, 1.0), 64.0);
  }
  return 1.0;
}

async function prepare() {
  // Fetch the stock catalogue in parallel with Vogel WebGPU initialization for instant startup.
  const [, loadedStocks] = await Promise.all([
    backend.prepare(session, () => {}),
    stocks ? Promise.resolve(stocks) : backend.loadStocks(),
  ]);
  stocks = loadedStocks;
  return {
    json: {
      stocks: stocks.map((s) => s.id),
      catalogue: stocks,
      backend: session.backendName,
      renderEngine: session.renderEngine,
    },
  };
}

async function setRenderEngine({ engine }) {
  if (engine !== "vogel") {
    throw new Error(
      `Unsupported render engine '${engine}'. The browser editor runs exclusively on Vogel/Slang WebGPU.`,
    );
  }
  const result = await session.setRenderEngine("vogel");
  shown.clear();
  shownFull.clear();
  return { json: result };
}

function capabilities() {
  return {
    json: {
      imageExportTypes: ["image/png", "image/tiff", "image/jpeg", "image/webp", DPX_TYPE],
      video: true,
      videoExportTypes: ["mp4", "webm"].map((id) => ({
        id,
        label: VIDEO_LABELS[id],
        extension: id,
        type: `video/${id}`,
        quality: true,
      })),
      // Browser editor is 100% Slang/Vogel WebGPU — no legacy Halide option or stage sidecars.
      renderEngines: [{ id: "vogel", label: "Vogel (WebGPU)" }],
      pipelineStages: false,
    },
  };
}

// A photo of a library folder comes by its path, the others as their bytes.
async function importFile({ name, type, path, negative = false }, bytes) {
  const file = bytes ? new File([bytes], name, { type: type || "" }) : await folderFile(path);
  const { image } = await backend.importMedia(file, { negative });
  const headroom = measureImageHeadroom(image);
  image.contentHeadroom = headroom;
  const video = image.video ? await movieDescriptor(image.video) : null;
  const taken = image.lensMetadata?.taken;
  const handle = nextHandle++;
  images.set(handle, { image, file });
  // A bounded picture for the strip and the library until the first develop.
  const preview = await backend
    .thumbnail({ file }, { maxEdge: 1024 })
    .then(async (url) => {
      if (!url) return null;
      const blob = await (await fetch(url)).blob();
      URL.revokeObjectURL(url);
      return blob;
    })
    .catch(() => null);
  return answer(
    {
      handle,
      naturalWidth: image.naturalWidth ?? image.width,
      naturalHeight: image.naturalHeight ?? image.height,
      identity: null,
      ...(headroom > 1.01 ? { hdr: { headroom } } : {}),
      ...(image.raw ? { original: { name } } : {}),
      ...(Number.isFinite(image.cameraBrightnessEV)
        ? { cameraBrightness: { ev: image.cameraBrightnessEV } }
        : {}),
      ...(video ? { video } : {}),
      ...(taken && Object.keys(taken).length ? { capture: taken } : {}),
      ...(image.negative ? { negative: image.negative } : {}),
    },
    { preview },
  );
}

/// The library's folders (photo-library/browser-folders.js): `path` is the folder's library name.
const libraryFolders = {
  chooseFolder: async () => ({ json: { path: await chooseFolder() } }),
  listFolder: async ({ path }) => ({ json: { rows: await listFolder(path) } }),
  forgetFolder: async ({ path }) => {
    await forgetFolder(path);
    return { json: {} };
  },
};

/// A library tile's picture of the file at `path`, as RGBA pixels (`thumbnail`).
async function thumbnail({ path, maxEdge = 480 }) {
  const drawn = await libraryThumbnail(await folderFile(path), maxEdge);
  if (!drawn) return { json: {} };
  return answer({ width: drawn.width, height: drawn.height }, { thumbnail: drawn.pixels });
}

/// The app's edit over the browser's defaults: the native host defaults what an edit leaves out
/// (a movie's settings until one changes), and the browser session expects the whole edit.
function editOf(params) {
  const base = defaultEdit(params.edit.stock ?? null);
  return { ...base, ...params.edit, video: { ...base.video, ...params.edit.video } };
}

/// The clip as the native host describes it; the browser plays no sound of its own.
async function movieDescriptor(clip) {
  const stats = await clip.track.computePacketStats(120).catch(() => null);
  return {
    start: clip.start,
    duration: clip.duration,
    frameRate: stats?.averagePacketRate || 30,
    audio: false,
  };
}

/// A develop of the render request the app sends (renderRequest plus each tool's options).
async function develop(params, extra = {}) {
  const entry = imageFor(params.handle);
  const mine = generation;
  const stale = () => mine !== generation;
  const stockMeta = params.edit?.stock ? stocks?.find((s) => s.id === params.edit.stock) : null;
  const result = await session.render({
    image: entry.image,
    edit: editOf(params),
    stock: params.edit.stock,
    maxEdge: params.maxEdge ?? 1600,
    stage: params.stage ?? null,
    cropMode: params.cropMode === true,
    showMask: params.showMask === true,
    videoTime: params.videoTime ?? null,
    viewport: params.viewport ?? null,
    draft: params.draft === true,
    rawPixels: extra.rawPixels ?? true,
    comparison: extra.comparison ?? params.original === true,
    // The film and preset rows are background work: a preview goes ahead of them.
    background: params.original === false,
    renderEngine: params.renderEngine ?? null,
    colorSpace: extra.colorSpace ?? "srgb",
    sceneHeadroom: entry.image.contentHeadroom ?? 1.0,
    isReflectionPrint: stockMeta?.reflectionPrint === true,
    stale,
    ...extra,
  }).catch((error) => {
    // A develop interrupted by a cancel can fail on the way out; it was cancelled.
    throw stale() ? new Cancelled() : error;
  });
  if (!result) throw new Cancelled();
  return result;
}

function originalGeometryKey(params, framePlan = null) {
  const e = params.edit || {};
  return JSON.stringify([
    params.handle,
    params.cropMode === true,
    params.videoTime ?? null,
    e.rotation ?? 0,
    e.flip === true,
    e.straighten ?? 0,
    e.perspectiveV ?? 0,
    e.perspectiveH ?? 0,
    e.crop ?? null,
    e.cropShape ?? null,
    e.lens ?? null,
    e.cameraBrightness === true,
    e.negative?.scanEncoding ?? null,
    e.printFrame && e.printFrame !== "none" ? e.printFrame : null,
    framePlan
      ? [
          framePlan.configuration,
          framePlan.placement,
          framePlan.crop ?? null,
          framePlan.strip ? e : null,
        ]
      : null,
  ]);
}

async function render(params) {
  const disp = currentDisplayHeadroom();
  const hasPrintFrame = !!(params.edit?.printFrame && params.edit.printFrame !== "none");
  const presentSlot = params.present?.slot || null;
  if (presentSlot) {
    const origKey =
      originalGeometryKey(params, hasPrintFrame ? { configuration: params.edit.printFrame } : null) +
      (params.viewport ? `|vp:${JSON.stringify(params.viewport)}` : "");
    const needPresentedOriginal =
      params.original !== false && presentedOriginalKeys.get(presentSlot) !== origKey;
    const result = await develop(params, {
      present: params.present,
      hdrInspect: params.hdrInspect ?? null,
      displayHeadroomStops: disp.stops,
      comparison: params.original !== false,
      needPresentedOriginal,
      colorSpace: "display-p3",
    });
    if (params.original !== false) {
      shown.set(params.handle, result);
      if (!result.viewport) shownFull.set(params.handle, result);
    }
    if (result.presented) {
      if (needPresentedOriginal && result.presented.original) {
        presentedOriginalKeys.set(presentSlot, origKey);
      }
      return {
        json: {
          width: result.width,
          height: result.height,
          backend: result.backend ?? session.backendName,
          renderMilliseconds: result.elapsed ?? 0,
          framePlan: result.framePlan ?? null,
          negativeMeasure: result.negativeMeasure ?? null,
          presented: result.presented,
          ...(result.detailBounds ? { detailBounds: result.detailBounds } : {}),
          hdrActive: !!result.hdrActive,
          targetHeadroomStops: result.targetHeadroomStops ?? 3.0,
          displayHeadroom: disp.headroom,
          displayHeadroomStops: disp.stops,
          displayHeadroomExact: disp.exact,
        },
      };
    }
  }
  const preKey = !hasPrintFrame ? originalGeometryKey(params, null) : null;
  const needOriginal =
    params.original === true && (hasPrintFrame || params.haveOriginal !== preKey);
  const result = await develop(params, { comparison: needOriginal });
  if (params.original !== false) {
    shown.set(params.handle, result);
    if (!result.viewport) shownFull.set(params.handle, result);
  }
  const key = originalGeometryKey(params, result.framePlan ?? null);
  const sendOriginal = params.original === true && params.haveOriginal !== key;
  const isRawPreview = result.rawFormat === "rgba8" && result.rawPixels != null;
  const isRawOriginal = sendOriginal && result.originalPixels != null;
  return answer(
    {
      width: result.width,
      height: result.height,
      backend: result.backend ?? session.backendName,
      renderMilliseconds: result.elapsed ?? 0,
      framePlan: result.framePlan ?? null,
      negativeMeasure: result.negativeMeasure ?? null,
      ...(result.detailBounds ? { detailBounds: result.detailBounds } : {}),
      displayHeadroom: disp.headroom,
      displayHeadroomStops: disp.stops,
      displayHeadroomExact: disp.exact,
      ...(isRawPreview ? { previewFormat: "rgba8" } : {}),
      ...(isRawOriginal
        ? {
            originalFormat: "rgba8",
            originalWidth: result.originalPixels.width,
            originalHeight: result.originalPixels.height,
          }
        : {}),
      ...(sendOriginal && (result.originalPixels || result.original) ? { originalKey: key } : {}),
    },
    {
      preview: isRawPreview ? result.rawPixels : result.blob,
      original: sendOriginal
        ? isRawOriginal
          ? result.originalPixels.pixels
          : result.original
        : null,
    },
  );
}

async function hdrHistogram() {
  const vogel = await session.ensureVogel();
  if (!vogel || typeof vogel.computeHdrHistogram !== "function") {
    return { json: {} };
  }
  const disp = currentDisplayHeadroom();
  const hist = await vogel.computeHdrHistogram({
    slot: 0,
    displayHeadroomStops: disp.stops,
  });
  if (!hist || !hist.bins) return { json: {} };
  return answer(hist.json, { bins: hist.bins });
}

async function autoCrop({ handle, scanEncoding = null }) {
  const entry = imageFor(handle);
  const isNegative = !!entry.image?.negative;
  const prepared = await session.source(
    entry.image,
    {
      ...defaultEdit(),
      rotation: 0,
      flip: false,
      straighten: 0,
      perspectiveV: 0,
      perspectiveH: 0,
      ...(scanEncoding ? { negative: { scanEncoding } } : {}),
    },
    512,
    true,
    null,
    true,
    () => {},
    () => false,
    null,
  );
  if (!prepared?.source) {
    return {
      json: {
        detected: false,
        alreadyCropped: true,
        cropShape: "rectangle",
        crop: [[0, 0], [1, 0], [1, 1], [0, 1]],
        straighten: 0,
        perspectiveV: 0,
        perspectiveH: 0,
      },
    };
  }
  const { source } = prepared;
  const pixels = source.read(0, 0, source.width, source.height);
  const shownMeasure = shownFull.get(handle)?.negativeMeasure ?? shown.get(handle)?.negativeMeasure;
  const border = Array.isArray(shownMeasure?.border) ? shownMeasure.border : null;
  return {
    json: detectAutoCrop(pixels, source.width, source.height, { isNegative, border }),
  };
}

async function autoAdjust({ handle, edit }) {
  const result = await backend.autoAdjust({
    image: imageFor(handle).image,
    edit: editOf({ edit }),
    session,
    onProgress: () => {},
  });
  return { json: result };
}

function matchesPrintMedium(cached, targetEdit) {
  if (!cached || cached.viewport || !cached.printPixels) return false;
  const prev = cached.edit;
  if (!prev) return false;
  return prev.stock === targetEdit.stock && (prev.medium ?? null) === (targetEdit.medium ?? null);
}

async function fullPrint(request, targetEdit) {
  const cached = shownFull.get(request.handle);
  if (matchesPrintMedium(cached, targetEdit)) return cached;
  const fresh = await develop(
    { ...request, viewport: null, maxEdge: Math.min(request.maxEdge ?? 1024, 1024) },
    { encode: false, comparison: false, background: false },
  );
  if (!fresh.viewport) shownFull.set(request.handle, fresh);
  return fresh;
}

async function autoPrintExposure({ handle, edit }) {
  const full = editOf({ edit });
  let shownResult = shownFull.get(handle) ?? null;
  const area = full.negative ? pictureArea(full.negative) : null;
  if (area) {
    // A scanned negative's print is metered on its picture alone: the picked picture area
    // framed in place of the crop, whatever the frame is cropped to, as its reading is
    // measured. Developed for this alone, and kept out of what the viewer shows.
    shownResult = await develop(
      { handle, edit: { ...full, crop: area, cropShape: "corners" }, viewport: null, maxEdge: 1024 },
      { encode: false, comparison: false, background: false },
    );
  } else if (full.negative && !matchesPrintMedium(shownResult, full)) {
    shownResult = await fullPrint({ handle, edit: full, maxEdge: 1024 }, full);
  }
  const activeEdit = full.negative && shownResult?.edit ? shownResult.edit : full;
  const stock = stocks?.find((s) => s.id === activeEdit.stock) ?? null;
  const result = await backend.autoPrintExposure({
    image: imageFor(handle).image,
    edit: activeEdit,
    stock,
    session,
    shownResult,
    onProgress: () => {},
  });
  return { json: result };
}

async function balancePrintNeutral({ render: request, point }) {
  const full = editOf({ edit: request?.edit });
  const rendered = await fullPrint(request, full);
  const activeEdit = rendered?.edit ?? full;
  const stock = stocks?.find((s) => s.id === activeEdit.stock) ?? null;
  const result = await backend.balancePrintNeutral({
    result: rendered,
    image: imageFor(request.handle).image,
    session,
    edit: activeEdit,
    stock,
    point,
    onProgress: () => {},
  });
  return { json: result };
}

/// A develop to sample: the shown one, or a fresh one when the photograph has none yet.
async function sampled(request) {
  return shown.get(request.handle) ?? (await develop(request, { encode: false }));
}

async function sampleScene({ render: request, point }) {
  return { json: await backend.sampleScene(await sampled(request), point) };
}

/// The shown photograph's tone curve (tone-curve.js), in the sRGB the browser's pictures come
/// back in: null with no film or for a scanned negative, which prints its scan, as natively.
async function toneCurve({ render: request }) {
  if (!request?.edit?.stock || request.edit.negative) return { json: null };
  const result = await develop(request, {
    toneCurve: true,
    encode: false,
    comparison: false,
    background: false,
  });
  return { json: result.toneCurve };
}

async function negativeSampleFilmBase({ render: request, point, area }) {
  const scans = backend.negativeScans;
  return {
    json: area
      ? await scans.sampleFilmBaseArea(await sampled(request), area)
      : await scans.sampleFilmBase(await sampled(request), point),
  };
}

async function negativeSampleNeutral({ render: request, point }) {
  return { json: await backend.negativeScans.sampleNeutral(await sampled(request), point) };
}

async function negativeSampleDensity({ render: request, point }) {
  const result = await sampled(request);
  const rgb = await backend.negativeScans.sampleNeutral(result, point);
  const border =
    result.negativeMeasure?.border ?? request.edit?.negative?.border ?? [1, 1, 1];
  const flare = result.negativeMeasure?.flare ?? [0, 0, 0];
  const d = [0, 1, 2].map((c) => {
    const net = rgb[c] - (flare[c] ?? 0);
    const clear = border[c] - (flare[c] ?? 0);
    if (!(Number.isFinite(net) && Number.isFinite(clear) && net > 1e-6 && clear > 1e-6)) {
      throw new Error("Pick a shadow or highlight inside the picture, where the scan shows the film.");
    }
    return Math.max(0, -Math.log10(net / clear));
  });
  const density = Math.min(Math.max(0.25 * d[0] + 0.65 * d[1] + 0.1 * d[2], 0), 3.5);
  return { json: { density, rgb } };
}

async function printFrame(request) {
  const plan = new TextDecoder().decode(
    await loadFilmProfile({
      ...request,
      format: request.format || null,
      medium: request.medium || null,
      viewingKelvin: request.viewingKelvin ?? null,
    }),
  );
  return { json: JSON.parse(plan) };
}

async function stages({ stock, medium, halationModel, digitalReference }) {
  return {
    json: await session.stages(
      stock,
      medium ?? null,
      halationModel ?? "legacy",
      digitalReference ?? "auto-levels",
    ),
  };
}

async function lensCatalogue() {
  return { json: (await backend.lenses.load()).profiles };
}

async function importLensCatalogue({ profiles }) {
  const file = new File([JSON.stringify(profiles)], "lenses.json", { type: "application/json" });
  return { json: await backend.lenses.import(file) };
}

async function removeLensCatalogue() {
  await backend.lenses.remove();
  return { json: {} };
}

async function lensPlan({ handle, lens }) {
  // The correction table is the engine's; the app shows the plan's note and measurement.
  const { table: _table, ...plan } = await backend.resolveLensPlan(imageFor(handle).image, lens);
  return { json: plan };
}

/// The browser writes no metadata and no HDR, and has no memory limit of its own to report. A
/// Cineon Log scan exports as DPX; the medium is offered only to negatives, which keep it.
function exportOptions(params) {
  const dpx = params?.edit?.medium === "cineon-log";
  return { json: { metadata: null, hdr: false, unavailable: [], dpx } };
}

async function exportImage(params) {
  const filename = params.filename || "fotufilm-export.jpg";
  await backend.exportImage({
    session,
    image: imageFor(params.handle).image,
    edit: editOf(params),
    stock: params.edit.stock,
    // No bound is the full picture; the session reads a missing one as no pixels at all.
    maxEdge: params.maxEdge ?? Infinity,
    type: params.type,
    quality: params.quality,
    metadata: params.metadata,
    filename,
    onProgress: () => {},
  });
  return { json: { filename, path: filename } };
}

async function exportVideo(params) {
  const filename = params.filename || "fotufilm-export.mp4";
  const controller = new AbortController();
  videoExport = controller;
  try {
    const saved = await backend.exportVideo({
      session,
      image: imageFor(params.handle).image,
      edit: editOf(params),
      stock: params.edit.stock,
      maxEdge: params.maxEdge ?? Infinity,
      format: params.format,
      quality: "high",
      filename,
      signal: controller.signal,
    });
    // Without a save panel the movie was written to the browser's own storage: download it.
    if (saved.url) {
      download(await (await fetch(saved.url)).blob(), filename);
      setTimeout(() => saved.dispose(), 60000);
    }
    return { json: { filename, path: filename } };
  } finally {
    if (videoExport === controller) videoExport = null;
  }
}

function release({ handle }) {
  const entry = images.get(handle);
  images.delete(handle);
  shown.delete(handle);
  shownFull.delete(handle);
  if (entry) backend.releaseImage(entry.image);
  return { json: {} };
}

function imageFor(handle) {
  const entry = images.get(handle);
  if (!entry) throw new Error("That photograph is no longer open.");
  return entry;
}

/// Packs named blobs or raw typed arrays into one payload with their byte ranges, as the native
/// host answers. Zero-copy passthrough when there is a single typed-array payload (all interactive
/// preview drags).
async function answer(json, blobs) {
  const parts = [];
  const payloads = {};
  let offset = 0;
  for (const [name, blob] of Object.entries(blobs)) {
    if (!blob) continue;
    const bytes = ArrayBuffer.isView(blob)
      ? new Uint8Array(blob.buffer, blob.byteOffset, blob.byteLength)
      : new Uint8Array(await blob.arrayBuffer());
    payloads[name] = [offset, bytes.length];
    parts.push(bytes);
    offset += bytes.length;
  }
  if (!parts.length) return { json };
  if (parts.length === 1) {
    return { json: { ...json, payloads }, payload: parts[0] };
  }
  const payload = new Uint8Array(offset);
  let at = 0;
  for (const part of parts) {
    payload.set(part, at);
    at += part.length;
  }
  return { json: { ...json, payloads }, payload };
}

const methods = {
  capabilities,
  prepare,
  setRenderEngine,
  importFile,
  ...libraryFolders,
  thumbnail,
  render,
  hdrHistogram,
  autoCrop,
  autoAdjust,
  autoPrintExposure,
  balancePrintNeutral,
  sampleScene,
  toneCurve,
  negativeSampleFilmBase,
  negativeSampleNeutral,
  negativeSampleDensity,
  printFrame,
  stages,
  lensCatalogue,
  importLensCatalogue,
  removeLensCatalogue,
  lensPlan,
  exportOptions,
  export: exportImage,
  exportVideo,
  release,
};

globalThis.fotufilmEngine = Object.freeze({
  /// Answers {json: string, payload?: Uint8Array}, or {error, cancelled} — never rejects.
  async call(method, paramsJSON, bytes) {
    try {
      const handler = methods[method];
      if (!handler) throw new Error(`The browser engine does not answer ${method}.`);
      const { json, payload } = await handler(JSON.parse(paramsJSON || "{}"), bytes);
      return { json: JSON.stringify(json), payload: payload ?? null };
    } catch (error) {
      const cancelled = error instanceof Cancelled || error?.name === "AbortError";
      return { error: error?.message || String(error), cancelled };
    }
  },
  cancel() {
    generation++;
    videoExport?.abort();
  },
  // WebGPU HDR/EDR presenter bridge for Flutter Web (`presenter_web.dart` / `picture_web.dart`).
  async presenterAttach() {
    const vogel = await session.ensureVogel();
    if (!vogel || typeof vogel.attachLayerCanvas !== "function") return null;
    ensureHeadroomListener();
    return {
      layers: ["preview", "preview.original", "detail", "detail.original"],
      display: currentDisplayHeadroom(),
      capabilities: vogel.presenterCapabilities || null,
    };
  },
  async attachLayer(layer, canvasElement) {
    const vogel = await session.ensureVogel();
    if (!vogel || typeof vogel.attachLayerCanvas !== "function") return 0;
    const token = nextCanvasToken++;
    const ok = await vogel.attachLayerCanvas(layer, canvasElement, token);
    return ok ? token : 0;
  },
  async detachLayer(layer, token = 0) {
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.detachLayerCanvas !== "function") return;
    await vogel.detachLayerCanvas(layer, token);
  },
  async presenterShow(frame, original = 0) {
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.presenterShow !== "function") return null;
    return vogel.presenterShow(frame, original);
  },
  async presenterStage(frame, original = 0) {
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.presenterStage !== "function") return null;
    return vogel.presenterStage(frame, original);
  },
  async presenterCommitStaged(layer, frame = 0) {
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.presenterCommitStaged !== "function") return false;
    return vogel.presenterCommitStaged(layer, frame);
  },
  async presenterSetComparing(comparing, durationMs = 0) {
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.presenterSetComparing !== "function") return;
    await vogel.presenterSetComparing(!!comparing, durationMs);
  },
  async presenterClear(layer) {
    presentedOriginalKeys.delete(layer);
    const vogel = session.vogelDeveloper;
    if (!vogel || typeof vogel.presenterClear !== "function") return;
    await vogel.presenterClear(layer);
  },
  displayHeadroom() {
    return currentDisplayHeadroom();
  },
  onHeadroomChange(cb) {
    if (typeof cb !== "function") return () => {};
    ensureHeadroomListener();
    headroomListeners.add(cb);
    return () => headroomListeners.delete(cb);
  },
  async presenterDescribe() {
    const vogel = session.vogelDeveloper;
    const presenter =
      vogel && typeof vogel.presenterDescribe === "function"
        ? await vogel.presenterDescribe()
        : null;
    return {
      display: currentDisplayHeadroom(),
      presenter,
    };
  },
});
