import test from 'node:test'
import assert from 'node:assert/strict'
import {
  defaultEdit,
  initialHistory,
  historyReducer,
  fullCrop,
  rotatedCrop,
  flippedCrop,
  cropForRatio,
  validCrop,
  parseEdit,
} from '../../src/editor-state.js'
import { homography, mapPoint, outputSize } from '../../src/geometry.js'
import { whiteBalanceGains, packedGrade } from '../../src/color-controls.js'
import { boxMean, measureTone, toneKey } from '../../src/tone-base.js'

test('a continuous edit is one undo and a new edit discards redo', () => {
  let history = initialHistory
  for (const ev of [0.2, 0.4, 0.6])
    history = historyReducer(history, {
      type: 'edit',
      patch: { params: { ...history.present.params, ev } },
      group: 'ev',
    })
  assert.equal(history.past.length, 1)
  history = historyReducer(history, { type: 'undo' })
  assert.equal(history.present.params.ev, 0)
  history = historyReducer(history, { type: 'redo' })
  assert.equal(history.present.params.ev, 0.6)
  history = historyReducer(history, { type: 'undo' })
  history = historyReducer(history, { type: 'edit', patch: { flip: true } })
  assert.equal(history.future.length, 0)
})
test('edits round-trip and invalid files cannot enter the renderer', () => {
  const edit = defaultEdit('gold200')
  const save = (edit) => JSON.stringify({ version: 1, edit })
  assert.deepEqual(parseEdit(save(edit), ['gold200']), edit)
  for (const invalid of [
    { ...edit, stock: 'missing' },
    {
      ...edit,
      crop: [
        [0, 0],
        [1, 1],
        [1, 0],
        [0, 1],
      ],
    },
    { ...edit, rotation: 12 },
    { ...edit, params: {} },
    { ...edit, params: { ...edit.params, ev: 100 } },
    { ...edit, ratio: 'potato' },
  ]) {
    assert.throws(() => parseEdit(save(invalid), ['gold200']))
  }
})
test('perspective crop maps all four corners and rejects concave selections', () => {
  const crop = [
    [0.1, 0.2],
    [0.8, 0.1],
    [0.9, 0.9],
    [0.2, 0.8],
  ]
  const matrix = homography(crop)
  fullCrop().forEach(([u, v], i) =>
    mapPoint(matrix, u, v).forEach((value, c) => assert.ok(Math.abs(value - crop[i][c]) < 1e-12)),
  )
  assert.equal(
    validCrop([
      [0, 0],
      [1, 0],
      [0.4, 0.1],
      [0, 1],
    ]),
    false,
  )
  assert.throws(() =>
    homography([
      [0, 0],
      [1, 1],
      [1, 0],
      [0, 1],
    ]),
  )
  let turned = crop
  for (let i = 0; i < 4; i++) turned = rotatedCrop(turned)
  turned.flat().forEach((v, i) => assert.ok(Math.abs(v - crop.flat()[i]) < 1e-12))
  const flipped = flippedCrop(flippedCrop(crop))
  flipped.flat().forEach((v, i) => assert.ok(Math.abs(v - crop.flat()[i]) < 1e-12))
  assert.deepEqual(outputSize(cropForRatio('1:1', 1600, 1000), 1600, 1000), {
    width: 1000,
    height: 1000,
  })
})
test('white balance and grade preserve neutral and have expected directions', () => {
  assert.deepEqual(whiteBalanceGains(), [1, 1, 1])
  const tungsten = whiteBalanceGains(2856, 0)
  assert.ok(tungsten[0] < 1 && tungsten[2] > 1)
  for (const k of [2000, 4000, 4500, 5000, 6504, 12000])
    for (const tint of [-100, 0, 100])
      assert.ok(whiteBalanceGains(k, tint).every((v) => Number.isFinite(v) && v > 0))
  assert.deepEqual(packedGrade({}), [0, 0, 0, 1, 1, 1, 1, 1, 1])
  const warm = packedGrade({ gradeHighlightsWarmth: 1 })
  assert.ok(warm[3] > 1 && warm[5] < 1)
  // The shadows pad adds colour and takes none out: its lowest channel stays on black.
  const pushed = packedGrade({ gradeShadowsWarmth: 0.7, gradeShadowsTint: 1 }).slice(0, 3)
  assert.ok(Math.min(...pushed) >= 0 && Math.min(...pushed) < 0.01)
  assert.ok(pushed[1] > pushed[0] && pushed[0] > pushed[2])
})
test('regional masks preserve a uniform field and box means clip at the edge', async () => {
  assert.deepEqual(Array.from(boxMean([1, 2, 3, 4], 2, 2, 1)), [2.5, 2.5, 2.5, 2.5])
  const source = {
    width: 80,
    height: 40,
    read: (x, y, w, h) => new Float32Array(w * h * 4).fill(0.18),
  }
  const grid = await measureTone(source, { ev: 0 }, (bytes) => bytes, [1, 1, 1])
  assert.equal(grid.width, 64)
  assert.equal(grid.height, 32)
  assert.ok(Math.abs(toneKey(grid, 0, 32, 15, 80, 40)) < 1e-6)
})

