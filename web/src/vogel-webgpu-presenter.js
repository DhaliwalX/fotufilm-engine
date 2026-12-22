// WebGPU HDR/EDR photo layer presenter for the browser editor.
// Mirrors macOS PhotoLayer.swift / EnginePresenter.swift: draws GPU-resident linear Display P3
// (rgba16float) and SDR (rgba8unorm) textures directly into per-layer WebGPU canvases with zero
// CPU pixel readback, negotiating the highest fidelity swapchain tier supported by the browser:
//
//   Tier 1 (Chrome 155+):       rgba16float + display-p3-linear + toneMapping: extended (zero OETF)
//   Tier 2 (Chrome 129+/Safari): rgba16float + display-p3        + toneMapping: extended (ext-sRGB OETF)
//   Tier 3 (Wide-gamut SDR):    preferredFormat + display-p3     + toneMapping: standard
//   Tier 4 (Fallback SDR):      preferredFormat + srgb           (exact linear Display P3 -> sRGB 3x3)
//
// Supports linear-light edited<->original compare blending (Space / press-hold), staged commits
// for flicker-free rotation/flip layout transitions, and per-layer bounded texture retention.

const PRESENT_WGSL = /* wgsl */ `
struct VSOut {
  @builtin(position) pos: vec4<f32>,
  @location(0) uv: vec2<f32>,
};

struct BlendParams {
  mixAmount: f32,
  editedIsLinear: u32,
  originalIsLinear: u32,
  canvasIsLinear: u32,
  applyP3ToSrgb: u32,
  clampSdr: u32,
  bypassEncode: u32,
  _pad: u32,
};

@group(0) @binding(0) var<uniform> params: BlendParams;
@group(0) @binding(1) var editedTex: texture_2d<f32>;
@group(0) @binding(2) var originalTex: texture_2d<f32>;
@group(0) @binding(3) var linSampler: sampler;

@vertex
fn vs_main(@builtin(vertex_index) idx: u32) -> VSOut {
  let x = f32((idx << 1u) & 2u);
  let y = f32(idx & 2u);
  var out: VSOut;
  out.pos = vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
  out.uv = vec2<f32>(x, y);
  return out;
}

fn srgb_to_linear_ch(c: f32) -> f32 {
  let a = abs(c);
  let dec = select(pow((a + 0.055) / 1.055, 2.4), a / 12.92, a <= 0.04045);
  return select(-dec, dec, c >= 0.0);
}

fn srgb_to_linear(v: vec3<f32>) -> vec3<f32> {
  return vec3<f32>(
    srgb_to_linear_ch(v.x),
    srgb_to_linear_ch(v.y),
    srgb_to_linear_ch(v.z),
  );
}

fn linear_to_ext_srgb_ch(c: f32) -> f32 {
  let a = abs(c);
  let enc = select(1.055 * pow(a, 1.0 / 2.4) - 0.055, 12.92 * a, a <= 0.0031308);
  return select(-enc, enc, c >= 0.0);
}

fn linear_to_ext_srgb(v: vec3<f32>) -> vec3<f32> {
  return vec3<f32>(
    linear_to_ext_srgb_ch(v.x),
    linear_to_ext_srgb_ch(v.y),
    linear_to_ext_srgb_ch(v.z),
  );
}

fn p3_to_srgb(p: vec3<f32>) -> vec3<f32> {
  return vec3<f32>(
    1.2249401 * p.x - 0.2249404 * p.y,
   -0.0420569 * p.x + 1.0420571 * p.y,
   -0.0196376 * p.x - 0.0786361 * p.y + 1.0982735 * p.z,
  );
}

@fragment
fn fs_main(in: VSOut) -> @location(0) vec4<f32> {
  let edDim = textureDimensions(editedTex);
  let coord = vec2<i32>(
    clamp(vec2<i32>(in.pos.xy), vec2<i32>(0), vec2<i32>(edDim) - vec2<i32>(1)),
  );
  let edRaw = textureLoad(editedTex, coord, 0);

  // Fast exact passthrough for already-encoded SDR / Cineon Log frames when not comparing.
  if (params.bypassEncode != 0u && params.mixAmount <= 0.0001) {
    return vec4<f32>(edRaw.rgb * edRaw.a, edRaw.a);
  }

  let edLin = select(srgb_to_linear(edRaw.rgb), edRaw.rgb, params.editedIsLinear != 0u);
  var rgb = edLin;
  var alpha = edRaw.a;

  if (params.mixAmount > 0.0001) {
    let orDim = textureDimensions(originalTex);
    var orRaw: vec4<f32>;
    if (orDim.x == edDim.x && orDim.y == edDim.y) {
      orRaw = textureLoad(originalTex, coord, 0);
    } else {
      orRaw = textureSampleLevel(originalTex, linSampler, in.uv, 0.0);
    }
    let orLin = select(srgb_to_linear(orRaw.rgb), orRaw.rgb, params.originalIsLinear != 0u);
    let m = clamp(params.mixAmount, 0.0, 1.0);
    rgb = mix(edLin, orLin, m);
    alpha = mix(edRaw.a, orRaw.a, m);
  }

  if (params.applyP3ToSrgb != 0u) {
    rgb = p3_to_srgb(rgb);
  }
  if (params.clampSdr != 0u) {
    rgb = clamp(rgb, vec3<f32>(0.0), vec3<f32>(1.0));
  } else {
    rgb = max(rgb, vec3<f32>(0.0));
  }

  if (params.canvasIsLinear == 0u) {
    rgb = linear_to_ext_srgb(rgb);
  }
  return vec4<f32>(rgb * alpha, alpha);
}
`;

