import test from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { pixelSource } from "../../src/engine.js";
import {
  areaPreview,
  average,
  pictureAreaFrame,
  denseEnd,
  denoiseLinearScan,
  denoisePasses,
  denoiseHaloRadius,
  readDenoisedRect,
  channelEnds,
  midtone,
  estimatedBorder,
  filmBase,
  filmBaseArea,
  frameLight,
  holder,
  withoutHolder,
  netOfFlare,
  pickedNeutral,
  readingFlare,
  rollClearFilm,
  strayLight,
  plainReading,
  plainCrosstalk,
  PLAIN_CROSSTALK,
  positiveSource,
  tonalSlopes,
  detectUntaggedEncoding,
  convertUntaggedScanEncoding,
} from "../../src/negative-reading.js";
import { inspectTiffEncoding, stripTiffIccProfile } from "../../src/tiff-import.js";
import {
  effectiveBacklightBorder,
  newNegative,
  parseNegative,
  pictureArea,
  readingRequest,
  readsModel,
  rollBalance,
  rolledDenseEnd,
} from "../../src/negative-document.js";
import { NEGATIVE } from "../../src/engine-constants.js";

// A scan of `width`×`height` linear RGBA, each pixel from `at(x, y)`.
function scan(width, height, at) {
  const data = new Float32Array(width * height * 4);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) data.set([...at(x, y), 1], (y * width + x) * 4);
  return pixelSource({ width, height, data });
}
const border = [0.8, 0.5, 0.25];
// Film `density` above the base in every channel, as a scanner reads it.
const film = (density) => border.map((v) => v * 10 ** -density);

test("the estimated base is the film passing the most light", () => {
  const source = scan(40, 30, (x) => (x < 4 ? border : film(1 + x / 40)));
  const estimate = estimatedBorder(source.read(0, 0, 40, 30));
  estimate.forEach((v, c) => assert.ok(Math.abs(v - border[c]) < 1e-6));
  assert.equal(estimatedBorder(new Float32Array(8)), null);
});

test("the densest end reads the central frame's highlights over the base", () => {
  // A dark holder at the edges stays out of the reading.
  const source = scan(50, 50, (x, y) =>
    x < 5 || y < 5 || x >= 45 || y >= 45 ? film(3) : film((x - 5) / 40),
  );
  const dense = denseEnd(border, source.read(0, 0, 50, 50), 50, 50);
  dense.forEach((v) => assert.ok(Math.abs(v - 39 / 40) < 1e-5, String(v)));
  assert.equal(denseEnd(border, new Float32Array(4 * 4), 1, 1), null);
});

test("the densest end is one set of pixels, which a saturated colour cannot stand in for", () => {
  // A grey wall, a small white, and a yellow flower as dense as nothing else to red and green
  // and thin to blue.
  const wall = [0.6, 0.6, 0.6],
    white = [1, 1.05, 1.1],
    flower = [1.6, 1.3, 0.3];
  const source = scan(100, 100, (x, y) => {
    const density = y >= 40 && y < 60 ? (x >= 20 && x < 40 ? flower : x >= 60 && x < 70 ? white : wall) : wall;
    return border.map((v, c) => v * 10 ** -density[c]);
  });
  const pixels = source.read(0, 0, 100, 100);
  const dense = denseEnd(border, pixels, 100, 100);
  dense.forEach((v, c) => assert.ok(Math.abs(v - white[c]) < 1e-5, String(v)));
  // Each channel's own densest pixels are the flower's red and green and the white's blue.
  const ends = channelEnds(border, pixels, 100, 100);
  [flower[0], flower[1], white[2]].forEach((v, c) => assert.ok(Math.abs(ends[c] - v) < 1e-5));
  assert.equal(channelEnds(border, new Float32Array(4 * 4), 1, 1), null);
});

test("the mid-tones are the central frame's mean density over the base", () => {
  const source = scan(50, 50, (x, y) =>
    x < 5 || y < 5 || x >= 45 || y >= 45 ? film(3) : border.map((v, c) => v * 10 ** -((c + 1) * (x < 25 ? 0.2 : 0.6))),
  );
  const mean = midtone(border, source.read(0, 0, 50, 50), 50, 50);
  mean.forEach((v, c) => assert.ok(Math.abs(v - (c + 1) * 0.4) < 1e-5, String(v)));
  assert.equal(midtone(border, new Float32Array(4 * 4), 1, 1), null);
});

test("picked clear film is the patch's median, and must be film", () => {
  const source = scan(160, 100, (x) => (x < 80 ? border : [0, 0, 0]));
  filmBase(source, [0.1, 0.5]).forEach((v, c) => assert.ok(Math.abs(v - border[c]) < 1e-6));
  assert.throws(() => filmBase(source, [0.9, 0.5]), /clear, unexposed film/);
  // Something neutral in the picture is picked the same way, and says so where it cannot be.
  pickedNeutral(source, [0.1, 0.5]).forEach((v, c) => assert.ok(Math.abs(v - border[c]) < 1e-6));
  assert.throws(() => pickedNeutral(source, [0.9, 0.5]), /grey or white in the picture/);
});

test("a frame's tonal steps say how red and blue rise against green", () => {
  // Steps of 0.15 in green every five pixels, red rising 0.8 and blue 1.2 times as far, inside
  // a dark holder.
  const stepped = scan(200, 100, (x, y) => {
    if (x < 10 || y < 5 || x >= 190 || y >= 95) return film(3);
    const green = 0.2 + Math.floor(x / 5) * 0.15;
    return border.map((v, c) => v * 10 ** -(green * [0.8, 1, 1.2][c]));
  });
  const slopes = tonalSlopes(border, stepped.read(0, 0, 200, 100), 200, 100);
  assert.ok(Math.abs(slopes[0] - 0.8) < 1e-3, String(slopes[0]));
  assert.ok(Math.abs(slopes[1] - 1.2) < 1e-3, String(slopes[1]));
  // A frame without steps, one too small, and a base that is no film say nothing.
  const flat = scan(200, 100, () => film(1));
  assert.equal(tonalSlopes(border, flat.read(0, 0, 200, 100), 200, 100), null);
  assert.equal(tonalSlopes(border, new Float32Array(4), 1, 1), null);
  assert.equal(tonalSlopes([0.8, 0, 0.25], stepped.read(0, 0, 200, 100), 200, 100), null);
  // Steps on the toe, under three tenths over the clear film, are passed over: there red rises
  // as fast as green here, and the steps above them still say 0.8.
  const toed = scan(200, 100, (x, y) => {
    if (x < 10 || y < 5 || x >= 190 || y >= 95) return film(3);
    const green = 0.02 + Math.floor(x / 5) * 0.04;
    if (x < 40) return border.map((v) => v * 10 ** -green);
    const above = 0.3 + Math.floor((x - 40) / 5) * 0.15;
    return border.map((v, c) => v * 10 ** -(above * [0.8, 1, 1.2][c]));
  });
  const clear = tonalSlopes(border, toed.read(0, 0, 200, 100), 200, 100);
  assert.ok(Math.abs(clear[0] - 0.8) < 1e-3, String(clear[0]));
});

