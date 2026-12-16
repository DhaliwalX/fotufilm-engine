import {
  preferredCanvasColorSpace,
  pixelsCanvas,
  colorContext,
  validateColorSpace,
} from './canvas-color.js'
import { createBackgroundDeveloper } from './background-developer.js'
import { VogelWebGpuDeveloper } from './vogel-webgpu-developer.js'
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
import { loadMediumBytes } from './output-media.js'
import { loadSceneExposure } from './scene-light.js'
import { rawSource, scaledLinearImage } from './raw-source.js'
import { defaultEdit, fullCrop } from './editor-state.js'
import { validateStockSettings } from './stock-settings.js'
import { sourceIlluminant } from './editor-catalogue.js'
import { compositeSelection } from './backend/browser-selective.js'
import {
  INVALID_BORDER,
  areaPreview,
  denseEnd,
  readDenoisedRect,
  channelEnds,
  midtone,
  average,
  tonalSlopes,
  rollClearFilm,
  pictureAreaFrame,
  frameLight,
  holder,
  withoutHolder,
  readingFlare,
  netOfFlare,
  estimatedBorder,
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
  assetUrl,
  sceneScreenMeter,
  prepareLinearSource,
  developNormal,
  imageSource,
  frameRegion,
  measuredTone,
  loadPack,
  parsePack,
  loadStages,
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
    this.packs = new Map()
    this.developer = null
    // Whether the developer has a canvas to draw `present` previews into (presentTo).
    this.presenting = false
    this.renderEngine = 'halide'
    this.vogelDeveloper = null
    this.sources = []
    this.scaledImages = []
    this.scenePacks = new WeakMap()
    this.negativeReadings = new WeakMap()
    this.closed = false
    this.lifecycle = new AbortController()
  }
  get backend() {
    if (this.renderEngine === 'vogel') return this.vogelDeveloper?.backend || 'vogel-webgpu'
    return this.developer?.backend || 'wasm'
  }
  get backendName() {
    if (this.renderEngine === 'vogel') return this.vogelDeveloper?.backendName || 'Vogel/WebGPU'
    return this.developer?.backend === 'webgpu' ? 'Legacy/WebGPU' : 'Legacy/WASM'
  }
  async setRenderEngine(engine) {
    if (engine !== 'halide' && engine !== 'vogel') {
      throw new Error(`Unknown render engine '${engine}'. Expected 'halide' or 'vogel'.`)
    }
    return this.enqueue(
      async () => {
        if (engine === 'vogel') {
          if (!this.vogelDeveloper) {
            this.vogelDeveloper = await VogelWebGpuDeveloper.create()
          }
        }
        this.renderEngine = engine
        return {
          renderEngine: this.renderEngine,
          backend: this.backend,
          backendName: this.backendName,
        }
      },
      false,
      { label: `switching render engine to ${engine}` },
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
  async pack(
    id,
    medium = null,
    halationModel = 'legacy',
    digitalReference = 'auto-levels',
  ) {
    const key = `${id}:${medium || 'default'}:${halationModel}:${digitalReference}`
    if (this.packs.has(key)) {
      const value = this.packs.get(key)
      this.packs.delete(key)
      this.packs.set(key, value)
      return value
    }
    let pack,
      stockMetadata,
      stagesUrl = null
    if (halationModel === 'layered') {
      if (medium)
        throw new Error(
          'Layered Transport uses the film’s default output medium.',
        )
      pack = await loadPack(assetUrl(`packs/${id}.layered.pack`))
    } else {
      this.catalog ??= loadStockIndex().catch((error) => {
        this.catalog = null
        throw error
      })
      const stock = (await this.catalog).find((item) => item.id === id)
      stockMetadata = stock
      const mediumChoice = stock?.media.find(
        (item) => item.id === (medium || stock.defaultMedium),
      )
      const choice = mediumChoice?.screenConversions
        ? mediumChoice.screenConversions.find(
            (item) => item.id === digitalReference,
          )
        : mediumChoice
      if (!choice)
        throw new Error(
          'This output medium is unavailable for the selected film.',
        )
      const base = await loadPack(assetUrl(`packs/${id}.pack`))
      pack = choice.pack
        ? parsePack(
            await loadMediumBytes(base.bytes, assetUrl(`packs/${choice.pack}`)),
          )
        : base
      stagesUrl = choice.stages ? assetUrl(`packs/${choice.stages}`) : null
      if (choice.meter) pack = { ...pack, screenMeter: choice.meter }
    }
    const entry = { pack, stages: null, stagesUrl, stock: stockMetadata }
    this.packs.set(key, entry)
    if (this.packs.size > 4) this.packs.delete(this.packs.keys().next().value)
    return entry
  }
  async renderer(pack, background = false, onProgress = () => {}) {
    if (this.developer?.isAborted) this.developerReady = null
    this.developerReady ??= createBackgroundDeveloper(pack, onProgress, () =>
      this.onRendererReady?.(),
      {
        signal: this.lifecycle.signal,
        onWarmupProgress: (state) => this.onWarmupProgress?.(state),
      },
    )
      .then((developer) => {
        if (this.closed) {
          developer?.dispose()
          return null
        }
        this.developer = developer
        return developer
      })
      .catch((error) => {
        this.developerReady = null
        throw error
      })
    return this.developerReady
  }
  /** Hands `canvas`, an OffscreenCanvas, to the developer to draw `present` previews into. */
  async presentTo(canvas) {
    const developer = await this.renderer(null)
    if (!developer?.presentTo) return false
    developer.presentTo(canvas)
    this.presenting = true
    return true
  }
  async prepare(onProgress) {
    this.onWarmupProgress = onProgress
    const developer = await this.renderer(null)
    return developer ? developer.gpuReady : false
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
    const catalogue = lensIsActive(edit.lens) ? await loadLensCatalogue() : null
    const key = JSON.stringify([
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
    ])
    const cached = this.sources.find(
      (item) => item.image === image && item.key === key,
    )
    if (cached) return cached
    const lensPlan = lensIsActive(edit.lens)
      ? await resolveLensPlan(image, edit.lens, onProgress)
      : null
    const lensTable = lensPlan && !lensPlan.identity ? lensPlan.table : null
    const input = image
    const perspective = await loadPerspective(input, edit, onProgress)
    const floating =
      displaySize ||
      input.raw ||
      input.linear ||
      lensTable ||
      perspective ||
      Math.abs(edit.straighten) > 0.001
    const edge =
      floating && !input.raw && !input.linear
        ? sampledEdge(input, edit, maxEdge, cropMode, displaySize)
        : null
    const sampled = edge ? this.scaledImage(input, edge) : input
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
    const entry = { image, key, canvas, source, original: null }
    if (cacheSource && maxEdge <= 2400) {
      this.sources.unshift(entry)
      this.sources.length = Math.min(3, this.sources.length)
    }
    return entry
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
    let kept = this.negativeReadings.get(image)
    if (!kept)
      this.negativeReadings.set(
        image,
        (kept = { border: null, whole: null, holders: new Map(), framings: [] }),
      )
    // The framed scan by area at 512 pixels, from a copy four times that across: close to the
    // desktop host's reduction of the whole scan, at a size a browser reads quickly.
    const read = async (edit) => {
      const prepared = await this.source(image, edit, 2048, false, null, false, report, stale)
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
    // film (ApproximateNegativeScan.estimatedFilmBase), which the import read.
    const estimate = (readsModel(edit.negative) && image.negative?.base) || kept.border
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
  async capturePack(pack, stock, kelvin, report) {
    if (!pack || !Number.isFinite(kelvin) || kelvin <= 0) return pack
    const key = pack.id === '01-bypassed' ? stock + '@bypassed' : stock
    const exposure = await loadSceneExposure(key, kelvin, report)
    const cached = this.scenePacks.get(pack)
    if (cached?.exposure === exposure) return cached
    const corrected = { ...pack, exposure }
    this.scenePacks.set(pack, corrected)
    return corrected
  }
  async render({
    image,
    edit,
    stock,
    maxEdge = 1600,
    stage = null,
    difference = false,
    cropMode = false,
    background = false,
    comparison = !background,
    purpose = 'preview',
    videoTime = null,
    encode = true,
    bitDepth = 8,
    colorSpace = bitDepth === 16 ? 'display-p3' : preferredCanvasColorSpace(),
    cacheSource = true,
    showMask = false,
    viewport = null,
    // Develops the grey ramp of tone-curve.js as this photograph would develop, for its curve.
    toneCurve = false,
    // Draws a plain preview into the canvas given to presentTo, on the GPU, rather than reading it
    // back: the result then has no canvas, and its printPixels are a small sample of the frame.
    // A frame the developer cannot draw there (on the CPU, in tiles, a print frame, a selection) is
    // read back as before.
    present = false,
    // Optional per-request render engine override ('halide' | 'vogel') for side-by-side comparison.
    renderEngine = null,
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
    const dynamic = needsRuntimeProfile(edit, sceneKelvin) || developsStrip
    if (dynamic && stage !== null)
      throw new Error(
        'Pipeline inspection requires default film, print and filter settings.',
      )
    const work = { label: background ? 'film thumbnail' : purpose }
    const report = (text) => {
      if (this.activeWork === work) {
        work.stage = text
        this.notifyWaiting()
      }
      if (!this.closed && !stale()) onProgress(text)
    }
    const effectiveEngine = renderEngine || this.renderEngine
    if (effectiveEngine !== 'halide' && effectiveEngine !== 'vogel') {
      throw new Error(`Unknown render engine '${effectiveEngine}'. Expected 'halide' or 'vogel'.`)
    }
    const useVogel = effectiveEngine === 'vogel'
    if (useVogel) {
      if (stage !== null) {
        throw new Error(
          'Vogel WebGPU engine only supports full-pipeline rendering; switch to Legacy in Settings for Pipeline Walk inspection.',
        )
      }
      if (!this.vogelDeveloper) {
        this.vogelDeveloper = await VogelWebGpuDeveloper.create()
      }
    }
    if (
      !useVogel &&
      edit.stock !== null &&
      !this.packs.has(
        `${stock}:${edit.medium || 'default'}:${dynamic ? 'legacy' : edit.halationModel || 'legacy'}:${edit.digitalReference || 'auto-levels'}`,
      )
    )
      report(
        edit.medium
          ? 'Loading film and output-medium profile'
          : 'Loading film profile',
      )
    const entry =
      useVogel || edit.stock === null
        ? null
        : await this.pack(
            stock,
            edit.medium,
            dynamic ? 'legacy' : edit.halationModel,
            edit.digitalReference,
          )
    if (this.closed || stale()) return null
    if (!useVogel && !entry && !this.developerReady) report('Loading light and color engine')
    const developer = useVogel
      ? null
      : await this.renderer(
          entry?.pack,
          background && !!entry,
          report,
          dynamic,
        )
    work.onWait = report
    return this.enqueue(
      async () => {
        if (this.closed || stale()) return null
        const started = performance.now()
        if (entry?.pack.transport && stage !== null)
          throw new Error('Pipeline inspection is available with Legacy.')
        if (entry && stage !== null) {
          report('Loading pipeline inspection stages')
          entry.stages ??= await loadStages(
            assetUrl(`packs/${stock}.stages`),
            entry.pack,
            entry.stagesUrl,
          )
        }
        if (stale()) return null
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
        // scan, which the kernels read as the film. The current reading is the engine's own
        // (WebNegativePlainRequest), with the scan's light and camera; the first is plainReading.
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
        const needsHalideScanDenoise =
          !useVogel &&
          negative &&
          (((edit.negative?.chromaDenoise ?? 0) > 0.001 && !entry?.stock?.monochrome) ||
            (edit.negative?.lumaDenoise ?? 0) > 0.001)
        const halideOpaqueLimit =
          Number.isFinite(reading?.holder) && reading.holder > 0
            ? Math.min(3.6, reading.holder + 0.3)
            : 3.6
        const denoisedScan = (pixels) =>
          needsHalideScanDenoise
            ? {
                width: pixels.width,
                height: pixels.height,
                read(x, y, w, h) {
                  return readDenoisedRect(pixels, x, y, w, h, {
                    border: reading.border,
                    flare: reading.flare || [0, 0, 0],
                    chroma: edit.negative.chromaDenoise ?? 0,
                    luma: edit.negative.lumaDenoise ?? 0,
                    detail: edit.negative.denoiseDetail ?? 0.5,
                    size: edit.negative.denoiseSize ?? 0.5,
                    isMonochrome: !!entry?.stock?.monochrome,
                    opaqueLimit: halideOpaqueLimit,
                  })
                },
              }
            : pixels
        const scene = (pixels) =>
          plain ? positiveSource(pixels, plain, preparation) : denoisedScan(pixels)
        const source = scene(scan)
        // The light over the whole strip, the photograph's own continued past its edges.
        const film = strip ? stripSource(source, strip) : source
        const sourceCanvas = plain || frameCrop || needsHalideScanDenoise ? null : prepared.canvas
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
        const needsMeter =
          !negative &&
          (dynamic ||
          entry?.pack.screenMeter ||
          (controls.localTone && (controls.highlights || controls.shadows)) ||
          (edit.selective?.localTone &&
            (edit.selective.params.highlights || edit.selective.params.shadows)))
        const meter =
          viewport && needsMeter
            ? await this.source(
                image,
                edit,
                640,
                cropMode,
                videoTime,
                cacheSource,
                report,
                stale,
              )
            : prepared
        if (!meter || stale()) return null
        const meterSource = scene(meter.source)
        const selected = edit.stock === null ? null : stage
        const vogel = useVogel ? this.vogelDeveloper : null
        if (useVogel && !vogel) {
          throw new Error('Vogel WebGPU engine is not initialized (no fallback to CPU).')
        }
        const pack = useVogel
          ? null
          : dynamic
          ? parsePack(
              await loadFilmProfile(
                {
                  stock,
                  width: film.width,
                  height: film.height,
                  ...(strip ? { unexposedEdge: strip } : {}),
                  format: edit.format,
                  medium: edit.medium,
                  sceneKelvin,
                  filters: edit.filters,
                  filterMetering: edit.filterMetering,
                  ...(negative
                    ? {
                        negative: { ...asked, light: negativeLight(edit.params) },
                      }
                    : await sceneScreenMeter(
                        meterSource,
                        controls,
                        edit.medium === 'lab-scan',
                      )),
                  controls: {
                    ...profileRequestControls(edit, entry.stock),
                    digitalReference: edit.digitalReference || 'auto-levels',
                    halationModel: edit.halationModel || 'legacy',
                  },
                },
                report,
              ),
            )
          : await this.capturePack(
              entry
                ? selected === null
                  ? entry.pack
                  : entry.stages[selected]
                : null,
              stock,
              sceneKelvin,
              report,
            )
        if (!useVogel && entry && !pack)
          throw new Error('This pipeline stage is unavailable.')
        if (
          !useVogel &&
          viewport &&
          !negative &&
          (pack?.screenMeter ||
            (controls.localTone && (controls.highlights || controls.shadows)))
        )
          output.toneGrid = await measuredTone(meterSource, controls)
        if (!useVogel) developer?.usePack(pack)
        let vogelNegativePlan = null
        if (useVogel && negative) {
          this.catalog ??= loadStockIndex().catch((error) => {
            this.catalog = null
            throw error
          })
          const stockMeta = (await this.catalog).find((item) => item.id === stock)
          if (stale()) return null
          const negReq = {
            kind: 'negative-vogel',
            stock,
            width: film.width,
            height: film.height,
            format: edit.format,
            medium: edit.medium,
            filters: edit.filters,
            filterMetering: edit.filterMetering,
            negative: { ...asked, light: negativeLight(edit.params) },
            controls: {
              ...(stockMeta ? profileRequestControls(edit, stockMeta) : {}),
              digitalReference: edit.digitalReference || 'auto-levels',
              halationModel: edit.halationModel || 'legacy',
            },
          }
          const planKey = JSON.stringify(negReq)
          this.vogelNegativePlans ??= new Map()
          vogelNegativePlan = this.vogelNegativePlans.get(planKey) || null
          if (!vogelNegativePlan) {
            const dec = new TextDecoder()
            let plan = JSON.parse(dec.decode(await loadFilmProfile(negReq, report)))
            if (stale()) return null
            if (plan.useNonlinearSpectral && plan.customResponse && plan.neutral) {
              const unmixed = vogel.unmixPoint(edit.stock, plan.customResponse, plan.neutral)
              const unmixedShadow = plan.shadowNeutral
                ? vogel.unmixPoint(edit.stock, plan.customResponse, plan.shadowNeutral)
                : null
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
            if (this.vogelNegativePlans.size >= 16) {
              this.vogelNegativePlans.delete(this.vogelNegativePlans.keys().next().value)
            }
            this.vogelNegativePlans.set(planKey, plan)
            vogelNegativePlan = plan
          }
          if (negativeMeasure && vogelNegativePlan?.diagnostics) {
            negativeMeasure.diagnostics = vogelNegativePlan.diagnostics
          }
        } else if (!useVogel && negative && !background && negativeMeasure && readsModel(edit.negative)) {
          // Provide live engine diagnostics on Halide Web renders as well (cached by request key).
          this.catalog ??= loadStockIndex().catch((error) => {
            this.catalog = null
            throw error
          })
          const stockMeta = (await this.catalog).find((item) => item.id === stock)
          if (!stale()) {
            const diagReq = {
              kind: 'negative-vogel',
              stock,
              width: film.width,
              height: film.height,
              format: edit.format,
              medium: edit.medium,
              filters: edit.filters,
              filterMetering: edit.filterMetering,
              negative: { ...asked, light: negativeLight(edit.params) },
              controls: {
                ...(stockMeta ? profileRequestControls(edit, stockMeta) : {}),
                digitalReference: edit.digitalReference || 'auto-levels',
                halationModel: edit.halationModel || 'legacy',
              },
            }
            const diagKey = JSON.stringify(diagReq)
            this.vogelNegativePlans ??= new Map()
            let diagPlan = this.vogelNegativePlans.get(diagKey) || null
            if (!diagPlan) {
              diagPlan = JSON.parse(
                new TextDecoder().decode(await loadFilmProfile(diagReq, report)),
              )
              if (!stale()) {
                if (this.vogelNegativePlans.size >= 16) {
                  this.vogelNegativePlans.delete(this.vogelNegativePlans.keys().next().value)
                }
                this.vogelNegativePlans.set(diagKey, diagPlan)
              }
            }
            if (diagPlan?.diagnostics) {
              negativeMeasure.diagnostics = diagPlan.diagnostics
            }
          }
        }
        const vogelExtras = useVogel
          ? {
              profile: edit.profile || {},
              sceneKelvin: sceneKelvin ?? null,
              filters: edit.filters || [],
              filterMetering: edit.filterMetering || 'throughTheLens',
              halationModel: edit.halationModel || 'legacy',
              unexposedEdge: strip || null,
              meterRegion: edit.meterRegion || null,
              negativeVogel: vogelNegativePlan,
            }
          : null
        if (toneCurve) {
          // On the photograph's own readings, with grain and regional tone left off, so the
          // ramp shows tone alone.
          const rampControls = { ...controls, grain: 0, localTone: false }
          const toneGrid = !useVogel && pack?.screenMeter ? await measuredTone(meterSource, rampControls) : null
          const ramp = toneRamp()
          const rampOutput = { bitDepth: 8, colorSpace, toneGrid }
          const developed = useVogel
            ? await vogel.develop({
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
            : developer
              ? await developer.develop(ramp, rampControls, rendering, stale, rampOutput)
              : await developNormal(ramp, rampControls, rendering, stale, rampOutput)
          if (!developed || stale()) return null
          return { toneCurve: rampCurve(developed.pixels) }
        }
        const presentable =
          present && this.presenting && !useVogel && bitDepth === 8 && !viewport && !cropMode &&
          stage === null && !difference && !encode && !comparison && !framePlan && !negative &&
          !edit.selective?.sample
        const developed = useVogel
          ? await vogel.develop({
              source: film,
              stockId: edit.stock,
              mediumId: edit.medium,
              digitalReference: edit.digitalReference || 'auto-levels',
              formatId: edit.format,
              controls: { ...controls, ...vogelExtras },
              output,
              report: rendering,
              stale,
            })
          : developer
            ? await developer.develop(film, controls, rendering, stale, { ...output, present: presentable })
            : await developNormal(film, controls, rendering, stale, output)
        if (!developed || stale()) return null
        if (developed.presented) {
          return {
            viewport,
            framePlan,
            colorSpace,
            presented: true,
            sceneSource: frameCrop ? scene(whole) : source,
            scanSource: whole,
            // A small sample of the frame on the canvas, for what reads its pixels.
            printPixels: developed.pixels,
            printWidth: developed.presented.width,
            printHeight: developed.presented.height,
            printInset: null,
            edit,
            negativeRequest: null,
            negativeMeasure,
            canvas: null,
            blob: null,
            original: null,
            elapsed: developed.elapsed,
            renderMilliseconds: performance.now() - started,
            delta: null,
            backend: developer.backend,
            width: outputWidth,
            height: outputHeight,
          }
        }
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
          const localOutput =
            !useVogel && viewport
              ? {
                  ...output,
                  toneGrid:
                    pack?.screenMeter ||
                    (localControls.localTone &&
                      (localControls.highlights || localControls.shadows))
                      ? await measuredTone(meterSource, localControls)
                      : null,
                }
              : output
          const selected = showMask
            ? null
            : useVogel
              ? await vogel.develop({
                  source: film,
                  stockId: edit.stock,
                  mediumId: edit.medium,
                  digitalReference: edit.digitalReference || 'auto-levels',
                  formatId: edit.format,
                  controls: { ...localControls, ...vogelExtras },
                  output: localOutput,
                  report: rendering,
                  stale,
                })
              : developer
                ? await developer.develop(
                    film,
                    localControls,
                    rendering,
                    stale,
                    localOutput,
                  )
                : await developNormal(
                    film,
                    localControls,
                    rendering,
                    stale,
                    localOutput,
                  )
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
        let delta = null
        if (difference && selected > 0) {
          report('Rendering previous stage for comparison')
          developer.usePack(
            await this.capturePack(
              entry.stages[selected - 1],
              stock,
              sceneKelvin,
              report,
            ),
          )
          const before = await developer.develop(
            source,
            controls,
            rendering,
            stale,
            { ...output, bitDepth: 8 },
          )
          let peak = 0
          for (let i = 0; i < pixels.length; i++)
            if (i % 4 !== 3)
              peak = Math.max(peak, Math.abs(pixels[i] - before.pixels[i]))
          const gain = peak < 0.5 ? 1 : Math.min(128, 127 / peak)
          pixels = pixels.map((v, i) =>
            i % 4 === 3 ? 255 : 128 + (v - before.pixels[i]) * gain,
          )
          delta = { peak, gain }
        }
        if (stale()) return null
        const backend = useVogel ? vogel.backendName : (developer?.backend || 'reference')
        if (bitDepth === 16) {
          const output = await renderPrintFrame16(
            pixels,
            outputWidth,
            outputHeight,
            framePlan,
            () => this.closed || stale(),
            colorSpace,
            { developed: !!strip },
          )
          if (!output || stale()) return null
          return {
            ...output,
            backend,
            elapsed,
            framePlan,
            negativeMeasure,
            renderMilliseconds: performance.now() - started,
          }
        }
        report(`Encoding ${purpose} image`)
        let canvas = pixelsCanvas(pixels, outputWidth, outputHeight, colorSpace)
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
        // Exports and background thumbnails keep their blob; previews are shown and replaced.
        const transient = !background && purpose !== 'export'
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
          const plain = await this.renderer(null)
          plain.usePack(null)
          const baseline = await plain.develop(
            source,
            defaultEdit().params,
            rendering,
            stale,
            { colorSpace, region },
          )
          if (!baseline || stale()) return null
          // The photograph alone, which the comparison frames as drawn.
          const baselineWidth = region?.width || source.width,
            baselineHeight = region?.height || source.height
          original = transient
            ? await encodePreview(
                baseline.pixels,
                baselineWidth,
                baselineHeight,
                colorSpace,
              )
            : await canvasBlob(
                pixelsCanvas(baseline.pixels, baselineWidth, baselineHeight, colorSpace),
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
          delta,
          backend,
          width: canvas.width,
          height: canvas.height,
        }
      },
      background,
      work,
    )
  }
  stages(
    stock,
    medium = null,
    halationModel = 'legacy',
    digitalReference = 'auto-levels',
  ) {
    if (halationModel === 'layered') return Promise.resolve([])
    return this.enqueue(
      async () => {
        const entry = await this.pack(
          stock,
          medium,
          halationModel,
          digitalReference,
        )
        entry.stages ??= await loadStages(
          assetUrl(`packs/${stock}.stages`),
          entry.pack,
          entry.stagesUrl,
        )
        return entry.stages.map((s) => ({ id: s.id, label: s.label }))
      },
      false,
      { label: 'pipeline inspection profiles' },
    )
  }
  dispose() {
    this.closed = true
    this.lifecycle.abort()
    return this.enqueue(() => {
      this.developer?.dispose()
      this.vogelDeveloper?.dispose()
      this.sources = []
      this.scaledImages = []
      this.developer = null
      this.vogelDeveloper = null
      this.packs.clear()
    })
  }
}