// Optional GPU compute pass to clamp outer frame pixels (outside a scanned negative's exposed
// picture quad) strictly to <= 1.0 SDR while keeping interior highlights untouched.
const CLAMP_OUTER_QUAD_WGSL = /* wgsl */ `
struct QuadParams {
  width: u32,
  height: u32,
  _pad0: u32,
  _pad1: u32,
  v0: vec2<f32>,
  v1: vec2<f32>,
  v2: vec2<f32>,
  v3: vec2<f32>,
};

@group(0) @binding(0) var<uniform> q: QuadParams;
@group(0) @binding(1) var srcTex: texture_2d<f32>;
@group(0) @binding(2) var dstTex: texture_storage_2d<rgba16float, write>;

fn cross2(a: vec2<f32>, b: vec2<f32>, p: vec2<f32>) -> f32 {
  return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x);
}

@compute @workgroup_size(16, 16, 1)
fn main(@builtin(global_invocation_id) tid: vec3<u32>) {
  if (tid.x >= q.width || tid.y >= q.height) {
    return;
  }
  let px = textureLoad(srcTex, vec2<i32>(tid.xy), 0);
  let p = vec2<f32>(f32(tid.x) + 0.5, f32(tid.y) + 0.5);
  let c0 = cross2(q.v0, q.v1, p);
  let c1 = cross2(q.v1, q.v2, p);
  let c2 = cross2(q.v2, q.v3, p);
  let c3 = cross2(q.v3, q.v0, p);
  let insidePos = (c0 >= 0.0 && c1 >= 0.0 && c2 >= 0.0 && c3 >= 0.0);
  let insideNeg = (c0 <= 0.0 && c1 <= 0.0 && c2 <= 0.0 && c3 <= 0.0);
  if (insidePos || insideNeg) {
    textureStore(dstTex, vec2<i32>(tid.xy), px);
  } else {
    textureStore(dstTex, vec2<i32>(tid.xy), vec4<f32>(min(px.rgb, vec3<f32>(1.0)), px.a));
  }
}
`;

function scheduleFrame(cb) {
  if (typeof requestAnimationFrame === "function") {
    return { raf: true, id: requestAnimationFrame(cb) };
  }
  return { raf: false, id: setTimeout(() => cb(performance.now()), 16) };
}

function cancelScheduledFrame(handle) {
  if (!handle) return;
  if (handle.raf && typeof cancelAnimationFrame === "function") {
    cancelAnimationFrame(handle.id);
  } else {
    clearTimeout(handle.id);
  }
}