test("a frame's average is the middle of its tones between the toe and its highlights", () => {
  // A wall, the clear film beside it, a lamp, and a few pixels of a colour.
  const wall = [0.52, 0.6, 0.71];
  const pictured = scan(100, 100, (x, y) => {
    const density =
      y >= 10 && y < 30
        ? [0.03, 0.04, 0.02]
        : x >= 40 && x < 60 && y >= 40 && y < 50
          ? [2.4, 2.2, 1.9]
          : x >= 60 && x < 64 && y >= 60 && y < 64
            ? [1.3, 0.9, 0.2]
            : wall;
    return border.map((v, c) => v * 10 ** -density[c]);
  });
  const middle = average(border, pictured.read(0, 0, 100, 100), 100, 100);
  middle.forEach((v, c) => assert.ok(Math.abs(v - wall[c]) < 1e-5, String(v)));
  // A night with a few lamps has too little between its shadows and its lamps to tell.
  const night = scan(100, 100, (x, y) => {
    const density = x >= 50 && x < 55 && y >= 60 && y < 65 ? wall : [0.03, 0.04, 0.02];
    return border.map((v, c) => v * 10 ** -density[c]);
  });
  assert.equal(average(border, night.read(0, 0, 100, 100), 100, 100), null);
  assert.equal(average(border, new Float32Array(4), 1, 1), null);
});

test("the clearest film of a drawn rectangle is its clearest tenth", () => {
  // Rebate over the top fifth, picture under it, and a pinhole in the rebate.
  const strip = scan(100, 100, (x, y) => {
    if (x === 50 && y === 5) return border.map((v) => v * 1.3);
    const density = y < 20 ? 0.02 : 0.7;
    return border.map((v) => v * 10 ** -density);
  });
  const clear = filmBaseArea(strip, [0.2, 0.02, 0.8, 0.5]);
  clear.forEach((v, c) => assert.ok(Math.abs(v - border[c] * 10 ** -0.02) < 1e-5, String(v)));
  // Inside the picture it is the thinnest of the picture, which is no clear film.
  assert.ok(filmBaseArea(strip, [0.2, 0.4, 0.8, 0.9])[1] < border[1] * 0.5);
  for (const bad of [[0.5, 0.2, 0.5, 0.6], [0.2, 0.6, 0.8, 0.3], [0.2, 0.1, 1.4, 0.3], [0.2, 0.1, 0.8], null])
    assert.throws(() => filmBaseArea(strip, bad));
});

test("a picked picture area is measured whole", () => {
  // A highlight along the area's top edge, which the central 80% of the area leaves out.
  const pictured = scan(100, 100, (x, y) => {
    const density = y < 8 ? [1.6, 1.7, 1.8] : [0.4, 0.5, 0.6];
    return border.map((v, c) => v * 10 ** -density[c]);
  });
  const pixels = pictured.read(0, 0, 100, 100);
  assert.ok(Math.abs(denseEnd(border, pixels, 100, 100)[1] - 0.5) < 1e-5);
  const whole = pictureAreaFrame(pixels, 100, 100);
  assert.equal(whole.width - 2 * Math.floor(whole.width / 10), 100);
  assert.ok(Math.abs(denseEnd(border, whole.pixels, whole.width, whole.height)[1] - 1.7) < 1e-5);
  const middle = midtone(border, whole.pixels, whole.width, whole.height);
  assert.ok(Math.abs(middle[1] - (0.92 * 0.5 + 0.08 * 1.7)) < 1e-4, String(middle[1]));
  // The area is four corners inside the frame that turn the same way round.
  const corners = [
    [0.1, 0.15],
    [0.9, 0.12],
    [0.88, 0.85],
    [0.12, 0.9],
  ];
  assert.deepEqual(pictureArea({ area: corners }), corners);
  assert.equal(pictureArea({ area: null }), null);
  assert.equal(pictureArea({ area: corners.slice(0, 3) }), null);
  assert.equal(pictureArea({ area: [...corners].reverse() }), null);
  assert.equal(pictureArea({ area: [corners[0], [1.2, 0.1], corners[2], corners[3]] }), null);
  const kept = { ...newNegative("white", 2), area: corners };
  assert.deepEqual(parseNegative(kept).area, corners);
  assert.throws(() => parseNegative({ ...kept, area: corners.slice(0, 3) }), /Invalid negative reading/);
});

test("a roll keeps the average its frames come to and the colour of its clear film", () => {
  const film = [0.44, 0.2, 0.1];
  const tone = [0.52, 0.6, 0.71];
  const measures = [0.5, 0.8, 1, 1.3].map((exposure) => ({
    denseEnd: [1, 1, 1],
    average: tone,
    clear: film.map((v) => v * exposure),
  }));
  // A frame that read its clear film off its picture, red 0.07 short, and so its red that thin.
  const off = [0.44 * 10 ** -0.07, 0.2, 0.1];
  measures.push({ denseEnd: [1, 1, 1], average: [tone[0] - 0.07, tone[1], tone[2]], clear: off });
  const roll = rollBalance(measures);
  assert.ok(Math.abs(roll.clear[0] - 2.2) < 1e-9 && Math.abs(roll.clear[1] - 0.5) < 1e-9);
  roll.average.forEach((v, c) => assert.ok(Math.abs(v - tone[c]) < 1e-9, String(v)));
  // The frame keeps its level and takes the roll's colour; another film keeps its own.
  const taken = rollClearFilm(off, roll);
  assert.equal(taken[1], off[1]);
  assert.ok(Math.abs(taken[0] / taken[1] - 2.2) < 1e-9 && Math.abs(taken[2] / taken[1] - 0.5) < 1e-9);
  assert.deepEqual(rollClearFilm([0.2, 0.2, 0.2], roll), [0.2, 0.2, 0.2]);
  assert.deepEqual(rollClearFilm(off, { colour: [1, 1], frames: 4 }), off);
  assert.deepEqual(rollClearFilm(off, null), off);
  // Measured again on the roll, that frame is read against the roll's clear film: the same roll.
  const again = [...measures];
  again[4] = { denseEnd: [1, 1, 1], average: tone, clear: off, border: taken };
  rollBalance(again).average.forEach((v, c) => assert.ok(Math.abs(v - tone[c]) < 1e-9, String(v)));
  // One frame's says nothing of a roll's, and a frame filled by a colour moves the middle little.
  const few = rollBalance([measures[0], { denseEnd: [1, 1, 1] }]);
  assert.equal("average" in few, false);
  assert.equal("clear" in few, false);
  const sunset = rollBalance([...measures, { denseEnd: [1, 1, 1], average: [1.3, 0.7, 0.3] }]);
  assert.ok(Math.abs(sunset.average[0] - sunset.average[1] - (tone[0] - tone[1])) < 1e-9);
});

