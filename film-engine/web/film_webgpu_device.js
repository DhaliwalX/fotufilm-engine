// FilmCompute WebGPU Backend (100% Core Baseline, requiredFeatures: [])
// Complete JS/WebGPU implementation mirroring C++ `film::compute::IGpuDevice` + high-level `WebGpuFilmPipeline`:
//   - Handle-tracked 2D/3D textures & buffers with exact VRAM accounting (allocated + peak texture & buffer bytes)
//   - Canonical Slang binding order: buffers[0..B-1], textures[B..B+T-1], samplers[B+T..B+T+S-1]
//   - Full command recording (`submitAndWait`), compute/render passes, clearBuffer, copyBufferToTexture3D,
//     uploadTexture2D / readbackTexture2D / readbackBuffer
//   - Production `WebGpuFilmPipeline` running full spatial FilmSimulator (MTF, Halation, DIR, Grain),
//     GPU FilmStatsReduceU16, DirectView, DigitalOutput, OutputEffects, DisplayPackFrag, LensPreGate, PrintFinishing.

const PIXEL_FORMAT_BYTES = {
  rgba8unorm: 4,
  bgra8unorm: 4,
  rgb10a2unorm: 4,
  r32float: 4,
  rgba16uint: 8,
  rgba16float: 8,
  rgba32float: 16,
};

export class FilmWebGpuDevice {
  constructor(device, adapterInfo = "") {
    this.device = device;
    this.adapterInfo = adapterInfo;
    this.modules = new Map();
    this.computePipelines = new Map();
    this.renderPipelines = new Map();
    this.textures = new Map();
    this.buffers = new Map();
    this.nextId = 1;
    this.allocatedTexBytes = 0;
    this.allocatedBufBytes = 0;
    this.peakVramBytes = 0;
  }

