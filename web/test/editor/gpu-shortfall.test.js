import test from 'node:test'
import assert from 'node:assert/strict'
import { gpuShortfall } from '../../src/engine.js'

test('the GPU says why it cannot develop a film, and nothing when it can', () => {
  const transport = gpuShortfall({ transport: {}, featureMask: 0 })
  const annular = gpuShortfall({ featureMask: 1 << 28 })
  assert.ok(transport && annular)
  assert.notEqual(transport, annular)
  assert.equal(gpuShortfall({ featureMask: (1 << 7) | (1 << 14) }), null)
})
