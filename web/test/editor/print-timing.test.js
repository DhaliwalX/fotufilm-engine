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

test("extractProfile preserves solved print timing fields and limited flag", () => {
  const res = extractProfile({
    screenCyan: -0.22,
    screenMagenta: 0,
    screenYellow: 0.35,
    printerExposure: null,
    limited: false,
  });
  assert.deepEqual(res, {
    profile: { screenCyan: -0.22, screenMagenta: 0, screenYellow: 0.35 },
    limited: false,
  });
});