  static async create() {
    if (typeof navigator === "undefined" || !navigator.gpu) {
      throw new Error("WebGPU navigator.gpu unavailable");
    }
    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) {
      throw new Error("No WebGPU adapter available");
    }
    const device = await adapter.requestDevice({ requiredFeatures: [] });
    const info = adapter.info ? `${adapter.info.vendor || ""} ${adapter.info.architecture || ""}`.trim() : "WebGPU";
    return new FilmWebGpuDevice(device, info);
  }

  backendKind() { return "WebGPU"; }
  deviceName() { return this.adapterInfo; }
  allocatedTextureBytes() { return this.allocatedTexBytes; }
  allocatedBufferBytes() { return this.allocatedBufBytes; }
  peakTextureBytes() { return this.peakVramBytes; }
  resetPeakTextureBytes() { this.peakVramBytes = this.allocatedTexBytes + this.allocatedBufBytes; }

  createTexture({ width, height, depth = 1, format, dim = "2d", usage, label = "tex" }) {
    if (!width || !height || !depth) throw new Error("Invalid texture dimensions");
    if (dim === "2d" && (width > 16384 || height > 16384)) throw new Error("2D texture exceeds 16384 limit");
    if (dim === "3d" && (width > 2048 || height > 2048 || depth > 2048)) throw new Error("3D texture exceeds 2048 limit");
    const tex = this.device.createTexture({
      label,
      dimension: dim,
      size: [width, height, depth],
      format,
      usage,
    });
    const bpp = PIXEL_FORMAT_BYTES[format] || 4;
    const bytes = width * height * depth * bpp;
    const id = this.nextId++;
    this.textures.set(id, { tex, width, height, depth, format, dim, bytes });
    this.allocatedTexBytes += bytes;
    this.peakVramBytes = Math.max(this.peakVramBytes, this.allocatedTexBytes + this.allocatedBufBytes);
    return { id, tex, width, height, depth, format, dim };
  }

  destroyTexture(handle) {
    if (!handle) return;
    const rec = this.textures.get(handle.id);
    if (!rec) return;
    rec.tex.destroy();
    this.allocatedTexBytes = Math.max(0, this.allocatedTexBytes - rec.bytes);
    this.textures.delete(handle.id);
  }

  textureDesc(handle) {
    const rec = handle ? this.textures.get(handle.id) : null;
    return rec ? { width: rec.width, height: rec.height, depth: rec.depth, format: rec.format, dim: rec.dim }
               : { width: 0, height: 0, depth: 0, format: "", dim: "2d" };
  }

  createBuffer({ size, usage, label = "buf" }) {
    const alignedSize = Math.max(Math.ceil(size / 4) * 4, 16);
    const buf = this.device.createBuffer({ label, size: alignedSize, usage });
    const id = this.nextId++;
    this.buffers.set(id, { buf, bytes: alignedSize });
    this.allocatedBufBytes += alignedSize;
    this.peakVramBytes = Math.max(this.peakVramBytes, this.allocatedTexBytes + this.allocatedBufBytes);
    return { id, buf, size: alignedSize };
  }

  destroyBuffer(handle) {
    if (!handle) return;
    const rec = this.buffers.get(handle.id);
    if (!rec) return;
    rec.buf.destroy();
    this.allocatedBufBytes = Math.max(0, this.allocatedBufBytes - rec.bytes);
    this.buffers.delete(handle.id);
  }

  createBufferFromBytes(bytes, usage, label = "buf") {
    const h = this.createBuffer({ size: bytes.byteLength, usage: usage | GPUBufferUsage.COPY_DST, label });
    this.device.queue.writeBuffer(h.buf, 0, bytes);
    return h;
  }

  uploadBuffer(handle, bytes, offset = 0) {
    const raw = handle.buf || handle;
    this.device.queue.writeBuffer(raw, offset, bytes);
  }

  uploadTexture2D(handle, data, bytesPerRow) {
    const rec = this.textures.get(handle.id);
    if (!rec) throw new Error("Invalid texture handle in uploadTexture2D");
    this.device.queue.writeTexture(
      { texture: rec.tex },
      data,
      { bytesPerRow, rowsPerImage: rec.height },
      [rec.width, rec.height, 1]
    );
  }

  uploadTexture3D(handle, data, bytesPerRow, rowsPerImage) {
    const rec = this.textures.get(handle.id);
    if (!rec) throw new Error("Invalid texture handle in uploadTexture3D");
    this.device.queue.writeTexture(
      { texture: rec.tex },
      data,
      { bytesPerRow, rowsPerImage },
      [rec.width, rec.height, rec.depth]
    );
  }

  async loadModule(stem, wgslCode) {
    const mod = this.device.createShaderModule({ label: stem, code: wgslCode });
    const info = await mod.getCompilationInfo();
    const errors = info.messages.filter((m) => m.type === "error");
    if (errors.length > 0) {
      throw new Error(`WGSL error in ${stem}: ${errors.map((e) => `L${e.lineNum}: ${e.message}`).join("; ")}`);
    }
    this.modules.set(stem, mod);
    return mod;
  }

  async createComputePipeline(stem, entryPoint) {
    const mod = this.modules.get(stem);
    if (!mod) throw new Error(`Missing WGSL module ${stem}`);
    const pso = await this.device.createComputePipelineAsync({
      label: `${stem}::${entryPoint}`,
      layout: "auto",
      compute: { module: mod, entryPoint },
    });
    this.computePipelines.set(stem, pso);
    return pso;
  }

  async createFullscreenRenderPipeline(vsStem, vsEntry, fsStem, fsEntry, targetFormat) {
    const vmod = this.modules.get(vsStem);
    const fmod = this.modules.get(fsStem);
    if (!vmod || !fmod) throw new Error(`Missing vertex/fragment module ${vsStem}/${fsStem}`);
    const key = `${fsStem}::${targetFormat}`;
    const pso = await this.device.createRenderPipelineAsync({
      label: key,
      layout: "auto",
      vertex: { module: vmod, entryPoint: vsEntry },
      fragment: { module: fmod, entryPoint: fsEntry, targets: [{ format: targetFormat }] },
      primitive: { topology: "triangle-list" },
    });
    this.renderPipelines.set(key, pso);
    return pso;
  }

  createCanonicalBindGroup(pipeline, { buffers = [], textures = [], samplers = [] }) {
    const entries = [];
    let binding = 0;
    for (const b of buffers) {
      entries.push({ binding: binding++, resource: { buffer: b.buf || b } });
    }
    for (const t of textures) {
      const raw = t.tex || t;
      entries.push({ binding: binding++, resource: raw.createView ? raw.createView() : raw });
    }
    for (const s of samplers) {
      entries.push({ binding: binding++, resource: s });
    }
    return this.device.createBindGroup({
      layout: pipeline.getBindGroupLayout(0),
      entries,
    });
  }

  dispatchCompute(encoder, stem, bindings, gridW, gridH, gridD = 1, tgW = 16, tgH = 16, tgD = 1) {
    const pso = this.computePipelines.get(stem);
    if (!pso) throw new Error(`Missing compute pipeline ${stem}`);
    const bg = this.createCanonicalBindGroup(pso, bindings);
    const pass = encoder.beginComputePass();
    pass.setPipeline(pso);
    pass.setBindGroup(0, bg);
    pass.dispatchWorkgroups(Math.ceil(gridW / tgW), Math.ceil(gridH / tgH), Math.ceil(gridD / tgD));
    pass.end();
  }

  drawFullscreenFragment(encoder, fsStem, targetTex, targetFormat, bindings) {
    const pso = this.renderPipelines.get(`${fsStem}::${targetFormat}`);
    if (!pso) throw new Error(`Missing render pipeline ${fsStem}::${targetFormat}`);
    const bg = this.createCanonicalBindGroup(pso, bindings);
    const rawTex = targetTex.tex || targetTex;
    const pass = encoder.beginRenderPass({
      colorAttachments: [
        {
          view: rawTex.createView(),
          loadOp: "clear",
          storeOp: "store",
          clearValue: { r: 0, g: 0, b: 0, a: 1 },
        },
      ],
    });
    pass.setPipeline(pso);
    pass.setBindGroup(0, bg);
    pass.draw(3);
    pass.end();
  }

  async submitAndWait(recordFn) {
    const enc = this.device.createCommandEncoder();
    recordFn(enc);
    this.device.queue.submit([enc.finish()]);
    await this.device.queue.onSubmittedWorkDone();
  }

  async readbackBuffer(handle, byteLength) {
    const rawBuf = handle.buf || handle;
    const readBuf = this.device.createBuffer({
      size: byteLength,
      usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
    });
    const enc = this.device.createCommandEncoder();
    enc.copyBufferToBuffer(rawBuf, 0, readBuf, 0, byteLength);
    this.device.queue.submit([enc.finish()]);
    await readBuf.mapAsync(GPUMapMode.READ);
    const copy = new Uint8Array(readBuf.getMappedRange()).slice();
    readBuf.unmap();
    readBuf.destroy();
    return copy;
  }

  async readbackTexture2D(texHandle, width, height, bytesPerPixel) {
    const rawTex = texHandle.tex || texHandle;
    const unalignedBpr = width * bytesPerPixel;
    const alignedBpr = Math.ceil(unalignedBpr / 256) * 256;
    const readBuf = this.device.createBuffer({
      size: alignedBpr * height,
      usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
    });
    const enc = this.device.createCommandEncoder();
    enc.copyTextureToBuffer(
      { texture: rawTex },
      { buffer: readBuf, bytesPerRow: alignedBpr, rowsPerImage: height },
      { width, height, depthOrArrayLayers: 1 }
    );
    this.device.queue.submit([enc.finish()]);
    await readBuf.mapAsync(GPUMapMode.READ);
    const mapped = new Uint8Array(readBuf.getMappedRange());
    const out = new Uint8Array(unalignedBpr * height);
    for (let y = 0; y < height; y++) {
      out.set(mapped.subarray(y * alignedBpr, y * alignedBpr + unalignedBpr), y * unalignedBpr);
    }
    readBuf.unmap();
    readBuf.destroy();
    return out;
  }

  destroyAll() {
    for (const h of [...this.textures.values()]) h.tex.destroy();
    for (const h of [...this.buffers.values()]) h.buf.destroy();
    this.textures.clear();
    this.buffers.clear();
    this.allocatedTexBytes = 0;
    this.allocatedBufBytes = 0;
  }
}