export class WebGpuPhotoPresenter {
  constructor(device) {
    this.device = device;
    this.preferredFormat =
      typeof navigator !== "undefined" && navigator.gpu?.getPreferredCanvasFormat
        ? navigator.gpu.getPreferredCanvasFormat()
        : "bgra8unorm";
    this.shaderModule = device.createShaderModule({
      label: "VogelPhotoPresenter",
      code: PRESENT_WGSL,
    });
    this.sampler = device.createSampler({
      label: "VogelPhotoPresenterSampler",
      magFilter: "linear",
      minFilter: "linear",
      addressModeU: "clamp-to-edge",
      addressModeV: "clamp-to-edge",
    });
    this.uniformBuf = device.createBuffer({
      label: "VogelPhotoPresenterUBO",
      size: 32,
      usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
    });
    this._uniformScratch = new ArrayBuffer(32);
    this._uniformF32 = new Float32Array(this._uniformScratch);
    this._uniformU32 = new Uint32Array(this._uniformScratch);

    this._pipelines = new Map();
    this._clampQuadPipe = null;
    this._clampQuadUbo = null;

    this._nextFrameId = 1;
    // frameId -> { id, layer, tex, view, width, height, format, isLinear, wantsExtended, colorSpace }
    this._frames = new Map();
    // layerName -> { canvas, ctx, token, config, editedId, originalId, stagedEditedId, stagedOriginalId }
    this._layers = new Map([
      ["preview", this._emptyLayer("preview")],
      ["detail", this._emptyLayer("detail")],
    ]);

    this._mix = 0;
    this._target = 0;
    this._speed = 0;
    this._pace = 0;
    this._animHandle = null;

    this.capabilities = this._probeCapabilities();
  }

  _emptyLayer(name) {
    return {
      name,
      canvas: null,
      ctx: null,
      token: 0,
      config: null,
      editedId: 0,
      originalId: 0,
      stagedEditedId: 0,
      stagedOriginalId: 0,
    };
  }

  _probeCapabilities() {
    const out = {
      canPresentOffscreen: false,
      supportsExtendedToneMapping: false,
      extendedColorSpace: null,
      supportsDisplayP3: false,
      preferredFormat: this.preferredFormat,
    };
    if (typeof OffscreenCanvas === "undefined") return out;
    let probeCanvas = null;
    let ctx = null;
    try {
      probeCanvas = new OffscreenCanvas(1, 1);
      ctx = probeCanvas.getContext("webgpu");
    } catch (_) {
      ctx = null;
    }
    if (!ctx) return out;
    out.canPresentOffscreen = true;

    const extCfg = this._configureContext(ctx, true);
    if (extCfg && extCfg.toneMappingMode === "extended" && extCfg.format === "rgba16float") {
      out.supportsExtendedToneMapping = true;
      out.extendedColorSpace = extCfg.colorSpace;
      out.supportsDisplayP3 =
        extCfg.colorSpace === "display-p3-linear" || extCfg.colorSpace === "display-p3";
    }
    if (!out.supportsDisplayP3) {
      const sdrCfg = this._configureContext(ctx, false);
      if (sdrCfg && sdrCfg.colorSpace === "display-p3") {
        out.supportsDisplayP3 = true;
      }
    }
    try {
      ctx.unconfigure?.();
    } catch (_) {}
    return out;
  }

  _pipelineFor(format) {
    let rec = this._pipelines.get(format);
    if (rec) return rec;
    const pso = this.device.createRenderPipeline({
      label: `VogelPhotoPresenter_${format}`,
      layout: "auto",
      vertex: { module: this.shaderModule, entryPoint: "vs_main" },
      fragment: {
        module: this.shaderModule,
        entryPoint: "fs_main",
        targets: [{ format }],
      },
      primitive: { topology: "triangle-list" },
    });
    rec = { pso, bgl0: pso.getBindGroupLayout(0) };
    this._pipelines.set(format, rec);
    return rec;
  }