test("readings draw a scan down by area, never past its own extremes", () => {
  // Hard-edged stripes, one bright pixel in three: each output pixel is their exact mean.
  const source = scan(30, 9, (x) => (x % 3 === 0 ? [0.9, 0.6, 0.3] : [0.1, 0.1, 0.1]));
  const { pixels, width, height } = areaPreview(source.read(0, 0, 30, 9), 30, 9, 10);
  assert.deepEqual([width, height], [10, 3]);
  for (let i = 0; i < pixels.length; i += 4)
    [0.9, 0.6, 0.3].forEach((v, c) => assert.ok(Math.abs(pixels[i + c] - (v + 0.2) / 3) < 1e-6));
  const small = scan(4, 4, () => border).read(0, 0, 4, 4);
  assert.equal(areaPreview(small, 4, 4).pixels, small);
});

// The scan preparation module, when tools/build-negative-wasm.sh has built it.
const prepared = new URL("../../public/negative/prepare.mjs", import.meta.url);
async function preparation() {
  const fetch = globalThis.fetch;
  globalThis.fetch = async (url) =>
    new Response(await readFile(new URL(url)), { headers: { "Content-Type": "application/wasm" } });
  try {
    const { default: create } = await import(prepared);
    return await create();
  } finally {
    globalThis.fetch = fetch;
  }
}

test("without a film a negative reads as a plain positive, its densest end diffuse white", {
  skip: !existsSync(prepared) && "build the scan preparation with tools/build-negative-wasm.sh",
}, async () => {
  // As Tests/FotufilmCoreTests/PlainNegativeScanTests.swift reads it.
  const gamma = 0.6,
    highlight = 0.18 * 5.656854;
  const dense = [1.2, 1.1, 0.88];
  const reading = plainReading(border, dense);
  assert.ok(Math.abs(reading.gains[0] - 1.1 / 1.2) < 1e-9);
  assert.ok(Math.abs(reading.gains[2] - 1.1 / 0.88) < 1e-9);
  const step = gamma * Math.log10(2);
  const source = positiveSource(
    scan(4, 1, (x) =>
      x === 0
        ? border.map((v, c) => v * 10 ** -dense[c])
        : x === 1
          ? border.map((v, c) => v * 10 ** -(dense[c] - step / reading.gains[c]))
          : x === 2
            ? [0, 0, 0]
            : border.map((v) => v * 1.2),
    ),
    reading,
    await preparation(),
  );
  const light = source.read(0, 0, 4, 1);
  for (let c = 0; c < 3; c++) {
    assert.ok(Math.abs(light[c] - highlight) < 1e-4);
    assert.ok(Math.abs(light[4 + c] - highlight / 2) < 1e-4);
    // A holder, which passes no light, is white, and light clearer than the clear film black.
    assert.ok(Math.abs(light[8 + c] - highlight * 8) < 1e-4);
    assert.ok(light[12 + c] < 0.03);
  }
  assert.equal(light[11], 1);
});

test("the plain reading balances on the densest end", () => {
  assert.deepEqual(plainReading(border, null), {
    border,
    gains: [1, 1, 1],
    reference: 1,
    weights: [
      [1, 0, 0],
      [0, 1, 0],
      [0, 0, 1],
    ],
  });
  assert.deepEqual(plainReading(border, [0.1, 1, 3]).gains, [2, 1, 0.5]);
});

test("the plain reading undoes crosstalk as PlainNegativeScan does", () => {
  const near = (a, b, tolerance = 1e-5) => assert.ok(Math.abs(a - b) < tolerance, `${a} ≠ ${b}`);
  // Without a frame to keep, rows blend from each channel alone to the full correction and sum
  // to one, so equal densities stay equal.
  for (const light of ["white", "rgb"]) {
    const full = plainCrosstalk(1, light),
      half = plainCrosstalk(0.5, light);
    for (let r = 0; r < 3; r++) {
      near(full[r].reduce((a, b) => a + b), 1);
      for (let c = 0; c < 3; c++) {
        near(full[r][c], PLAIN_CROSSTALK[light][r][c]);
        near(half[r][c], ((r === c ? 1 : 0) + full[r][c]) / 2, 1e-6);
      }
    }
  }
  assert.deepEqual(plainCrosstalk(5), plainCrosstalk(1));
  // The frame's densest end reads as it did, so its balance is the frame's own.
  const dense = [1.0, 1.3, 1.1];
  const weights = plainCrosstalk(1, "white", dense);
  for (let r = 0; r < 3; r++)
    near(weights[r].reduce((sum, w, c) => sum + w * dense[c], 0), dense[r]);
  const muted = plainReading(border, dense),
    separated = plainReading(border, dense, 1);
  for (let c = 0; c < 3; c++) near(separated.gains[c], muted.gains[c]);
  near(separated.reference, muted.reference);
  // Red, green and blue LEDs leave far less to undo than white light.
  const off = (w) => w[0][1] ** 2 + w[0][2] ** 2 + w[1][0] ** 2 + w[1][2] ** 2 + w[2][0] ** 2 + w[2][1] ** 2;
  assert.ok(off(plainCrosstalk(1, "rgb")) < 0.01 * off(plainCrosstalk(1, "white")));
});

test("a roll's colour is the median of its frames' highlight colours", () => {
  // Three frames under one light, one filled by a sunset, and two too thin to read.
  const ends = [
    [0.9, 1.0, 1.2],
    [1.8, 2.0, 2.4],
    [1.35, 1.5, 1.8],
    [1.5, 1.0, 0.6],
    [0.01, 0.02, 0.03],
    null,
  ];
  const measures = ends.map((denseEnd) => ({ denseEnd }));
  const roll = rollBalance(measures);
  assert.equal(roll.frames, 4);
  // Medians of red/green {0.9, 0.9, 0.9, 1.5} and blue/green {1.2, 1.2, 1.2, 0.6}.
  assert.ok(Math.abs(roll.colour[0] - 0.9) < 1e-6, String(roll.colour[0]));
  assert.ok(Math.abs(roll.colour[1] - 1.2) < 1e-6, String(roll.colour[1]));
  // Its level is the median green of those ends, and with their colour its neutral.
  assert.ok(Math.abs(roll.level - 1.25) < 1e-6, String(roll.level));
  // An even count takes the middle two.
  assert.deepEqual(
    rollBalance([{ denseEnd: [1, 1, 1] }, { denseEnd: [2, 1, 3] }]).colour,
    [1.5, 2],
  );
  assert.equal(rollBalance([{ denseEnd: [1, 1, 1] }]), null);
  assert.equal(rollBalance([]), null);

  // How steep its records read comes from six frames' tonal steps or more, never fewer.
  assert.equal(roll.slopes, undefined);
  const steps = [
    [0.8, 1.1],
    [0.9, 1.2],
    [1.0, 1.3],
    [0.85, 1.25],
    [0.95, 1.15],
    [0.9, 1.2],
  ];
  const stepped = steps.map((slopes, i) => ({ denseEnd: ends[i % 3], slopes }));
  assert.equal(rollBalance(stepped.slice(0, 5)).slopes, undefined);
  const contrast = rollBalance([...stepped, { denseEnd: ends[0], slopes: [NaN, 1] }, null]);
  assert.ok(Math.abs(contrast.slopes[0] - 0.9) < 1e-6);
  assert.ok(Math.abs(contrast.slopes[1] - 1.2) < 1e-6);
  assert.equal(contrast.frames, 7);
});