// High-level WebGPU FilmPipeline executing full spatial FilmSimulator + FilmStats + Delivery + Finishing
export class WebGpuFilmPipeline {
  constructor(gpu) {
    this.gpu = gpu;
  }

  async runFullSpatialDirectView({
    sceneF32, width, height, texExpLut, texViewLut, bufHd,
    loghMin, loghMax, dMax, polarity = 0,
    enableMtf = true, enableHalo = true, enableDir = true, enableGrain = true,
    enableLens = false, enableEffects = false, enableFinishing = false,
  }) {
    const g = this.gpu;
    const texScene = g.createTexture({
      width, height, format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST, label: "WebScene",
    });
    g.uploadTexture2D(texScene, sceneF32, width * 16);

    const texLensOut = g.createTexture({
      width, height, format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebLensOut",
    });
    const texExp = g.createTexture({
      width, height, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebExp",
    });
    const texTmpA = g.createTexture({
      width, height, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebTmpA",
    });
    const texTmpB = g.createTexture({
      width, height, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebTmpB",
    });
    const haloW = Math.max(1, Math.ceil(width / 2));
    const haloH = Math.max(1, Math.ceil(height / 2));
    const texHaloA = g.createTexture({
      width: haloW, height: haloH, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebHaloA",
    });
    const texHaloB = g.createTexture({
      width: haloW, height: haloH, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebHaloB",
    });
    const texFxLin = enableEffects ? g.createTexture({
      width, height, format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebFxLin",
    }) : null;
    const texFxTmpA = enableEffects ? g.createTexture({
      width, height, format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebFxTmpA",
    }) : null;
    const texFxTmpB = enableEffects ? g.createTexture({
      width, height, format: "rgba32float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebFxTmpB",
    }) : null;
    const texDev = g.createTexture({
      width, height, format: "rgba16uint",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.STORAGE_BINDING, label: "WebDevU16",
    });
    const texStage = g.createTexture({
      width, height, format: "rgba8unorm",
      usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_SRC, label: "WebStage",
    });
    const texOut = g.createTexture({
      width, height, format: "rgba8unorm",
      usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC, label: "WebOut",
    });

    const bufsToDestroy = [];
    const mkUbo = (ab, label) => {
      const h = g.createBufferFromBytes(new Uint8Array(ab), GPUBufferUsage.UNIFORM, label);
      bufsToDestroy.push(h);
      return h;
    };

    // LensPreGateParamsGPU (96 B)
    const lensAb = new ArrayBuffer(96);
    const lu = new Uint32Array(lensAb), lf = new Float32Array(lensAb);
    lu[0] = width; lu[1] = height;
    lf[2] = enableLens ? 0.15 : 0.0; lf[3] = 0.0; lf[4] = enableLens ? 0.005 : 0.0; lf[5] = enableLens ? 0.5 : 0.0;
    lf[6] = width / Math.max(height, 1);
    lf.set([1, 0, 0, 0], 8); lf.set([0, 1, 0, 0], 12); lf.set([0, 0, 1, 0], 16); lf.set([0.18, 0.18, 0.18, 1], 20);
    const uboLens = mkUbo(lensAb, "LensUbo");

    // UpstreamExposeParamsGPU (192 B)
    const upAb = new ArrayBuffer(192);
    const upU = new Uint32Array(upAb), upF = new Float32Array(upAb);
    upU[0] = width; upU[1] = height; upU[2] = 97; upU[5] = width; upU[6] = height; upF[7] = 1.0; upU[8] = 1;
    upF[9] = 1.0; upF[10] = 1.0; upF[11] = 1.0; upF[13] = 1.0; upF[14] = 1.0;
    upF[20] = -1.0; // gate_geom.x < 0 disables camera gate
    upU[28] = 1;    // lut_albedo_slices (1 = 2D test table)
    upF[30] = 0.16; // lut_ceil_soft_band
    upF.set([0.2627002120, 0.6779980715, 0.0593017165, 0.0], 32);
    upF.set([1.0, 0.0, 0.0, 0.2627002120], 36);
    upF.set([0.0, 1.0, 0.0, 0.6779980715], 40);
    upF.set([0.0, 0.0, 1.0, 0.0593017165], 44);
    const uboUp = mkUbo(upAb, "UpUbo");

    const dsAb = new ArrayBuffer(16);
    new Uint32Array(dsAb).set([width, height, haloW, haloH]);
    const uboDs = mkUbo(dsAb, "DsUbo");

    const mkBlurUbo = (bw, bh, dx, dy, sig, rad, lbl) => {
      const ab = new ArrayBuffer(48);
      const u = new Uint32Array(ab), i = new Int32Array(ab), f = new Float32Array(ab);
      u[0] = bw; u[1] = bh; i[2] = dx; i[3] = dy; f.set([sig, sig, sig, 0], 4); i[8] = rad;
      return mkUbo(ab, lbl);
    };
    const uboMtfH  = mkBlurUbo(width, height, 1, 0, enableMtf ? 1.0 : 0.0, enableMtf ? 3 : 0, "MtfH");
    const uboMtfV  = mkBlurUbo(width, height, 0, 1, enableMtf ? 1.0 : 0.0, enableMtf ? 3 : 0, "MtfV");
    const uboHaloH = mkBlurUbo(haloW, haloH, 1, 0, enableHalo ? 2.0 : 0.0, enableHalo ? 6 : 0, "HaloH");
    const uboHaloV = mkBlurUbo(haloW, haloH, 0, 1, enableHalo ? 2.0 : 0.0, enableHalo ? 6 : 0, "HaloV");
    const uboDirH  = mkBlurUbo(width, height, 1, 0, enableDir ? 1.5 : 0.0, enableDir ? 5 : 0, "DirH");
    const uboDirV  = mkBlurUbo(width, height, 0, 1, enableDir ? 1.5 : 0.0, enableDir ? 5 : 0, "DirV");

    // DevelopPreDirParamsGPU (112 B)
    const pdAb = new ArrayBuffer(112);
    const pdU = new Uint32Array(pdAb), pdF = new Float32Array(pdAb);
    pdU[0] = width; pdU[1] = height; pdU[2] = width; pdU[3] = height;
    pdU[6] = haloW; pdU[7] = haloH; pdU[8] = 256; pdU[9] = polarity;
    pdF[10] = loghMin; pdF[11] = loghMax;
    pdF.set(enableHalo ? [0.0055, 0.00011, 0.0, 0] : [0, 0, 0, 0], 12);
    pdF.set([1 / Math.max(dMax[0], 1e-6), 1 / Math.max(dMax[1], 1e-6), 1 / Math.max(dMax[2], 1e-6), 0], 16);
    pdF.set([1, 1, 1, 0], 20);
    pdF.set([1, 1, 1, 0], 24);
    const uboPd = mkUbo(pdAb, "PreDirUbo");

    // DevelopFinalizeEmulsionU16ParamsGPU (288 B) + 1x1x16 dummy/test emulsion atlas & table
    const dfAb = new ArrayBuffer(288);
    const dfU = new Uint32Array(dfAb), dfF = new Float32Array(dfAb);
    dfU[0] = width; dfU[1] = height; dfU[2] = width; dfU[3] = height;
    dfU[8] = haloW; dfU[9] = haloH; dfU[10] = 256; dfU[11] = polarity;
    dfF[12] = loghMin; dfF[13] = loghMax; dfF[14] = 0.0; dfU[15] = 42;
    dfF.set(enableHalo ? [0.0055, 0.00011, 0.0, 0] : [0, 0, 0, 0], 16);
    dfF.set([1 / Math.max(dMax[0], 1e-6), 1 / Math.max(dMax[1], 1e-6), 1 / Math.max(dMax[2], 1e-6), 0], 20);
    dfF.set([1, 1, 1, 0], 24);
    if (enableDir) {
      dfF.set([0.08, -0.02, -0.02, 0], 28);
      dfF.set([-0.02, 0.08, -0.02, 0], 32);
      dfF.set([-0.02, -0.02, 0.08, 0], 36);
    }
    // Offset 176 B (float index 44): dir_gamma; 192 B (48): carrier_rect; 208 B (52): carrier_geom
    dfF.set([1, 1, 1, 0], 44);
    dfF.set([0, -1, 0, 1], 52);
    // Offset 224 B (float index 56): EmulsionGrainParamsGPU (64 B)
    dfF.set([dMax[0], dMax[1], dMax[2], enableGrain ? 1.0 : 0.0], 56);
    dfF.set([width / 24.89, height / 18.66, 1.0, 0.6], 60);
    dfF.set([1.0, 1.0, 1.0, 1.0], 64);
    dfU[68] = enableGrain ? 1 : 0; dfU[69] = 1; dfU[70] = 42; dfU[71] = 0;
    const uboFin = mkUbo(dfAb, "FinUbo");

    const grainTableF32 = new Float32Array(64 * 4);
    if (enableGrain) {
      for (let i = 0; i < 64; i++) {
        grainTableF32[i * 4 + 0] = 0.015;
        grainTableF32[i * 4 + 1] = 0.9;
        grainTableF32[i * 4 + 2] = 0.0;
      }
    }
    const bufGrainTable = g.createBufferFromBytes(new Uint8Array(grainTableF32.buffer), GPUBufferUsage.STORAGE, "GrainTable");
    bufsToDestroy.push(bufGrainTable);
    const texGrainAtlas = g.createTexture({
      dim: "3d", width: 1, height: 1, depth: 16, format: "rgba16float",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST, label: "GrainAtlas3D",
    });
    const grainSampler = g.device.createSampler({
      magFilter: "linear", minFilter: "linear",
      addressModeU: "repeat", addressModeV: "repeat", addressModeW: "clamp-to-edge",
    });

    // FilmStatsParamsGPU (32 B)
    const stAb = new ArrayBuffer(32);
    const stU = new Uint32Array(stAb), stF = new Float32Array(stAb);
    stU[0] = width; stU[1] = height; stU[2] = 0; stU[3] = 0; stU[4] = width; stU[5] = height;
    stF[6] = -0.34; stF[7] = 4.76;
    const uboSt = mkUbo(stAb, "StatsUbo");
    const histBytes = (4 * 256 + 1) * 4;
    const bufHist = g.createBufferFromBytes(new Uint8Array(histBytes), GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC, "StatsHist");
    bufsToDestroy.push(bufHist);

    // DirectViewParamsGPU (368 B: 64 B header + 48 B ViewingBPC + 192 B OutputGrade + 64 B DisplayParams)
    const dvAb = new ArrayBuffer(368);
    const dvU = new Uint32Array(dvAb), dvF = new Float32Array(dvAb);
    dvU[0] = width; dvU[1] = height; dvU[2] = 33; dvU[3] = 0;
    dvF.set([dMax[0], dMax[1], dMax[2], 0], 4);
    dvF.set([0, 0, 0, 0], 8);
    dvF.set([1.0, 0.0, 0.0, 0.0], 12);
    // DisplayParams starts at byte offset 304 (uint/float index 76)
    dvU[76] = 0; dvU[77] = 0; dvU[78] = 0; dvF[79] = 1.0;
    const uboDv = mkUbo(dvAb, "DvUbo");

    // 1x1 dummy gamut hull texture for legacy delivery bindings
    const texDummyHull = g.createTexture({ width: 1, height: 1, format: "rgba32float", usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST, label: "DummyHull1x1" });
    g.uploadTexture2D(texDummyHull, new Float32Array([0, 0.5, 0, 0]), 16);

    // Optional OutputEffects + DisplayPack + PrintFinishing
    const fxAb = new ArrayBuffer(64);
    const fxU = new Uint32Array(fxAb), fxF = new Float32Array(fxAb);
    fxU[0] = width; fxU[1] = height; fxU[2] = width; fxU[3] = height;
    fxF[8] = 0.4; fxF[9] = 0.2; fxF[10] = -0.3; fxF[11] = 0.5; fxF[12] = 0.5;
    const uboFx = mkUbo(fxAb, "FxUbo");

    // DisplayPackParamsGPU (80 B: 16 B header + 64 B DisplayParams)
    const dpAb = new ArrayBuffer(80);
    const dpU = new Uint32Array(dpAb), dpF = new Float32Array(dpAb);
    dpU[0] = width; dpU[1] = height; dpU[4] = 0; dpU[5] = 0; dpU[6] = 0; dpF[7] = 1.0;
    const uboDp = mkUbo(dpAb, "DpUbo");

    const finAb = new ArrayBuffer(64);
    const fnU = new Uint32Array(finAb), fnF = new Float32Array(finAb);
    fnU[0] = width; fnU[1] = height; fnF[2] = 0.05; fnF[3] = 1.5; fnF[4] = 0.02; fnF[5] = 0.004; fnU[6] = 7;
    fnF.set([0.96, 0.95, 0.92, 1.0], 8);
    fnU[12] = width; fnU[13] = height;
    const uboFinish = mkUbo(finAb, "FinishUbo");

    await g.submitAndWait((enc) => {
      let sceneSrc = texScene;
      if (enableLens) {
        g.dispatchCompute(enc, "lens_pre_gate", { buffers: [uboLens], textures: [texScene, texScene, texLensOut] }, width, height);
        sceneSrc = texLensOut;
      }
      g.dispatchCompute(enc, "upstream_expose", { buffers: [uboUp], textures: [sceneSrc, texExpLut, texExp] }, width, height);
      g.dispatchCompute(enc, "pyramid_downsample", { buffers: [uboDs], textures: [texExp, texHaloA] }, haloW, haloH);
      g.dispatchCompute(enc, "separable_blur_h16", { buffers: [uboHaloH], textures: [texHaloA, texHaloB] }, haloW, haloH, 1, 128, 1, 1);
      g.dispatchCompute(enc, "separable_blur_v16", { buffers: [uboHaloV], textures: [texHaloB, texHaloA] }, haloW, haloH, 1, 4, 64, 1);

      let mtfSrc = texExp;
      if (enableMtf) {
        g.dispatchCompute(enc, "separable_blur_h16", { buffers: [uboMtfH], textures: [texExp, texTmpA] }, width, height, 1, 128, 1, 1);
        g.dispatchCompute(enc, "separable_blur_v16", { buffers: [uboMtfV], textures: [texTmpA, texTmpB] }, width, height, 1, 4, 64, 1);
        mtfSrc = texTmpB;
      }

      g.dispatchCompute(enc, "develop_pre_dir", { buffers: [uboPd, bufHd], textures: [mtfSrc, texHaloA, texTmpA] }, width, height);
      let dirSrc = texTmpA;
      if (enableDir) {
        const scratch = (mtfSrc === texTmpB) ? texExp : texTmpB;
        g.dispatchCompute(enc, "separable_blur_h16", { buffers: [uboDirH], textures: [texTmpA, scratch] }, width, height, 1, 128, 1, 1);
        g.dispatchCompute(enc, "separable_blur_v16", { buffers: [uboDirV], textures: [scratch, texTmpA] }, width, height, 1, 4, 64, 1);
        dirSrc = texTmpA;
      }
      g.dispatchCompute(enc, "develop_finalize_emulsion_u16", {
        buffers: [uboFin, bufHd, bufGrainTable],
        textures: [mtfSrc, texHaloA, dirSrc, texGrainAtlas, texDev],
        samplers: [grainSampler],
      }, width, height, 1, 8, 8, 1);
      g.dispatchCompute(enc, "film_stats_reduce_u16", { buffers: [uboSt, bufHist], textures: [texDev] }, width, height);

      const deliverTarget = enableFinishing ? texStage : texOut;
      if (!enableEffects) {
        g.drawFullscreenFragment(enc, "fused_direct_view_frag", deliverTarget, "rgba8unorm", { buffers: [uboDv], textures: [texDev, texViewLut, texDummyHull] });
      } else {
        g.dispatchCompute(enc, "direct_view_to_linear", { buffers: [uboDv], textures: [texDev, texViewLut, texFxLin] }, width, height);
        g.dispatchCompute(enc, "separable_blur", { buffers: [uboMtfH], textures: [texFxLin, texFxTmpA] }, width, height);
        g.dispatchCompute(enc, "separable_blur", { buffers: [uboMtfV], textures: [texFxTmpA, texFxTmpB] }, width, height);
        g.dispatchCompute(enc, "output_effects", { buffers: [uboFx], textures: [texFxLin, texFxTmpB, texFxTmpA] }, width, height);
        g.drawFullscreenFragment(enc, "display_pack_frag", deliverTarget, "rgba8unorm", { buffers: [uboDp], textures: [texFxTmpA, texDummyHull] });
      }
      if (enableFinishing) {
        g.drawFullscreenFragment(enc, "print_finishing_frag", texOut, "rgba8unorm", { buffers: [uboFinish], textures: [texStage] });
      }
    });

    const outR8 = await g.readbackTexture2D(texOut, width, height, 4);
    const histRaw = new Uint32Array((await g.readbackBuffer(bufHist, histBytes)).buffer);
    const validPixels = histRaw[1024];

    for (const t of [texScene, texLensOut, texExp, texTmpA, texTmpB, texHaloA, texHaloB, texFxLin, texFxTmpA, texFxTmpB, texGrainAtlas, texDev, texStage, texOut, texDummyHull]) {
      if (t) g.destroyTexture(t);
    }
    for (const b of bufsToDestroy) g.destroyBuffer(b);
    return { outR8, validPixels, histRaw };
  }

