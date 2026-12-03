import Foundation
import Metal
import FotufilmHalide
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// Layered Transport on Metal: scene preparation and development through the shipping AOT entry
/// points, and the transport through the Halide pipeline on Metal.
public enum LayeredMetalTransport {
    /// Whether this Layered Transport configuration can execute end-to-end on Metal device buffers
    /// without visiting CPU memory (full stage, no lens flare/diffusion, at most one donor, AOT
    /// Metal buffer wrapping, runtime MSL pack/alpha pipelines, and continuation variant available).
    public static func canProcessOnDevice(stock: FilmStock,
                                          options: FotufilmEngine.Options,
                                          realtime: Bool = false) -> Bool {
        guard fotufilm_transport_metal_buffers_available() == 1,
              TransportBackend.metal.isAvailable,
              options.transportConstruction(for: stock) != nil,
              options.stage == .full,
              stock.donorLayers.count <= 1,
              stock.flare * max(0, options.flareScale) + options.lensFilters.addedVeilingGlare <= 0,
              options.diffusionFilter == nil,
              let device = MTLCreateSystemDefaultDevice(),
              gpuKernelState(device) != nil
        else { return false }
        var check = (stock.isMonochrome ? FilmEngineFeature.monochrome : 0) | FilmEngineFeature.floatIO
        if realtime { check |= FilmEngineFeature.realtime }
        return fotufilm_halide_metal_variant_exists(check) == 1
    }

    public static func process(_ pixels: [Float], width: Int, height: Int, stock: FilmStock,
                               options: FotufilmEngine.Options, frameIndex: UInt64 = 0,
                               invocation: FilmEngineInvocation? = nil, pixelPitchMM: Double? = nil) throws -> [Float] {
        var linear: FilmOutputTransform? = nil
        return try process(pixels, width: width, height: height, stock: stock, options: options,
                           frameIndex: frameIndex, invocation: invocation, pixelPitchMM: pixelPitchMM,
                           outputTransform: &linear)
    }

