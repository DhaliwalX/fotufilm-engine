import test from 'node:test'
import assert from 'node:assert/strict'
import { RenderSession } from '../../src/render-session.js'
import { VogelWebGpuDeveloper, lensTransmittance, resolveVogelFormatSupport } from '../../src/vogel-webgpu-developer.js'
import {
  PRINT_TONE_FIXED,
  patchNegativeVogelPlan,
  solveAutoDensityWindow,
} from '../../src/density-window-lut.js'
import { densityGrid, detectAutoCrop } from '../../src/negative-reading.js'
import { scaledRawImage } from '../../src/raw-source.js'
import { defaultEdit } from '../../src/editor-state.js'
import { readingRequest } from '../../src/negative-document.js'

test('RenderSession defaults strictly to Vogel/Slang WebGPU and rejects halide or unknown engines', async () => {
  const session = new RenderSession()
  assert.equal(session.renderEngine, 'vogel')
  await assert.rejects(
    () => session.setRenderEngine('halide'),
    /Unsupported render engine.*Vogel\/Slang WebGPU/i,
  )
  await assert.rejects(
    () => session.setRenderEngine('nonexistent'),
    /Unsupported render engine/i,
  )
  assert.equal(session.renderEngine, 'vogel')
  const fakeImage = { naturalWidth: 32, naturalHeight: 32, width: 32, height: 32 }
  await assert.rejects(
    () =>
      session.render({
        image: fakeImage,
        edit: defaultEdit('portra400'),
        stock: 'portra400',
        renderEngine: 'halide',
      }),
    /Unsupported render engine.*Vogel\/Slang WebGPU/i,
  )
  session.dispose()
})

test('Vogel WebGPU fails explicitly with zero fallback when navigator.gpu is unavailable', async () => {
  const session = new RenderSession()
  const hadDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
  const origGpu = globalThis.navigator?.gpu
  try {
    if (globalThis.navigator && origGpu !== undefined) {
      Object.defineProperty(globalThis.navigator, 'gpu', {
        value: undefined,
        configurable: true,
      })
    }
    await assert.rejects(
      () => VogelWebGpuDeveloper.create(),
      /navigator\.gpu is unavailable.*no fallback/i,
    )
    await assert.rejects(
      () => session.setRenderEngine('vogel'),
      /navigator\.gpu is unavailable.*no fallback/i,
    )
    assert.equal(session.renderEngine, 'vogel')
  } finally {
    if (globalThis.navigator && origGpu !== undefined) {
      Object.defineProperty(globalThis.navigator, 'gpu', {
        value: origGpu,
        configurable: true,
      })
    } else if (!hadDescriptor) {
      // Nothing to restore
    }
  }
  session.dispose()
})