test('browser color constants stay aligned with the native parity fixture', async () => {
  const { readFile } = await import('node:fs/promises')
  const fixture = JSON.parse(await readFile(new URL('./color-fixtures.json', import.meta.url)))
  for (const balance of fixture.balances)
    whiteBalanceGains(balance.temperature, balance.tint).forEach((v, i) =>
      assert.ok(Math.abs(v - balance.gains[i]) < 1e-12),
    )
  assert.deepEqual(packedGrade(fixture.grade.controls), fixture.grade.packed)
  for (const levelled of fixture.levelledGrades)
    assert.deepEqual(packedGrade(levelled.controls), levelled.packed)
})

test('foreground renders run before pending thumbnails, without overlapping heaps', async () => {
  const { RenderSession } = await import('../../src/render-session.js')
  const session = new RenderSession(),
    order = []
  const waiting = []
  let release
  const gate = new Promise((resolve) => {
    release = resolve
  })
  const firstWork = { label: 'film thumbnail', stage: 'Rendering tile 1 of 2' }
  const first = session.enqueue(async () => {
    order.push('start')
    await gate
    order.push('end')
  }, true, firstWork)
  const background = session.enqueue(() => order.push('thumbnail'), true)
  const preview = session.enqueue(() => order.push('preview'), false, {
    label: 'preview', onWait: (status) => waiting.push(status),
  })
  assert.equal(waiting.at(-1), 'Waiting for film thumbnail · Rendering tile 1 of 2')
  firstWork.stage = 'Encoding thumbnail'
  session.notifyWaiting()
  assert.equal(waiting.at(-1), 'Waiting for film thumbnail · Encoding thumbnail')
  release()
  await Promise.all([first, background, preview])
  assert.deepEqual(order, ['start', 'end', 'preview', 'thumbnail'])
  await session.dispose()
  assert.equal(await session.render({}), null)
})

test('explicit source light cannot silently use transport components for a different illuminant', async () => {
  const { needsRuntimeProfile } = await import('../../src/render-session.js')
  const layered = { ...defaultEdit('gold200'), halationModel: 'layered' }
  assert.equal(needsRuntimeProfile(layered, null), false)
  assert.equal(needsRuntimeProfile({ ...layered, sceneLight: 'incandescent' }, 2856), true)
  assert.equal(needsRuntimeProfile({ ...layered, medium: 'screen' }, null), true)
  assert.equal(needsRuntimeProfile({ ...layered, digitalReference: 'graded-print' }, null), true)
  assert.equal(needsRuntimeProfile({ ...layered, profile: { halation: 0.5 } }, null), true)
  assert.equal(needsRuntimeProfile({ ...defaultEdit('gold200'), sceneLight: 'incandescent' }, 2856), false)
})

test('film settings survive edits and validate stock-independent values', () => {
  const edit = { ...defaultEdit('gold200'), format: '16mm', profile: { expired: 10, grainModel: 'film', grainMottle: 'heavy' } }
  const save = edit => JSON.stringify({ version: 1, edit })
  assert.deepEqual(parseEdit(save(edit), ['gold200']), edit)
  for (const profile of [{ expired: -1 }, { grainModel: 'unknown' }, { grainMottle: 1 }, { madeUp: 1 }, []])
    assert.throws(() => parseEdit(save({ ...edit, profile }), ['gold200']))
  assert.throws(() => parseEdit(save({ ...edit, format: 'unknown' }), ['gold200']))
  const older = defaultEdit('gold200'); delete older.profile; delete older.format
  assert.deepEqual(parseEdit(save(older), ['gold200']), defaultEdit('gold200'))
})