  _tryConfigure(ctx, opts) {
    try {
      ctx.configure(opts);
      const actual = typeof ctx.getConfiguration === "function" ? ctx.getConfiguration() : null;
      const format = actual?.format || opts.format;
      const colorSpace = actual?.colorSpace || opts.colorSpace || "srgb";
      const toneMappingMode =
        actual?.toneMapping?.mode || opts.toneMapping?.mode || "standard";
      if (opts.format && format !== opts.format) return null;
      if (opts.colorSpace && colorSpace !== opts.colorSpace) return null;
      if (opts.toneMapping?.mode && toneMappingMode !== opts.toneMapping.mode) return null;
      return {
        format,
        colorSpace,
        toneMappingMode,
        requestedExtended: !!opts._requestedExtended,
        canvasIsLinear: colorSpace === "display-p3-linear" || colorSpace === "srgb-linear",
        applyP3ToSrgb: colorSpace === "srgb" || colorSpace === "srgb-linear",
      };
    } catch (_) {
      return null;
    }
  }

  _configureContext(ctx, wantsExtended) {
    const tag = (res) => (res ? { ...res, requestedExtended: !!wantsExtended } : null);
    if (wantsExtended) {
      // Tier 1: Chrome 155+ linear Display P3 extended float swapchain (zero OETF).
      const t1 = this._tryConfigure(ctx, {
        device: this.device,
        format: "rgba16float",
        colorSpace: "display-p3-linear",
        toneMapping: { mode: "extended" },
        alphaMode: "premultiplied",
      });
      if (t1) return tag(t1);

      // Tier 2: Chrome 129-154 & Safari 18+ Display P3 extended-sRGB float swapchain.
      const t2 = this._tryConfigure(ctx, {
        device: this.device,
        format: "rgba16float",
        colorSpace: "display-p3",
        toneMapping: { mode: "extended" },
        alphaMode: "premultiplied",
      });
      if (t2) return tag(t2);

      // Tier 2b: sRGB extended float swapchain.
      const t2b = this._tryConfigure(ctx, {
        device: this.device,
        format: "rgba16float",
        colorSpace: "srgb",
        toneMapping: { mode: "extended" },
        alphaMode: "premultiplied",
      });
      if (t2b) return tag(t2b);
    }

    // Tier 3: Wide-gamut SDR Display P3.
    const t3 =
      this._tryConfigure(ctx, {
        device: this.device,
        format: this.preferredFormat,
        colorSpace: "display-p3",
        toneMapping: { mode: "standard" },
        alphaMode: "premultiplied",
      }) ||
      this._tryConfigure(ctx, {
        device: this.device,
        format: this.preferredFormat,
        colorSpace: "display-p3",
        alphaMode: "premultiplied",
      });
    if (t3) return tag(t3);

    // Tier 4: Standard sRGB fallback.
    return tag(
      this._tryConfigure(ctx, {
        device: this.device,
        format: this.preferredFormat,
        colorSpace: "srgb",
        alphaMode: "premultiplied",
      }) ||
        this._tryConfigure(ctx, {
          device: this.device,
          format: "bgra8unorm",
          alphaMode: "premultiplied",
        }),
    );
  }

  attachCanvas(layerName, canvas, token = 0) {
    let layer = this._layers.get(layerName);
    if (!layer) {
      layer = this._emptyLayer(layerName);
      this._layers.set(layerName, layer);
    }
    const ctx = canvas ? canvas.getContext("webgpu") : null;
    if (!ctx) return false;
    layer.canvas = canvas;
    layer.ctx = ctx;
    layer.token = token;
    layer.config = null;

    // Immediately redraw any frame that arrived before Flutter mounted this platform view.
    if (layer.editedId) {
      this._redrawLayer(layer);
    } else {
      this._clearCanvas(layer);
    }
    return true;
  }

  detachCanvas(layerName, token = 0) {
    const layer = this._layers.get(layerName);
    if (!layer) return;
    if (token && layer.token && layer.token !== token) return;
    try {
      layer.ctx?.unconfigure?.();
    } catch (_) {}
    layer.canvas = null;
    layer.ctx = null;
    layer.config = null;
    layer.token = 0;
  }