test('RenderSession routes scanned negatives to Vogel with split cache, draft denoise bypass, and rawPixels fast path', async () => {
  const session = new RenderSession()
  let stubDevelopCalls = 0
  let lastDevelopArgs = null
  session.vogelDeveloper = {
    backend: 'vogel-webgpu',
    backendName: 'Vogel/WebGPU (Test)',
    async develop(args) {
      stubDevelopCalls += 1
      lastDevelopArgs = args
      return {
        pixels: new Uint8ClampedArray(args.source.width * args.source.height * 4).fill(128),
        width: args.source.width,
        height: args.source.height,
        elapsed: 1,
      }
    },
    dispose() {},
  }
  const switched = await session.setRenderEngine('vogel')
  assert.equal(switched.renderEngine, 'vogel')
  assert.equal(switched.backend, 'vogel-webgpu')
  assert.equal(session.backendName, 'Vogel/WebGPU (Test)')

  const fakeImage = { naturalWidth: 32, naturalHeight: 32, width: 32, height: 32 }
  await assert.rejects(
    () =>
      session.render({
        image: fakeImage,
        edit: defaultEdit('portra400'),
        stock: 'portra400',
        stage: 'negative',
      }),
    /Vogel WebGPU engine only supports full-pipeline rendering/i,
  )
  assert.equal(stubDevelopCalls, 0)

  // Scanned negatives route through Vogel WebGPU with resolution-independent split base plan.
  const scanEdit = {
    ...defaultEdit('portra400'),
    medium: 'screen',
    params: { ...defaultEdit('portra400').params, ev: 0.75 },
    negative: {
      border: [0.4, 0.6, 0.2],
      reading: 2,
      scanLight: 'white',
      crosstalk: 1,
      chromaDenoise: 0.5,
      lumaDenoise: 0.25,
    },
  }
  const fakeSource = {
    width: 4,
    height: 4,
    async read() {
      return new Float32Array(4 * 4 * 4).fill(0.25)
    },
  }
  const fakeReading = {
    border: [0.4, 0.6, 0.2],
    clear: null,
    flare: [0, 0, 0],
    holder: null,
    dense: [1.1, 1.0, 0.9],
    slopes: null,
    midtone: [0.5, 0.6, 0.45],
    average: [0.55, 0.62, 0.48],
  }
  session.catalog = Promise.resolve([{ id: 'portra400', available: [], profile: {} }])
  session.source = async () => ({
    source: fakeSource,
    canvas: null,
    original: null,
    originalPixels: null,
  })
  session.negativeFraming = async () => fakeReading

  const asked = readingRequest(scanEdit.negative, fakeReading, undefined)
  const baseAsked = { ...asked }
  delete baseAsked.chromaDenoise
  delete baseAsked.lumaDenoise
  delete baseAsked.denoiseDetail
  delete baseAsked.denoiseSize
  const expectedBaseReq = {
    kind: 'negative-vogel',
    stock: 'portra400',
    width: 1024,
    height: 1024,
    format: scanEdit.format,
    medium: 'screen',
    filters: scanEdit.filters,
    filterMetering: scanEdit.filterMetering,
    negative: {
      ...baseAsked,
      light: { ev: 0, temperature: 6504, tint: 0 },
    },
    controls: {
      digitalReference: 'auto-levels',
      halationModel: 'legacy',
    },
  }
  const stubPlan = {
    paper: 'screen',
    isMonochrome: false,
    useNonlinearSpectral: true,
    useLabDigitalRefV2: true,
    autoPrintToneMode: 1,
    printToneMode: 1,
    printUserTrimEV: 0,
    balanceMaxD: 4.0,
    gains: [1, 1, 1],
    border: [0.4, 0.6, 0.2],
    densityWindowBase: {
      targetBlack: 0.16,
      targetWhite: 1.25,
      topG: 2.5,
      topC: [2.5, 2.5, 2.5],
      baseBalanceLut: new Array(195).fill(0),
      baseDEq: Array.from({ length: 195 }, (_, idx) => (4.0 * (idx % 65)) / 64),
      gToC: Array.from({ length: 3 * 129 }, (_, idx) => (2.5 * (idx % 129)) / 128),
      fallbackWhite: 1.25,
    },
  }
  session.vogelNegativePlans = new Map([[JSON.stringify(expectedBaseReq), stubPlan]])

  // First settled render: full denoise + live EV trim + raw RGBA8 fast path (no PNG/canvas!).
  const settled = await session.render({
    image: fakeImage,
    edit: scanEdit,
    stock: 'portra400',
    rawPixels: true,
    draft: false,
    comparison: false,
  })
  assert.equal(stubDevelopCalls, 1)
  assert.equal(settled.rawFormat, 'rgba8')
  assert.equal(settled.canvas, null)
  assert.equal(settled.blob, null)
  assert.equal(settled.rawPixels.length, 4 * 4 * 4)
  assert.equal(lastDevelopArgs.controls.negativeVogel.chromaDenoise, 0.5)
  assert.equal(lastDevelopArgs.controls.negativeVogel.printUserTrimEV, 0.75)

  // Interactive draft drag of EV + Dmin/Dmax + Flutter's exact dCurve / dRedCurve / dGreenCurve /
  // dBlueCurve keys: reuses cached base plan (ZERO WASI!), suppresses unchanged denoise during
  // drag, and rebakes balanceLut + printToneMode = fixed (3, FF_PRINT_TONE_FIXED).
  const draggedEdit = {
    ...scanEdit,
    params: { ...scanEdit.params, ev: 1.25 },
    negative: {
      ...scanEdit.negative,
      dMin: 0.1,
      dMax: 1.8,
      dCurve: [[0, 0], [0.5, 0.62], [1, 1]],
      dRedCurve: [[0, 0], [0.5, 0.58], [1, 1]],
      dBlueCurve: [[0, 0], [0.5, 0.42], [1, 1]],
    },
  }
  const draftResult = await session.render({
    image: fakeImage,
    edit: draggedEdit,
    stock: 'portra400',
    rawPixels: true,
    draft: true,
    comparison: false,
  })
  assert.equal(stubDevelopCalls, 2)
  assert.equal(draftResult.rawFormat, 'rgba8')
  assert.equal(lastDevelopArgs.controls.negativeVogel.chromaDenoise, 0)
  assert.equal(lastDevelopArgs.controls.negativeVogel.lumaDenoise, 0)
  assert.equal(lastDevelopArgs.controls.negativeVogel.printUserTrimEV, 1.25)
  assert.equal(lastDevelopArgs.controls.negativeVogel.printToneMode, PRINT_TONE_FIXED)
  assert.equal(lastDevelopArgs.controls.negativeVogel.balanceLut.length, 195)
  assert.ok(lastDevelopArgs.controls.negativeVogel.balanceLut.some((v) => Math.abs(v) > 1e-3))
  // Red and blue channels must diverge when dRedCurve and dBlueCurve differ!
  const midLut = lastDevelopArgs.controls.negativeVogel.balanceLut
  assert.ok(Math.abs(midLut[0 * 65 + 16] - midLut[2 * 65 + 16]) > 0.05)

  session.dispose()
})