test("a scan's stray light is read from its holder only where it plainly shows one", () => {
  // As Tests/FotufilmCoreTests/NegativeScanFlareTests.swift draws them.
  const width = 200,
    height = 140;
  const picture = (u, v) => [0.2 + 1.3 * u, 0.25 + 1.5 * u * (0.7 + 0.3 * v), 0.3 + 1.7 * u];
  const draw = (margin, holder, density = picture) =>
    scan(width, height, (x, y) => {
      const u = (x + 0.5) / width,
        v = (y + 0.5) / height;
      const inside = u > margin && u < 1 - margin && v > margin && v < 1 - margin;
      if (holder && !inside) return holder.map((h) => h * (1 + 0.1 * (u - 0.5)));
      return border.map((b, c) => b * 10 ** -density(u, v)[c]);
    }).read(0, 0, width, height);
  const stray = border.map((v) => v * 0.0006);
  const held = draw(0.12, stray);
  const found = strayLight(border, held, width, height);
  found.forEach((v, c) => assert.ok(Math.abs(v - stray[c]) < 0.06 * stray[c], String(v)));
  const light = frameLight(held, width, height);
  light.forEach((v, c) => assert.ok(v > 20 * found[c]));

  // The holder is left out of what a frame measures: its densest end is then the picture's.
  const wide = draw(0.2, stray);
  const shown = holder(border, wide, width, height);
  shown.light.forEach((v, c) => assert.ok(Math.abs(v - stray[c]) < 0.06 * stray[c]));
  assert.deepEqual(shown.stray, strayLight(border, wide, width, height));
  assert.ok(denseEnd(border, wide, width, height)[1] > 3);
  assert.ok(shown.limit > 1.6 && shown.limit < 3.1, String(shown.limit));
  const film = withoutHolder(wide, width, height, border, shown.limit);
  // The picture's middle is kept; a pixel beside the holder is not.
  assert.ok(!Number.isNaN(film[((height / 2) * width + width / 2) * 4 + 1]));
  assert.ok(Number.isNaN(film[((height / 2) * width + 0.2 * width + 1) * 4 + 1]));
  const dense = denseEnd(border, film, width, height);
  assert.ok(dense[1] > 1.1 && dense[1] < 1.6, String(dense[1]));
  assert.equal(holder(border, draw(0, null), width, height), null);

  // The film filling the scan, a dense sky reaching into its middle, a lamp at its corner, a
  // grey mask no darker than the film, and a holder that shows no light have none to measure.
  assert.equal(strayLight(border, draw(0, null), width, height), null);
  assert.equal(
    strayLight(border, draw(0, null, (u, v) => (v < 0.35 ? [2.2, 2.4, 2.6] : picture(u, v))), width, height),
    null,
  );
  assert.equal(
    strayLight(
      border,
      draw(0, null, (u, v) => (u < 0.08 && v < 0.08 ? [2.9, 2.9, 2.9] : picture(u, v))),
      width,
      height,
    ),
    null,
  );
  assert.equal(strayLight(border, draw(0.12, border.map((v) => v * 0.02)), width, height), null);
  assert.equal(strayLight(border, draw(0.12, [0, 0, 0]), width, height), null);
  assert.equal(strayLight([0.8, 0, 0.25], held, width, height), null);
  assert.equal(frameLight(new Float32Array(4), 1, 1), null);

  // It is no more than the largest share of the middle's light an edit's flare can be.
  const thin = draw(0.12, border.map((v) => v * 0.1), (u) => [0, 1, 2].map(() => 0.05 + 0.5 * u));
  const capped = strayLight(border, thin, width, height);
  const thinLight = frameLight(thin, width, height);
  capped.forEach((v, c) => {
    assert.ok(v < 0.05 * border[c]);
    assert.ok(Math.abs(v - 0.02 * thinLight[c]) < 0.3 * v);
  });
});

test("a reading's flare is the edit's share of the frame's light, else the holder's", () => {
  const light = [0.2, 0.1, 0.04],
    holder = [0.001, 0.0006, 0.0002];
  assert.deepEqual(readingFlare({ reading: 2 }, border, light, holder), holder);
  assert.deepEqual(readingFlare({ reading: 2 }, border, light, null), [0, 0, 0]);
  readingFlare({ reading: 2, flare: 0.01 }, border, light, holder).forEach((v, c) =>
    assert.ok(Math.abs(v - light[c] * 0.01) < 1e-12),
  );
  assert.deepEqual(readingFlare({ reading: 2, flare: 0 }, border, light, holder), [0, 0, 0]);
  assert.deepEqual(readingFlare({ reading: 2, flare: 0.01 }, border, null, holder), [0, 0, 0]);
  // The first reading takes none off; and no more than half the clear film's is taken.
  assert.deepEqual(readingFlare({ flare: 0.01 }, border, light, holder), [0, 0, 0]);
  assert.deepEqual(readingFlare({ reading: 2 }, border, light, [0.7, NaN, -1]), [0.4, 0, 0]);

  // The measures a reading takes are net of it.
  const pixels = new Float32Array([0.5, 0.4, 0.3, 1, 0.1, 0.2, 0.3, 0.5]);
  assert.equal(netOfFlare(pixels, [0, 0, 0]), pixels);
  const net = netOfFlare(pixels, [0.1, 0.05, 0]);
  [0.4, 0.35, 0.3, 1, 0, 0.15, 0.3, 0.5].forEach((v, i) => assert.ok(Math.abs(net[i] - v) < 1e-6));
});

