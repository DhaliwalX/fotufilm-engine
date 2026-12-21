import test from "node:test";
import assert from "node:assert/strict";
import {
  cameraHighlightRollOff,
  estimateCameraBrightnessEV,
  inverseCameraOOTF,
  stripBlackBordersRGBA,
} from "../../src/camera-brightness.js";
import { defaultEdit, parseEdit } from "../../src/editor-state.js";

function makeScene() {
  const out = new Float32Array(4096);
  for (let i = 0; i < 4096; i++) {
    out[i] = 0.003 * Math.pow(2, (((i * 2654435761) >>> 0) % 4096) / 4096 * 10);
  }
  return out;
}

function renderCamera(scene, stops, gamma = 1.3) {
  const m = 0.18;
  const k = (1 - m) / m;
  const out = new Float32Array(scene.length);
  for (let i = 0; i < scene.length; i++) {
    const raised = Math.max(scene[i] * Math.pow(2, stops), 1e-6);
    const p = Math.pow(raised / m, gamma);
    out[i] = p / (p + k);
  }
  return out;
}

test("inverseCameraOOTF anchors mid-grey 0.18 identically", () => {
  assert.ok(Math.abs(inverseCameraOOTF(0.18) - 0.18) < 1e-6);
});

test("estimateCameraBrightnessEV measures normal, negative, high-DRO, low-key and high-key scenes", () => {
  const scene = makeScene();
  for (const stops of [-0.55, 0.5, 0.88, 1.45, 2.1]) {
    const cam = renderCamera(scene, stops);
    const measured = estimateCameraBrightnessEV(scene, cam);
    assert.ok(measured != null, `expected measurement for ${stops}`);
    assert.ok(Math.abs(measured - stops) < 0.04, `got ${measured} for ${stops}`);
  }
  // Low-key scene
  const dark = scene.map((v) => v * 0.04);
  const darkMeasured = estimateCameraBrightnessEV(dark, renderCamera(dark, 0.9));
  assert.ok(darkMeasured != null && Math.abs(darkMeasured - 0.9) < 0.06);
  // High-key scene
  const bright = scene.map((v) => 0.14 + v * 0.6);
  const brightMeasured = estimateCameraBrightnessEV(bright, renderCamera(bright, 0.85));
  assert.ok(brightMeasured != null && Math.abs(brightMeasured - 0.85) < 0.06);
});

test("estimateCameraBrightnessEV distinguishes Linear DNG from converter linear preview", () => {
  const scene = makeScene().map((v) => Math.min(v * 0.2, 1));
  assert.equal(estimateCameraBrightnessEV(scene, scene, { isLinearDNG: true }), 0);
  assert.equal(estimateCameraBrightnessEV(scene, scene, { isLinearDNG: false }), null);
});

test("stripBlackBordersRGBA removes letterbox and pillarbox bars", () => {
  const w = 64, h = 64;
  const rgba = new Float32Array(w * h * 4);
  for (let y = 10; y < 54; y++) {
    for (let x = 8; x < 56; x++) {
      const p = (y * w + x) * 4;
      rgba[p] = 0.25; rgba[p + 1] = 0.25; rgba[p + 2] = 0.25; rgba[p + 3] = 1;
    }
  }
  const stripped = stripBlackBordersRGBA(rgba, w, h);
  assert.equal(stripped.width, 48);
  assert.equal(stripped.height, 44);
  assert.ok(Math.abs(stripped.rgba[0] - 0.25) < 1e-6);
});

test("cameraHighlightRollOff leaves <= 0.65 linear and smoothly rolls bright skies", () => {
  assert.deepEqual(cameraHighlightRollOff(0.18, 0.35, 0.64), [0.18, 0.35, 0.64]);
  const [r, g, b] = cameraHighlightRollOff(0.9, 1.25, 1.9);
  assert.ok(b < 1 && b > 0.85);
  assert.ok(b > g && g > r);
});

test("parseEdit applies smart Camera Brightness migration for legacy saved edits", () => {
  const fresh = defaultEdit("gold200");
  assert.equal(fresh.cameraBrightness, true);

  const untouchedLegacy = { ...fresh };
  delete untouchedLegacy.cameraBrightness;
  assert.equal(
    parseEdit(JSON.stringify({ version: 1, edit: untouchedLegacy }), ["gold200"]).cameraBrightness,
    true,
  );

  const editedLegacy = { ...fresh, params: { ...fresh.params, ev: 0.9 } };
  delete editedLegacy.cameraBrightness;
  assert.equal(
    parseEdit(JSON.stringify({ version: 1, edit: editedLegacy }), ["gold200"]).cameraBrightness,
    false,
  );
});

test("sampleRawImageLuminances averages cells to suppress checkerboard high-ISO noise", async () => {
  const { sampleRawImageLuminances } = await import("../../src/camera-brightness.js");
  const w = 128, h = 128;
  const data = new Uint16Array(w * h * 3);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const v = ((x + y) & 1) === 0 ? 3277 : 655; // alternating ~0.05 and ~0.01 -> true mean ~0.03
      const p = (y * w + x) * 3;
      data[p] = v; data[p + 1] = v; data[p + 2] = v;
    }
  }
  const lumas = sampleRawImageLuminances({ width: w, height: h, raw: { data, colors: 3, sceneScale: 1 } }, 16);
  const sorted = Float32Array.from(lumas).sort();
  const med = sorted[sorted.length >> 1];
  assert.ok(Math.abs(med - 0.03) < 0.002, `expected ~0.03, got ${med}`);
});
