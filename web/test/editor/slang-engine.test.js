import test from 'node:test'
import assert from 'node:assert/strict'
import { RenderSession } from '../../src/render-session.js'
import { SlangWebGpuDeveloper } from '../../src/slang-webgpu-developer.js'
import { defaultEdit } from '../../src/editor-state.js'

test('RenderSession defaults to halide and rejects unknown render engine names', async () => {
  const session = new RenderSession()
  assert.equal(session.renderEngine, 'halide')
  await assert.rejects(
    () => session.setRenderEngine('nonexistent'),
    /Unknown render engine/i,
  )
  assert.equal(session.renderEngine, 'halide')
})

test('Slang WebGPU fails explicitly with zero fallback when navigator.gpu is unavailable', async () => {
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
      () => SlangWebGpuDeveloper.create(),
      /navigator\.gpu is unavailable.*no fallback/i,
    )
    await assert.rejects(
      () => session.setRenderEngine('slang'),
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

test('RenderSession with slang selected rejects Pipeline Walk and scanned negatives with no fallback', async () => {
  const session = new RenderSession()
  // Inject a stubbed Slang developer to test RenderSession routing & strict rejection gates without WebGPU hardware.
  let stubDevelopCalls = 0
  session.slangDeveloper = {
    backend: 'slang-webgpu',
    backendName: 'Slang/WebGPU (Test)',
    async develop() {
      stubDevelopCalls += 1
      throw new Error('stub develop should not be called for unsupported modes')
    },
    dispose() {},
  }
  const switched = await session.setRenderEngine('slang')
  assert.equal(switched.renderEngine, 'slang')
  assert.equal(switched.backend, 'slang-webgpu')
  assert.equal(session.backendName, 'Slang/WebGPU (Test)')

  const fakeImage = { naturalWidth: 32, naturalHeight: 32, width: 32, height: 32 }
  await assert.rejects(
    () =>
      session.render({
        image: fakeImage,
        edit: defaultEdit('portra400'),
        stock: 'portra400',
        stage: 'negative',
      }),
    /Slang WebGPU engine only supports full-pipeline rendering/i,
  )
  assert.equal(stubDevelopCalls, 0)

  const scanEdit = { ...defaultEdit('portra400'), negative: { enabled: true } }
  await assert.rejects(
    () =>
      session.render({
        image: fakeImage,
        edit: scanEdit,
        stock: 'portra400',
      }),
    /Slang WebGPU engine does not yet support browser scanned-negative printing/i,
  )
  assert.equal(stubDevelopCalls, 0)

  const back = await session.setRenderEngine('halide')
  assert.equal(back.renderEngine, 'halide')
  session.dispose()
})
