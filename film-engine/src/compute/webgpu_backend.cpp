// FilmCompute WebGPU backend for Emscripten (__EMSCRIPTEN__).
// Implements the exact film::compute::IGpuDevice + IGpuCommandEncoder contract on WebGPU Core Baseline
// (`requiredFeatures: []`), bridging the single-source C++ Vogel engine (FilmAssets + FilmGraph +
// FilmSession + FilmCAPI) directly to the browser's GPUDevice and compiled Slang WGSL shaders.

#if defined(__EMSCRIPTEN__)

#include "film/compute/backend.hpp"

#include <emscripten/emscripten.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <iostream>
#include <memory>
#include <string>
#include <unordered_map>

namespace film::compute {

namespace {

// JS bridge helpers operating on Module._vogelGpu (per-module-instance WebGPU state).
// Synchronous GPU resource/encoding operations use EM_JS; only queue completion and buffer/texture
// mapAsync readbacks use EM_ASYNC_JS (suspended cleanly via Emscripten Asyncify).

EM_JS(int, vogel_js_is_ready, (), {
    return (Module._vogelGpu && Module._vogelGpu.device) ? 1 : 0;
});

EM_JS(int, vogel_js_device_name, (char* outPtr, int maxLen), {
    const name = (Module._vogelGpu && Module._vogelGpu.deviceName) ? String(Module._vogelGpu.deviceName) : "WebGPU";
    stringToUTF8(name, outPtr, maxLen);
    return name.length;
});

EM_JS(uint32_t, vogel_js_create_texture, (uint32_t w, uint32_t h, uint32_t d,
                                          uint32_t fmtEnum, uint32_t dimEnum,
                                          uint32_t usageMask, const char* labelPtr), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    const formats = [
        "rgba16uint",   // 0 RGBA16Uint
        "r32float",     // 1 R32Float
        "rgba16float",  // 2 RGBA16Float
        "rgba32float",  // 3 RGBA32Float
        "rgba8unorm",   // 4 RGBA8Unorm
        "bgra8unorm",   // 5 BGRA8Unorm
        "rgb10a2unorm", // 6 RGB10A2Unorm
        null,           // 7 RGBA16Unorm (not core baseline)
        "r8unorm",      // 8 R8Unorm
        "rg8unorm",     // 9 RG8Unorm
        null,           // 10 R16Unorm (not core baseline)
        null,           // 11 RG16Unorm (not core baseline)
        null,           // 12 RGB9E5Float (not storage-writable)
        "rgba8unorm-srgb", // 13 RGBA8Srgb
    ];
    const format = formats[fmtEnum] || null;
    if (!format) {
        g.lastError = "Unsupported WebGPU core-baseline texture format enum: " + fmtEnum;
        return 0;
    }
    const dimension = dimEnum === 1 ? "3d" : "2d";
    let usage = GPUTextureUsage.COPY_DST;
    if (usageMask & 1) usage |= GPUTextureUsage.TEXTURE_BINDING;
    if (usageMask & 2) usage |= GPUTextureUsage.STORAGE_BINDING;
    if (usageMask & 4) usage |= GPUTextureUsage.RENDER_ATTACHMENT;
    if (usageMask & 8) usage |= GPUTextureUsage.COPY_SRC;
    if (usageMask & 16) usage |= GPUTextureUsage.COPY_DST;
    // Allow readback / blit on render targets, storage textures, and sampled textures.
    if (usageMask & (1 | 2 | 4)) usage |= GPUTextureUsage.COPY_SRC;

    const label = labelPtr ? UTF8ToString(labelPtr) : undefined;
    try {
        const tex = g.device.createTexture({
            label,
            dimension,
            size: [w, h, dimension === "3d" ? d : 1],
            format,
            usage,
        });
        const view = tex.createView();
        const id = g.nextId++;
        g.textures.set(id, { tex, view, w, h, d: dimension === "3d" ? d : 1, dim: dimension, format });
        return id;
    } catch (e) {
        g.lastError = "createTexture failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(void, vogel_js_destroy_texture, (uint32_t id), {
    const g = Module._vogelGpu;
    if (!g) return;
    const rec = g.textures.get(id);
    if (rec) {
        rec.tex.destroy();
        g.textures.delete(id);
    }
});

EM_JS(uint32_t, vogel_js_create_buffer, (uint32_t sizeBytes, uint32_t usageMask, const char* labelPtr), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    const aligned = Math.max(((sizeBytes + 3) & ~3) >>> 0, 16);
    let usage = GPUBufferUsage.COPY_DST;
    if (usageMask & 1) usage |= GPUBufferUsage.UNIFORM;
    if (usageMask & 2) usage |= GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC;
    if (usageMask & 4) usage |= GPUBufferUsage.COPY_SRC;
    if (usageMask & 8) usage |= GPUBufferUsage.COPY_DST;
    const label = labelPtr ? UTF8ToString(labelPtr) : undefined;
    try {
        const buf = g.device.createBuffer({ label, size: aligned, usage });
        const id = g.nextId++;
        g.buffers.set(id, { buf, size: aligned });
        return id;
    } catch (e) {
        g.lastError = "createBuffer failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(void, vogel_js_destroy_buffer, (uint32_t id), {
    const g = Module._vogelGpu;
    if (!g) return;
    const rec = g.buffers.get(id);
    if (rec) {
        rec.buf.destroy();
        g.buffers.delete(id);
    }
});

EM_JS(int, vogel_js_upload_buffer, (uint32_t id, uint32_t dataPtr, uint32_t len, uint32_t offset), {
    const g = Module._vogelGpu;
    const rec = g && g.buffers.get(id);
    if (!rec) return 0;
    if (len === 0) return 1;
    try {
        if ((len & 3) === 0 && (offset & 3) === 0) {
            g.device.queue.writeBuffer(rec.buf, offset, HEAPU8, dataPtr, len);
        } else {
            const aligned = (len + 3) & ~3;
            const tmp = new Uint8Array(aligned);
            tmp.set(HEAPU8.subarray(dataPtr, dataPtr + len));
            g.device.queue.writeBuffer(rec.buf, offset, tmp);
        }
        return 1;
    } catch (e) {
        g.lastError = "uploadBuffer failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_ASYNC_JS(int, vogel_js_readback_buffer, (uint32_t id, uint32_t dstPtr, uint32_t len, uint32_t offset), {
    const g = Module._vogelGpu;
    const rec = g && g.buffers.get(id);
    if (!rec || !g.device) return 0;
    if (len === 0) return 1;
    const aligned = Math.max(((len + 3) & ~3) >>> 0, 4);
    try {
        let pool = g.bufReadbackStaging;
        if (!pool || pool.size < aligned || (pool.size > 4 * 1024 * 1024 && aligned < 512 * 1024)) {
            if (pool) pool.buf.destroy();
            const allocSize = Math.max(aligned, 4096);
            pool = {
                buf: g.device.createBuffer({
                    label: "VogelReadbackBufPool",
                    size: allocSize,
                    usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
                }),
                size: allocSize,
            };
            g.bufReadbackStaging = pool;
        }
        const enc = g.device.createCommandEncoder({ label: "VogelReadbackBufEnc" });
        enc.copyBufferToBuffer(rec.buf, offset, pool.buf, 0, aligned);
        g.device.queue.submit([enc.finish()]);
        await pool.buf.mapAsync(GPUMapMode.READ, 0, aligned);
        const mapped = new Uint8Array(pool.buf.getMappedRange(0, aligned));
        HEAPU8.set(mapped.subarray(0, len), dstPtr);
        pool.buf.unmap();
        // Queue completed through this copy: safe to recycle UBO arena and destroy retired slabs.
        g.uboOffset = 0;
        if (g.retiredUbos && g.retiredUbos.length) {
            for (let i = 0; i < g.retiredUbos.length; i++) g.retiredUbos[i].destroy();
            g.retiredUbos.length = 0;
        }
        return 1;
    } catch (e) {
        if (g.bufReadbackStaging) {
            try { g.bufReadbackStaging.buf.destroy(); } catch (_) {}
            g.bufReadbackStaging = null;
        }
        g.lastError = "readbackBuffer failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(int, vogel_js_upload_texture_2d, (uint32_t id, uint32_t dataPtr, uint32_t bytesPerRow,
                                        uint32_t w, uint32_t h), {
    const g = Module._vogelGpu;
    const rec = g && g.textures.get(id);
    if (!rec) return 0;
    try {
        const total = bytesPerRow * h;
        g.device.queue.writeTexture(
            { texture: rec.tex },
            HEAPU8.subarray(dataPtr, dataPtr + total),
            { bytesPerRow, rowsPerImage: h },
            [w, h, 1]
        );
        return 1;
    } catch (e) {
        g.lastError = "uploadTexture2D failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_ASYNC_JS(int, vogel_js_readback_texture_2d, (uint32_t id, uint32_t dstPtr, uint32_t dstBpr,
                                                uint32_t w, uint32_t h, uint32_t bpp), {
    const g = Module._vogelGpu;
    const rec = g && g.textures.get(id);
    if (!rec || !g.device) return 0;
    const unalignedBpr = w * bpp;
    const alignedBpr = Math.ceil(unalignedBpr / 256) * 256;
    const needed = alignedBpr * h;
    try {
        let pool = g.texReadbackStaging;
        if (!pool || pool.size < needed || (pool.size > 32 * 1024 * 1024 && needed < 8 * 1024 * 1024)) {
            if (pool) pool.buf.destroy();
            pool = {
                buf: g.device.createBuffer({
                    label: "VogelReadbackTexPool",
                    size: needed,
                    usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
                }),
                size: needed,
            };
            g.texReadbackStaging = pool;
        }
        const enc = g.device.createCommandEncoder({ label: "VogelReadbackTexEnc" });
        enc.copyTextureToBuffer(
            { texture: rec.tex },
            { buffer: pool.buf, bytesPerRow: alignedBpr, rowsPerImage: h },
            [w, h, 1]
        );
        g.device.queue.submit([enc.finish()]);
        await pool.buf.mapAsync(GPUMapMode.READ, 0, needed);
        const mapped = new Uint8Array(pool.buf.getMappedRange(0, needed));
        if (alignedBpr === dstBpr && alignedBpr === unalignedBpr) {
            HEAPU8.set(mapped.subarray(0, unalignedBpr * h), dstPtr);
        } else {
            for (let y = 0; y < h; y++) {
                HEAPU8.set(
                    mapped.subarray(y * alignedBpr, y * alignedBpr + unalignedBpr),
                    dstPtr + y * dstBpr
                );
            }
        }
        pool.buf.unmap();
        // Queue completed through this frame readback: recycle UBO arena and destroy retired slabs.
        g.uboOffset = 0;
        if (g.retiredUbos && g.retiredUbos.length) {
            for (let i = 0; i < g.retiredUbos.length; i++) g.retiredUbos[i].destroy();
            g.retiredUbos.length = 0;
        }
        return 1;
    } catch (e) {
        if (g.texReadbackStaging) {
            try { g.texReadbackStaging.buf.destroy(); } catch (_) {}
            g.texReadbackStaging = null;
        }
        g.lastError = "readbackTexture2D failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(uint32_t, vogel_js_create_sampler, (int linearFilter, int clampToEdge), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    const addr = clampToEdge ? "clamp-to-edge" : "repeat";
    const filt = linearFilter ? "linear" : "nearest";
    try {
        const smp = g.device.createSampler({
            addressModeU: addr,
            addressModeV: addr,
            addressModeW: "clamp-to-edge",
            magFilter: filt,
            minFilter: filt,
            mipmapFilter: "nearest",
        });
        const id = g.nextId++;
        g.samplers.set(id, smp);
        return id;
    } catch (e) {
        g.lastError = "createSampler failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(void, vogel_js_destroy_sampler, (uint32_t id), {
    const g = Module._vogelGpu;
    if (g) g.samplers.delete(id);
});

EM_JS(uint32_t, vogel_js_create_compute_pipeline, (const char* stemPtr, const char* entryPtr), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    const stem = UTF8ToString(stemPtr);
    const entry = UTF8ToString(entryPtr);
    const key = stem + "::" + entry;
    const existing = g.computeByKey.get(key);
    if (existing) return existing;

    let mod = g.modules.get(stem);
    if (!mod) {
        const src = g.wgslSources.get(stem);
        if (!src) {
            g.lastError = "Missing WGSL shader source for '" + stem + "'";
            return 0;
        }
        mod = g.device.createShaderModule({ label: stem, code: src });
        g.modules.set(stem, mod);
    }
    try {
        const pso = g.device.createComputePipeline({
            label: key,
            layout: "auto",
            compute: { "module": mod, entryPoint: entry },
        });
        const id = g.nextId++;
        g.computePipelines.set(id, { pso, bgl0: pso.getBindGroupLayout(0) });
        g.computeByKey.set(key, id);
        return id;
    } catch (e) {
        g.lastError = "createComputePipeline(" + key + ") failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(uint32_t, vogel_js_create_render_pipeline, (const char* vsStemPtr, const char* vsEntryPtr,
                                                  const char* fsStemPtr, const char* fsEntryPtr,
                                                  uint32_t fmtEnum), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    const formats = [
        "rgba16uint", "r32float", "rgba16float", "rgba32float",
        "rgba8unorm", "bgra8unorm", "rgb10a2unorm", null,
    ];
    const format = formats[fmtEnum] || null;
    if (!format) {
        g.lastError = "Unsupported WebGPU render target format enum: " + fmtEnum;
        return 0;
    }
    const vsStem = UTF8ToString(vsStemPtr);
    const vsEntry = UTF8ToString(vsEntryPtr);
    const fsStem = UTF8ToString(fsStemPtr);
    const fsEntry = UTF8ToString(fsEntryPtr);
    const key = vsStem + "::" + vsEntry + "->" + fsStem + "::" + fsEntry + "::" + format;
    const existing = g.renderByKey.get(key);
    if (existing) return existing;

    const getMod = (stem) => {
        let m = g.modules.get(stem);
        if (!m) {
            const src = g.wgslSources.get(stem);
            if (!src) {
                g.lastError = "Missing WGSL shader source for '" + stem + "'";
                return null;
            }
            m = g.device.createShaderModule({ label: stem, code: src });
            g.modules.set(stem, m);
        }
        return m;
    };
    const vmod = getMod(vsStem);
    const fmod = getMod(fsStem);
    if (!vmod || !fmod) return 0;

    try {
        const pso = g.device.createRenderPipeline({
            label: key,
            layout: "auto",
            vertex: { "module": vmod, entryPoint: vsEntry },
            fragment: {
                "module": fmod,
                entryPoint: fsEntry,
                targets: [{ format }],
            },
            primitive: { topology: "triangle-list" },
        });
        const id = g.nextId++;
        g.renderPipelines.set(id, { pso, bgl0: pso.getBindGroupLayout(0) });
        g.renderByKey.set(key, id);
        return id;
    } catch (e) {
        g.lastError = "createRenderPipeline(" + key + ") failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

EM_JS(int, vogel_js_begin_encoder, (), {
    const g = Module._vogelGpu;
    if (!g || !g.device) return 0;
    g.hadError = false;
    g.submitStartMs = performance.now();
    g.enc = g.device.createCommandEncoder({ label: "VogelCmdEnc" });
    return 1;
});

EM_JS(void, vogel_js_dispatch_compute, (uint32_t psoId,
                                        uint32_t bufArgsPtr, uint32_t nBufs,
                                        uint32_t texIdsPtr, uint32_t nTexs,
                                        uint32_t smpIdsPtr, uint32_t nSmps,
                                        uint32_t wgX, uint32_t wgY, uint32_t wgZ), {
    const g = Module._vogelGpu;
    if (!g || !g.enc || g.hadError) return;
    const pipeRec = g.computePipelines.get(psoId);
    if (!pipeRec) {
        g.hadError = true;
        g.lastError = "Invalid compute pipeline handle " + psoId;
        return;
    }
    const allocInlineUbo = (inlinePtr, inlineSize) => {
        const align = g.uboAlign || 256;
        const sizeAligned = Math.max(((inlineSize + 15) & ~15) >>> 0, 16);
        const stride = Math.ceil(sizeAligned / align) * align;
        const arenaCap = g.uboArenaSize || (2 * 1024 * 1024);
        const curOff = g.uboOffset || 0;
        const curCap = g.uboArenaCap || 0;
        if (!g.uboArena || (curOff + stride) > curCap) {
            if (g.uboArena) {
                g.retiredUbos = g.retiredUbos || [];
                g.retiredUbos.push(g.uboArena);
            }
            const nextCap = Math.max(arenaCap, stride * 4);
            g.uboArena = g.device.createBuffer({
                label: "VogelUboArena",
                size: nextCap,
                usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
            });
            g.uboArenaCap = nextCap;
            g.uboOffset = 0;
        }
        const off = g.uboOffset;
        g.uboOffset = off + stride;
        if ((inlineSize & 3) === 0) {
            g.device.queue.writeBuffer(g.uboArena, off, HEAPU8, inlinePtr, inlineSize);
        } else {
            const pad = (inlineSize + 3) & ~3;
            const tmp = new Uint8Array(pad);
            tmp.set(HEAPU8.subarray(inlinePtr, inlinePtr + inlineSize));
            g.device.queue.writeBuffer(g.uboArena, off, tmp);
        }
        return { buffer: g.uboArena, offset: off, size: sizeAligned };
    };
    const entries = [];
    let binding = 0;
    const bBase = bufArgsPtr >> 2;
    for (let i = 0; i < nBufs; i++) {
        const bufId = HEAPU32[bBase + i * 4 + 0];
        const offset = HEAPU32[bBase + i * 4 + 1];
        const inlinePtr = HEAPU32[bBase + i * 4 + 2];
        const inlineSize = HEAPU32[bBase + i * 4 + 3];
        if (inlinePtr !== 0 && inlineSize > 0) {
            entries.push({ binding: binding++, resource: allocInlineUbo(inlinePtr, inlineSize) });
        } else {
            const rec = g.buffers.get(bufId);
            if (!rec) {
                g.hadError = true;
                g.lastError = "Invalid buffer handle " + bufId;
                return;
            }
            entries.push({
                binding: binding++,
                resource: offset ? { buffer: rec.buf, offset } : { buffer: rec.buf },
            });
        }
    }
    const tBase = texIdsPtr >> 2;
    for (let i = 0; i < nTexs; i++) {
        const rec = g.textures.get(HEAPU32[tBase + i]);
        if (!rec) {
            g.hadError = true;
            g.lastError = "Invalid texture handle " + HEAPU32[tBase + i];
            return;
        }
        entries.push({ binding: binding++, resource: rec.view });
    }
    const sBase = smpIdsPtr >> 2;
    for (let i = 0; i < nSmps; i++) {
        const smp = g.samplers.get(HEAPU32[sBase + i]);
        if (!smp) {
            g.hadError = true;
            g.lastError = "Invalid sampler handle " + HEAPU32[sBase + i];
            return;
        }
        entries.push({ binding: binding++, resource: smp });
    }
    const bg = g.device.createBindGroup({ layout: pipeRec.bgl0, entries });
    const pass = g.enc.beginComputePass();
    pass.setPipeline(pipeRec.pso);
    pass.setBindGroup(0, bg);
    pass.dispatchWorkgroups(wgX, wgY, wgZ);
    pass.end();
});

EM_JS(void, vogel_js_draw_fragment, (uint32_t psoId, uint32_t targetTexId,
                                     int useSubrect, uint32_t dx, uint32_t dy, uint32_t dw, uint32_t dh,
                                     uint32_t bufArgsPtr, uint32_t nBufs,
                                     uint32_t texIdsPtr, uint32_t nTexs,
                                     uint32_t smpIdsPtr, uint32_t nSmps), {
    const g = Module._vogelGpu;
    if (!g || !g.enc || g.hadError) return;
    const pipeRec = g.renderPipelines.get(psoId);
    const target = g.textures.get(targetTexId);
    if (!pipeRec || !target) {
        g.hadError = true;
        g.lastError = "Invalid render pipeline or color target handle";
        return;
    }
    const allocInlineUbo = (inlinePtr, inlineSize) => {
        const align = g.uboAlign || 256;
        const sizeAligned = Math.max(((inlineSize + 15) & ~15) >>> 0, 16);
        const stride = Math.ceil(sizeAligned / align) * align;
        const arenaCap = g.uboArenaSize || (2 * 1024 * 1024);
        const curOff = g.uboOffset || 0;
        const curCap = g.uboArenaCap || 0;
        if (!g.uboArena || (curOff + stride) > curCap) {
            if (g.uboArena) {
                g.retiredUbos = g.retiredUbos || [];
                g.retiredUbos.push(g.uboArena);
            }
            const nextCap = Math.max(arenaCap, stride * 4);
            g.uboArena = g.device.createBuffer({
                label: "VogelUboArena",
                size: nextCap,
                usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
            });
            g.uboArenaCap = nextCap;
            g.uboOffset = 0;
        }
        const off = g.uboOffset;
        g.uboOffset = off + stride;
        if ((inlineSize & 3) === 0) {
            g.device.queue.writeBuffer(g.uboArena, off, HEAPU8, inlinePtr, inlineSize);
        } else {
            const pad = (inlineSize + 3) & ~3;
            const tmp = new Uint8Array(pad);
            tmp.set(HEAPU8.subarray(inlinePtr, inlinePtr + inlineSize));
            g.device.queue.writeBuffer(g.uboArena, off, tmp);
        }
        return { buffer: g.uboArena, offset: off, size: sizeAligned };
    };
    const entries = [];
    let binding = 0;
    const bBase = bufArgsPtr >> 2;
    for (let i = 0; i < nBufs; i++) {
        const bufId = HEAPU32[bBase + i * 4 + 0];
        const offset = HEAPU32[bBase + i * 4 + 1];
        const inlinePtr = HEAPU32[bBase + i * 4 + 2];
        const inlineSize = HEAPU32[bBase + i * 4 + 3];
        if (inlinePtr !== 0 && inlineSize > 0) {
            entries.push({ binding: binding++, resource: allocInlineUbo(inlinePtr, inlineSize) });
        } else {
            const rec = g.buffers.get(bufId);
            if (!rec) {
                g.hadError = true;
                g.lastError = "Invalid fragment buffer handle " + bufId;
                return;
            }
            entries.push({
                binding: binding++,
                resource: offset ? { buffer: rec.buf, offset } : { buffer: rec.buf },
            });
        }
    }
    const tBase = texIdsPtr >> 2;
    for (let i = 0; i < nTexs; i++) {
        const rec = g.textures.get(HEAPU32[tBase + i]);
        if (!rec) {
            g.hadError = true;
            g.lastError = "Invalid fragment texture handle " + HEAPU32[tBase + i];
            return;
        }
        entries.push({ binding: binding++, resource: rec.view });
    }
    const sBase = smpIdsPtr >> 2;
    for (let i = 0; i < nSmps; i++) {
        const smp = g.samplers.get(HEAPU32[sBase + i]);
        if (!smp) {
            g.hadError = true;
            g.lastError = "Invalid fragment sampler handle " + HEAPU32[sBase + i];
            return;
        }
        entries.push({ binding: binding++, resource: smp });
    }
    const bg = g.device.createBindGroup({ layout: pipeRec.bgl0, entries });
    const pass = g.enc.beginRenderPass({
        colorAttachments: [{
            view: target.view,
            loadOp: useSubrect ? "load" : "clear",
            storeOp: "store",
            clearValue: { r: 0, g: 0, b: 0, a: 1 },
        }],
    });
    if (useSubrect) {
        pass.setViewport(dx, dy, dw, dh, 0, 1);
        pass.setScissorRect(dx, dy, dw, dh);
    }
    pass.setPipeline(pipeRec.pso);
    pass.setBindGroup(0, bg);
    pass.draw(3);
    pass.end();
});

EM_JS(void, vogel_js_copy_tex_2d_region, (uint32_t srcId, uint32_t sx, uint32_t sy,
                                          uint32_t dstId, uint32_t dx, uint32_t dy,
                                          uint32_t w, uint32_t h), {
    const g = Module._vogelGpu;
    if (!g || !g.enc || g.hadError) return;
    const src = g.textures.get(srcId);
    const dst = g.textures.get(dstId);
    if (!src || !dst) { g.hadError = true; return; }
    g.enc.copyTextureToTexture(
        { texture: src.tex, origin: [sx, sy, 0] },
        { texture: dst.tex, origin: [dx, dy, 0] },
        [w, h, 1]
    );
});

EM_JS(void, vogel_js_copy_buf_to_tex, (uint32_t srcBufId, uint32_t offset,
                                       uint32_t bpr, uint32_t bpi,
                                       uint32_t dstTexId, uint32_t w, uint32_t h, uint32_t d), {
    const g = Module._vogelGpu;
    if (!g || !g.enc || g.hadError) return;
    const src = g.buffers.get(srcBufId);
    const dst = g.textures.get(dstTexId);
    if (!src || !dst) { g.hadError = true; return; }

    if ((bpr & 255) === 0 && (d === 1 || bpi === bpr * h)) {
        g.enc.copyBufferToTexture(
            { buffer: src.buf, offset, bytesPerRow: bpr, rowsPerImage: h },
            { texture: dst.tex },
            [w, h, d]
        );
    } else {
        // Single-row copies only require texel-block alignment (16 B for rgba32float),
        // keeping 33^3 and 97x97x3 spectral LUTs 100% GPU-resident with zero padding buffers.
        const sliceStride = d > 1 ? bpi : 0;
        for (let z = 0; z < d; z++) {
            for (let y = 0; y < h; y++) {
                g.enc.copyBufferToTexture(
                    { buffer: src.buf, offset: offset + z * sliceStride + y * bpr },
                    { texture: dst.tex, origin: [0, y, z] },
                    [w, 1, 1]
                );
            }
        }
    }
});

EM_JS(void, vogel_js_clear_buffer, (uint32_t bufId, uint32_t offset, uint32_t sizeBytes), {
    const g = Module._vogelGpu;
    if (!g || !g.enc || g.hadError) return;
    const rec = g.buffers.get(bufId);
    if (!rec) { g.hadError = true; return; }
    const avail = Math.max(rec.size - offset, 0);
    const len = Math.min(((sizeBytes + 3) & ~3) >>> 0, avail & ~3);
    if (len > 0) g.enc.clearBuffer(rec.buf, offset, len);
});

// Synchronous GPU queue submission: WebGPU's GPUQueue executes command buffers in strict FIFO
// order, and readbackBuffer / readbackTexture2D mapAsync already synchronize the queue before
// reading results. Avoiding per-pass Asyncify suspension, popErrorScope, and onSubmittedWorkDone
// eliminates 10-30 GPU-process IPC round-trips and pipeline bubbles per frame!
EM_JS(double, vogel_js_end_and_submit, (), {
    const g = Module._vogelGpu;
    if (!g || !g.device || !g.enc) return -1.0;
    const enc = g.enc;
    g.enc = null;
    if (g.hadError) return -1.0;
    try {
        g.device.queue.submit([enc.finish()]);
        if (g.retiredUbos && g.retiredUbos.length) {
            const retired = g.retiredUbos.splice(0);
            g.device.queue.onSubmittedWorkDone().then(() => {
                for (let i = 0; i < retired.length; i++) retired[i].destroy();
            }).catch(() => {});
        }
        return Math.max(performance.now() - g.submitStartMs, 0.0);
    } catch (e) {
        g.lastError = "WebGPU submit failed: " + (e && e.message ? e.message : String(e));
        return -1.0;
    }
});

void packBindGroup(const BindGroup& bindings,
                   std::array<uint32_t, 64>& bufArgs, uint32_t& nBufs,
                   std::array<uint32_t, 16>& texIds,  uint32_t& nTexs,
                   std::array<uint32_t, 8>&  smpIds,  uint32_t& nSmps) noexcept
{
    nBufs = static_cast<uint32_t>(std::min<size_t>(bindings.buffers.size(), 16));
    for (uint32_t i = 0; i < nBufs; ++i) {
        const auto& b = bindings.buffers[i];
        bufArgs[i * 4 + 0] = static_cast<uint32_t>(b.buffer.id);
        bufArgs[i * 4 + 1] = static_cast<uint32_t>(b.offset);
        bufArgs[i * 4 + 2] = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(b.inline_data));
        bufArgs[i * 4 + 3] = b.inline_size;
    }
    nTexs = static_cast<uint32_t>(std::min<size_t>(bindings.textures.size(), 16));
    for (uint32_t i = 0; i < nTexs; ++i) {
        texIds[i] = static_cast<uint32_t>(bindings.textures[i].texture.id);
    }
    nSmps = static_cast<uint32_t>(std::min<size_t>(bindings.samplers.size(), 8));
    for (uint32_t i = 0; i < nSmps; ++i) {
        smpIds[i] = static_cast<uint32_t>(bindings.samplers[i].sampler.id);
    }
}

class WebGpuCommandEncoder final : public IGpuCommandEncoder {
public:
    void dispatchCompute(GpuComputePipelineHandle pipeline,
                         const BindGroup& bindings,
                         uint32_t grid_w,
                         uint32_t grid_h,
                         uint32_t grid_d,
                         uint32_t tg_w,
                         uint32_t tg_h,
                         uint32_t tg_d) override
    {
        if (!pipeline.valid() || grid_w == 0 || grid_h == 0 || grid_d == 0) return;
        std::array<uint32_t, 64> bufArgs{};
        std::array<uint32_t, 16> texIds{};
        std::array<uint32_t, 8>  smpIds{};
        uint32_t nBufs = 0, nTexs = 0, nSmps = 0;
        packBindGroup(bindings, bufArgs, nBufs, texIds, nTexs, smpIds, nSmps);

        const uint32_t wgX = (grid_w + tg_w - 1u) / std::max(tg_w, 1u);
        const uint32_t wgY = (grid_h + tg_h - 1u) / std::max(tg_h, 1u);
        const uint32_t wgZ = (grid_d + tg_d - 1u) / std::max(tg_d, 1u);
        vogel_js_dispatch_compute(static_cast<uint32_t>(pipeline.id),
                                  static_cast<uint32_t>(reinterpret_cast<uintptr_t>(bufArgs.data())), nBufs,
                                  static_cast<uint32_t>(reinterpret_cast<uintptr_t>(texIds.data())), nTexs,
                                  static_cast<uint32_t>(reinterpret_cast<uintptr_t>(smpIds.data())), nSmps,
                                  wgX, wgY, wgZ);
    }

    void drawFullscreenFragment(GpuRenderPipelineHandle pipeline,
                                GpuTextureHandle color_target,
                                const BindGroup& bindings) override
    {
        if (!pipeline.valid() || !color_target.valid()) return;
        std::array<uint32_t, 64> bufArgs{};
        std::array<uint32_t, 16> texIds{};
        std::array<uint32_t, 8>  smpIds{};
        uint32_t nBufs = 0, nTexs = 0, nSmps = 0;
        packBindGroup(bindings, bufArgs, nBufs, texIds, nTexs, smpIds, nSmps);
        vogel_js_draw_fragment(static_cast<uint32_t>(pipeline.id),
                               static_cast<uint32_t>(color_target.id),
                               0, 0, 0, 0, 0,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(bufArgs.data())), nBufs,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(texIds.data())), nTexs,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(smpIds.data())), nSmps);
    }

    void drawSubrectFragment(GpuRenderPipelineHandle pipeline,
                             GpuTextureHandle color_target,
                             uint32_t dst_x,
                             uint32_t dst_y,
                             uint32_t dst_w,
                             uint32_t dst_h,
                             const BindGroup& bindings) override
    {
        if (!pipeline.valid() || !color_target.valid() || dst_w == 0 || dst_h == 0) return;
        std::array<uint32_t, 64> bufArgs{};
        std::array<uint32_t, 16> texIds{};
        std::array<uint32_t, 8>  smpIds{};
        uint32_t nBufs = 0, nTexs = 0, nSmps = 0;
        packBindGroup(bindings, bufArgs, nBufs, texIds, nTexs, smpIds, nSmps);
        vogel_js_draw_fragment(static_cast<uint32_t>(pipeline.id),
                               static_cast<uint32_t>(color_target.id),
                               1, dst_x, dst_y, dst_w, dst_h,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(bufArgs.data())), nBufs,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(texIds.data())), nTexs,
                               static_cast<uint32_t>(reinterpret_cast<uintptr_t>(smpIds.data())), nSmps);
    }

    void copyTexture2DRegion(GpuTextureHandle src_tex,
                             uint32_t src_x, uint32_t src_y,
                             GpuTextureHandle dst_tex,
                             uint32_t dst_x, uint32_t dst_y,
                             uint32_t width, uint32_t height) override
    {
        if (!src_tex.valid() || !dst_tex.valid() || width == 0 || height == 0) return;
        vogel_js_copy_tex_2d_region(static_cast<uint32_t>(src_tex.id), src_x, src_y,
                                    static_cast<uint32_t>(dst_tex.id), dst_x, dst_y, width, height);
    }

    void copyBufferToTexture2D(GpuBufferHandle src_buffer,
                               uint64_t src_offset,
                               uint32_t bytes_per_row,
                               GpuTextureHandle dst_tex,
                               uint32_t width,
                               uint32_t height) override
    {
        if (!src_buffer.valid() || !dst_tex.valid() || width == 0 || height == 0) return;
        vogel_js_copy_buf_to_tex(static_cast<uint32_t>(src_buffer.id),
                                 static_cast<uint32_t>(src_offset),
                                 bytes_per_row, bytes_per_row * height,
                                 static_cast<uint32_t>(dst_tex.id), width, height, 1u);
    }

    void copyBufferToTexture3D(GpuBufferHandle src_buffer,
                               uint64_t src_offset,
                               uint32_t bytes_per_row,
                               uint32_t bytes_per_image,
                               GpuTextureHandle dst_tex,
                               uint32_t width,
                               uint32_t height,
                               uint32_t depth) override
    {
        if (!src_buffer.valid() || !dst_tex.valid() || width == 0 || height == 0 || depth == 0) return;
        vogel_js_copy_buf_to_tex(static_cast<uint32_t>(src_buffer.id),
                                 static_cast<uint32_t>(src_offset),
                                 bytes_per_row, bytes_per_image,
                                 static_cast<uint32_t>(dst_tex.id), width, height, depth);
    }

    void clearBuffer(GpuBufferHandle buffer, uint64_t offset, uint64_t size_bytes) override {
        if (!buffer.valid() || size_bytes == 0) return;
        vogel_js_clear_buffer(static_cast<uint32_t>(buffer.id),
                              static_cast<uint32_t>(offset),
                              static_cast<uint32_t>(size_bytes));
    }
};

class WebGpuDevice final : public IGpuDevice {
public:
    WebGpuDevice() = default;

    ~WebGpuDevice() override {
        for (const auto& [id, td] : textures_) {
            (void)td;
            vogel_js_destroy_texture(static_cast<uint32_t>(id));
        }
        textures_.clear();
        for (const auto& [id, sz] : buffers_) {
            (void)sz;
            vogel_js_destroy_buffer(static_cast<uint32_t>(id));
        }
        buffers_.clear();
    }

    GpuBackendKind backendKind() const noexcept override { return GpuBackendKind::WebGPU; }
    bool canRenderTo(PixelFormat format) const noexcept override { return format != PixelFormat::RGBA16Unorm; }

    std::string deviceName() const override {
        char buf[256] = {};
        vogel_js_device_name(buf, static_cast<int>(sizeof(buf)));
        return std::string(buf);
    }

    GpuTextureHandle createTexture(const TextureDesc& desc) override {
        if (desc.width == 0 || desc.height == 0 || desc.depth == 0) return {};
        const uint32_t id = vogel_js_create_texture(
            desc.width, desc.height, desc.depth,
            static_cast<uint32_t>(desc.format),
            static_cast<uint32_t>(desc.dim),
            static_cast<uint32_t>(desc.usage),
            desc.debug_label);
        if (id == 0) return {};
        textures_[id] = desc;
        allocated_tex_bytes_ += desc.byteSize();
        peak_tex_bytes_ = std::max(peak_tex_bytes_, allocated_tex_bytes_);
        return GpuTextureHandle{id};
    }

    void destroyTexture(GpuTextureHandle handle) override {
        if (!handle.valid()) return;
        auto it = textures_.find(handle.id);
        if (it == textures_.end()) return;
        const uint64_t sz = it->second.byteSize();
        allocated_tex_bytes_ = (allocated_tex_bytes_ >= sz) ? (allocated_tex_bytes_ - sz) : 0;
        textures_.erase(it);
        vogel_js_destroy_texture(static_cast<uint32_t>(handle.id));
    }

    TextureDesc textureDesc(GpuTextureHandle handle) const noexcept override {
        auto it = textures_.find(handle.id);
        return (it != textures_.end()) ? it->second : TextureDesc{};
    }

    GpuTextureHandle wrapExternalTexture(void* /*native_handle*/, const TextureDesc& /*desc*/) override {
        return {};
    }

    GpuBufferHandle createBuffer(const BufferDesc& desc) override {
        if (desc.size_bytes == 0 || desc.size_bytes > 0x7FFFFFFFull) return {};
        const uint32_t id = vogel_js_create_buffer(
            static_cast<uint32_t>(desc.size_bytes),
            static_cast<uint32_t>(desc.usage),
            desc.debug_label);
        if (id == 0) return {};
        buffers_[id] = desc.size_bytes;
        allocated_buf_bytes_ += desc.size_bytes;
        return GpuBufferHandle{id};
    }

    void destroyBuffer(GpuBufferHandle handle) override {
        if (!handle.valid()) return;
        auto it = buffers_.find(handle.id);
        if (it == buffers_.end()) return;
        const uint64_t sz = it->second;
        allocated_buf_bytes_ = (allocated_buf_bytes_ >= sz) ? (allocated_buf_bytes_ - sz) : 0;
        buffers_.erase(it);
        vogel_js_destroy_buffer(static_cast<uint32_t>(handle.id));
    }

    bool uploadBuffer(GpuBufferHandle handle, std::span<const uint8_t> data, uint64_t offset) override {
        if (!handle.valid()) return false;
        return vogel_js_upload_buffer(
            static_cast<uint32_t>(handle.id),
            static_cast<uint32_t>(reinterpret_cast<uintptr_t>(data.data())),
            static_cast<uint32_t>(data.size()),
            static_cast<uint32_t>(offset)) != 0;
    }

    bool readbackBuffer(GpuBufferHandle handle, std::span<uint8_t> dst, uint64_t offset) override {
        if (!handle.valid()) return false;
        return vogel_js_readback_buffer(
            static_cast<uint32_t>(handle.id),
            static_cast<uint32_t>(reinterpret_cast<uintptr_t>(dst.data())),
            static_cast<uint32_t>(dst.size()),
            static_cast<uint32_t>(offset)) != 0;
    }

    bool uploadTexture2D(GpuTextureHandle handle, std::span<const uint8_t> data, uint32_t bytes_per_row) override {
        auto it = textures_.find(handle.id);
        if (it == textures_.end()) return false;
        const auto& td = it->second;
        const uint32_t minBpr = td.width * bytesPerPixel(td.format);
        const uint32_t bpr = bytes_per_row ? bytes_per_row : minBpr;
        if (bpr < minBpr || data.size() < static_cast<size_t>(bpr) * td.height) return false;
        return vogel_js_upload_texture_2d(
            static_cast<uint32_t>(handle.id),
            static_cast<uint32_t>(reinterpret_cast<uintptr_t>(data.data())),
            bpr, td.width, td.height) != 0;
    }

    bool readbackTexture2D(GpuTextureHandle handle, std::span<uint8_t> dst, uint32_t bytes_per_row) override {
        auto it = textures_.find(handle.id);
        if (it == textures_.end()) return false;
        const auto& td = it->second;
        const uint32_t bpp = bytesPerPixel(td.format);
        const uint32_t minBpr = td.width * bpp;
        const uint32_t bpr = bytes_per_row ? bytes_per_row : minBpr;
        if (bpr < minBpr || dst.size() < static_cast<size_t>(bpr) * td.height) return false;
        return vogel_js_readback_texture_2d(
            static_cast<uint32_t>(handle.id),
            static_cast<uint32_t>(reinterpret_cast<uintptr_t>(dst.data())),
            bpr, td.width, td.height, bpp) != 0;
    }

    GpuSamplerHandle createSampler(const SamplerDesc& desc) override {
        const uint32_t id = vogel_js_create_sampler(desc.linear_filter ? 1 : 0, desc.clamp_to_edge ? 1 : 0);
        return id ? GpuSamplerHandle{id} : GpuSamplerHandle{};
    }

    void destroySampler(GpuSamplerHandle handle) override {
        if (handle.valid()) vogel_js_destroy_sampler(static_cast<uint32_t>(handle.id));
    }

    bool loadBinaryArchive(const std::string& /*path*/) override { return false; }
    bool saveBinaryArchive(const std::string& /*path*/) override { return false; }

    GpuComputePipelineHandle createComputePipeline(std::string_view shader_stem,
                                                   std::string_view entry_name,
                                                   bool /*fail_on_archive_miss*/) override
    {
        std::string key(shader_stem);
        key.append("::");
        key.append(entry_name);
        if (auto it = compute_cache_.find(key); it != compute_cache_.end()) {
            return GpuComputePipelineHandle{it->second};
        }
        std::string stemStr(shader_stem);
        std::string entryStr(entry_name);
        const uint32_t id = vogel_js_create_compute_pipeline(stemStr.c_str(), entryStr.c_str());
        if (id == 0) return {};
        compute_cache_[key] = id;
        return GpuComputePipelineHandle{id};
    }

    GpuRenderPipelineHandle createFullscreenRenderPipeline(std::string_view vs_shader_stem,
                                                           std::string_view vs_entry_name,
                                                           std::string_view fs_shader_stem,
                                                           std::string_view fs_entry_name,
                                                           PixelFormat target_format,
                                                           bool /*fail_on_archive_miss*/) override
    {
        std::string key(vs_shader_stem);
        key.append("::");
        key.append(fs_shader_stem);
        key.append("::");
        key.append(fs_entry_name);
        key.push_back('#');
        key.append(std::to_string(static_cast<uint32_t>(target_format)));
        if (auto it = render_cache_.find(key); it != render_cache_.end()) {
            return GpuRenderPipelineHandle{it->second};
        }
        std::string vsStem(vs_shader_stem), vsEntry(vs_entry_name);
        std::string fsStem(fs_shader_stem), fsEntry(fs_entry_name);
        const uint32_t id = vogel_js_create_render_pipeline(
            vsStem.c_str(), vsEntry.c_str(),
            fsStem.c_str(), fsEntry.c_str(),
            static_cast<uint32_t>(target_format));
        if (id == 0) return {};
        render_cache_[key] = id;
        return GpuRenderPipelineHandle{id};
    }

    bool submitAndWait(const std::function<void(IGpuCommandEncoder&)>& record,
                       DispatchStats* out_stats) override
    {
        if (!vogel_js_begin_encoder()) return false;
        WebGpuCommandEncoder enc{};
        record(enc);
        const double ms = vogel_js_end_and_submit();
        if (ms < 0.0) return false;
        if (out_stats) {
            out_stats->gpu_ms = ms;
            out_stats->cpu_submit_ms = ms;
        }
        return true;
    }

    uint64_t allocatedTextureBytes() const noexcept override { return allocated_tex_bytes_; }
    uint64_t allocatedBufferBytes() const noexcept override { return allocated_buf_bytes_; }
    uint64_t peakTextureBytes() const noexcept override { return peak_tex_bytes_; }
    void     resetPeakTextureBytes() noexcept override { peak_tex_bytes_ = allocated_tex_bytes_; }

private:
    std::unordered_map<uint64_t, TextureDesc> textures_;
    std::unordered_map<uint64_t, uint64_t>    buffers_;
    std::unordered_map<std::string, uint64_t> compute_cache_;
    std::unordered_map<std::string, uint64_t> render_cache_;
    uint64_t allocated_tex_bytes_ = 0;
    uint64_t allocated_buf_bytes_ = 0;
    uint64_t peak_tex_bytes_      = 0;
};

} // namespace

std::unique_ptr<IGpuDevice> createWebGpuDevice(const std::string& /*compiled_shader_dir*/) {
    if (!vogel_js_is_ready()) {
        std::cerr << "[FilmCompute/WebGPU] GPUDevice not attached to Module._vogelGpu\n";
        return nullptr;
    }
    return std::make_unique<WebGpuDevice>();
}

} // namespace film::compute

#endif // defined(__EMSCRIPTEN__)