  /**
   * Configures a WebGPU canvas context for true extended HDR (`rgba16float` + `toneMapping: { mode: 'extended' }`
   * + `display-p3`) when supported by the browser & display, gracefully falling back to SDR canvas format.
   */
  configureHdrCanvas(canvas, { preferHdr = true } = {}) {
    const context = canvas.getContext("webgpu");
    if (!context) throw new Error("Canvas webgpu context unavailable");
    const preferredSdr = (typeof navigator !== "undefined" && navigator.gpu?.getPreferredCanvasFormat)
      ? navigator.gpu.getPreferredCanvasFormat()
      : "bgra8unorm";
    if (preferHdr) {
      try {
        context.configure({
          device: this.gpu.device,
          format: "rgba16float",
          colorSpace: "display-p3",
          toneMapping: { mode: "extended" },
          alphaMode: "premultiplied",
        });
        return { context, format: "rgba16float", colorSpace: "display-p3", hdrExtended: true };
      } catch (_) {
        // Browser or display lacks WebGPU extended toneMapping; fall through cleanly to SDR.
      }
    }
    context.configure({
      device: this.gpu.device,
      format: preferredSdr,
      colorSpace: "display-p3",
      alphaMode: "premultiplied",
    });
    return { context, format: preferredSdr, colorSpace: "display-p3", hdrExtended: false };
  }