test("a new negative is read with the current reading, an older one as it was", () => {
  const fresh = newNegative("screen");
  assert.equal(fresh.reading, NEGATIVE.currentReading);
  assert.equal(fresh.crosstalk, 0);
  assert.equal(fresh.balanceStrength, undefined);
  assert.equal(fresh.chromaDenoise, 0.5);

  const vogelFresh = newNegative("screen", NEGATIVE.currentReading, true);
  assert.equal(vogelFresh.crosstalk, 0);
  assert.equal(vogelFresh.balanceStrength, 0.68);
  assert.equal(vogelFresh.chromaDenoise, 0.5);
  assert.equal(newNegative("rgb", NEGATIVE.currentReading, true).crosstalk, 0);
  assert.ok(readsModel(fresh));
  assert.deepEqual(parseNegative(fresh), fresh);
  const first = { border: null, lightFrame: null, roll: null, crosstalk: 0.4, scanLight: "rgb" };
  assert.ok(!readsModel(first));
  assert.deepEqual(parseNegative(first), first);
  assert.deepEqual(newNegative("white", 1), { ...first, crosstalk: 0, scanLight: "white" });

  // What the current reading keeps crosses a save and back.
  const kept = {
    ...fresh,
    border: [0.8, 0.5, 0.25],
    roll: {
      colour: [0.9, 1.2],
      frames: 7,
      level: 1.25,
      slopes: [0.9, 1.2],
      average: [0.52, 0.6, 0.71],
      clear: [2.2, 0.5],
    },
    camera: "scanner",
    balance: "roll",
    neutral: [0.2, 0.1, 0.05],
    flare: 0.0125,
  };
  assert.deepEqual(parseNegative(kept), kept);
  for (const change of [
    { reading: 0 },
    { camera: "" },
    { balance: "page" },
    { neutral: [0.2, 0.1] },
    { roll: { colour: [0.9, 1.2], frames: 7, average: [0.5, 0, 0.7] } },
    { roll: { colour: [0.9, 1.2], frames: 7, clear: [2.2] } },
    { neutral: [0.2, 0, 0.05] },
    { flare: 0.03 },
    { flare: -0.001 },
    { scanLight: "uv" },
    { roll: { colour: [0.9, 1.2], frames: 7, slopes: [0.9, -1] } },
    { roll: { colour: [0.9, 1.2], frames: 7, level: 0 } },
  ])
    assert.throws(() => parseNegative({ ...kept, ...change }), /Invalid negative reading/);
});

test("a request says of a reading what its edit keeps and its frame measures", () => {
  const measured = { border, dense: [1.5, 1.0, 0.6], average: [0.5, 0.6, 0.7], slopes: [0.9, 1.2] };
  const roll = { colour: [0.9, 1.2], frames: 4, level: 1.25 };
  // The first reading: the frame's densest end on its roll's colour, as before.
  const first = readingRequest(
    { border: null, lightFrame: null, roll, crosstalk: 0.4, scanLight: "rgb" },
    measured,
    { camera: { make: "SONY", model: "ILCE-7CM2" } },
  );
  assert.deepEqual(Object.keys(first), ["border", "denseEnd", "crosstalk", "scanLight"]);
  assert.deepEqual(first.denseEnd.map((v) => Number(v.toFixed(6))), [0.9, 1, 1.2]);
  assert.deepEqual([first.border, first.crosstalk, first.scanLight], [border, 0.4, "rgb"]);
  assert.deepEqual(readingRequest({ roll: null }, measured), {
    border,
    denseEnd: measured.dense,
    crosstalk: 0,
    scanLight: "white",
  });

  // The current one: the frame's own densest end, the roll beside it, and the scan's source.
  const source = { camera: { make: "SONY", model: "ILCE-7CM2" }, kelvin: 5100 };
  const current = readingRequest(
    { ...newNegative("screen"), roll, balance: "roll", neutral: [0.2, 0.1, 0.05], lightFrame: "a" },
    measured,
    source,
  );
  assert.deepEqual(current, {
    border,
    denseEnd: measured.dense,
    average: measured.average,
    reading: NEGATIVE.currentReading,
    crosstalk: 0,
    scanLight: "screen",
    balance: "roll",
    neutral: [0.2, 0.1, 0.05],
    roll,
    chromaDenoise: 0.5,
    source,
  });
  // Density strength goes with the current reading, and never with the first.
  assert.equal(readingRequest({ reading: 2, density: 1.2 }, measured).density, 1.2);
  assert.equal("density" in readingRequest({ density: 1.2 }, measured), false);
  assert.equal(parseNegative({ ...newNegative("white", 2), density: 1.2 }).density, 1.2);
  assert.throws(() => parseNegative({ ...newNegative("white", 2), density: 3 }), /Invalid negative reading/);
  // The frame's tonal steps are its roll's to take, not its own reading's; its average goes
  // with the current reading, which balances the frame on it.
  assert.equal("slopes" in current, false);
  assert.equal("average" in readingRequest({ roll: null }, measured), false);
  assert.equal("average" in readingRequest({ reading: 2 }, { ...measured, average: [NaN, 1, 1] }), false);
  // The mid-tones go with the current reading, which times its print by them.
  const toned = { ...measured, midtone: [0.5, 0.6, 0.7] };
  assert.deepEqual(readingRequest({ reading: 2 }, toned).midtone, toned.midtone);
  assert.equal("midtone" in readingRequest({ roll: null }, toned), false);
  assert.equal("midtone" in readingRequest({ reading: 2 }, { ...measured, midtone: [NaN, 1, 1] }), false);
  // Stray light the reading takes off goes with it, none where there is none, and never with
  // the first reading.
  const lit = { ...measured, flare: [0.002, 0.001, 0.0005] };
  assert.deepEqual(readingRequest({ reading: 2, roll: null }, lit).strayLight, lit.flare);
  assert.equal("strayLight" in readingRequest({ reading: 2 }, { ...measured, flare: [0, 0, 0] }), false);
  assert.equal("strayLight" in readingRequest({ roll: null }, lit), false);
  // A scan whose file says nothing sends no source, and an edit only what it keeps.
  assert.deepEqual(readingRequest({ reading: 2, roll: null }, { border, dense: null }), {
    border,
    denseEnd: null,
    reading: 2,
  });
});

test("a frame on its roll keeps its own green and takes the roll's colour", () => {
  const roll = { colour: [0.9, 1.2], frames: 4 };
  const rolled = rolledDenseEnd([1.5, 1.0, 0.6], roll);
  assert.deepEqual(rolled.map((v) => Number(v.toFixed(6))), [0.9, 1, 1.2]);
  // Without a roll, or a frame too thin to read, the frame reads as it is.
  assert.deepEqual(rolledDenseEnd([1.5, 1.0, 0.6], null), [1.5, 1.0, 0.6]);
  assert.deepEqual(rolledDenseEnd([1, 0.01, 1], roll), [1, 0.01, 1]);
  assert.equal(rolledDenseEnd(null, roll), null);
  // The plain reading balances a rolled frame on the roll: green held, red and blue scaled.
  const plain = plainReading([0.8, 0.5, 0.25], rolledDenseEnd([1.5, 1.0, 0.6], roll));
  assert.ok(Math.abs(plain.gains[0] - 1 / 0.9) < 1e-6);
  assert.ok(Math.abs(plain.gains[2] - 1 / 1.2) < 1e-6);
  assert.equal(plain.reference, 1);
});