    /// The same, delivering `outputTransform`'s encoding from the development itself when the
    /// build carries it; otherwise `outputTransform` comes back nil and the result is linear.
    public static func process(_ pixels: [Float], width: Int, height: Int, stock: FilmStock,
                               options: FotufilmEngine.Options, frameIndex: UInt64 = 0,
                               invocation: FilmEngineInvocation? = nil, pixelPitchMM: Double? = nil,
                               realtime: Bool = false,
                               outputTransform: inout FilmOutputTransform?) throws -> [Float] {
        guard pixels.count == width * height * 4, let model = options.transportConstruction(for: stock),
              TransportBackend.metal.isAvailable else { throw TransportError.backend("Metal transport unavailable") }
        let n = width * height
        let scene = TransportScene(rgba: pixels, width: width, height: height)
        // Heads rendered one at a time — a lens with flare or diffusion — expose the scene packed
        // opaque, as `render` packs it, through a light grid; both are made on the first such head.
        var opaque: [Float]?, grid = [Float]()
        let light = { (head: FilmEngineInvocation, destination: UnsafeMutablePointer<Float>) throws in
            if opaque == nil {
                var packed = pixels
                packed.withUnsafeMutableBufferPointer { packed in
                    rows(height) { range in
                        for i in range.lowerBound * width..<range.upperBound * width { packed[4 * i + 3] = 1 }
                    }
                }
                opaque = packed
                grid = [Float](repeating: 0, count: n * 3)
            }
            try lightGrid(opaque!, width: width, height: height, head, into: &grid)
            grid.withUnsafeBufferPointer { grid in
                rows(height) { range in
                    for i in range.lowerBound * width..<range.upperBound * width {
                        for c in 0..<3 { destination[c * n + i] = grid[3 * i + c] }
                    }
                }
            }
        }
        let execution = TransportExecution(render: render, backend: .metal, light: light)
        guard options.stage != .texture else {
            outputTransform = nil
            var result = try LayeredTransportRenderer.process(image: scene.image, stock: stock,
                options: options, model: model, frameIndex: frameIndex, execution: execution,
                invocation: invocation, pixelPitchMM: pixelPitchMM)
            var output = pixels
            output.withUnsafeMutableBufferPointer { output in
                withPlanes(&result.planes) { planes in
                    rows(height) { range in
                        for i in range.lowerBound * width..<range.upperBound * width {
                            for c in 0..<3 { output[4 * i + c] = planes[c][i] }
                        }
                    }
                }
            }
            return output
        }
        // The records develop as the develop reads them, interleaved, a donor stock's fourth in
        // the alpha (opaque otherwise); the scene's alpha is laid back over the developed frame.
        // The sum is let go before the development takes room of its own.
        var records = pixels
        var continuation: FilmEngineInvocation
        do {
            let exposed = try LayeredTransportRenderer.expose(scene: scene, stock: stock,
                options: options, model: model, frameIndex: frameIndex, execution: execution,
                invocation: invocation, pixelPitchMM: pixelPitchMM)
            exposed.sum.withUnsafeBufferPointer { sum in
                records.withUnsafeMutableBufferPointer { records in
                    rows(height) { range in
                        for i in range.lowerBound * width..<range.upperBound * width {
                            for c in 0..<exposed.channels { records[4 * i + c] = sum[c * n + i] }
                            if exposed.channels == 3 { records[4 * i + 3] = 1 }
                        }
                    }
                }
            }
            continuation = exposed.continuation
        }
        // The kernel would premultiply by the records' alpha — opaque, or a donor's fourth
        // record — so it encodes straight and the scene's alpha premultiplies below, on the
        // kernel's rule.
        var premultiplies = false
        if realtime { continuation.featureMask |= FilmEngineFeature.realtime }
        if var transform = outputTransform,
           encodes(continuation.featureMask, transfer: transform.transfer, realtime: realtime) {
            premultiplies = transform.premultiplied
            transform.premultiplied = false
            continuation.featureMask |= FilmEngineFeature.encodeOut
                | outputTransferFeature(transform.transfer, realtime: realtime)
            continuation.setOutputTransform(transform)
        } else {
            outputTransform = nil
        }
        var output = try develop(records, width: width, height: height, continuation)
        pixels.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { output in
                rows(height) { range in
                    for i in range.lowerBound * width..<range.upperBound * width {
                        let alpha = source[4 * i + 3]
                        if premultiplies && alpha != 1 {
                            for c in 0..<3 { output[4 * i + c] *= alpha }
                        }
                        output[4 * i + 3] = alpha
                    }
                }
            }
        }
        return output
    }

    /// Executes Layered Transport end-to-end on Metal device buffers with zero CPU copies or
    /// host-queue stalls: runs `TransportDomainPipeline` + all `TransportPipeline` components
    /// into `sumBuffer`, packs planar records into `recordsBuffer`, develops directly into
    /// `outputBuffer` (honouring `flipOutputY` and `outputStride`), and restores/premultiplies
    /// `sceneBuffer`'s original alpha on the GPU.
    public static func processMetalBuffers(
        sceneBuffer: MTLBuffer,
        sumBuffer: MTLBuffer,
        recordsBuffer: MTLBuffer,
        outputBuffer: MTLBuffer,
        flipOutputY: Bool,
        outputStride: Int,
        width: Int, height: Int,
        stock: FilmStock,
        options: FotufilmEngine.Options,
        frameIndex: UInt64 = 0,
        invocation: FilmEngineInvocation? = nil,
        pixelPitchMM: Double? = nil,
        realtime: Bool = false,
        outputTransform: inout FilmOutputTransform?
    ) throws {
        guard width > 0, height > 0,
              let model = options.transportConstruction(for: stock),
              canProcessOnDevice(stock: stock, options: options, realtime: realtime),
              let gpuKernels = gpuKernelState(sceneBuffer.device)
        else { throw TransportError.backend("GPU-resident Metal transport unavailable") }

        let pixels = width * height
        let stride = max(outputStride, width)
        let plan = try LayeredTransportRenderer.prepareFrameComponents(
            stock: stock, options: options, model: model,
            width: width, height: height, frameIndex: frameIndex,
            invocation: invocation, pixelPitchMM: pixelPitchMM)
        guard sceneBuffer.length >= pixels * 16,
              sumBuffer.length >= pixels * plan.channels * 4,
              recordsBuffer.length >= pixels * 16,
              outputBuffer.length >= ((height - 1) * stride + width) * 16
        else { throw TransportError.invalid("Metal transport buffer too small") }

        let sceneHandle = UInt64(UInt(bitPattern: Unmanaged.passUnretained(sceneBuffer as AnyObject).toOpaque()))
        let sumHandle = UInt64(UInt(bitPattern: Unmanaged.passUnretained(sumBuffer as AnyObject).toOpaque()))
        let recordsHandle = UInt64(UInt(bitPattern: Unmanaged.passUnretained(recordsBuffer as AnyObject).toOpaque()))
        let outputHandle = UInt64(UInt(bitPattern: Unmanaged.passUnretained(outputBuffer as AnyObject).toOpaque()))

        // 1) Transport exposure directly on GPU buffers (coalesced into active CB).
        let transportStatus: Int32 = withExtendedLifetime((sceneBuffer, sumBuffer)) {
            guard let first = plan.components.first?.head else {
                // Degenerate zero-component frame: zero-fill sumBuffer via finish(deliver=1).
                guard let frame = plan.invocation.configuration.withUnsafeBufferPointer({ cfg in
                    fotufilm_transport_frame_begin_metal(
                        sceneHandle, cfg.baseAddress, sumHandle,
                        Int32(width), Int32(height), Int32(plan.channels))
                }) else { return -3 }
                return fotufilm_transport_frame_finish(frame, 1)
            }
            guard let frame = first.configuration.withUnsafeBufferPointer({ cfg in
                fotufilm_transport_frame_begin_metal(
                    sceneHandle, cfg.baseAddress, sumHandle,
                    Int32(width), Int32(height), Int32(plan.channels))
            }) else { return -3 }
            var status: Int32 = 0
            for (head, stencils) in plan.components where status == 0 {
                status = head.configuration.withUnsafeBufferPointer { cfg in
                    head.spectral.exposure.values.withUnsafeBufferPointer { lut in
                        stencils.withUnsafeBufferPointer { st in
                            fotufilm_transport_frame_add(
                                frame, cfg.baseAddress, lut.baseAddress, st.baseAddress)
                        }
                    }
                }
            }
            let finished = fotufilm_transport_frame_finish(frame, status == 0 ? 1 : 0)
            return status == 0 ? finished : status
        }
        guard transportStatus == 0 else {
            throw TransportError.backend("Metal transport frame failed (\(transportStatus))")
        }

        // 2) Pack planar sum -> interleaved RGBA records on GPU.
        guard dispatchPack(gpuKernels, sum: sumBuffer, records: recordsBuffer,
                           pixels: pixels, channels: plan.channels)
        else {
            throw TransportError.backend("Metal transport record pack failed")
        }

        // 3) Develop interleaved records directly into outputBuffer (straight alpha; original
        //    scene alpha is restored and premultiplied in step 4).
        var continuation = plan.continuation
        continuation.featureMask |= FilmEngineFeature.floatIO
        if realtime { continuation.featureMask |= FilmEngineFeature.realtime }
        var premultiplies = false
        if var transform = outputTransform,
           encodes(continuation.featureMask, transfer: transform.transfer, realtime: realtime) {
            premultiplies = transform.premultiplied
            transform.premultiplied = false
            continuation.featureMask |= FilmEngineFeature.encodeOut
                | outputTransferFeature(transform.transfer, realtime: realtime)
            continuation.setOutputTransform(transform)
        } else {
            outputTransform = nil
        }

        let needLayout = flipOutputY || stride > width
        if needLayout {
            fotufilm_halide_metal_set_io_layout(
                0, 0, 0, 0,
                flipOutputY ? 1 : 0, Int32(stride), Int32(height))
        }
        defer {
            if needLayout {
                fotufilm_halide_metal_set_io_layout(0, 0, 0, 0, 0, 0, 0)
            }
        }
        let devStatus: Int32 = withExtendedLifetime((recordsBuffer, outputBuffer)) {
            continuation.configuration.withUnsafeBufferPointer { config in
                continuation.withSpectralPointers { exposure, film, paper in
                    fotufilm_halide_metal_process_buffers_float(
                        recordsHandle, outputHandle, Int32(width), Int32(height), 0, 0,
                        config.baseAddress, exposure, film, paper,
                        Int32(continuation.spectral.exposure.dimension),
                        continuation.spectralCacheID, continuation.featureMask,
                        continuation.seed)
                }
            }
        }
        guard devStatus == 0 else {
            throw TransportError.backend("Metal transport develop failed (\(devStatus))")
        }

        // 4) Restore original scene alpha (and premultiply RGB if requested) on GPU.
        guard dispatchRestoreAlpha(gpuKernels, scene: sceneBuffer, output: outputBuffer,
                                   width: width, height: height,
                                   flipOutputY: flipOutputY, outputStride: stride,
                                   premultiply: premultiplies)
        else {
            throw TransportError.backend("Metal transport alpha restore failed")
        }
    }

    /// The scene's light under a head invocation, as the three-channel grid LIGHT_OUT produces.
    /// Transport clears the legacy halation radii, so the grid has unit stride and retains every
    /// source pixel. The ordinary float entry point promises RGBA and cannot receive this variant.
    private static func lightGrid(_ scene: [Float], width: Int, height: Int,
                                  _ supplied: FilmEngineInvocation, into output: inout [Float]) throws {
        var invocation = supplied
        invocation.featureMask |= FilmEngineFeature.floatIO
        let status = scene.withUnsafeBufferPointer { source in
            if invocation.featureMask & FilmEngineFeature.flare != 0 {
                invocation.flareMean = invocation.measuredAreaWeightedFlareMean(
                    linearRGBA: source.baseAddress!, width: width, height: height)
            }
            return output.withUnsafeMutableBufferPointer { destination in
                invocation.configuration.withUnsafeBufferPointer { config in
                    invocation.withSpectralPointers { exposure, film, paper in
                        fotufilm_halide_metal_process_light_grid(
                            source.baseAddress, destination.baseAddress,
                            Int32(width), Int32(height), 0, Int32(height),
                            0, 0, config.baseAddress, exposure, film, paper,
                            Int32(invocation.spectral.exposure.dimension),
                            invocation.spectralCacheID, invocation.featureMask, invocation.seed)
                    }
                }
            }
        }
        guard status == 0 else { throw TransportError.backend("Metal transport stage failed (\(status))") }
    }

    private static func render(_ image: ImageBuffer, _ supplied: FilmEngineInvocation,
                               _ lightOnly: Bool) throws -> ImageBuffer {
        let width = image.width, height = image.height, n = image.pixelCount
        var input = Array(repeating: Float(1), count: n * 4)
        // A fourth plane is a donor stock's fourth record, read from the record input's alpha.
        let carried = image.planes.count
        input.withUnsafeMutableBufferPointer { input in
            reading(image.planes[...]) { planes in
                rows(height) { range in
                    for i in range.lowerBound * width..<range.upperBound * width {
                        for c in 0..<carried { input[4 * i + c] = planes[c][i] }
                    }
                }
            }
        }
        var result = ImageBuffer(width: width, height: height)
        if lightOnly {
            var grid = [Float](repeating: 0, count: n * 3)
            try lightGrid(input, width: width, height: height, supplied, into: &grid)
            unpack(grid, channels: 3, into: &result)
            return result
        }
        unpack(try develop(input, width: width, height: height, supplied), channels: 4, into: &result)
        return result
    }

    /// Whether the build develops a Layered frame's records under `mask` with its encoding.
    public static func encodes(_ mask: Int32,
                               transfer: FilmOutputTransform.Transfer? = nil,
                               realtime: Bool = false) -> Bool {
        var check = mask | FilmEngineFeature.floatIO | FilmEngineFeature.encodeOut
        if realtime {
            check |= FilmEngineFeature.realtime | outputTransferFeature(transfer, realtime: true)
        }
        return fotufilm_halide_metal_variant_exists(check) == 1
    }

    private struct GPUKernelState {
        let packPipeline: MTLComputePipelineState
        let alphaPipeline: MTLComputePipelineState
        let queue: MTLCommandQueue
    }

    private struct PackArgs {
        var pixels: UInt32
        var channels: UInt32
    }

    private struct AlphaArgs {
        var width: UInt32
        var height: UInt32
        var outputStride: UInt32
        var flipOutputY: UInt32
        var premultiply: UInt32
    }

    private static let gpuKernelSource = """
        #include <metal_stdlib>
        using namespace metal;
        static inline float sanitize_record(float v) {
            uint u = as_type<uint>(v);
            // Bit-pattern guard (immune to fast-math): keep only finite non-negative floats.
            return ((u & 0x80000000u) == 0u && (u & 0x7f800000u) != 0x7f800000u) ? v : 0.0f;
        }
        struct PackArgs { uint pixels; uint channels; };
        kernel void fotufilm_pack_transport_records(
            device const float *sum [[buffer(0)]],
            device float4 *records [[buffer(1)]],
            constant PackArgs &args [[buffer(2)]],
            uint idx [[thread_position_in_grid]]) {
            if (idx >= args.pixels) return;
            float r = sanitize_record(sum[idx]);
            float g = sanitize_record(sum[args.pixels + idx]);
            float b = sanitize_record(sum[2u * args.pixels + idx]);
            float a = (args.channels == 4u) ? sanitize_record(sum[3u * args.pixels + idx]) : 1.0f;
            records[idx] = float4(r, g, b, a);
        }
        struct AlphaArgs {
            uint width; uint height; uint outputStride; uint flipOutputY; uint premultiply;
        };
        kernel void fotufilm_restore_transport_alpha(
            device const float4 *scene [[buffer(0)]],
            device float4 *output [[buffer(1)]],
            constant AlphaArgs &args [[buffer(2)]],
            uint2 at [[thread_position_in_grid]]) {
            if (at.x >= args.width || at.y >= args.height) return;
            float alpha = scene[at.y * args.width + at.x].w;
            uint outY = (args.flipOutputY != 0u) ? (args.height - 1u - at.y) : at.y;
            uint outIdx = outY * args.outputStride + at.x;
            float4 px = output[outIdx];
            if (args.premultiply != 0u && alpha != 1.0f) {
                px.xyz *= alpha;
            }
            px.w = alpha;
            output[outIdx] = px;
        }
        """

    private static let gpuKernelLock = NSLock()
    nonisolated(unsafe) private static var gpuKernelStates: [ObjectIdentifier: GPUKernelState?] = [:]

    private static func gpuKernelState(_ device: MTLDevice) -> GPUKernelState? {
        gpuKernelLock.lock()
        defer { gpuKernelLock.unlock() }
        let key = ObjectIdentifier(device)
        if let cached = gpuKernelStates[key] { return cached }
        let opts = MTLCompileOptions()
        if #available(macOS 15.0, iOS 18.0, *) {
            opts.mathMode = .safe
        } else {
            opts.fastMathEnabled = false
        }
        guard let library = try? device.makeLibrary(source: gpuKernelSource, options: opts),
              let packFn = library.makeFunction(name: "fotufilm_pack_transport_records"),
              let alphaFn = library.makeFunction(name: "fotufilm_restore_transport_alpha"),
              let packPipeline = try? device.makeComputePipelineState(function: packFn),
              let alphaPipeline = try? device.makeComputePipelineState(function: alphaFn),
              let queue = device.makeCommandQueue()
        else {
            gpuKernelStates[key] = .some(nil)
            return nil
        }
        let state = GPUKernelState(packPipeline: packPipeline, alphaPipeline: alphaPipeline, queue: queue)
        gpuKernelStates[key] = state
        return state
    }

    private static func dispatchPack(_ state: GPUKernelState, sum: MTLBuffer, records: MTLBuffer,
                                     pixels: Int, channels: Int) -> Bool {
        var args = PackArgs(pixels: UInt32(pixels), channels: UInt32(channels))
        let tgWidth = min(pixels, state.packPipeline.maxTotalThreadsPerThreadgroup)
        let grid = MTLSize(width: pixels, height: 1, depth: 1)
        let tg = MTLSize(width: max(1, tgWidth), height: 1, depth: 1)
        func encode(_ enc: MTLComputeCommandEncoder) {
            enc.setComputePipelineState(state.packPipeline)
            enc.setBuffer(sum, offset: 0, index: 0)
            enc.setBuffer(records, offset: 0, index: 1)
            enc.setBytes(&args, length: MemoryLayout<PackArgs>.size, index: 2)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        }
        if let rawEnc = fotufilm_halide_metal_host_compute_encoder(),
           let enc = Unmanaged<AnyObject>.fromOpaque(rawEnc).takeUnretainedValue()
               as? MTLComputeCommandEncoder {
            encode(enc)
            return true
        }
        guard let cb = state.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return false }
        encode(enc)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    private static func dispatchRestoreAlpha(_ state: GPUKernelState, scene: MTLBuffer,
                                             output: MTLBuffer, width: Int, height: Int,
                                             flipOutputY: Bool, outputStride: Int,
                                             premultiply: Bool) -> Bool {
        var args = AlphaArgs(width: UInt32(width), height: UInt32(height),
                             outputStride: UInt32(outputStride),
                             flipOutputY: flipOutputY ? 1 : 0,
                             premultiply: premultiply ? 1 : 0)
        let across = min(width, state.alphaPipeline.threadExecutionWidth)
        let tg = MTLSize(width: max(1, across),
                         height: max(1, min(height, state.alphaPipeline.maxTotalThreadsPerThreadgroup / max(1, across))),
                         depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        func encode(_ enc: MTLComputeCommandEncoder) {
            enc.setComputePipelineState(state.alphaPipeline)
            enc.setBuffer(scene, offset: 0, index: 0)
            enc.setBuffer(output, offset: 0, index: 1)
            enc.setBytes(&args, length: MemoryLayout<AlphaArgs>.size, index: 2)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        }
        if let rawEnc = fotufilm_halide_metal_host_compute_encoder(),
           let enc = Unmanaged<AnyObject>.fromOpaque(rawEnc).takeUnretainedValue()
               as? MTLComputeCommandEncoder {
            encode(enc)
            return true
        }
        guard let cb = state.queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return false }
        encode(enc)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    /// The float develop of interleaved RGBA under an invocation.
    private static func develop(_ input: [Float], width: Int, height: Int,
                                _ supplied: FilmEngineInvocation) throws -> [Float] {
        var invocation = supplied
        invocation.featureMask |= FilmEngineFeature.floatIO
        if invocation.featureMask & FilmEngineFeature.flare != 0 {
            input.withUnsafeBufferPointer {
                invocation.flareMean = invocation.measuredAreaWeightedFlareMean(
                    linearRGBA: $0.baseAddress!, width: width, height: height)
            }
        }
        var output = [Float](repeating: 0, count: width * height * 4)
        let status = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                invocation.configuration.withUnsafeBufferPointer { config in
                    invocation.withSpectralPointers { exposure, film, paper in
                        fotufilm_halide_metal_process_linear_float(source.baseAddress, destination.baseAddress,
                            Int32(width), Int32(height), 0, 0, config.baseAddress,
                            exposure, film, paper, Int32(invocation.spectral.exposure.dimension),
                            invocation.spectralCacheID, invocation.featureMask, invocation.seed)
                    }
                }
            }
        }
        guard status == 0 else { throw TransportError.backend("Metal transport stage failed (\(status))") }
        return output
    }

    private static func unpack(_ interleaved: [Float], channels: Int, into image: inout ImageBuffer) {
        let width = image.width
        interleaved.withUnsafeBufferPointer { source in
            withPlanes(&image.planes) { planes in
                rows(image.height) { range in
                    for i in range.lowerBound * width..<range.upperBound * width {
                        for c in 0..<3 { planes[c][i] = source[channels * i + c] }
                    }
                }
            }
        }
    }

    /// The first three planes' storage, writable from several threads at once.
    private static func withPlanes(_ planes: inout [[Float]],
                                   _ body: ([UnsafeMutablePointer<Float>]) -> Void) {
        // Swapped out so each plane is borrowed alone, without a copy.
        var r = [Float](), g = [Float](), b = [Float]()
        swap(&r, &planes[0]); swap(&g, &planes[1]); swap(&b, &planes[2])
        defer { swap(&r, &planes[0]); swap(&g, &planes[1]); swap(&b, &planes[2]) }
        r.withUnsafeMutableBufferPointer { r in
            g.withUnsafeMutableBufferPointer { g in
                b.withUnsafeMutableBufferPointer { b in
                    body([r.baseAddress!, g.baseAddress!, b.baseAddress!])
                }
            }
        }
    }

    /// Every plane's storage, read from several threads at once.
    private static func reading(_ planes: ArraySlice<[Float]>, _ gathered: [UnsafePointer<Float>] = [],
                                _ body: ([UnsafePointer<Float>]) -> Void) {
        guard let first = planes.first else { return body(gathered) }
        first.withUnsafeBufferPointer { reading(planes.dropFirst(), gathered + [$0.baseAddress!], body) }
    }

    /// Runs `body` over bands of rows in parallel.
    private static func rows(_ height: Int, _ body: (Range<Int>) -> Void) {
        let bands = min(height, 64)
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            body(band * height / bands..<(band + 1) * height / bands)
        }
    }
}