  /**
   * Dispatches `HdrHistogramReduce.slang` (`hdr_histogram_reduce`) on WebGPU to compute the
   * Lightroom-style 384-bin SDR+HDR float histogram and clipping counters directly on the GPU.
   */
  async computeHdrHistogram(texLinearP3, width, height, {
    targetHeadroomStops = 3.0,
    displayHeadroomStops = 0.0,
    hdrActive = true,
    gamut = 0, // 0 = Display P3, 1 = Rec.2020
    maxSampleEdge = 1024,
  } = {}) {
    const g = this.gpu;
    const stride = Math.max(1, Math.ceil(Math.max(width, height) / Math.max(64, maxSampleEdge)));
    const uboAb = new ArrayBuffer(32);
    const u32 = new Uint32Array(uboAb);
    const f32 = new Float32Array(uboAb);
    u32[0] = width;
    u32[1] = height;
    u32[2] = stride;
    u32[3] = gamut;
    f32[4] = targetHeadroomStops;
    f32[5] = displayHeadroomStops;
    u32[6] = hdrActive ? 1 : 0;
    u32[7] = 0;
    const ubo = g.createBufferFromBytes(new Uint8Array(uboAb), GPUBufferUsage.UNIFORM, "HdrHistUbo");
    // 2848 uint32 words matching HdrHistogramReduce.slang layout.
    const outBytes = 2848 * 4;
    const outBuf = g.createBuffer({
      size: outBytes,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST,
      label: "HdrHistOut",
    });
    const sampleW = Math.ceil(width / stride);
    const sampleH = Math.ceil(height / stride);
    await g.submitAndWait((enc) => {
      enc.clearBuffer(outBuf.buf, 0, outBytes);
      g.dispatchCompute(enc, "hdr_histogram_reduce", {
        buffers: [ubo, outBuf],
        textures: [texLinearP3],
      }, sampleW, sampleH, 1, 16, 16, 1);
    });
    const raw = new Uint32Array((await g.readbackBuffer(outBuf, outBytes)).buffer);
    g.destroyBuffer(ubo);
    g.destroyBuffer(outBuf);
    return raw;
  }