  /// Copies a GPU texture (e.g., Vogel's hdr_composite_surface or out_surface) into an owned
  /// frame texture with zero CPU readback. Returns the new frameId.
  captureTexture({
    layer,
    tex,
    width,
    height,
    format = "rgba16float",
    isLinear = true,
    wantsExtended = false,
    colorSpace = "display-p3",
    bypassEncode = false,
    clampOuterQuad = null,
  }) {
    const id = this._nextFrameId++;
    const needsClamp = Array.isArray(clampOuterQuad) && clampOuterQuad.length === 8 && format === "rgba16float";
    const usage =
      GPUTextureUsage.TEXTURE_BINDING |
      GPUTextureUsage.COPY_DST |
      (needsClamp ? GPUTextureUsage.STORAGE_BINDING : 0);
    const owned = this.device.createTexture({
      label: `VogelPresentedFrame_${layer}_${id}`,
      size: [width, height, 1],
      format,
      usage,
    });
    const view = owned.createView();
    const enc = this.device.createCommandEncoder({ label: `VogelCapture_${id}` });
    if (needsClamp) {
      this._encodeClampOuterQuad(enc, tex, view, width, height, clampOuterQuad);
    } else {
      enc.copyTextureToTexture({ texture: tex }, { texture: owned }, [width, height, 1]);
    }
    this.device.queue.submit([enc.finish()]);
    this._frames.set(id, {
      id,
      layer,
      tex: owned,
      view,
      width,
      height,
      format,
      isLinear: !!isLinear,
      wantsExtended: !!wantsExtended,
      colorSpace,
      bypassEncode: !!bypassEncode,
    });
    this._pruneLayer(layer);
    return id;
  }

  /// Uploads RGBA8 pixels (e.g. framed print, selective composite, or original comparison) into
  /// a presented frame texture.
  uploadRgba8Frame({
    layer,
    rgba8,
    width,
    height,
    colorSpace = "display-p3",
    isLinear = false,
    bypassEncode = false,
  }) {
    const id = this._nextFrameId++;
    const owned = this.device.createTexture({
      label: `VogelPresentedRgba8_${layer}_${id}`,
      size: [width, height, 1],
      format: "rgba8unorm",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
    });
    const bytes =
      rgba8 instanceof Uint8Array
        ? rgba8
        : new Uint8Array(rgba8.buffer, rgba8.byteOffset, rgba8.byteLength);
    this.device.queue.writeTexture(
      { texture: owned },
      bytes,
      { bytesPerRow: width * 4, rowsPerImage: height },
      [width, height, 1],
    );
    this._frames.set(id, {
      id,
      layer,
      tex: owned,
      view: owned.createView(),
      width,
      height,
      format: "rgba8unorm",
      isLinear: !!isLinear,
      wantsExtended: false,
      colorSpace,
      bypassEncode: !!bypassEncode,
    });
    this._pruneLayer(layer);
    return id;
  }

  /// Clamps pixels outside `quad8` (4 `[x, y]` vertices in output pixels) strictly to <= 1.0 SDR
  /// directly on an `rgba16float` master texture so preview, overlays, and histogram all agree.
  clampTextureOuterQuadInPlace(tex, width, height, quad8) {
    if (!tex || !Array.isArray(quad8) || quad8.length !== 8 || width <= 0 || height <= 0) return;
    const tmp = this.device.createTexture({
      label: "VogelClampOuterQuadTmp",
      size: [width, height, 1],
      format: "rgba16float",
      usage: GPUTextureUsage.STORAGE_BINDING | GPUTextureUsage.COPY_SRC,
    });
    const enc = this.device.createCommandEncoder({ label: "VogelClampOuterQuadInPlace" });
    this._encodeClampOuterQuad(enc, tex, tmp.createView(), width, height, quad8);
    enc.copyTextureToTexture({ texture: tmp }, { texture: tex }, [width, height, 1]);
    this.device.queue.submit([enc.finish()]);
    this.device.queue
      .onSubmittedWorkDone()
      .then(() => tmp.destroy())
      .catch(() => {
        try {
          tmp.destroy();
        } catch (_) {}
      });
  }

