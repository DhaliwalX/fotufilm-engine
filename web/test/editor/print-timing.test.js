import test from "node:test";
import assert from "node:assert/strict";
import { BACKEND_METHODS } from "../../src/backend/contract.js";
import {
  extractProfile,
  regionPrintLuminances,
  samplePrintPatch,
  toLinearDisplayP3,
} from "../../src/backend/browser-print-timing.js";

test("backend contract exposes autoPrintExposure and balancePrintNeutral", () => {
  assert.ok(BACKEND_METHODS.includes("autoPrintExposure"));
  assert.ok(BACKEND_METHODS.includes("balancePrintNeutral"));
});

test("samplePrintPatch averages a grain-free linear Display P3 patch and respects printInset", () => {
  // 20x20 image with a 4px border and a uniform cool grey interior (sRGB 120, 140, 175).
  const width = 20, height = 20;
  const pixels = new Uint8ClampedArray(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const inside = x >= 4 && x < 16 && y >= 4 && y < 16;
      const i = (y * width + x) * 4;
      pixels[i] = inside ? 120 : 255;
      pixels[i + 1] = inside ? 140 : 255;
      pixels[i + 2] = inside ? 175 : 255;
      pixels[i + 3] = 255;
    }
  }
  const sample = samplePrintPatch(
    {
      printPixels: pixels,
      printWidth: width,
      printHeight: height,
      printInset: { left: 4, top: 4, width: 12, height: 12 },
      colorSpace: "srgb",
    },
    [0.5, 0.5],
  );
  assert.ok(sample);
  const expected = toLinearDisplayP3(120 / 255, 140 / 255, 175 / 255, "srgb");
  for (let c = 0; c < 3; c++) {
    assert.ok(Math.abs(sample[c] - expected[c]) < 1e-5);
  }
  // Out-of-bounds points return null.
  assert.equal(samplePrintPatch({ printPixels: pixels, printWidth: width, printHeight: height }, [-0.1, 0.5]), null);
});

test("regionPrintLuminances pools Display P3 luminance across the photograph", () => {
  const width = 16, height = 16;
  const pixels = new Uint8ClampedArray(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    pixels[i * 4] = 186;
    pixels[i * 4 + 1] = 186;
    pixels[i * 4 + 2] = 186;
    pixels[i * 4 + 3] = 255;
  }
  const lumas = regionPrintLuminances({
    printPixels: pixels,
    printWidth: width,
    printHeight: height,
    colorSpace: "display-p3",
  });
  assert.equal(lumas.length, 256);
  // sRGB/P3 186/255 ≈ 0.7294 -> linear ≈ 0.491
  assert.ok(Math.abs(lumas[0] - 0.491) < 0.01);
});

test("samplePrintPatch undoes framePlan.cropFraction on cropping Film Borders", () => {
  // Aperture covers x in [0.2, 0.8] (width 0.6) of the whole photograph; left half of aperture is
  // red (200, 60, 60) and right half is blue (60, 60, 200). Whole-photo x = 0.35 maps to aperture
  // x = (0.35 - 0.2) / 0.6 = 0.25 (left half = red).
  const width = 40, height = 20;
  const pixels = new Uint8ClampedArray(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      const left = x < width / 2;
      pixels[i] = left ? 200 : 60;
      pixels[i + 1] = 60;
      pixels[i + 2] = left ? 60 : 200;
      pixels[i + 3] = 255;
    }
  }
  const result = {
    printPixels: pixels,
    printWidth: width,
    printHeight: height,
    framePlan: { cropFraction: { x: 0.2, y: 0, width: 0.6, height: 1 } },
    colorSpace: "display-p3",
  };
  const leftSample = samplePrintPatch(result, [0.35, 0.5]);
  assert.ok(leftSample);
  assert.ok(leftSample[0] > leftSample[2] * 3, "Should sample left red half inside crop");
  // Point outside the cropped aperture returns null.
  assert.equal(samplePrintPatch(result, [0.1, 0.5]), null);
  // Zoomed viewport tile must never be sampled as whole-photograph coordinates.
  assert.equal(
    samplePrintPatch({ ...result, viewport: { width: 800, height: 400, region: { x: 0, y: 0, width: 40, height: 20 } } }, [0.5, 0.5]),
    null,
  );
  assert.deepEqual(
    regionPrintLuminances({ ...result, viewport: { width: 800, height: 400, region: { x: 0, y: 0, width: 40, height: 20 } } }),
    [],
  );
});

test("regionPrintLuminances uses log-domain pooling across each cell", () => {
  const width = 128, height = 128;
  const pixels = new Uint8ClampedArray(width * height * 4);
  // Checkerboard of sRGB 26 (~0.01 linear) and sRGB 255 (1.0 linear): geometric mean ≈ 0.10,
  // whereas arithmetic mean would be ≈ 0.505.
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      const v = (x + y) % 2 === 0 ? 26 : 255;
      pixels[i] = v;
      pixels[i + 1] = v;
      pixels[i + 2] = v;
      pixels[i + 3] = 255;
    }
  }
  const lumas = regionPrintLuminances({
    printPixels: pixels,
    printWidth: width,
    printHeight: height,
    colorSpace: "display-p3",
  });
  assert.equal(lumas.length, 4096);
  assert.ok(lumas[0] > 0.08 && lumas[0] < 0.13, `Expected geometric mean ~0.10, got ${lumas[0]}`);
});

test("extractProfile preserves solved print timing fields, printerLamp, and limited flag", () => {
  const res = extractProfile({
    screenCyan: -0.22,
    screenMagenta: 0,
    screenYellow: 0.35,
    printerLamp: 3200,
    printerExposure: null,
    limited: true,
  });
  assert.deepEqual(res, {
    profile: { screenCyan: -0.22, screenMagenta: 0, screenYellow: 0.35, printerLamp: 3200 },
    limited: true,
  });
  // Balance on Grey answers the print's own colour, whatever makes it.
  assert.deepEqual(
    extractProfile({ printCyan: -6, printMagenta: 0, printYellow: 12, limited: false }),
    { profile: { printCyan: -6, printMagenta: 0, printYellow: 12 }, limited: false },
  );
  // Auto Exposure answers the print's own exposure, whatever times the print.
  assert.deepEqual(extractProfile({ printExposure: 1.25, limited: false }), {
    profile: { printExposure: 1.25 },
    limited: false,
  });
});