test("quick wins: 2-point shadow neutral, slopes, balance strength, timing, backlight anchor and RGB flare", () => {
  const extended = {
    ...newNegative("white", 2),
    border: [0.9, 0.88, 0.85],
    borderAnchor: "backlight",
    neutral: [0.22, 0.12, 0.06],
    shadowNeutral: [0.58, 0.3, 0.16],
    balanceStrength: 0.7,
    redSlope: 1.08,
    blueSlope: 0.92,
    timing: "night",
    flareRGB: [0.012, 0.006, 0.002],
  };
  assert.deepEqual(parseNegative(extended), extended);
  const req = readingRequest(extended, {
    border,
    anchorRGB: [0.9, 0.88, 0.85],
    borderSampled: true,
    frameLight: [0.5, 0.4, 0.3],
    dense: [1.1, 1.0, 0.9],
  });
  assert.equal(req.borderAnchor, "backlight");
  assert.deepEqual(req.anchorRGB, [0.9, 0.88, 0.85]);
  assert.equal(req.borderSampled, true);
  assert.deepEqual(req.frameLight, [0.5, 0.4, 0.3]);
  assert.deepEqual(req.shadowNeutral, extended.shadowNeutral);
  assert.equal(req.balanceStrength, 0.7);
  assert.equal(req.redSlope, 1.08);
  assert.equal(req.blueSlope, 0.92);
  assert.equal(req.timing, "night");

  // Backlight border conversion subtracts standard orange base mask for color stocks and 0.15 D for monochrome.
  const colorEff = effectiveBacklightBorder([0.9, 0.9, 0.9], { monochrome: false });
  assert.ok(colorEff[0] > colorEff[1] && colorEff[1] > colorEff[2], String(colorEff));
  const bwEff = effectiveBacklightBorder([0.9, 0.9, 0.9], { monochrome: true });
  assert.ok(Math.abs(bwEff[0] - 0.9 * 10 ** -0.15) < 1e-6);
  assert.ok(Math.abs(bwEff[0] - bwEff[2]) < 1e-9);

  const stray = readingFlare(extended, [0.9, 0.88, 0.85], [0.5, 0.4, 0.3], null);
  assert.ok(Math.abs(stray[0] - 0.5 * 0.012) < 1e-6);
  assert.ok(Math.abs(stray[1] - 0.4 * 0.006) < 1e-6);
  assert.ok(Math.abs(stray[2] - 0.3 * 0.002) < 1e-6);

  for (const bad of [
    { borderAnchor: "lamp" },
    { timing: "sunrise" },
    { balanceStrength: 1.5 },
    { redSlope: 0.4 },
    { blueSlope: 2.0 },
    { shadowNeutral: [0.2, 0, 0.1] },
    { flareRGB: [0.05, 0, 0] },
    { chromaDenoise: 1.2 },
    { lumaDenoise: -0.2 },
    { denoiseDetail: 1.5 },
    { denoiseSize: -0.1 },
  ])
    assert.throws(() => parseNegative({ ...extended, ...bad }), /Invalid negative reading/);

  // Color Noise, Grain Smoothing, Detail Preservation & Noise Size round-trip + JS denoiser verification.
  const denoisedEdit = {
    ...extended,
    chromaDenoise: 0.75,
    lumaDenoise: 0.3,
    denoiseDetail: 0.65,
    denoiseSize: 0.4,
  };
  assert.deepEqual(parseNegative(denoisedEdit), denoisedEdit);
  const denoisedReq = readingRequest(denoisedEdit, { border, dense: [1.1, 1.0, 0.9] });
  assert.equal(denoisedReq.chromaDenoise, 0.75);
  assert.equal(denoisedReq.lumaDenoise, 0.3);
  assert.equal(denoisedReq.denoiseDetail, 0.65);
  assert.equal(denoisedReq.denoiseSize, 0.4);

  // Consecutive octaves at 4000 px have zero skipped step=4 octave.
  const passes4k = denoisePasses(4000, 3000, 0.5, 0.75, 0.3, false);
  assert.deepEqual(passes4k.map((p) => p.step), [1, 2, 4, 8, 16]);
  assert.ok(denoiseHaloRadius(4000, 3000, 1.0, 0.5, 0, false) > denoiseHaloRadius(4000, 3000, 0.0, 0.5, 0, false));

  const w = 32, h = 32;
  const noisy = new Float32Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4;
      const baseD = x < 16 ? 0.35 : 1.05;
      const sign = ((x * 7 + y * 13) % 2 === 0 ? 1 : -1);
      const du = 0.08 * sign;
      const dv = -0.10 * ((x * 11 + y * 5) % 2 === 0 ? 1 : -1);
      const m = baseD - 0.28 * du - 0.16 * dv;
      const d = [m + du, m, m + dv];
      noisy[i] = border[0] * 10 ** -d[0];
      noisy[i + 1] = border[1] * 10 ** -d[1];
      noisy[i + 2] = border[2] * 10 ** -d[2];
      noisy[i + 3] = 1;
    }
  }
  const out = new Float32Array(noisy);
  denoiseLinearScan(out, w, h, { border, chroma: 0.85, luma: 0 });
  let uBefore = 0, uAfter = 0, n = 0;
  for (let y = 4; y < 28; y++) {
    for (let x = 4; x < 12; x++) {
      const i = (y * w + x) * 4;
      const db = [0, 1, 2].map((c) => -Math.log10(noisy[i + c] / border[c]));
      const da = [0, 1, 2].map((c) => -Math.log10(out[i + c] / border[c]));
      uBefore += Math.abs(db[0] - db[1]);
      uAfter += Math.abs(da[0] - da[1]);
      // Luminance density preserved!
      const yb = 0.28 * db[0] + 0.56 * db[1] + 0.16 * db[2];
      const ya = 0.28 * da[0] + 0.56 * da[1] + 0.16 * da[2];
      assert.ok(Math.abs(ya - yb) < 1e-4, `luma drifted: ${ya} vs ${yb}`);
      n++;
    }
  }
  assert.ok(uAfter < uBefore * 0.35, `chroma noise did not drop enough: ${uAfter / n} vs ${uBefore / n}`);

  // Halo-padded strip read (5-row strips) must be bit-identical to whole-frame read (ZERO seams!).
  const srcObj = {
    width: w,
    height: h,
    read(rx, ry, rw, rh) {
      const rect = new Float32Array(rw * rh * 4);
      for (let row = 0; row < rh; row++) {
        const off = ((ry + row) * w + rx) * 4;
        rect.set(noisy.subarray(off, off + rw * 4), row * rw * 4);
      }
      return rect;
    },
  };
  const opts = { border, chroma: 0.75, luma: 0.35, detail: 0.6, size: 0.55 };
  const wholeRead = readDenoisedRect(srcObj, 0, 0, w, h, opts);
  let maxStripDiff = 0;
  for (let sy = 0; sy < h; sy += 5) {
    const sh = Math.min(5, h - sy);
    const strip = readDenoisedRect(srcObj, 0, sy, w, sh, opts);
    for (let i = 0; i < strip.length; i++) {
      maxStripDiff = Math.max(maxStripDiff, Math.abs(strip[i] - wholeRead[sy * w * 4 + i]));
    }
  }
  assert.ok(maxStripDiff < 1e-6, `strip halo mismatch: ${maxStripDiff}`);

  // Monochrome denoise filters green channel only and leaves R/B untouched!
  const monoOut = new Float32Array(noisy);
  denoiseLinearScan(monoOut, w, h, { border, chroma: 0.9, luma: 0.65, isMonochrome: true });
  let rChanged = 0, bChanged = 0, gChanged = 0;
  for (let i = 0; i < w * h; i++) {
    const off = i * 4;
    if (monoOut[off] !== noisy[off]) rChanged++;
    if (monoOut[off + 2] !== noisy[off + 2]) bChanged++;
    if (Math.abs(monoOut[off + 1] - noisy[off + 1]) > 1e-6) gChanged++;
  }
  assert.equal(rChanged, 0, "mono denoise must not alter R channel");
  assert.equal(bChanged, 0, "mono denoise must not alter B channel");
  assert.ok(gChanged > w * h * 0.5, "mono denoise must smooth G channel");
});

