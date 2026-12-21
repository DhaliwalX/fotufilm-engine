import {
  preferredCanvasColorSpace,
  pixelsCanvas,
  colorContext,
  validateColorSpace,
} from './canvas-color.js'
import { createVogelDeveloper, developNoFilmFast } from './vogel-worker-client.js'
import { patchNegativeVogelPlan } from './density-window-lut.js'
import { loadPerspective } from './perspective.js'
import { cropSource, frameRenderEdit, stripSource } from './print-frame.js'
import { loadPrintFrame } from './backend/browser-print-frame.js'
import { renderPrintFrame16 } from './print-frame-16.js'
import { comparePrintFrame, renderPrintFrame } from './print-frame-renderer.js'
import { lensIsActive } from './lens-correction.js'
import { resolveLensPlan } from './lens-plan.js'
import { loadLensCatalogue } from './lens-catalogue.js'
import { loadFilmProfile } from './film-profile.js'
import {
  hasProfileSettings,
  profileRequestControls,
} from './profile-settings.js'
import { LinearImage } from './linear-image.js'
import { rawSource, scaledLinearImage, scaledRawImage } from './raw-source.js'
import { defaultEdit, fullCrop } from './editor-state.js'
import { validateStockSettings } from './stock-settings.js'
import { sourceIlluminant } from './editor-catalogue.js'
import { compositeSelection } from './backend/browser-selective.js'
import {
  INVALID_BORDER,
  areaPreview,
  denseEnd,
  channelEnds,
  midtone,
  average,
  densityGrid,
  tonalSlopes,
  rollClearFilm,
  pictureAreaFrame,
  frameLight,
  holder,
  withoutHolder,
  readingFlare,
  netOfFlare,
  estimatedBorder,
  convertUntaggedScanEncoding,
  loadScanPreparation,
  plainReading,
  positiveSource,
} from './negative-reading.js'
import {
  effectiveBacklightBorder,
  pictureArea,
  readingRequest,
  readsModel,
} from './negative-document.js'
import { rampCurve, toneRamp } from './tone-curve.js'
import {
  prepareLinearSource,
  imageSource,
  frameRegion,
  decodeRGBA,
} from './engine.js'
import { canvasBlob, cropImage, orientImage, outputSize } from './geometry.js'
import { encodePreview } from './canvas-encoder.js'

import { loadStockIndex } from "./stock-index.js";
export { loadStockIndex } from "./stock-index.js";

const sameCrop = (a, b) => a.every((point, i) => point.every((v, c) => v === b[i][c]))
// The size to convert a video frame to when the edit leaves its geometry alone.
// `rawSource` would then only scale the whole frame, sampling it where the video
// conversion samples it, so converting at that size gives the same pixels
// without converting, copying and reading back every native pixel first.
function videoFrameSize(image, edit, maxEdge, cropMode, displaySize) {
  const identity =
    !displaySize &&
    !lensIsActive(edit.lens) &&
    !edit.rotation &&
    !edit.flip &&
    Math.abs(edit.straighten) <= 0.001 &&
    !edit.perspectiveV &&
    !edit.perspectiveH &&
    (cropMode || sameCrop(edit.crop, fullCrop()))
  const { naturalWidth: width, naturalHeight: height } = image
  const scale = Math.min(1, maxEdge / Math.max(width, height))
  if (!identity || scale >= 1) return null
  return {
    width: Math.max(1, Math.round(width * scale)),
    height: Math.max(1, Math.round(height * scale)),
  }
}

// Straighten, perspective and lens correction resample a browser-decoded photo in
// JS. Reading every pixel of a large photo for each preview stalls the page, so
// these resample a linear copy the browser scaled to the source pixels one output
// pixel covers. Straighten zooms in by its cover factor.
function sampledEdge(image, edit, maxEdge, cropMode, displaySize) {
  const w = image.naturalWidth || image.width,
    h = image.naturalHeight || image.height
  const swapped = edit.rotation % 2 !== 0
  const ow = swapped ? h : w,
    oh = swapped ? w : h
  const crop = cropMode ? fullCrop() : edit.crop
  const full = outputSize(crop, ow, oh)
  const scale = Math.min(1, maxEdge / Math.max(ow, oh))
  const output =
    displaySize ||
    outputSize(crop, Math.round(ow * scale), Math.round(oh * scale))
  const angle = (Math.abs(edit.straighten) * Math.PI) / 180
  const cos = Math.cos(angle),
    sin = Math.sin(angle)
  const cover = Math.max((w * cos + h * sin) / w, (h * cos + w * sin) / h)
  const density =
    Math.max(output.width / full.width, output.height / full.height) * cover
  let edge = Math.ceil(Math.max(w, h) * density)
  // Keep rawSource's frame size: the copy's longer edge covers maxEdge.
  if (!displaySize) edge = Math.max(edge, maxEdge)
  return edge < Math.max(w, h) ? edge : null
}

// The light controls an enlarger or a scan carries into a scanned negative's print
// (WebProfileRequest.Negative.light); the rest finish the print at render time.
function negativeLight(params) {
  return Object.fromEntries(
    ['ev', 'temperature', 'tint']
      .filter((key) => Number.isFinite(params?.[key]))
      .map((key) => [key, params[key]]),
  )
}

// WASM instances share a heap. Serialize stock changes, renders, exports and disposal.
/// Whether an edit develops from a profile prepared at its render size: any film setting does, and
/// so does a Layered Transport edit away from the film's own medium, style and light, which are
/// all its sealed pack holds.
export function needsRuntimeProfile(edit, sceneKelvin) {
  if (edit.stock === null) return false
  // A scanned negative prints from a profile metered on its own reading.
  if (edit.negative || hasProfileSettings(edit)) return true
  return (
    edit.halationModel === 'layered' &&
    (!!edit.medium ||
      !!sceneKelvin ||
      (edit.digitalReference || 'auto-levels') !== 'auto-levels')
  )
}