test('patchNegativeVogelPlan identity at stock usable span matches zero delta', () => {
  const basePlan = {
    isMonochrome: true,
    useLabDigitalRefV2: true,
    autoPrintToneMode: 1,
    printToneMode: 1,
    printUserTrimEV: 0,
    balanceMaxD: 4.0,
    gains: [1, 1, 1],
    balanceLut: null,
    densityWindowBase: {
      targetBlack: 0.14,
      targetWhite: 1.25,
      topG: 2.5,
      topC: [2.5, 2.5, 2.5],
      baseBalanceLut: new Array(195).fill(0),
      baseDEq: Array.from({ length: 195 }, (_, idx) => (4.0 * (idx % 65)) / 64),
      gToC: Array.from({ length: 3 * 129 }, (_, idx) => (2.5 * (idx % 129)) / 128),
      fallbackWhite: 1.25,
    },
  }
  const patched = patchNegativeVogelPlan(basePlan, {
    edit: {
      params: { ev: 0 },
      profile: {},
      negative: { dMin: 0.14, dMax: 1.25, dGamma: 1.0 },
    },
    reading: { dense: [1.25, 1.25, 1.25] },
    suppressDenoise: false,
  })
  assert.equal(patched.printToneMode, PRINT_TONE_FIXED)
  for (let i = 0; i < 195; i++) {
    assert.ok(Math.abs((patched.balanceLut?.[i] ?? 0)) < 1e-5, `index ${i} expected ~0`)
  }
})

test('solveAutoDensityWindow bounds autoDMin >= 0 and matches Manual LUT bit-for-bit', () => {
  const basePlan = {
    isMonochrome: false,
    useNonlinearSpectral: false,
    useLabDigitalRefV2: true,
    autoPrintToneMode: 1,
    printToneMode: 1,
    printUserTrimEV: 0,
    balanceMaxD: 4.0,
    gains: [1, 1, 1],
    balanceLut: null,
    densityWindowBase: {
      targetBlack: 0.16,
      targetWhite: 1.25,
      topG: 2.5,
      topC: [2.5, 2.5, 2.5],
      baseBalanceLut: new Array(195).fill(0),
      baseDEq: Array.from({ length: 195 }, (_, idx) => (4.0 * (idx % 65)) / 64),
      gToC: Array.from({ length: 3 * 129 }, (_, idx) => (2.5 * (idx % 129)) / 128),
      fallbackWhite: 1.25,
    },
  }
  const makeGrid = (vals) => {
    const cells = new Float32Array(vals.length * 4)
    for (let i = 0; i < vals.length; i++) {
      cells[i * 4 + 0] = vals[i]
      cells[i * 4 + 1] = vals[i]
      cells[i * 4 + 2] = vals[i]
      cells[i * 4 + 3] = 1.0
    }
    return { width: vals.length, height: 1, cells }
  }

  // Dark backlit corridor: autoDMin strictly == 0.0, never negative.
  const corridor = Array.from({ length: 100 }, (_, i) =>
    i < 60 ? 0.01 + i * 0.001 : i < 90 ? 0.08 + (i - 60) * 0.012 : 0.55 + (i - 90) * 0.028,
  )
  const grid = makeGrid(corridor)
  const autoStats = solveAutoDensityWindow(grid, basePlan)
  assert.ok(autoStats)
  assert.equal(autoStats.dMin, 0)
  assert.ok(autoStats.dMax > 0.72 && autoStats.dMax < 0.96)
  assert.equal(autoStats.histogram.length, 48)

  // Auto-Range vs Manual at (autoDMin, autoDMax) must produce bit-identical balanceLut and Fixed mode.
  const autoPatched = patchNegativeVogelPlan(basePlan, {
    edit: { params: { ev: 0 }, profile: {}, negative: {} },
    reading: { dense: [0.8, 0.8, 0.8], grid },
    suppressDenoise: false,
  })
  const manualPatched = patchNegativeVogelPlan(basePlan, {
    edit: {
      params: { ev: 0 },
      profile: {},
      negative: { dMin: autoPatched.diagnostics.autoDMin, dMax: autoPatched.diagnostics.autoDMax },
    },
    reading: { dense: [0.8, 0.8, 0.8], grid },
    suppressDenoise: false,
  })
  assert.equal(autoPatched.printToneMode, PRINT_TONE_FIXED)
  assert.equal(manualPatched.printToneMode, PRINT_TONE_FIXED)
  assert.equal(autoPatched.diagnostics.autoDMin, 0)
  assert.deepEqual(autoPatched.balanceLut, manualPatched.balanceLut)
})