test("dMin, dMax, and dGamma density window bounds validate, round-trip, and forward in readingRequest", () => {
  const parsed = parseNegative({ ...newNegative("white", 2), dMin: 0.08, dMax: 1.45, dGamma: 1.35 });
  assert.equal(parsed.dMin, 0.08);
  assert.equal(parsed.dMax, 1.45);
  assert.equal(parsed.dGamma, 1.35);

  const req = readingRequest(parsed, {
    border: [0.4, 0.2, 0.1],
    dense: [1.2, 1.3, 1.1],
  });
  assert.equal(req.dMin, 0.08);
  assert.equal(req.dMax, 1.45);
  assert.equal(req.dGamma, 1.35);

  const plainReq = readingRequest(
    parseNegative({ ...newNegative("white", 1), dMin: 0.05, dMax: 1.3, dGamma: 0.8 }),
    { border: [0.4, 0.2, 0.1], dense: [1.2, 1.3, 1.1] },
  );
  assert.equal(plainReq.dMin, 0.05);
  assert.equal(plainReq.dMax, 1.3);
  assert.equal(plainReq.dGamma, 0.8);

  const lifted = parseNegative({ ...newNegative("white", 2), dMin: -0.45, dMax: 0.15 });
  assert.equal(lifted.dMin, -0.45);
  assert.equal(lifted.dMax, 0.15);

  assert.throws(() => parseNegative({ ...newNegative("white", 2), dMin: -1.5 }));
  assert.throws(() => parseNegative({ ...newNegative("white", 2), dMin: 3.0 }));
  assert.throws(() => parseNegative({ ...newNegative("white", 2), dMax: 0.01 }));
  assert.throws(() => parseNegative({ ...newNegative("white", 2), dMax: 4.0 }));
  assert.throws(() => parseNegative({ ...newNegative("white", 2), dGamma: 0.2 }));
  assert.throws(() => parseNegative({ ...newNegative("white", 2), dGamma: 3.0 }));

  // Monotone cubic Tone Curves (`dCurve`, `dRedCurve`, `dGreenCurve`, `dBlueCurve`) validate,
  // round-trip, and forward in readingRequest.
  const sCurve = [
    [0, 0],
    [0.25, 0.18],
    [0.75, 0.82],
    [1, 1],
  ];
  const rCurve = [
    [0, 0.05],
    [0.5, 0.62],
    [1, 1],
  ];
  const curved = parseNegative({
    ...newNegative("white", 2),
    dCurve: sCurve,
    dRedCurve: rCurve,
    dGreenCurve: [[0, 0], [0.5, 0.45], [1, 1]],
    dBlueCurve: [[0, 0], [0.5, 0.55], [1, 0.95]],
  });
  assert.deepEqual(curved.dCurve, sCurve);
  assert.deepEqual(curved.dRedCurve, rCurve);
  const curvedReq = readingRequest(curved, {
    border: [0.4, 0.2, 0.1],
    dense: [1.2, 1.3, 1.1],
  });
  assert.deepEqual(curvedReq.dCurve, sCurve);
  assert.deepEqual(curvedReq.dRedCurve, rCurve);
  assert.deepEqual(curvedReq.dGreenCurve, [[0, 0], [0.5, 0.45], [1, 1]]);
  assert.deepEqual(curvedReq.dBlueCurve, [[0, 0], [0.5, 0.55], [1, 0.95]]);

  for (const bad of [
    { dCurve: [[0, 0]] }, // too few points
    { dCurve: [[0, 0], [0.5, 0.5], [0.4, 0.6], [1, 1]] }, // non-increasing x
    { dRedCurve: [[0, -0.1], [1, 1]] }, // out of [0, 1]
    { dBlueCurve: [[0, 0], [1.2, 1]] }, // out of [0, 1]
  ]) {
    assert.throws(() => parseNegative({ ...newNegative("white", 2), ...bad }), /Invalid negative reading/);
  }
});