  _encodeClampOuterQuad(enc, srcTex, dstView, width, height, quad8) {
    if (!this._clampQuadPipe) {
      const mod = this.device.createShaderModule({
        label: "VogelClampOuterQuad",
        code: CLAMP_OUTER_QUAD_WGSL,
      });
      const pso = this.device.createComputePipeline({
        label: "VogelClampOuterQuadPSO",
        layout: "auto",
        compute: { module: mod, entryPoint: "main" },
      });
      this._clampQuadPipe = { pso, bgl0: pso.getBindGroupLayout(0) };
      this._clampQuadUbo = this.device.createBuffer({
        label: "VogelClampOuterQuadUBO",
        size: 48,
        usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
      });
    }
    const buf = new ArrayBuffer(48);
    const u32 = new Uint32Array(buf);
    const f32 = new Float32Array(buf);
    u32[0] = width;
    u32[1] = height;
    u32[2] = 0;
    u32[3] = 0;
    for (let i = 0; i < 8; i++) f32[4 + i] = quad8[i];
    this.device.queue.writeBuffer(this._clampQuadUbo, 0, buf);
    const bg = this.device.createBindGroup({
      layout: this._clampQuadPipe.bgl0,
      entries: [
        { binding: 0, resource: { buffer: this._clampQuadUbo } },
        { binding: 1, resource: srcTex.createView() },
        { binding: 2, resource: dstView },
      ],
    });
    const pass = enc.beginComputePass();
    pass.setPipeline(this._clampQuadPipe.pso);
    pass.setBindGroup(0, bg);
    pass.dispatchWorkgroups(Math.ceil(width / 16), Math.ceil(height / 16), 1);
    pass.end();
  }

  /// Shows `frameId` (and optional matching `originalId`) on its layer immediately.
  show(frameId, originalId = 0) {
    const frame = this._frames.get(frameId);
    if (!frame) return null;
    const baseLayer = frame.layer.endsWith(".original")
      ? frame.layer.slice(0, -".original".length)
      : frame.layer;
    let layer = this._layers.get(baseLayer);
    if (!layer) {
      layer = this._emptyLayer(baseLayer);
      this._layers.set(baseLayer, layer);
    }
    if (frame.layer.endsWith(".original")) {
      layer.originalId = frameId;
    } else {
      layer.editedId = frameId;
      if (originalId) layer.originalId = originalId;
      layer.stagedEditedId = 0;
      layer.stagedOriginalId = 0;
    }
    this._redrawLayer(layer);
    this._pruneLayer(baseLayer);
    this._pruneLayer(`${baseLayer}.original`);
    return { width: frame.width, height: frame.height };
  }

  /// Stages a frame until Flutter commits the matching layout transform via `commitStaged`.
  stage(frameId, originalId = 0) {
    const frame = this._frames.get(frameId);
    if (!frame) return null;
    const baseLayer = frame.layer.endsWith(".original")
      ? frame.layer.slice(0, -".original".length)
      : frame.layer;
    let layer = this._layers.get(baseLayer);
    if (!layer) {
      layer = this._emptyLayer(baseLayer);
      this._layers.set(baseLayer, layer);
    }
    layer.stagedEditedId = frameId;
    if (originalId) layer.stagedOriginalId = originalId;
    return { width: frame.width, height: frame.height };
  }

  commitStaged(layerName, frameId) {
    const layer = this._layers.get(layerName);
    if (!layer) return false;
    const targetId = frameId || layer.stagedEditedId;
    if (!targetId || !this._frames.has(targetId)) return false;
    layer.editedId = targetId;
    if (layer.stagedOriginalId) layer.originalId = layer.stagedOriginalId;
    layer.stagedEditedId = 0;
    layer.stagedOriginalId = 0;
    this._redrawLayer(layer);
    this._pruneLayer(layerName);
    this._pruneLayer(`${layerName}.original`);
    return true;
  }

  clear(layerName) {
    const baseLayer = layerName.endsWith(".original")
      ? layerName.slice(0, -".original".length)
      : layerName;
    const layer = this._layers.get(baseLayer);
    if (!layer) return;
    if (layerName.endsWith(".original")) {
      layer.originalId = 0;
      layer.stagedOriginalId = 0;
      this._redrawLayer(layer);
    } else {
      layer.editedId = 0;
      layer.originalId = 0;
      layer.stagedEditedId = 0;
      layer.stagedOriginalId = 0;
      this._clearCanvas(layer);
    }
    this._pruneLayer(baseLayer);
    this._pruneLayer(`${baseLayer}.original`);
  }