  /**
   * Dispatches `HdrPreviewComposite.slang` (`hdr_preview_composite`) on WebGPU for ISO 21496-1
   * adaptive display rendering + Preview SDR + HDR Zone & Clipping overlays into `outTex`.
   */
  async compositeHdrPreview(texHdrLinear, texSdrLinear, outTex, width, height, {
    overlayFlags = 0,
    previewSdr = false,
    encodeSrgb = false,
    isHdrMode = true,
    targetHeadroomStops = 3.0,
    displayHeadroomStops = 0.0,
    sdrTrimEv = 0.0,
    sdrRolloff = 0.5,
  } = {}) {
    const g = this.gpu;
    const uboAb = new ArrayBuffer(48);
    const u32 = new Uint32Array(uboAb);
    const f32 = new Float32Array(uboAb);
    u32[0] = width;
    u32[1] = height;
    u32[2] = overlayFlags >>> 0;
    u32[3] = (previewSdr ? 1 : 0) | (encodeSrgb ? 2 : 0) | (isHdrMode ? 4 : 0);
    f32[4] = targetHeadroomStops;
    f32[5] = displayHeadroomStops;
    f32[6] = sdrTrimEv;
    f32[7] = sdrRolloff;
    const ubo = g.createBufferFromBytes(new Uint8Array(uboAb), GPUBufferUsage.UNIFORM, "HdrCompUbo");
    await g.submitAndWait((enc) => {
      g.dispatchCompute(enc, "hdr_preview_composite", {
        buffers: [ubo],
        textures: [texHdrLinear, texSdrLinear || texHdrLinear, outTex],
      }, width, height, 1, 16, 16, 1);
    });
    g.destroyBuffer(ubo);
  }
}