test("untagged TIFF header inspection, encoding auto-detection, conversion, and parseNegative", () => {
  // Build minimal Classic TIFF header with BitsPerSample (tag 258), optional SampleFormat (339), optional ICC (34675).
  function makeTiffHeader({ bitDepth = 16, isFloat = false, hasICC = false, bigEndian = false }) {
    const entries = [
      { tag: 258, type: 3, count: 3, values: [bitDepth, bitDepth, bitDepth] },
      ...(isFloat ? [{ tag: 339, type: 3, count: 1, values: [3] }] : []),
      ...(hasICC ? [{ tag: 34675, type: 7, count: 16, values: new Array(16).fill(0) }] : []),
    ];
    const buf = new ArrayBuffer(256);
    const v = new DataView(buf);
    const le = !bigEndian;
    v.setUint8(0, le ? 73 : 77);
    v.setUint8(1, le ? 73 : 77);
    v.setUint16(2, 42, le);
    v.setUint32(4, 8, le);
    v.setUint16(8, entries.length, le);
    let dataOff = 8 + 2 + entries.length * 12 + 4;
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i];
      const pos = 10 + i * 12;
      v.setUint16(pos, e.tag, le);
      v.setUint16(pos + 2, e.type, le);
      v.setUint32(pos + 4, e.count, le);
      const byteSize = e.type === 3 ? e.count * 2 : e.count;
      if (byteSize <= 4) {
        if (e.type === 3) v.setUint16(pos + 8, e.values[0], le);
      } else {
        v.setUint32(pos + 8, dataOff, le);
        if (e.type === 3) {
          for (let j = 0; j < e.values.length; j++) v.setUint16(dataOff + j * 2, e.values[j], le);
        }
        dataOff += byteSize;
      }
    }
    return new Uint8Array(buf, 0, dataOff);
  }

  assert.deepEqual(inspectTiffEncoding(makeTiffHeader({ bitDepth: 8 })), {
    bitDepth: 8, isFloat: false, hasICC: false, misleadingLinearHDR: false, untagged: true,
  });
  assert.deepEqual(inspectTiffEncoding(makeTiffHeader({ bitDepth: 16, bigEndian: true })), {
    bitDepth: 16, isFloat: false, hasICC: false, misleadingLinearHDR: false, untagged: true,
  });
  assert.deepEqual(inspectTiffEncoding(makeTiffHeader({ bitDepth: 16, hasICC: true })), {
    bitDepth: 16, isFloat: false, hasICC: true, misleadingLinearHDR: false, untagged: false,
  });
  assert.deepEqual(inspectTiffEncoding(makeTiffHeader({ bitDepth: 32, isFloat: true })), {
    bitDepth: 32, isFloat: true, hasICC: false, misleadingLinearHDR: false, untagged: false,
  });

  // Misleading linear HDR TIFF (ColorPerfect MakeTiff `RAW-WB:` with ICC) detects & strips ICC cleanly.
  {
    const descStr = "RAW-WB: 0.44 1 0.60\0";
    const iccBytes = new Uint8Array(160);
    const entries = [
      { tag: 258, type: 3, count: 3, data: new Uint8Array([16, 0, 16, 0, 16, 0]) },
      { tag: 270, type: 2, count: descStr.length, data: new TextEncoder().encode(descStr) },
      { tag: 34675, type: 7, count: iccBytes.length, data: iccBytes },
    ];
    const buf = new ArrayBuffer(512);
    const v = new DataView(buf);
    v.setUint8(0, 73); v.setUint8(1, 73); v.setUint16(2, 42, true); v.setUint32(4, 8, true);
    v.setUint16(8, entries.length, true);
    let dataOff = 8 + 2 + entries.length * 12 + 4;
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i], pos = 10 + i * 12;
      v.setUint16(pos, e.tag, true); v.setUint16(pos + 2, e.type, true); v.setUint32(pos + 4, e.count, true);
      v.setUint32(pos + 8, dataOff, true);
      new Uint8Array(buf, dataOff, e.data.length).set(e.data);
      dataOff += e.data.length;
    }
    const raw = new Uint8Array(buf, 0, dataOff);
    const info = inspectTiffEncoding(raw);
    assert.equal(info.hasICC, true);
    assert.equal(info.misleadingLinearHDR, true);
    assert.equal(info.untagged, true);
    const stripped = stripTiffIccProfile(raw);
    const after = inspectTiffEncoding(stripped);
    assert.equal(after.hasICC, false);
    assert.equal(after.bitDepth, 16);
    assert.equal(after.untagged, true);
  }

  // Synthetic 64x64 C-41 scan: gamma-2.2 untagged 16-bit detects "srgb", linear 16-bit stays "linear".
  const srgbTo2020 = (r, g, b) => [
    0.627403896 * r + 0.329283038 * g + 0.043313066 * b,
    0.069097289 * r + 0.919540395 * g + 0.011362316 * b,
    0.016391439 * r + 0.088013308 * g + 0.895595253 * b,
  ];
  const linToSrgb = (c) => (c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055);
  const makeScan = (gamma22) => {
    const w = 64, h = 64;
    const pixels = new Float32Array(w * h * 4);
    const base = [0.35, 0.125, 0.07];
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) {
        const rebate = x < 6 || x >= w - 6 || y < 6 || y >= h - 6;
        const t = rebate ? 0 : (x - 6) / (w - 13);
        const atten = Math.pow(10, -t * 1.05);
        const rgb = base.map((b) => (gamma22 ? linToSrgb(b * atten) : b * atten));
        const rec = srgbTo2020(rgb[0], rgb[1], rgb[2]);
        const i = (y * w + x) * 4;
        pixels[i] = rec[0]; pixels[i + 1] = rec[1]; pixels[i + 2] = rec[2]; pixels[i + 3] = 1;
      }
    }
    return { pixels, w, h };
  };
  const g22 = makeScan(true);
  const lin = makeScan(false);
  assert.equal(detectUntaggedEncoding(g22.pixels, g22.w, g22.h, 8), "srgb");
  assert.equal(detectUntaggedEncoding(g22.pixels, g22.w, g22.h, 16), "srgb");
  assert.equal(detectUntaggedEncoding(lin.pixels, lin.w, lin.h, 16), "linear");

  // Bright clear-base γ2.2 TIFF (`R = 0.999`, `G = 0.70`, `B = 0.56`) still auto-detects as srgb,
  // while clipped pure-white frames (`R = G = B = 1.0`) stay linear.
  {
    const w = 64, h = 64;
    const pixels = new Float32Array(w * h * 4);
    const brightBase = [0.9994, 0.701, 0.566];
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) {
        const rebate = x < 6 || x >= w - 6 || y < 6 || y >= h - 6;
        const t = rebate ? 0 : (x - 6) / (w - 13);
        const atten = Math.pow(10, -t * 0.42);
        const rec = srgbTo2020(brightBase[0] * atten, brightBase[1] * atten, brightBase[2] * atten);
        const i = (y * w + x) * 4;
        pixels[i] = rec[0]; pixels[i + 1] = rec[1]; pixels[i + 2] = rec[2]; pixels[i + 3] = 1;
      }
    }
    assert.equal(detectUntaggedEncoding(pixels, w, h, 16), "srgb");
  }

  // Round-trip conversion: gamma-2.2 -> linear matches physical linear, and linear -> srgb recovers g22.
  const linearized = convertUntaggedScanEncoding(g22.pixels, true);
  for (let c = 0; c < 3; c++) assert.ok(Math.abs(linearized[c] - lin.pixels[c]) < 1e-4);
  const roundtrip = convertUntaggedScanEncoding(linearized, false);
  for (let c = 0; c < 3; c++) assert.ok(Math.abs(roundtrip[c] - g22.pixels[c]) < 1e-4);

  // parseNegative preserves linear/srgb, strips auto, and rejects invalid values.
  assert.equal(parseNegative({ ...newNegative("white", 2), scanEncoding: "srgb" }).scanEncoding, "srgb");
  assert.equal(parseNegative({ ...newNegative("white", 2), scanEncoding: "linear" }).scanEncoding, "linear");
  assert.equal(parseNegative({ ...newNegative("white", 2), scanEncoding: "auto" }).scanEncoding, undefined);
  assert.throws(() => parseNegative({ ...newNegative("white", 2), scanEncoding: "gamma18" }), /Invalid negative reading/);
});