export class RenderSession {
  constructor() {
    this.pending = []
    this.running = false
    this.activeWork = null
    this.renderEngine = 'vogel'
    this.vogelDeveloper = null
    this.vogelDeveloperReady = null
    this.sources = []
    this.scaledImages = []
    this.rawWorkingCopies = new WeakMap()
    this.encodedScans = new WeakMap()
    this.negativeReadings = new WeakMap()
    this.lastNoiseByImage = new WeakMap()
    this._imageIds = new WeakMap()
    this._nextImageId = 1
    this.closed = false
    this.lifecycle = new AbortController()
  }
  _imageId(image) {
    let id = this._imageIds.get(image)
    if (!id) {
      id = this._nextImageId++
      this._imageIds.set(image, id)
    }
    return id
  }
  get backend() {
    return this.vogelDeveloper?.backend || 'vogel-webgpu'
  }
  get backendName() {
    return this.vogelDeveloper?.backendName || 'Vogel/WebGPU'
  }
  async ensureVogel() {
    if (this.vogelDeveloper && !this.vogelDeveloper.disposed) return this.vogelDeveloper
    this.vogelDeveloperReady ??= createVogelDeveloper()
      .then((dev) => {
        if (this.closed) {
          dev.dispose()
          return null
        }
        this.vogelDeveloper = dev
        return dev
      })
      .catch((error) => {
        this.vogelDeveloperReady = null
        throw error
      })
    return this.vogelDeveloperReady
  }
  async setRenderEngine(engine) {
    if (engine !== 'vogel') {
      throw new Error(
        `Unsupported render engine '${engine}'. The browser editor runs exclusively on Vogel/Slang WebGPU.`,
      )
    }
    return this.enqueue(
      async () => {
        await this.ensureVogel()
        this.renderEngine = 'vogel'
        return {
          renderEngine: this.renderEngine,
          backend: this.backend,
          backendName: this.backendName,
        }
      },
      false,
      { label: 'initializing Vogel WebGPU engine' },
    )
  }
  notifyWaiting() {
    if (!this.activeWork) return
    const { label, stage } = this.activeWork
    for (const item of this.pending)
      item.details.onWait?.(`Waiting for ${label}${stage ? ` · ${stage}` : ''}`)
  }
  enqueue(work, background = false, details = { label: 'engine work' }) {
    return new Promise((resolve, reject) => {
      this.pending.push({ work, background, details, resolve, reject })
      this.notifyWaiting()
      this.drain()
    })
  }
  async drain() {
    if (this.running) return
    this.running = true
    while (this.pending.length) {
      const firstForeground = this.pending.findIndex((item) => !item.background)
      const [item] = this.pending.splice(Math.max(0, firstForeground), 1)
      this.activeWork = item.details
      this.notifyWaiting()
      try {
        item.resolve(await item.work())
      } catch (error) {
        item.reject(error)
      }
    }
    this.activeWork = null
    this.running = false
  }
  async prepare(onProgress) {
    this.onWarmupProgress = onProgress
    onProgress?.({ value: 25, label: 'Loading Vogel WebGPU engine' })
    const dev = await this.ensureVogel()
    onProgress?.({ value: 100, label: 'Vogel WebGPU ready' })
    return !!dev
  }
  resolvedScanEncoding(image, edit) {
    const info = image?.untaggedScan
    if (!info) return null
    const requested = edit?.negative?.scanEncoding
    if (requested === 'linear' || requested === 'srgb') return requested
    return info.detectedEncoding ?? (info.bitDepth <= 8 ? 'srgb' : 'linear')
  }
  encodedImage(image, edit) {
    const info = image?.untaggedScan
    if (!info || !image.linear?.data) return image
    const eff = this.resolvedScanEncoding(image, edit)
    const wantLinear = eff === 'linear'
    if (wantLinear === !!info.decodedAsLinear) return image
    const cached = this.encodedScans.get(image)
    if (cached && cached.encoding === eff) return cached.value
    const converted = convertUntaggedScanEncoding(image.linear.data, !wantLinear)
    const next = new LinearImage({
      pixels: converted,
      width: image.naturalWidth,
      height: image.naturalHeight,
    })
    next.deep = image.deep
    next.lensMetadata = image.lensMetadata
    next.negative = image.negative
    next.untaggedScan = { ...info, decodedAsLinear: wantLinear }
    this.encodedScans.set(image, { encoding: eff, value: next })
    return next
  }
  async source(
    image,
    edit,
    maxEdge,
    cropMode,
    videoTime,
    cacheSource = true,
    onProgress = () => {},
    stale = () => false,
    displaySize = null,
  ) {
    if (image.video) {
      const frame = await image.video.frame(
        videoTime ?? image.video.start,
        edit.video.encoding,
        videoFrameSize(image, edit, maxEdge, cropMode, displaySize),
      )
      return this.source(
        frame,
        edit,
        maxEdge,
        cropMode,
        null,
        false,
        onProgress,
        stale,
        displaySize,
      )
    }
    const activeImage = this.encodedImage(image, edit)
    const effEncoding = this.resolvedScanEncoding(image, edit)
    const catalogue = lensIsActive(edit.lens) ? await loadLensCatalogue() : null
    const cameraBrightnessActive =
      edit.cameraBrightness === true &&
      !edit.negative &&
      Number.isFinite(image?.cameraBrightnessEV)
    const key = JSON.stringify([
      effEncoding,
      catalogue?.revision,
      maxEdge,
      displaySize,
      cropMode,
      edit.rotation,
      edit.flip,
      lensIsActive(edit.lens) ? edit.lens : null,
      cropMode ? null : edit.crop,
      edit.straighten,
      edit.perspectiveV || 0,
      edit.perspectiveH || 0,
      cameraBrightnessActive,
    ])
    const cached = this.sources.find(
      (item) => item.image === image && item.key === key,
    )
    if (cached) return cached
    const lensPlan = lensIsActive(edit.lens)
      ? await resolveLensPlan(activeImage, edit.lens, onProgress)
      : null
    const lensTable = lensPlan && !lensPlan.identity ? lensPlan.table : null
    const input = activeImage
    const perspective = await loadPerspective(input, edit, onProgress)
    const floating =
      displaySize ||
      input.raw ||
      input.linear ||
      lensTable ||
      perspective ||
      Math.abs(edit.straighten) > 0.001
    // Use a 2048px scene-linear working copy for full-res camera RAW previews & readings
    // (9x fewer pixels resampled, matrix already applied once). Exports (> 2048) use full RAW.
    const useRawWorking =
      !!input.raw &&
      !displaySize &&
      Number.isFinite(maxEdge) &&
      maxEdge <= 2048 &&
      Math.max(input.naturalWidth || input.width, input.naturalHeight || input.height) > 2048
    const edge =
      floating && !input.raw && !input.linear
        ? sampledEdge(input, edit, maxEdge, cropMode, displaySize)
        : null
    const sampled = useRawWorking
      ? this.rawWorkingCopy(input)
      : edge
        ? this.scaledImage(input, edge)
        : input
    const oriented = floating ? null : orientImage(input, edit, maxEdge)
    const canvas = floating
      ? null
      : cropMode
        ? oriented
        : await cropImage(oriented, edit)
    const prepare = displaySize ? async (source) => source : prepareLinearSource
    const source = await prepare(
      floating
        ? rawSource(
            sampled,
            edit,
            maxEdge,
            cropMode,
            lensTable,
            perspective,
            displaySize,
          )
        : imageSource(canvas),
      stale,
    )
    if (!source) return null
    const entry = { image, key, canvas, source, original: null, originalPixels: null }
    if (cacheSource && maxEdge <= 2400) {
      this.sources.unshift(entry)
      this.sources.length = Math.min(6, this.sources.length)
    }
    return entry
  }
  rawWorkingCopy(image) {
    let copy = this.rawWorkingCopies.get(image)
    if (!copy) {
      copy = scaledRawImage(image, 2048)
      this.rawWorkingCopies.set(image, copy)
    }
    return copy
  }
  // A copy up to twice the size needed serves; a drag and the detail view reuse it.
  scaledImage(image, edge) {
    let entry = this.scaledImages.find(
      (item) =>
        item.image === image && item.edge >= edge && item.edge <= 2 * edge,
    )
    if (!entry) {
      // A little headroom keeps the copy as straighten's cover factor grows.
      const size = Math.ceil(edge * 1.25)
      entry = { image, edge: size, value: scaledLinearImage(image, size) }
      this.scaledImages.unshift(entry)
      this.scaledImages.length = Math.min(3, this.scaledImages.length)
    }
    return entry.value
  }
  // What a scanned negative's reading takes from its framing: the clear film it is measured
  // against, sampled or else the thinnest film of the whole scan, the stray light the reading
  // takes off, and, net of that, the framing's densest end and the rises across its tonal steps.
  // What a framing measures is kept, so each film reads it without drawing the scan again.
  async negativeFraming(image, edit, report, stale) {
    const effEncoding = this.resolvedScanEncoding(image, edit) ?? 'default'
    let byEncoding = this.negativeReadings.get(image)
    if (!byEncoding) this.negativeReadings.set(image, (byEncoding = new Map()))
    let kept = byEncoding.get(effEncoding)
    if (!kept) {
      kept = { border: null, whole: null, holders: new Map(), framings: [] }
      byEncoding.set(effEncoding, kept)
    }
    // The framed scan by area at 512 pixels, from a copy four times that across: close to the
    // desktop host's reduction of the whole scan, at a size a browser reads quickly.
    const read = async (targetEdit) => {
      const withEncoding =
        edit?.negative?.scanEncoding != null
          ? { ...targetEdit, negative: { ...(targetEdit.negative ?? {}), scanEncoding: edit.negative.scanEncoding } }
          : targetEdit
      const prepared = await this.source(image, withEncoding, 2048, false, null, false, report, stale)
      if (!prepared || stale()) return null
      const { source } = prepared
      return areaPreview(
        decodeRGBA(source.read(0, 0, source.width, source.height)),
        source.width,
        source.height,
      )
    }
    // The whole scan, for the readings that look past the framing: the clear film where none
    // is sampled, and the holder.
    const whole = async () => (kept.whole ??= await read(defaultEdit()))
    if (!edit.negative.border && !kept.border) {
      const scan = await whole()
      if (!scan) return null
      kept.border = estimatedBorder(scan.pixels)
      if (!kept.border) throw new Error(INVALID_BORDER)
    }
    // The current reading takes the film's base where the scan shows its bare light past the
    // film (ApproximateNegativeScan.estimatedFilmBase), which the import read for the detected
    // encoding. If the user overrode Scan Encoding, use the border estimated under the override.
    const matchesImportEncoding =
      !image.untaggedScan || effEncoding === (image.untaggedScan.detectedEncoding ?? 'linear')
    const estimate =
      (readsModel(edit.negative) && matchesImportEncoding && image.negative?.base) || kept.border
    // The frame's own clear film, and the one it is read against: on a roll, its own in the
    // roll's colour of clear film (WebNativeEdit.Negative.clearFilm).
    const sampledBorder =
      Array.isArray(edit.negative.border) && edit.negative.border.length === 3
    const own = sampledBorder ? edit.negative.border : estimate
    // A scan merged from an exposure under each LED has three exposures, each its own, and
    // no colour of clear film to share (WebNativeEdit.Negative.sharesClearFilm).
    const shares = readsModel(edit.negative) && edit.negative.scanLight !== 'rgb'
    const rawBorder = sampledBorder || !shares ? own : rollClearFilm(own, edit.negative.roll)
    // Convert a sampled bare backlight to effective clear film BEFORE measuring tones/holder so
    // the browser matches native desktop and iOS identically; never convert an estimated film base.
    let border = rawBorder
    let anchorRGB = null
    if (sampledBorder && readsModel(edit.negative) && edit.negative.borderAnchor === 'backlight') {
      let stockProfile = null
      if (edit.stock) {
        this.catalog ??= loadStockIndex().catch((error) => {
          this.catalog = null
          throw error
        })
        stockProfile = (await this.catalog).find((item) => item.id === edit.stock)?.profile ?? null
        if (stale()) return null
      }
      border = effectiveBacklightBorder(rawBorder, stockProfile)
      anchorRGB = rawBorder
    }
    // A picture area picked on the scan is read instead of the crop, and read whole
    // (WebNativeEdit.Negative.pictureArea).
    const area = pictureArea(edit.negative)
    const measured = area ? { ...edit, crop: area, cropShape: 'corners' } : edit
    const framingOf = JSON.stringify([
      border,
      edit.rotation,
      edit.flip,
      lensIsActive(edit.lens) ? edit.lens : null,
      measured.crop,
      area != null,
      edit.straighten,
      edit.perspectiveV || 0,
      edit.perspectiveH || 0,
    ])
    // A reading through the scan's light and camera leaves the scan's holder out of what it
    // measures of the frame; the first reading measures as it did.
    let shown = null
    if (readsModel(edit.negative)) {
      const key = JSON.stringify(border)
      if (!kept.holders.has(key)) {
        const scan = await whole()
        if (!scan) return null
        if (kept.holders.size >= 8) kept.holders.clear()
        kept.holders.set(key, holder(border, scan.pixels, scan.width, scan.height))
      }
      shown = kept.holders.get(key)
    }
    const framing = JSON.stringify([framingOf, shown?.limit ?? null])
    let framed = kept.framings.find((item) => item.key === framing)
    if (!framed) {
      let preview = await read(measured)
      if (!preview) return null
      if (shown)
        preview.pixels = withoutHolder(preview.pixels, preview.width, preview.height, border, shown.limit)
      if (area) preview = pictureAreaFrame(preview.pixels, preview.width, preview.height)
      framed = {
        key: framing,
        border,
        preview,
        light: frameLight(preview.pixels, preview.width, preview.height),
        measures: new Map(),
      }
      kept.framings.push(framed)
      if (kept.framings.length > 8) kept.framings.shift()
    }
    // The holder's stray light is taken only where the edit leaves it to be measured.
    const measuresFlare = edit.negative.flare == null && edit.negative.flareRGB == null
    const flare = readingFlare(
      edit.negative,
      border,
      framed.light,
      measuresFlare ? (shown?.stray ?? null) : null,
    )
    const model = readsModel(edit.negative)
    const reading = JSON.stringify([flare, model])
    if (!framed.measures.has(reading)) {
      const { preview } = framed
      const pixels = netOfFlare(preview.pixels, flare),
        clear = border.map((v, c) => v - flare[c])
      framed.measures.set(reading, {
        // The first reading keeps its own densest end, and times its print on that alone.
        dense: (model ? denseEnd : channelEnds)(clear, pixels, preview.width, preview.height),
        midtone: midtone(clear, pixels, preview.width, preview.height),
        average: average(clear, pixels, preview.width, preview.height),
        slopes: tonalSlopes(clear, pixels, preview.width, preview.height),
        grid: model ? densityGrid(clear, pixels, preview.width, preview.height) : null,
      })
    }
    return {
      border,
      anchorRGB,
      borderSampled: sampledBorder,
      frameLight: framed.light,
      clear: shares && !anchorRGB ? own : null,
      flare,
      holder: shown?.limit ?? null,
      ...framed.measures.get(reading),
    }
  }
  async render({
    image,
    edit,
    stock,
    maxEdge = 1600,
    stage = null,
    cropMode = false,
    background = false,
    comparison = !background,
    purpose = 'preview',
    videoTime = null,
    encode = true,
    rawPixels = false,
    draft = false,
    bitDepth = 8,
    colorSpace = bitDepth === 16 ? 'display-p3' : preferredCanvasColorSpace(),
    cacheSource = true,
    showMask = false,
    viewport = null,
    // Develops the grey ramp of tone-curve.js as this photograph would develop, for its curve.
    toneCurve = false,
    renderEngine = null,
    present = null,
    hdrInspect = null,
    displayHeadroomStops = 0.0,
    sceneHeadroom = 1.0,
    isReflectionPrint = false,
    needPresentedOriginal = false,
    stale = () => false,
    onProgress = () => {},
  }) {
    validateColorSpace(colorSpace)
    const region = viewport
      ? frameRegion(viewport.width, viewport.height, viewport.region)
      : null
    const output = { bitDepth, colorSpace, region }
    if (this.closed || stale()) return null
    const requestedEdit = edit
    if (edit.stock !== null &&
        (hasProfileSettings(edit) || (edit.printFrame && edit.printFrame !== 'none'))) {
      this.catalog ??= loadStockIndex().catch((error) => {
        this.catalog = null
        throw error
      })
      validateStockSettings(edit, (await this.catalog).find((item) => item.id === stock))
    }
    const framed =
      !image.video &&
      !cropMode &&
      stage === null &&
      !background &&
      !toneCurve &&
      edit.printFrame &&
      edit.printFrame !== 'none'
    const frameConfiguration = framed
      ? await loadPrintFrame(edit, 1, 1, onProgress)
      : null
    if (this.closed || stale()) return null
    edit = frameRenderEdit(edit, frameConfiguration)
    const negative = !!edit.negative && edit.stock !== null
    const sceneKelvin = negative ? null : sourceIlluminant(edit)
    // A Film Border develops its whole strip with the photograph, from a profile prepared at
    // the strip's size with the gate at the photograph's edge. A scan already shows its film.
    const developsStrip =
      !!frameConfiguration?.strip && !viewport && !edit.negative && edit.stock !== null
    const work = { label: background ? 'film thumbnail' : purpose }
    const report = (text) => {
      if (this.activeWork === work) {
        work.stage = text
        this.notifyWaiting()
      }
      if (!this.closed && !stale()) onProgress(text)
    }
    const effectiveEngine = renderEngine || this.renderEngine
    if (effectiveEngine !== 'vogel') {
      throw new Error(
        `Unsupported render engine '${effectiveEngine}'. The browser editor runs exclusively on Vogel/Slang WebGPU.`,
      )
    }
    if (stage !== null) {
      throw new Error('Vogel WebGPU engine only supports full-pipeline rendering.')
    }
    const vogel = await this.ensureVogel()
    if (this.closed || stale() || !vogel) return null
    work.onWait = report
    return this.enqueue(
      async () => {
        if (this.closed || stale()) return null
        const started = performance.now()
        report(
          cropMode
            ? 'Preparing crop canvas'
            : 'Preparing crop and image pixels',
        )
        const prepared = await this.source(
          image,
          edit,
          maxEdge,
          cropMode,
          videoTime,
          cacheSource,
          report,
          stale,
          viewport ? { width: viewport.width, height: viewport.height } : null,
        )
        if (!prepared || stale()) return null
        const { source: whole } = prepared
        // A film border shows the part of the photograph its aperture fills, and the rest of the
        // render is of that part.
        const framePlan = framed && !viewport
          ? await loadPrintFrame(requestedEdit, whole.width, whole.height, report)
          : null
        if (stale()) return null
        const frameCrop = framePlan?.crop || null
        const scan = frameCrop ? cropSource(whole, frameCrop) : whole
        // The plan lays the frame out around the part it shows.
        const stripPlan = developsStrip ? framePlan : null
        const strip = stripPlan?.strip || null
        // Not `framed`, which says whether the picture takes a print frame.
        const reading = edit.negative
          ? await this.negativeFraming(image, edit, report, stale)
          : null
        if (edit.negative && (!reading || stale())) return null
        // What this frame measures for its roll, before any roll's colour.
        const negativeMeasure = reading
          ? {
              border: reading.border,
              clear: reading.clear,
              flare: reading.flare,
              denseEnd: reading.dense,
              slopes: reading.slopes,
              midtone: reading.midtone,
              average: reading.average,
            }
          : undefined
        // What a request says of the reading: the edit's, what the frame measures, and what the
        // scan's file says of its camera.
        const asked = reading
          ? readingRequest(edit.negative, reading, image.raw?.scanSource)
          : null
        // A negative without a film is a positive photograph; one read as a film prints from its
        // scan, which Vogel's Slang scanner kernels read directly on the GPU.
        const plain =
          edit.negative && !negative
            ? readsModel(edit.negative)
              ? JSON.parse(
                  new TextDecoder().decode(
                    await loadFilmProfile({ kind: 'negative-plain', negative: asked }, report),
                  ),
                )
              : {
                  ...plainReading(asked.border, asked.denseEnd, asked.crosstalk, asked.scanLight),
                  chromaDenoise: edit.negative.chromaDenoise ?? 0,
                  lumaDenoise: edit.negative.lumaDenoise ?? 0,
                  denoiseDetail: edit.negative.denoiseDetail ?? 0.5,
                  denoiseSize: edit.negative.denoiseSize ?? 0.5,
                }
            : null
        if (plain?.diagnostics && negativeMeasure) {
          negativeMeasure.diagnostics = plain.diagnostics
        }
        if (stale()) return null
        const preparation = plain ? await loadScanPreparation() : null
        if (stale()) return null
        const scene = (pixels) => (plain ? positiveSource(pixels, plain, preparation) : pixels)
        const source = scene(scan)
        // The light over the whole strip, the photograph's own continued past its edges.
        const film = strip ? stripSource(source, strip) : source
        const sourceCanvas = plain || frameCrop ? null : prepared.canvas
        const outputWidth = region?.width || film.width
        const outputHeight = region?.height || film.height
        const selectionSource = strip
          ? film
          : region
          ? {
              width: outputWidth,
              height: outputHeight,
              read: (x, y, w, h) =>
                source.read(x + region.x, y + region.y, w, h),
            }
          : source
        const rendering = (text) =>
          report(`${text} · ${source.width}×${source.height} ${purpose}`)
        const controls = {
          ...edit.params,
          gradeSpace: edit.gradeSpace,
          seed: edit.seed,
          // A scanned negative's tone acts on its print, keyed by each pixel's own brightness.
          localTone: negative ? false : edit.localTone,
          labScanDodging: edit.profile?.labScanDodging ?? 1,
        }
        let vogelNegativePlan = null
        if (negative) {
          this.catalog ??= loadStockIndex().catch((error) => {
            this.catalog = null
            throw error
          })
          const stockMeta = (await this.catalog).find((item) => item.id === stock)
          if (stale()) return null
          // Match HostService.swift: skip heavy 5-octave density bilateral denoise during
          // interactive `draft` drags of non-noise controls, keeping live denoise when noise
          // controls themselves move.
          const curNoise = [
            edit.negative?.chromaDenoise ?? 0,
            edit.negative?.lumaDenoise ?? 0,
            edit.negative?.denoiseDetail ?? 0.5,
            edit.negative?.denoiseSize ?? 0.5,
          ]
          const prevNoise = this.lastNoiseByImage.get(image)
          this.lastNoiseByImage.set(image, curNoise)
          const noiseUnchanged =
            !!prevNoise &&
            prevNoise[0] === curNoise[0] &&
            prevNoise[1] === curNoise[1] &&
            prevNoise[2] === curNoise[2] &&
            prevNoise[3] === curNoise[3]
          const suppressDenoise =
            draft &&
            noiseUnchanged &&
            (curNoise[0] > 0.001 || curNoise[1] > 0.001)

          // Build a split, resolution-independent base calibration request that strips
          // densityWindow (Dmin/Dmax/Gamma/dCurve/dRedCurve/dGreenCurve/dBlueCurve), denoise
          // sliders, and (on Lab-Digital-Ref-v2 screen prints) live EV/printExposure/screenExposure
          // so dragging any of those makes ZERO WASI Swift calls — `patchNegativeVogelPlan`
          // rebakes the 3×65 balance LUT in ~0.02 ms!
          const isScreenLabV2 =
            (edit.medium ?? 'screen') === 'screen' && readsModel(edit.negative)
          const baseAsked = { ...asked }
          delete baseAsked.dMin
          delete baseAsked.dMax
          delete baseAsked.dGamma
          delete baseAsked.dCurve
          delete baseAsked.dRedCurve
          delete baseAsked.dGreenCurve
          delete baseAsked.dBlueCurve
          delete baseAsked.toneCurve
          delete baseAsked.chromaDenoise
          delete baseAsked.lumaDenoise
          delete baseAsked.denoiseDetail
          delete baseAsked.denoiseSize
          const baseLight = negativeLight(edit.params)
          if (isScreenLabV2 && 'ev' in baseLight) baseLight.ev = 0
          const baseControls = {
            ...(stockMeta ? profileRequestControls(edit, stockMeta) : {}),
            digitalReference: edit.digitalReference || 'auto-levels',
            halationModel: edit.halationModel || 'legacy',
          }
          if (isScreenLabV2) {
            delete baseControls.printExposure
            delete baseControls.screenExposure
          }
          const negReq = {
            kind: 'negative-vogel',
            stock,
            width: 1024,
            height: 1024,
            format: edit.format,
            medium: edit.medium,
            filters: edit.filters,
            filterMetering: edit.filterMetering,
            negative: { ...baseAsked, light: baseLight },
            controls: baseControls,
          }
          const planKey = JSON.stringify(negReq)
          this.vogelNegativePlans ??= new Map()
          let basePlan = this.vogelNegativePlans.get(planKey) || null
          if (!basePlan) {
            const dec = new TextDecoder()
            let plan = JSON.parse(dec.decode(await loadFilmProfile(negReq, report)))
            if (stale()) return null
            if (plan.useNonlinearSpectral && plan.customResponse && plan.neutral) {
              const unmixed = await vogel.unmixPoint(edit.stock, plan.customResponse, plan.neutral)
              const unmixedShadow = plan.shadowNeutral
                ? await vogel.unmixPoint(edit.stock, plan.customResponse, plan.shadowNeutral)
                : null
              if (stale()) return null
              if (unmixed) {
                plan = JSON.parse(
                  dec.decode(
                    await loadFilmProfile(
                      {
                        ...negReq,
                        unmixedNeutral: unmixed,
                        ...(unmixedShadow ? { unmixedShadowNeutral: unmixedShadow } : {}),
                      },
                      report,
                    ),
                  ),
                )
                if (stale()) return null
              }
            }
            if (this.vogelNegativePlans.size >= 24) {
              this.vogelNegativePlans.delete(this.vogelNegativePlans.keys().next().value)
            }
            this.vogelNegativePlans.set(planKey, plan)
            basePlan = plan
          }
          // If the cached plan carries `densityWindowBase` (new builder.wasm), patch in JS in
          // ~0.02 ms; if an older builder.wasm without `densityWindowBase` was served and the
          // user set a density window, fall back to a keyed WASI request cleanly.
          const hasUserWindow =
            Number.isFinite(edit.negative?.dMin) ||
            Number.isFinite(edit.negative?.dMax) ||
            (Number.isFinite(edit.negative?.dGamma) && Math.abs(edit.negative.dGamma - 1) > 1e-4) ||
            !!edit.negative?.dCurve ||
            !!edit.negative?.dRedCurve ||
            !!edit.negative?.dGreenCurve ||
            !!edit.negative?.dBlueCurve ||
            !!edit.negative?.toneCurve
          if (!basePlan.densityWindowBase && hasUserWindow) {
            const exactReq = {
              ...negReq,
              negative: { ...asked, light: negativeLight(edit.params) },
              controls: {
                ...(stockMeta ? profileRequestControls(edit, stockMeta) : {}),
                digitalReference: edit.digitalReference || 'auto-levels',
                halationModel: edit.halationModel || 'legacy',
              },
            }
            const exactKey = JSON.stringify(exactReq)
            let exactPlan = this.vogelNegativePlans.get(exactKey) || null
            if (!exactPlan) {
              const dec = new TextDecoder()
              let plan = JSON.parse(dec.decode(await loadFilmProfile(exactReq, report)))
              if (stale()) return null
              if (plan.useNonlinearSpectral && plan.customResponse && plan.neutral) {
                const unmixed = await vogel.unmixPoint(edit.stock, plan.customResponse, plan.neutral)
                const unmixedShadow = plan.shadowNeutral
                  ? await vogel.unmixPoint(edit.stock, plan.customResponse, plan.shadowNeutral)
                  : null
                if (stale()) return null
                if (unmixed) {
                  plan = JSON.parse(
                    dec.decode(
                      await loadFilmProfile(
                        {
                          ...exactReq,
                          unmixedNeutral: unmixed,
                          ...(unmixedShadow ? { unmixedShadowNeutral: unmixedShadow } : {}),
                        },
                        report,
                      ),
                    ),
                  )
                  if (stale()) return null
                }
              }
              this.vogelNegativePlans.set(exactKey, plan)
              exactPlan = plan
            }
            vogelNegativePlan = patchNegativeVogelPlan(exactPlan, {
              edit,
              reading,
              suppressDenoise,
            })
          } else {
            vogelNegativePlan = patchNegativeVogelPlan(basePlan, {
              edit,
              reading,
              suppressDenoise,
            })
          }
          if (negativeMeasure && vogelNegativePlan?.diagnostics) {
            negativeMeasure.diagnostics = vogelNegativePlan.diagnostics
          }
        }
        const vogelExtras = {
          profile: edit.profile || {},
          sceneKelvin: sceneKelvin ?? null,
          sceneHeadroom: Number.isFinite(sceneHeadroom) ? Math.max(sceneHeadroom, 1.0) : 1.0,
          isReflectionPrint: !!isReflectionPrint,
          filters: edit.filters || [],
          filterMetering: edit.filterMetering || 'throughTheLens',
          halationModel: edit.halationModel || 'legacy',
          unexposedEdge: strip || null,
          meterRegion: edit.meterRegion || null,
          negativeVogel: vogelNegativePlan,
        }
        const detailBounds = region
          ? [
              region.x / Math.max(film.width, 1),
              region.y / Math.max(film.height, 1),
              region.width / Math.max(film.width, 1),
              region.height / Math.max(film.height, 1),
            ]
          : null
        const hasSelective = !!(edit.selective?.sample && !cropMode && stage === null && !negative)
        const canGpuPresent =
          !!present?.slot &&
          !framePlan &&
          !hasSelective &&
          bitDepth === 8 &&
          !toneCurve &&
          typeof vogel.presentDevelop === 'function'

        if (canGpuPresent) {
          // Omit view-only inspection flags, display headroom, and SDR companion sliders from
          // linearKey so toggling Preview SDR / HDR Zone Overlay / Clipping Overlays or adjusting
          // SDR Trim / SDR Roll-Off re-composites instantaneously from the GPU linear master!
          const linearProfile = { ...(edit.profile || {}) }
          delete linearProfile.printHdrSdrRollOff
          delete linearProfile.printHdrSdrTrim
          const linearKey = JSON.stringify([
            this._imageId(image),
            prepared.key,
            film.width,
            film.height,
            region,
            edit.stock ?? null,
            edit.medium ?? null,
            edit.digitalReference || 'auto-levels',
            edit.format ?? null,
            edit.filters || [],
            edit.filterMetering || 'throughTheLens',
            edit.halationModel || 'legacy',
            edit.localTone ?? null,
            edit.gradeSpace ?? null,
            edit.seed ?? null,
            edit.meterRegion ?? null,
            edit.params || {},
            linearProfile,
            sceneKelvin ?? null,
            Math.max(sceneHeadroom || 1.0, 1.0),
            !!isReflectionPrint,
            edit.negative?.clampOuterFrameHDR === true,
            vogelNegativePlan || null,
          ])

          let clampOuterQuad = null
          if (
            edit.negative?.clampOuterFrameHDR === true &&
            !cropMode &&
            sameCrop(edit.crop, fullCrop()) &&
            !edit.rotation &&
            !edit.flip &&
            Math.abs(edit.straighten || 0) <= 0.001 &&
            !edit.perspectiveV &&
            !edit.perspectiveH
          ) {
            const area = pictureArea(edit.negative)
            if (Array.isArray(area) && area.length === 4) {
              const ox = region?.x || 0
              const oy = region?.y || 0
              clampOuterQuad = [
                area[0][0] * film.width - ox,
                area[0][1] * film.height - oy,
                area[1][0] * film.width - ox,
                area[1][1] * film.height - oy,
                area[2][0] * film.width - ox,
                area[2][1] * film.height - oy,
                area[3][0] * film.width - ox,
                area[3][1] * film.height - oy,
              ]
            }
          }

          const cameraRollOff =
            edit.cameraBrightness === true &&
            !negative &&
            Number.isFinite(image?.cameraBrightnessEV)
          let originalRgba8 = null
          let originalWidth = 0
          let originalHeight = 0
          if (comparison && needPresentedOriginal) {
            const cachedOrig = viewport || plain || frameCrop ? null : prepared.originalPixelsP3
            if (cachedOrig) {
              originalRgba8 = cachedOrig.pixels
              originalWidth = cachedOrig.width
              originalHeight = cachedOrig.height
            } else {
              report('Preparing original for comparison')
              const baseline = await developNoFilmFast(source, defaultEdit().params, {
                colorSpace: 'display-p3',
                region,
                cameraHighlightRollOff: cameraRollOff,
              })
              if (!baseline || stale()) return null
              originalRgba8 = baseline.pixels
              originalWidth = baseline.width
              originalHeight = baseline.height
              if (!viewport && !plain && !frameCrop) {
                prepared.originalPixelsP3 = {
                  pixels: baseline.pixels,
                  width: baseline.width,
                  height: baseline.height,
                }
              }
            }
          }

          const presented = await vogel.presentDevelop({
            source: film,
            stockId: edit.stock,
            mediumId: edit.medium,
            digitalReference: edit.digitalReference || 'auto-levels',
            formatId: edit.format,
            controls: { ...controls, ...vogelExtras },
            output: {
              bitDepth: 8,
              colorSpace: 'display-p3',
              region,
              cameraHighlightRollOff: cameraRollOff && !edit.stock,
            },
            presentLayer: present.slot,
            linearKey,
            hdrInspect,
            displayHeadroomStops,
            clampOuterQuad,
            originalRgba8,
            originalWidth,
            originalHeight,
            report: rendering,
            stale,
          })
          if (!presented || stale()) return null
          return {
            viewport,
            detailBounds,
            framePlan: null,
            colorSpace: 'display-p3',
            sceneSource: frameCrop ? scene(whole) : source,
            scanSource: whole,
            printPixels: null,
            printWidth: outputWidth,
            printHeight: outputHeight,
            printInset: strip
              ? { left: strip.left, top: strip.top, width: source.width, height: source.height }
              : null,
            edit,
            negativeRequest: negative ? { ...asked, light: negativeLight(edit.params) } : null,
            negativeMeasure,
            presented: {
              frame: presented.frameId,
              ...(presented.originalId ? { original: presented.originalId } : {}),
            },
            hdrActive: presented.hdrActive,
            targetHeadroomStops: presented.targetHeadroomStops,
            isExtended: presented.isExtended,
            elapsed: presented.elapsed,
            renderMilliseconds: performance.now() - started,
            delta: null,
            backend: vogel.backendName,
            width: presented.width,
            height: presented.height,
          }
        }
        if (toneCurve) {
          const rampControls = { ...controls, grain: 0, localTone: false }
          const ramp = toneRamp()
          const rampOutput = { bitDepth: 8, colorSpace }
          const developed = await vogel.develop({
            source: ramp,
            stockId: edit.stock,
            mediumId: edit.medium,
            digitalReference: edit.digitalReference || 'auto-levels',
            formatId: edit.format,
            controls: { ...rampControls, ...vogelExtras, unexposedEdge: null },
            output: rampOutput,
            report: rendering,
            stale,
          })
          if (!developed || stale()) return null
          return { toneCurve: rampCurve(developed.pixels) }
        }
        const cameraRollOff =
          edit.cameraBrightness === true &&
          !negative &&
          Number.isFinite(image?.cameraBrightnessEV)
        const developOutput =
          cameraRollOff && !edit.stock
            ? { ...output, cameraHighlightRollOff: true }
            : output
        const developed = await vogel.develop({
          source: film,
          stockId: edit.stock,
          mediumId: edit.medium,
          digitalReference: edit.digitalReference || 'auto-levels',
          formatId: edit.format,
          controls: { ...controls, ...vogelExtras },
          output: developOutput,
          report: rendering,
          stale,
        })
        if (!developed || stale()) return null
        let { pixels, elapsed } = developed
        if (edit.selective?.sample && !cropMode && stage === null && !negative) {
          report('Developing selection')
          const local = edit.selective
          const localControls = {
            ...controls,
            ...local.params,
            localTone: local.localTone,
            gradeSpace: local.gradeSpace,
          }
          const selected = showMask
            ? null
            : await vogel.develop({
                source: film,
                stockId: edit.stock,
                mediumId: edit.medium,
                digitalReference: edit.digitalReference || 'auto-levels',
                formatId: edit.format,
                controls: { ...localControls, ...vogelExtras },
                output: developOutput,
                report: rendering,
                stale,
              })
          if (stale()) return null
          pixels = await compositeSelection(
            selectionSource,
            pixels,
            selected?.pixels,
            local,
            showMask,
            stale,
          )
          elapsed += selected?.elapsed || 0
        }
        if (stale()) return null
        const backend = vogel.backendName
        if (bitDepth === 16) {
          const out16 = await renderPrintFrame16(
            pixels,
            outputWidth,
            outputHeight,
            framePlan,
            () => this.closed || stale(),
            colorSpace,
            { developed: !!strip },
          )
          if (!out16 || stale()) return null
          return {
            ...out16,
            backend,
            elapsed,
            framePlan,
            negativeMeasure,
            renderMilliseconds: performance.now() - started,
          }
        }
        // When presenting a selective composite or print frame on the WebGPU presenter, upload
        // the finished RGBA8 pixels directly so PresentedLayer stays mounted without blinking.
        if (present?.slot && typeof vogel.presentRgba8 === 'function' && bitDepth === 8) {
          let finalPixels = pixels
          let finalWidth = outputWidth
          let finalHeight = outputHeight
          let origPixels = null
          let origW = 0
          let origH = 0
          if (framePlan) {
            report('Finishing print frame')
            let framedCanvas = pixelsCanvas(pixels, outputWidth, outputHeight, colorSpace)
            framedCanvas = await renderPrintFrame(
              framedCanvas,
              framePlan,
              () => this.closed || stale(),
              { developed: !!strip },
            )
            if (!framedCanvas || stale()) return null
            finalWidth = framedCanvas.width
            finalHeight = framedCanvas.height
            finalPixels = colorContext(framedCanvas, colorSpace).getImageData(
              0,
              0,
              finalWidth,
              finalHeight,
            ).data
            if (comparison && needPresentedOriginal) {
              report('Preparing original for comparison')
              const baseline = await developNoFilmFast(source, defaultEdit().params, {
                colorSpace,
                region,
                cameraHighlightRollOff: cameraRollOff,
              })
              if (!baseline || stale()) return null
              const baseCanvas = pixelsCanvas(
                baseline.pixels,
                baseline.width,
                baseline.height,
                colorSpace,
              )
              const framedOrig = await comparePrintFrame(
                baseCanvas,
                framedCanvas,
                framePlan,
                () => this.closed || stale(),
                { colorSpace },
              )
              if (!framedOrig || stale()) return null
              origW = framedOrig.width
              origH = framedOrig.height
              origPixels = colorContext(framedOrig, colorSpace).getImageData(
                0,
                0,
                origW,
                origH,
              ).data
            }
          } else if (comparison && needPresentedOriginal) {
            report('Preparing original for comparison')
            const baseline = await developNoFilmFast(source, defaultEdit().params, {
              colorSpace,
              region,
              cameraHighlightRollOff: cameraRollOff,
            })
            if (!baseline || stale()) return null
            origPixels = baseline.pixels
            origW = baseline.width
            origH = baseline.height
          }
          const presented = await vogel.presentRgba8({
            layer: present.slot,
            rgba8: finalPixels,
            width: finalWidth,
            height: finalHeight,
            colorSpace,
            originalRgba8: origPixels,
            originalWidth: origW,
            originalHeight: origH,
            hdrActive: false,
            targetHeadroomStops: 3.0,
            displayHeadroomStops,
          })
          if (!presented || stale()) return null
          return {
            viewport,
            detailBounds,
            framePlan,
            colorSpace,
            sceneSource: frameCrop ? scene(whole) : source,
            scanSource: whole,
            printPixels: pixels,
            printWidth: outputWidth,
            printHeight: outputHeight,
            printInset: strip
              ? { left: strip.left, top: strip.top, width: source.width, height: source.height }
              : null,
            edit,
            negativeRequest: negative ? { ...asked, light: negativeLight(edit.params) } : null,
            negativeMeasure,
            presented: {
              frame: presented.frameId,
              ...(presented.originalId ? { original: presented.originalId } : {}),
            },
            hdrActive: false,
            targetHeadroomStops: 3.0,
            isExtended: false,
            elapsed,
            renderMilliseconds: performance.now() - started,
            delta: null,
            backend,
            width: finalWidth,
            height: finalHeight,
          }
        }
        // Fast raw RGBA8 path for Flutter Web: zero DOM <canvas>, zero putImageData, zero PNG
        // encode, zero Blob/ArrayBuffer conversion!
        if (rawPixels && !framePlan) {
          let originalPixels = null
          if (comparison) {
            const cachedOrig = viewport || plain || frameCrop ? null : prepared.originalPixels
            if (cachedOrig) {
              originalPixels = cachedOrig
            } else {
              report('Preparing original for comparison')
              const baseline = await developNoFilmFast(
                source,
                defaultEdit().params,
                { colorSpace, region, cameraHighlightRollOff: cameraRollOff },
              )
              if (!baseline || stale()) return null
              originalPixels = {
                pixels: baseline.pixels,
                width: baseline.width,
                height: baseline.height,
              }
              if (!viewport && !plain && !frameCrop) prepared.originalPixels = originalPixels
            }
          }
          return {
            viewport,
            detailBounds,
            framePlan: null,
            colorSpace,
            sceneSource: frameCrop ? scene(whole) : source,
            scanSource: whole,
            printPixels: pixels,
            printWidth: outputWidth,
            printHeight: outputHeight,
            printInset: strip
              ? { left: strip.left, top: strip.top, width: source.width, height: source.height }
              : null,
            edit,
            negativeRequest: negative ? { ...asked, light: negativeLight(edit.params) } : null,
            negativeMeasure,
            rawFormat: 'rgba8',
            rawPixels: pixels,
            originalPixels,
            canvas: null,
            blob: null,
            original: null,
            elapsed,
            renderMilliseconds: performance.now() - started,
            delta: null,
            backend,
            width: outputWidth,
            height: outputHeight,
          }
        }
        report(`Encoding ${purpose} image`)
        const transient = !background && purpose !== 'export'
        const needsCanvas = !!framePlan || !transient || !encode
        let canvas = needsCanvas ? pixelsCanvas(pixels, outputWidth, outputHeight, colorSpace) : null
        if (framePlan) {
          report('Finishing print frame')
          canvas = await renderPrintFrame(
            canvas,
            framePlan,
            () => this.closed || stale(),
            { developed: !!strip },
          )
          if (!canvas || stale()) return null
        }
        const blob = !encode
          ? null
          : transient && !framePlan
            ? await encodePreview(pixels, outputWidth, outputHeight, colorSpace)
            : await canvasBlob(canvas)
        let original = viewport || plain || frameCrop ? null : prepared.original
        if (comparison && !original) report('Preparing original for comparison')
        if (comparison && !original && sourceCanvas)
          original = await canvasBlob(sourceCanvas)
        else if (comparison && !original) {
          const baseline = await developNoFilmFast(
            source,
            defaultEdit().params,
            { colorSpace, region, cameraHighlightRollOff: cameraRollOff },
          )
          if (!baseline || stale()) return null
          original = transient
            ? await encodePreview(
                baseline.pixels,
                baseline.width,
                baseline.height,
                colorSpace,
              )
            : await canvasBlob(
                pixelsCanvas(baseline.pixels, baseline.width, baseline.height, colorSpace),
              )
        }
        if (!viewport && !plain && !frameCrop) prepared.original = original
        if (
          comparison &&
          original &&
          framePlan?.configuration.frame !== 'none' &&
          framePlan
        ) {
          const bitmap = await createImageBitmap(original)
          const baseline = document.createElement('canvas')
          baseline.width = bitmap.width
          baseline.height = bitmap.height
          colorContext(baseline, colorSpace).drawImage(bitmap, 0, 0)
          bitmap.close()
          const framedOriginal = await comparePrintFrame(
            baseline,
            canvas,
            framePlan,
            () => this.closed || stale(),
            { colorSpace },
          )
          if (!framedOriginal || stale()) return null
          original = await canvasBlob(framedOriginal)
        }
        return {
          viewport,
          framePlan,
          colorSpace,
          // The whole photograph, where points are sampled.
          sceneSource: frameCrop ? scene(whole) : source,
          // The scan itself, where its clear film is picked.
          scanSource: whole,
          // Unframed rendered print pixels, where print eyedropper and auto-exposure sample.
          printPixels: pixels,
          printWidth: outputWidth,
          printHeight: outputHeight,
          printInset: strip
            ? { left: strip.left, top: strip.top, width: source.width, height: source.height }
            : null,
          edit,
          negativeRequest: negative ? { ...asked, light: negativeLight(edit.params) } : null,
          negativeMeasure,
          canvas,
          blob,
          original,
          elapsed,
          renderMilliseconds: performance.now() - started,
          delta: null,
          backend,
          width: canvas ? canvas.width : outputWidth,
          height: canvas ? canvas.height : outputHeight,
        }
      },
      background,
      work,
    )
  }
  stages() {
    return Promise.resolve([])
  }
  dispose() {
    this.closed = true
    this.lifecycle.abort()
    return this.enqueue(() => {
      this.vogelDeveloper?.dispose()
      this.sources = []
      this.scaledImages = []
      this.vogelDeveloper = null
      this.vogelDeveloperReady = null
    })
  }
}