  /// Springs the blend over, critically damped as Flutter's own spring of this period; at once for none.
  setComparing(comparing, periodMs = 0) {
    this._target = comparing ? 1 : 0;
    if (!(periodMs > 0) || (!this._animHandle && this._mix === this._target)) {
      if (this._animHandle) cancelScheduledFrame(this._animHandle);
      this._animHandle = null;
      this._speed = 0;
      this._mix = this._target;
      this._redrawAll();
      return;
    }
    this._pace = (2 * Math.PI * 1000) / periodMs;
    // One already on its way keeps its speed.
    if (this._animHandle) return;
    let last = performance.now();
    const tick = (now) => {
      now ??= performance.now();
      const seconds = Math.min(Math.max(now - last, 0) / 1000, 0.05);
      last = now;
      const pace = this._pace;
      const away = this._mix - this._target;
      const pull = this._speed + pace * away;
      const decay = Math.exp(-pace * seconds);
      this._speed = (this._speed - pace * pull * seconds) * decay;
      const next = this._target + (away + pull * seconds) * decay;
      const settled = Math.abs(next - this._target) < 1e-3 && Math.abs(this._speed) < 1e-2;
      if (settled) this._speed = 0;
      this._mix = settled ? this._target : Math.min(Math.max(next, 0), 1);
      this._animHandle = settled ? null : scheduleFrame(tick);
      this._redrawAll();
    };
    this._animHandle = scheduleFrame(tick);
  }

  _redrawAll() {
    for (const layer of this._layers.values()) {
      if (layer.editedId) this._redrawLayer(layer);
    }
  }

  _clearCanvas(layer) {
    if (!layer.ctx || !layer.canvas) return;
    if (!layer.config) {
      layer.config = this._configureContext(layer.ctx, false);
    }
    if (!layer.config) return;
    try {
      const view = layer.ctx.getCurrentTexture().createView();
      const enc = this.device.createCommandEncoder({ label: `VogelClear_${layer.name}` });
      const pass = enc.beginRenderPass({
        colorAttachments: [
          {
            view,
            loadOp: "clear",
            storeOp: "store",
            clearValue: { r: 0, g: 0, b: 0, a: 0 },
          },
        ],
      });
      pass.end();
      this.device.queue.submit([enc.finish()]);
    } catch (_) {}
  }

  _redrawLayer(layer) {
    if (!layer.ctx || !layer.canvas) return false;
    const edited = this._frames.get(layer.editedId);
    if (!edited) {
      this._clearCanvas(layer);
      return false;
    }
    const original = layer.originalId ? this._frames.get(layer.originalId) : null;
    const wantsExtended = !!edited.wantsExtended && this.capabilities.supportsExtendedToneMapping;

    const needResize = layer.canvas.width !== edited.width || layer.canvas.height !== edited.height;
    if (needResize) {
      layer.canvas.width = edited.width;
      layer.canvas.height = edited.height;
    }
    const needReconfig = !layer.config || layer.config.requestedExtended !== wantsExtended;
    if (needReconfig) {
      layer.config = this._configureContext(layer.ctx, wantsExtended);
    }
    if (!layer.config) return false;

    const cfg = layer.config;
    const effectiveMix = original ? Math.min(Math.max(this._mix, 0), 1) : 0;
    const pipe = this._pipelineFor(cfg.format);

    // If the frame is already encoded in the canvas's own color space (e.g. sRGB fallback upload or
    // Cineon Log) and we are not comparing or doing P3->sRGB conversion, bypass OETF round-trip.
    const sameGamut =
      (edited.colorSpace === "srgb" && cfg.applyP3ToSrgb) ||
      (edited.colorSpace !== "srgb" && !cfg.applyP3ToSrgb);
    const applyP3ToSrgb = edited.colorSpace !== "srgb" && cfg.applyP3ToSrgb ? 1 : 0;
    const bypassEncode =
      (edited.bypassEncode || (!edited.isLinear && sameGamut && !cfg.canvasIsLinear)) &&
      effectiveMix <= 0.0001
        ? 1
        : 0;
    const clampSdr = cfg.toneMappingMode === "extended" ? 0 : 1;

    this._uniformF32[0] = effectiveMix;
    this._uniformU32[1] = edited.isLinear ? 1 : 0;
    this._uniformU32[2] = original?.isLinear ? 1 : 0;
    this._uniformU32[3] = cfg.canvasIsLinear ? 1 : 0;
    this._uniformU32[4] = applyP3ToSrgb;
    this._uniformU32[5] = clampSdr;
    this._uniformU32[6] = bypassEncode;
    this._uniformU32[7] = 0;
    this.device.queue.writeBuffer(this.uniformBuf, 0, this._uniformScratch);

    try {
      const targetTex = layer.ctx.getCurrentTexture();
      const bg = this.device.createBindGroup({
        layout: pipe.bgl0,
        entries: [
          { binding: 0, resource: { buffer: this.uniformBuf } },
          { binding: 1, resource: edited.view },
          { binding: 2, resource: (original || edited).view },
          { binding: 3, resource: this.sampler },
        ],
      });
      const enc = this.device.createCommandEncoder({ label: `VogelPresent_${layer.name}` });
      const pass = enc.beginRenderPass({
        colorAttachments: [
          {
            view: targetTex.createView(),
            loadOp: "clear",
            storeOp: "store",
            clearValue: { r: 0, g: 0, b: 0, a: 0 },
          },
        ],
      });
      pass.setPipeline(pipe.pso);
      pass.setBindGroup(0, bg);
      pass.draw(3);
      pass.end();
      this.device.queue.submit([enc.finish()]);
      return true;
    } catch (err) {
      // Force reconfigure on next draw if context texture was invalidated.
      layer.config = null;
      console.warn(`WebGpuPhotoPresenter draw failed (${layer.name}):`, err);
      return false;
    }
  }