test('densityGrid and detectAutoCrop extract interior grid and trim letterbox borders', () => {
  const w = 64, h = 48
  const pixels = new Float32Array(w * h * 4)
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4
      const borderBar = y < 8 || y >= h - 8
      pixels[i] = borderBar ? 0.02 : 0.35 + (x / w) * 0.2
      pixels[i + 1] = borderBar ? 0.02 : 0.28 + (y / h) * 0.15
      pixels[i + 2] = borderBar ? 0.02 : 0.18
      pixels[i + 3] = 1
    }
  }
  const grid = densityGrid([0.8, 0.6, 0.4], pixels, w, h)
  assert.ok(grid && grid.cells.length >= 32)
  const crop = detectAutoCrop(pixels, w, h, { isNegative: false })
  assert.equal(crop.detected, true)
  assert.ok(crop.crop[0][1] >= 0.14 && crop.crop[2][1] <= 0.86)
})

test('scaledRawImage builds a bounded 2048px linear working copy with camera matrix applied', () => {
  const w = 4096, h = 2048
  const data = new Uint16Array(w * h * 3)
  for (let i = 0; i < w * h; i++) {
    data[i * 3 + 0] = 65535
    data[i * 3 + 1] = 32768
    data[i * 3 + 2] = 0
  }
  const working = scaledRawImage({
    naturalWidth: w,
    naturalHeight: h,
    width: w,
    height: h,
    raw: {
      data,
      colors: 3,
      sceneScale: 1,
      profile: { matrix: [1, 0, 0, 0, 1, 0, 0, 0, 1] },
    },
  }, 2048)
  assert.equal(working.naturalWidth, 2048)
  assert.equal(working.naturalHeight, 1024)
  assert.ok(working.linear.data instanceof Float32Array)
  assert.ok(Math.abs(working.linear.data[0] - 1.0) < 1e-3)
  assert.ok(Math.abs(working.linear.data[1] - 0.5) < 1e-3)
  assert.ok(Math.abs(working.linear.data[2] - 0.0) < 1e-3)
  assert.equal(working.linear.data[3], 1.0)
})

test('resolveVogelFormatSupport matches FilmFormat base overrides across 35mm, 120, 4x5, and instax', () => {
  const trix = { id: 'trix400', is_mono: true, gauge_w: 36, gauge_h: 24 }
  const portra = { id: 'portra400', is_mono: false, gauge_w: 36, gauge_h: 24 }
  const instax = { id: 'instaxmini', is_mono: false, is_instant: true, gauge_w: 62, gauge_h: 46 }

  assert.deepEqual(resolveVogelFormatSupport('35mm', trix), [0, 0, 0])
  assert.deepEqual(resolveVogelFormatSupport('120', trix), [100, 1.48, 1])
  assert.deepEqual(resolveVogelFormatSupport('4x5', trix), [190, 1.61, 1])
  assert.deepEqual(resolveVogelFormatSupport('4x5', portra), [190, 1.61, 0])
  assert.deepEqual(resolveVogelFormatSupport('35mm', instax), [0, 0, 0])
  assert.deepEqual(resolveVogelFormatSupport('35mm', portra, 2), [0, 0, 2])
})

test('Vogel gets lens filters as spectra, multiplied through the stack', () => {
  assert.equal(lensTransmittance(undefined), null)
  assert.equal(lensTransmittance(['blackpromist-1/2']), null, 'diffusion absorbs no band')
  const red = lensTransmittance(['w25'])
  assert.equal(red.length, 81)
  assert.ok(red[0] < 0.01 && red[60] > 0.8, 'a #25 stops blue and passes 680 nm')
  const infrared = lensTransmittance(['r72'])
  assert.ok(infrared[54] < 0.001 && infrared[80] > 0.8, 'an R72 stops 650 nm and passes 780 nm')
  const both = lensTransmittance(['w25', 'nd03'])
  assert.ok(Math.abs(both[60] - red[60] * lensTransmittance(['nd03'])[60]) < 1e-9)
})
