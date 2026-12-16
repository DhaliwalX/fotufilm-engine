// Draws a frame the WebGPU developer encoded (packed RGBA8, one u32 a pixel, still in a device
// buffer) into a WebGPU canvas, so a preview reaches the screen without being read back. One
// render pass reads the buffer a pixel per fragment; a small copy, sampled at most SAMPLE_EDGE on
// its long edge, is read back for whatever needs the pixels on the CPU (histograms and the like).

const SAMPLE_EDGE = 512

const SHADERS = /* wgsl */ `
struct Frame { width: u32, height: u32, sample_width: u32, sample_height: u32 }
@group(0) @binding(0) var<storage, read> pixels: array<u32>;
@group(0) @binding(1) var<uniform> frame: Frame;

@vertex fn cover(@builtin(vertex_index) index: u32) -> @builtin(position) vec4f {
  let corner = vec2f(f32((index << 1u) & 2u), f32(index & 2u));
  return vec4f(corner * 2.0 - 1.0, 0.0, 1.0);
}

@fragment fn draw(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let x = min(u32(at.x), frame.width - 1u);
  let y = min(u32(at.y), frame.height - 1u);
  return vec4f(unpack4x8unorm(pixels[y * frame.width + x]).rgb, 1.0);
}

@group(0) @binding(2) var<storage, read_write> sampled: array<u32>;
@compute @workgroup_size(8, 8) fn sample(@builtin(global_invocation_id) id: vec3u) {
  if (id.x >= frame.sample_width || id.y >= frame.sample_height) { return; }
  let x = id.x * frame.width / frame.sample_width;
  let y = id.y * frame.height / frame.sample_height;
  sampled[id.y * frame.sample_width + id.x] = pixels[y * frame.width + x];
}
`

export function createPresenter() {
  let canvas = null
  let context = null
  let configured = null
  let gpu = null
  let sample = null

  // Pipelines and buffers for one device and canvas format.
  const resources = (device, format) => {
    if (gpu?.device === device && gpu.format === format) return gpu
    const module = device.createShaderModule({ code: SHADERS })
    gpu = {
      device,
      format,
      draw: device.createRenderPipeline({
        layout: 'auto',
        vertex: { module, entryPoint: 'cover' },
        fragment: { module, entryPoint: 'draw', targets: [{ format }] },
        primitive: { topology: 'triangle-list' },
      }),
      sample: device.createComputePipeline({
        layout: 'auto',
        compute: { module, entryPoint: 'sample' },
      }),
      frame: device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST }),
      sampled: null,
      readback: null,
    }
    return gpu
  }

  return {
    /** The canvas frames are drawn into (an OffscreenCanvas), or null for none. */
    setCanvas(next) {
      canvas = next
      context = null
      configured = null
    },
    get ready() {
      return !!canvas
    },
    /**
     * Draws `width` × `height` packed RGBA8 pixels from `buffer` (at `offset`) into the canvas, in
     * `colorSpace`, and starts reading back a small sample of them. Returns 0, or -1 when there is
     * no canvas or it cannot draw with this device, for the caller to read the frame back instead.
     */
    present(device, buffer, offset, width, height, colorSpace) {
      if (!canvas || !(buffer instanceof GPUBuffer) || offset % 256 !== 0) return -1
      context ??= canvas.getContext('webgpu')
      if (!context) return -1
      const format = navigator.gpu.getPreferredCanvasFormat()
      const space = colorSpace === 'display-p3' ? 'display-p3' : 'srgb'
      if (configured?.device !== device || configured.space !== space) {
        context.configure({ device, format, colorSpace: space, alphaMode: 'opaque' })
        configured = { device, space }
      }
      if (canvas.width !== width || canvas.height !== height) {
        canvas.width = width
        canvas.height = height
      }
      const r = resources(device, format)
      const scale = Math.min(1, SAMPLE_EDGE / Math.max(width, height))
      const sampleWidth = Math.max(1, Math.round(width * scale))
      const sampleHeight = Math.max(1, Math.round(height * scale))
      const bytes = sampleWidth * sampleHeight * 4
      const size = SAMPLE_EDGE * SAMPLE_EDGE * 4
      r.sampled ??= device.createBuffer({ size, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC })
      // A sample nobody took may still be mapping: the next one reads back into a buffer of its own.
      if (!r.readback || r.mapping) {
        r.readback = device.createBuffer({ size, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST })
        r.mapping = false
      }
      device.queue.writeBuffer(r.frame, 0, new Uint32Array([width, height, sampleWidth, sampleHeight]))
      const pixels = { buffer, offset, size: width * height * 4 }
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [
          { view: context.getCurrentTexture().createView(), loadOp: 'clear', storeOp: 'store', clearValue: [0, 0, 0, 1] },
        ],
      })
      pass.setPipeline(r.draw)
      pass.setBindGroup(
        0,
        device.createBindGroup({
          layout: r.draw.getBindGroupLayout(0),
          entries: [
            { binding: 0, resource: pixels },
            { binding: 1, resource: { buffer: r.frame } },
          ],
        }),
      )
      pass.draw(3)
      pass.end()
      const compute = encoder.beginComputePass()
      compute.setPipeline(r.sample)
      compute.setBindGroup(
        0,
        device.createBindGroup({
          layout: r.sample.getBindGroupLayout(0),
          entries: [
            { binding: 0, resource: pixels },
            { binding: 1, resource: { buffer: r.frame } },
            { binding: 2, resource: { buffer: r.sampled } },
          ],
        }),
      )
      compute.dispatchWorkgroups(Math.ceil(sampleWidth / 8), Math.ceil(sampleHeight / 8))
      compute.end()
      encoder.copyBufferToBuffer(r.sampled, 0, r.readback, 0, bytes)
      device.queue.submit([encoder.finish()])
      const readback = r.readback
      r.mapping = true
      sample = readback
        .mapAsync(GPUMapMode.READ, 0, bytes)
        .then(() => {
          const copy = new Uint8ClampedArray(readback.getMappedRange(0, bytes).slice(0))
          readback.unmap()
          return { pixels: copy, width: sampleWidth, height: sampleHeight }
        })
        .finally(() => {
          if (r.readback === readback) r.mapping = false
        })
      return 0
    },
    /** The sample of the frame last drawn, once read back; null if none was drawn since. */
    takeSample() {
      const taken = sample
      sample = null
      return taken
    },
  }
}