  _pruneLayer(layerName) {
    const baseLayer = layerName.endsWith(".original")
      ? layerName.slice(0, -".original".length)
      : layerName;
    const layer = this._layers.get(baseLayer);
    const keep = new Set();
    if (layer) {
      if (layer.editedId) keep.add(layer.editedId);
      if (layer.originalId) keep.add(layer.originalId);
      if (layer.stagedEditedId) keep.add(layer.stagedEditedId);
      if (layer.stagedOriginalId) keep.add(layer.stagedOriginalId);
    }
    const matching = [];
    for (const f of this._frames.values()) {
      if (f.layer === layerName) matching.push(f);
    }
    matching.sort((a, b) => b.id - a.id);
    for (let i = 0; i < matching.length; i++) {
      const f = matching[i];
      if (i < 2 || keep.has(f.id)) continue;
      f.tex.destroy();
      this._frames.delete(f.id);
    }
  }

  describe() {
    const layers = {};
    for (const [name, layer] of this._layers.entries()) {
      const edited = layer.editedId ? this._frames.get(layer.editedId) : null;
      layers[name] = {
        attached: !!layer.ctx,
        editedId: layer.editedId,
        originalId: layer.originalId,
        width: layer.canvas?.width ?? 0,
        height: layer.canvas?.height ?? 0,
        format: layer.config?.format ?? null,
        colorSpace: layer.config?.colorSpace ?? null,
        toneMapping: layer.config?.toneMappingMode ?? null,
        edr: layer.config?.toneMappingMode === "extended",
        editedIsLinear: edited?.isLinear ?? false,
        wantsExtended: edited?.wantsExtended ?? false,
        mix: this._mix,
      };
    }
    return {
      capabilities: this.capabilities,
      frameCount: this._frames.size,
      layers,
    };
  }

  dispose() {
    if (this._animHandle) {
      cancelScheduledFrame(this._animHandle);
      this._animHandle = null;
    }
    for (const layer of this._layers.values()) {
      try {
        layer.ctx?.unconfigure?.();
      } catch (_) {}
      layer.canvas = null;
      layer.ctx = null;
      layer.config = null;
    }
    for (const f of this._frames.values()) {
      try {
        f.tex.destroy();
      } catch (_) {}
    }
    this._frames.clear();
    try {
      this.uniformBuf?.destroy();
      this._clampQuadUbo?.destroy();
    } catch (_) {}
  }
}
