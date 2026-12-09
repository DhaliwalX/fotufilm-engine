import test from 'node:test'
import assert from 'node:assert/strict'
import { RenderSession } from '../../src/render-session.js'
import { VogelWebGpuDeveloper } from '../../src/vogel-webgpu-developer.js'
import { defaultEdit } from '../../src/editor-state.js'
import { readingRequest } from '../../src/negative-document.js'

test('RenderSession defaults to halide and rejects unknown render engine names', async () => {
  const session = new RenderSession()
  assert.equal(session.renderEngine, 'halide')
  await assert.rejects(
    () => session.setRenderEngine('nonexistent'),
    /Unknown render engine/i,
  )
  assert.equal(session.renderEngine, 'halide')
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
    assert.equal(session.renderEngine, 'halide')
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
})

test('RenderSession with vogel selected rejects Pipeline Walk and routes scanned negatives to Vogel', async () => {
  const session = new RenderSession()
  // Inject a stubbed Vogel developer to test RenderSession routing & strict rejection gates without WebGPU hardware.
  let stubDevelopCalls = 0
  let lastDevelopArgs = null
  session.vogelDeveloper = {
    backend: 'vogel-webgpu',
    backendName: 'Vogel/WebGPU (Test)',
    async develop(args) {
      stubDevelopCalls += 1
      lastDevelopArgs = args
      return {
        pixels: new Uint8ClampedArray(args.source.width * args.source.height * 4),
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

  // Scanned negatives now route directly through Vogel WebGPU with the resolved negativeVogel plan.
  const scanEdit = {
    ...defaultEdit('portra400'),
    negative: { border: [0.4, 0.6, 0.2], reading: 2, scanLight: 'white', crosstalk: 1 },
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
  session.source = async () => ({ source: fakeSource, canvas: null, original: null })
  session.negativeFraming = async () => fakeReading
  const expectedReq = {
    kind: 'negative-vogel',
    stock: 'portra400',
    width: 4,
    height: 4,
    format: scanEdit.format,
    medium: scanEdit.medium,
    filters: scanEdit.filters,
    filterMetering: scanEdit.filterMetering,
    negative: {
      ...readingRequest(scanEdit.negative, fakeReading, undefined),
      light: { ev: 0, temperature: 6504, tint: 0 },
    },
    controls: {
      digitalReference: 'auto-levels',
      halationModel: 'legacy',
    },
  }
  const stubPlan = { paper: 'screen', useNonlinearSpectral: true, border: [0.4, 0.6, 0.2] }
  session.vogelNegativePlans = new Map([[JSON.stringify(expectedReq), stubPlan]])
  const result = await session.render({
    image: fakeImage,
    edit: scanEdit,
    stock: 'portra400',
    encode: false,
    comparison: false,
    bitDepth: 16,
  })
  assert.equal(stubDevelopCalls, 1)
  assert.equal(lastDevelopArgs.controls.negativeVogel, stubPlan)
  assert.equal(result.backend, 'Vogel/WebGPU (Test)')

  const back = await session.setRenderEngine('halide')
  assert.equal(back.renderEngine, 'halide')
  session.dispose()
})
