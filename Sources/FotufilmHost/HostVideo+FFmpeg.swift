#if canImport(CFotufilmVideo)
import CFotufilmVideo
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

// Movies through the system's FFmpeg (Sources/CFotufilmVideo), where there is no AVFoundation.
// The reader delivers the contracts `AVFoundationVideoSource` does; the writer the formats
// `AVFoundationVideoWriter` writes.

private func videoFailure(_ fallback: String) -> HostEngine.Failure {
    let reason = String(cString: ffv_last_error())
    return HostEngine.Failure(description: reason.isEmpty ? fallback : reason)
}

/// Opens movies with FFmpeg.
struct FFmpegVideoSources: HostVideoSourceFactory {
    static let extensions: Set<String> = ["mov", "mp4", "m4v", "mkv", "webm", "avi", "mts", "m2ts",
                                          "ts", "mxf", "3gp", "mpg", "mpeg", "wmv", "flv", "ogv"]

    func isMovie(_ url: URL) -> Bool { Self.extensions.contains(url.pathExtension.lowercased()) }

    func open(_ url: URL) throws -> HostVideoSource { try FFmpegVideoSource(url: url) }
}

/// Stands in where no FFmpeg loads, so a movie is refused for that reason and not read as a photo.
struct MissingFFmpeg: HostVideoSourceFactory {
    func isMovie(_ url: URL) -> Bool { FFmpegVideoSources().isMovie(url) }

    func open(_ url: URL) throws -> HostVideoSource {
        throw HostEngine.Failure(
            description: "Movies need FFmpeg 6, 7 or 8. Install it, then open Fotufilm again.")
    }
}

extension VideoSourceColor {
    /// `linearRec2020` of an HDR signal, for a GPU to make.
    var reading: HostVideoReading {
        // One channel through the curve alone, whatever the primaries.
        let curve = VideoSourceColor(transfer: transfer == .pq ? .pq : .hlg, primaries: .rec2020)
        let primaries: [Float]
        switch self.primaries {
        case .rec2020: primaries = HostVideoReading.identity
        case .displayP3: primaries = HostVideoReading.displayP3ToRec2020
        case .rec709: primaries = HostVideoReading.matrix(ColorScience.linearSRGBToRec2020)
        }
        let gamma = HLGTransfer.systemGamma
        return HostVideoReading(first: 0, last: 1, toLinear: primaries,
                                ootfExponent: transfer == .pq ? (1 - gamma) / gamma : 0) {
            transfer == .pq ? PQSceneTransfer.sceneLight($0) : curve.linearRec2020(SIMD3(repeating: $0)).x
        }
    }
}

/// A movie decoded by FFmpeg: 8-bit SDR colour-managed to Display P3 as the Mac's decoder manages
/// it, deeper SDR the same in float, HDR transfers and camera log as untouched signal converted
/// here, each to scene-linear Rec.2020.
final class FFmpegVideoSource: HostVideoSource {
    let url: URL
    let width: Int
    let height: Int
    let start: Double
    let duration: Double
    let frameRate: Double
    let hasAudio: Bool
    var taggedHeadroom: Float { tagged.sceneHeadroom }
    var isDeep: Bool { deepStorage || tagged.isHDR }

    let colorTag: String?

    private let tagged: VideoSourceColor
    private let deepStorage: Bool
    private let camera: CameraIdentity?
    private let sceneCCT: Float?
    private let lock = NSLock()
    /// The reader the previews step through, and what it was last asked for.
    private var cursor: (reader: OpaquePointer, key: String)?

    init(url: URL) throws {
        var info = ffv_info()
        guard let reader = ffv_open(url.path, Int32(FFV_STILLS), &info) else {
            throw videoFailure("This video could not be opened.")
        }
        ffv_close(reader)
        self.url = url
        width = Int(info.width)
        height = Int(info.height)
        start = info.start
        duration = info.end
        frameRate = info.frame_rate > 0 ? info.frame_rate : 30
        hasAudio = info.has_audio != 0
        deepStorage = info.bits > 8
        tagged = Self.tagged(transfer: info.transfer, primaries: info.primaries)
        colorTag = tagged.isHDR ? tagged.name : Self.tagName(primaries: info.primaries)
        // Make, model and white balance as the Mac reads them: the container's, then Sony's
        // embedded NonRealTimeMeta. A camera is both make and model or nothing.
        var make = Self.text(info.make), model = Self.text(info.model), cct: Float?
        if make == nil || model == nil || cct == nil, let sony = SonyNonRealTimeMeta.read(at: url) {
            make = make ?? sony.make
            model = model ?? sony.model
            cct = sony.cct
        }
        camera = make != nil && model != nil ? CameraIdentity(make: make, model: model) : nil
        sceneCCT = cct
    }

    deinit { if let cursor { ffv_close(cursor.reader) } }

    private static func text<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { raw in
            let text = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            return text.isEmpty ? nil : text
        }
    }

    /// The HDR transfer the stream declares, as `VideoSourceColor.tagged` reads a track's.
    private static func tagged(transfer: Int32, primaries: Int32) -> VideoSourceColor {
        let hdr: VideoSourceColor.Transfer
        switch transfer {
        case 18: hdr = .hlg
        case 16: hdr = .pq
        default: return .colorManagedSDR
        }
        switch primaries {
        case 1: return VideoSourceColor(transfer: hdr, primaries: .rec709)
        case 11, 12: return VideoSourceColor(transfer: hdr, primaries: .displayP3)
        default: return VideoSourceColor(transfer: hdr, primaries: .rec2020)
        }
    }

    /// An SDR stream's colour space by its primaries' code (ITU-T H.273).
    private static func tagName(primaries: Int32) -> String? {
        switch primaries {
        case 1: return VideoSourceColor.Primaries.rec709.name
        case 5, 6, 7: return "Rec.601"
        case 9: return VideoSourceColor.Primaries.rec2020.name
        case 11, 12: return VideoSourceColor.Primaries.displayP3.name
        default: return nil
        }
    }

    // MARK: Frames

    /// How a frame leaves the decoder: the Mac decoder's roads.
    private enum Road: String {
        case managed8, managedFloat, codes
    }

    private func road(_ interpretation: HostVideoInterpretation) -> Road {
        if case .camera = interpretation { return .codes }
        if tagged.isHDR { return .codes }
        return deepStorage ? .managedFloat : .managed8
    }

    private static let readAhead = 1.0

    /// Whether the previews still try the device's own decoder: until it fails on this movie.
    private var usesDevice = true

    /// The reader with the frame at `seconds` current. It reads on when that is a little way ahead,
    /// and is sent there otherwise.
    private func reader(at seconds: Double, road: Road) throws -> OpaquePointer {
        let key = "\(road)"
        if let cursor, cursor.key == key {
            var time = 0.0, length = 0.0
            ffv_current(cursor.reader, &time, &length)
            if seconds + tolerance >= time, seconds - time < Self.readAhead {
                var next = 0.0
                while true {
                    let waiting = ffv_peek(cursor.reader, &next)
                    guard waiting == 1, next <= seconds + tolerance else {
                        if waiting < 0, usesDevice { break }
                        return cursor.reader
                    }
                    guard ffv_step(cursor.reader) == 1 else { return cursor.reader }
                }
                usesDevice = false
            } else if ffv_seek(cursor.reader, max(start, seconds)) == 1 {
                return cursor.reader
            }
        }
        if let cursor { ffv_close(cursor.reader) }
        cursor = nil
        if usesDevice {
            if let reader = ffv_open(url.path, Int32(FFV_DEVICE), nil) {
                if ffv_seek(reader, max(start, seconds)) == 1 {
                    cursor = (reader, key)
                    return reader
                }
                ffv_close(reader)
            }
            usesDevice = false
        }
        guard let reader = ffv_open(url.path, Int32(FFV_SOFTWARE), nil) else { throw videoFailure("This video could not be read.") }
        cursor = (reader, key)
        guard ffv_seek(reader, max(start, seconds)) == 1 else {
            throw videoFailure("This video has no frame at \(seconds) s.")
        }
        return reader
    }

    func frame(at seconds: Double, width: Int, height: Int,
               interpretation: HostVideoInterpretation, displayCodes: Bool) throws -> HostVideoFrame {
        lock.lock()
        defer { lock.unlock() }
        let road = road(interpretation)
        // A movie paused has read past the frame it stopped on, which is still at hand.
        if let cursor, let shown = ahead.frame(at: seconds + tolerance, key: Ahead.key(road, interpretation)) {
            return try frame(cursor.reader, held: shown, width: width, height: height, road: road,
                             interpretation: interpretation, displayCodes: displayCodes)
        }
        ahead.clear()
        return try frame(try reader(at: seconds, road: road), width: width, height: height, road: road,
                         interpretation: interpretation, displayCodes: displayCodes)
    }

    func still(near seconds: Double, width: Int, height: Int) throws -> HostVideoFrame {
        guard let reader = ffv_open(url.path, Int32(FFV_STILLS), nil) else {
            throw videoFailure("This video could not be read.")
        }
        defer { ffv_close(reader) }
        guard ffv_seek_key(reader, max(start, seconds)) == 1 else {
            throw videoFailure("This video has no frame at \(seconds) s.")
        }
        return try frame(reader, width: width, height: height, road: road(.standard), interpretation: .standard,
                         displayCodes: true)
    }

    // MARK: Reading ahead

    /// Frames of a playing movie read before they are asked for, in order; the last of them is the
    /// reader's current one. It is emptied, under the source's lock, wherever the reader is sent
    /// somewhere else.
    private final class Ahead: @unchecked Sendable {
        /// Three frames to come: a tenth of a second for a slow one to hide in.
        static let depth = 4

        private let lock = NSLock()
        private var key = ""
        private var frames: [Held] = []
        private var last = -Double.infinity
        private var filling = false

        static func key(_ road: Road, _ interpretation: HostVideoInterpretation) -> String {
            "\(road)|\(interpretation)"
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        /// The frame showing at `seconds`, where it is certain to be: another follows it, or it is
        /// that frame's own time. The ones before it go.
        func frame(at seconds: Double, key: String) -> Held? {
            locked {
                guard key == self.key, let first = frames.first, first.time <= seconds else { return nil }
                let shown = frames.lastIndex { $0.time <= seconds }!
                guard shown + 1 < frames.count || seconds < frames[shown].time + frames[shown].duration else { return nil }
                frames.removeFirst(shown)
                return frames[0]
            }
        }

        func start(with frame: Held, key: String) {
            locked { (self.key, frames) = (key, [frame]) }
        }

        func clear() { locked { frames = [] } }

        /// Whether `key`'s frames are still wanted, one more of them if `frame` is given.
        func wants(_ key: String, adding frame: Held? = nil) -> Bool {
            locked {
                guard key == self.key, !frames.isEmpty else { return false }
                if let frame { frames.append(frame) }
                return frames.count < Self.depth
            }
        }

        /// Notes that `seconds` was asked for; true where the movie is stepping on and nobody is
        /// reading ahead for it yet.
        func begin(at seconds: Double, step: Double) -> Bool {
            locked {
                let moved = seconds - last
                last = seconds
                guard moved > 0, moved < step, !filling, !frames.isEmpty, frames.count < Self.depth else { return false }
                filling = true
                return true
            }
        }

        func end() { locked { filling = false } }
    }

    /// A frame the reader has read, kept.
    private final class Held {
        let time, duration: Double
        let planes: HostVideoPlanes
        fileprivate var source: ffv_planes

        init(_ source: ffv_planes, reading: HostVideoReading) {
            (self.source, time, duration) = (source, source.time, source.duration)
            let pointers = [source.planes.0, source.planes.1, source.planes.2].compactMap { $0.map(UnsafeRawPointer.init) }
            let rows = [source.row_bytes.0, source.row_bytes.1, source.row_bytes.2].map(Int.init)
            planes = HostVideoPlanes(planes: pointers, rowBytes: rows, width: Int(source.width),
                                     height: Int(source.height), reading: reading) {
                var source = source
                ffv_release(&source)
            }
            (planes.chromaWidth, planes.chromaHeight) = (Int(source.chroma_width), Int(source.chroma_height))
            planes.chromaCentred = (source.chroma_centred_x != 0, source.chroma_centred_y != 0)
            planes.bytesPerSample = Int(source.bytes_per_sample)
            planes.quarterTurns = Int(source.quarter_turns)
            planes.toSignal = withUnsafeBytes(of: source.to_signal) { Array($0.bindMemory(to: Float.self)) }
        }
    }

    private let ahead = Ahead()
    private static let aheadQueue = DispatchQueue(label: "fotufilm.video.ahead", qos: .userInitiated)
    private var tolerance: Double { 0.25 / frameRate }

    func planes(at seconds: Double, interpretation: HostVideoInterpretation) throws -> HostVideoPlanes? {
        let road = road(interpretation)
        let key = Ahead.key(road, interpretation)
        // One at hand is taken without waiting for the one being decoded.
        var shown = ahead.frame(at: seconds + tolerance, key: key)
        if shown == nil {
            lock.lock()
            defer { lock.unlock() }
            shown = ahead.frame(at: seconds + tolerance, key: key)
            if shown == nil {
                ahead.clear()
                shown = hold(try reader(at: seconds, road: road), interpretation, road: road)
                if let shown { ahead.start(with: shown, key: key) }
            }
        }
        if shown != nil, ahead.begin(at: seconds, step: Self.readAhead) {
            Self.aheadQueue.async { self.readOn(interpretation, road: road, key: key) }
        }
        return shown?.planes
    }

    private func hold(_ reader: OpaquePointer, _ interpretation: HostVideoInterpretation, road: Road) -> Held? {
        var held = ffv_planes()
        guard ffv_hold(reader, &held) == 1 else { return nil }
        return Held(held, reading: reading(interpretation, road: road, reader: reader))
    }

    /// Reads on until enough frames wait. A frame at a time, so a request for one it has not come to
    /// waits for no more than that. The movie's end and a decoder that fails are left for `reader`.
    private func readOn(_ interpretation: HostVideoInterpretation, road: Road, key: String) {
        defer { ahead.end() }
        while true {
            lock.lock()
            defer { lock.unlock() }
            guard ahead.wants(key), let cursor, ffv_step(cursor.reader) == 1,
                  let next = hold(cursor.reader, interpretation, road: road),
                  ahead.wants(key, adding: next) else { return }
        }
    }

    private var readings: [String: HostVideoReading] = [:]

    /// `frame`'s own conversion of a signal, for a GPU to make.
    private func reading(_ interpretation: HostVideoInterpretation, road: Road,
                         reader: OpaquePointer) -> HostVideoReading {
        let key = "\(road)|\(interpretation)"
        if let made = readings[key] { return made }
        let reading: HostVideoReading
        switch road {
        case .managed8, .managedFloat:
            var curve = [Float](repeating: 0, count: HostVideoReading.entries)
            var displayP3 = [Float](repeating: 0, count: 9), rec2020 = displayP3
            ffv_managed_colour(reader, &curve, Int32(curve.count), -0.5, 1.5, &displayP3, &rec2020)
            let eight = road == .managed8
            reading = HostVideoReading(curve: curve, first: -0.5, last: 1.5,
                                       toLinear: eight ? displayP3 : rec2020, clips: eight,
                                       toScene: eight ? HostVideoReading.displayP3ToRec2020
                                                      : HostVideoReading.identity)
        case .codes:
            if case .camera(let encoding) = interpretation {
                let curve = encoding.curve
                reading = HostVideoReading(first: -0.125, last: 1.125, toLinear: gamut(of: encoding),
                                           transfer: curve.linear)
            } else {
                reading = tagged.reading
            }
        }
        readings[key] = reading
        return reading
    }

    /// Row-major camera gamut to Rec.2020, with diffuse white at 1.
    private func gamut(of encoding: CameraLogEncoding) -> [Float] {
        CameraProfileCorrection.composedGamut(
            base: encoding.gamut.toRec2020.map { Float($0) }, camera: camera, cct: sceneCCT)
            .map { $0 / 0.9 }
    }

    func frames(from start: Double, to end: Double, width: Int, height: Int,
                interpretation: HostVideoInterpretation, displayCodes: Bool) throws
        -> HostVideoFrameReader {
        guard let reader = ffv_open(url.path, Int32(FFV_SOFTWARE), nil) else { throw videoFailure("This video could not be read.") }
        let road = road(interpretation)
        let opened = ffv_seek(reader, start)
        guard opened >= 0 else {
            ffv_close(reader)
            throw videoFailure("This video could not be read.")
        }
        return Frames(reader: reader, available: opened == 1, end: end) { [self] reader in
            try frame(reader, width: width, height: height, road: road,
                      interpretation: interpretation, displayCodes: displayCodes)
        }
    }

    private final class Frames: HostVideoFrameReader {
        let reader: OpaquePointer
        var available: Bool
        let end: Double
        let convert: (OpaquePointer) throws -> HostVideoFrame

        init(reader: OpaquePointer, available: Bool, end: Double,
             convert: @escaping (OpaquePointer) throws -> HostVideoFrame) {
            self.reader = reader
            self.available = available
            self.end = end
            self.convert = convert
        }

        deinit { ffv_close(reader) }

        func next() throws -> HostVideoFrame? {
            guard available else { return nil }
            var time = 0.0, length = 0.0
            ffv_current(reader, &time, &length)
            guard time < end else { return nil }
            let frame = try convert(reader)
            let stepped = ffv_step(reader)
            guard stepped >= 0 else { throw videoFailure("The video stopped decoding.") }
            available = stepped == 1
            return frame
        }
    }

    /// The reader's current frame, or a `held` one, at `width` x `height` on its road.
    private func frame(_ reader: OpaquePointer, held: Held? = nil, width: Int, height: Int, road: Road,
                       interpretation: HostVideoInterpretation,
                       displayCodes: Bool) throws -> HostVideoFrame {
        var time = 0.0, length = 0.0
        if let held { (time, length) = (held.time, held.duration) } else { ffv_current(reader, &time, &length) }
        func convert(_ format: Int32, _ pixels: UnsafeMutableRawPointer?, _ rowBytes: Int) -> Int32 {
            guard let held else {
                return ffv_convert(reader, format, Int32(width), Int32(height), pixels, rowBytes)
            }
            return ffv_convert_held(reader, &held.source, format, Int32(width), Int32(height), pixels, rowBytes)
        }
        if road == .managed8 {
            var codes = [UInt8](repeating: 0, count: width * height * 4)
            let status = codes.withUnsafeMutableBytes {
                convert(Int32(FFV_DISPLAY_P3_8), $0.baseAddress, width * 4)
            }
            guard status == 0 else { throw videoFailure("A video frame could not be read.") }
            // The Mac's 8-bit road hands its codes over, or reads them as light (`srgbTable`).
            return displayCodes
                ? HostVideoFrame(time: time, duration: length, width: width, height: height,
                                 rgba: [], display8: codes)
                : HostVideoFrame(time: time, duration: length, width: width, height: height,
                                 rgba: HostVideoFrame.scene(display8: codes))
        }
        var rgba = [Float](repeating: 1, count: width * height * 4)
        let format = road == .managedFloat ? FFV_LINEAR_REC2020 : FFV_SIGNAL
        let status = rgba.withUnsafeMutableBytes {
            convert(Int32(format), $0.baseAddress, width * 16)
        }
        guard status == 0 else { throw videoFailure("A video frame could not be read.") }
        if road == .codes {
            let pixel = pixelConversion(interpretation)
            rgba.withUnsafeMutableBufferPointer { out in
                let out = out
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        let rgb = pixel(SIMD3(out[i], out[i + 1], out[i + 2]))
                        out[i] = rgb.x.isFinite ? rgb.x : 0
                        out[i + 1] = rgb.y.isFinite ? rgb.y : 0
                        out[i + 2] = rgb.z.isFinite ? rgb.z : 0
                    }
                }
            }
        }
        return HostVideoFrame(time: time, duration: length, width: width, height: height, rgba: rgba)
    }

    /// Signal to the working space, as the Mac's decoder converts its untouched code values. An
    /// HDR clip keeps its tagged placement: this platform has no SDR rendition of it to align to
    /// (the Mac's `standardExposureGain`).
    private func pixelConversion(
        _ interpretation: HostVideoInterpretation
    ) -> (SIMD3<Float>) -> SIMD3<Float> {
        guard case .camera(let encoding) = interpretation else {
            let color = tagged
            return { color.linearRec2020($0) }
        }
        let curve = encoding.curve
        let m = gamut(of: encoding)
        let r = SIMD3(m[0], m[1], m[2]), g = SIMD3(m[3], m[4], m[5]), b = SIMD3(m[6], m[7], m[8])
        return { code in
            let linear = SIMD3(curve.linear(code.x), curve.linear(code.y), curve.linear(code.z))
            return SIMD3((r * linear).sum(), (g * linear).sum(), (b * linear).sum())
        }
    }

    // MARK: Sound

    func audioPCM(sampleRate: Int) throws -> (samples: [Int16], channels: Int)? {
        guard hasAudio else { return nil }
        var pointer: UnsafeMutablePointer<Int16>?
        var count = 0
        guard ffv_audio(url.path, Int32(sampleRate), &pointer, &count) == 1, let pointer else {
            return nil
        }
        defer { ffv_free(pointer) }
        var samples = Array(UnsafeBufferPointer(start: pointer, count: count))
        // Padded to the movie's length, so the clock runs to its last frame.
        let wanted = Int(duration * Double(sampleRate)) * 2
        if samples.count < wanted { samples.append(contentsOf: repeatElement(0, count: wanted - samples.count)) }
        return (samples, 2)
    }
}

/// Writes movies with FFmpeg.
struct FFmpegVideoWriters: HostVideoWriterFactory {
    var formats: [HostVideoFormat] {
        let codecs = ffv_codecs()
        return HostVideoFormat.deliveries.filter { format in
            codecs & (1 << FFmpegVideoWriter.codec(format.id)) != 0
        }
    }

    func writer(for format: HostVideoFormat) throws -> HostVideoWriter { FFmpegVideoWriter() }
}

final class FFmpegVideoWriter: HostVideoWriter {
    private var writer: OpaquePointer?
    private var delivery: HostVideoDelivery?
    /// The encoder's input for one frame, when it is not the developed pixels as they are.
    private var staging: UnsafeMutableRawBufferPointer?

    static func codec(_ id: String) -> Int32 {
        id == "hevc10" ? Int32(FFV_CODEC_HEVC10)
            : id.hasPrefix("prores") ? Int32(FFV_CODEC_PRORES) : Int32(FFV_CODEC_H264)
    }

    private static func proResProfile(_ id: String) -> Int32 {
        ["prores422proxy": 0, "prores422lt": 1, "prores422": 2, "prores422hq": 3,
         "prores4444": 4, "prores4444xq": 5][id] ?? 2
    }

    deinit {
        if let writer { ffv_writer_cancel(writer) }
        staging?.deallocate()
    }

    func begin(_ delivery: HostVideoDelivery) throws {
        self.delivery = delivery
        let hdr = delivery.hdr && delivery.format.carriesHDR
        let bitsPerPixel = delivery.format.compresses ? delivery.bitrate.bitsPerPixel(hdr: hdr) : nil
        let audio = (delivery.audio as? FFmpegVideoSource)?.url.path
        let targetNits = Double(exp2(max(delivery.hdrHeadroomStops, 0.5)))
            * Double(FilmOutputConversion.bt2408DiffuseWhiteNits)
        let masterMaxNits: Double = targetNits <= 1000 ? 1000 : (targetNits <= 4000 ? 4000 : 10000)
        let maxCLL = UInt16(min(max(targetNits.rounded(), 203), 10_000))
        let maxFALL = UInt16(min(Int(maxCLL), 400))
        let opened: OpaquePointer? = delivery.url.path.withCString { path in
            func open(_ audio: UnsafePointer<CChar>?) -> OpaquePointer? {
                var config = ffv_writer_config(
                    path: path, codec: Self.codec(delivery.format.id),
                    prores_profile: Self.proResProfile(delivery.format.id),
                    width: Int32(delivery.width), height: Int32(delivery.height),
                    frame_rate: delivery.frameRate,
                    bit_rate: bitsPerPixel.map {
                        Int64(Double(delivery.width * delivery.height) * delivery.frameRate * $0)
                    } ?? 0,
                    hdr: hdr ? 1 : 0, start: delivery.range.lowerBound,
                    end: delivery.range.upperBound, audio_path: audio,
                    hdr_transfer: delivery.hdrTransfer == .pq ? Int32(FFV_HDR_PQ) : Int32(FFV_HDR_HLG),
                    master_max_nits: masterMaxNits, max_cll: maxCLL, max_fall: maxFALL)
                return ffv_writer_open(&config)
            }
            guard let audio else { return open(nil) }
            return audio.withCString { open($0) }
        }
        guard let opened else { throw videoFailure("The video could not be written.") }
        writer = opened
        let pixels = ffv_writer_pixels(opened)
        if pixels != Int32(FFV_PIXELS_RGBA8) {
            // 16-bit RGBA for ProRes, or P010's luma and chroma planes for 10-bit HEVC.
            let bytes = pixels == Int32(FFV_PIXELS_RGBA64)
                ? delivery.width * delivery.height * 8
                : delivery.width * 2 * (delivery.height + delivery.height / 2)
            staging = .allocate(byteCount: bytes, alignment: 64)
        }
    }

    /// The encoder chosen, for timings and tests.
    var encoderName: String { writer.map { String(cString: ffv_writer_encoder($0)) } ?? "" }

    func append(_ pixels: UnsafeRawBufferPointer, at seconds: Double) throws {
        guard let writer, let delivery else { return }
        let (width, height) = (delivery.width, delivery.height)
        let hdr = delivery.hdr && delivery.format.carriesHDR
        var source = UnsafeRawPointer(pixels.baseAddress!)
        var rowBytes = width * 4
        if let staging {
            let base = staging.baseAddress!
            if ffv_writer_pixels(writer) == Int32(FFV_PIXELS_RGBA64) {
                HostVideoPixels.fillRGB16(pixels, width: width, height: height,
                                          knee: delivery.shoulderKnee, hdr: hdr,
                                          hdrTransfer: delivery.hdrTransfer, into: base,
                                          rowBytes: width * 8, layout: .rgbaLittleEndian)
                rowBytes = width * 8
            } else {
                let luma = base.assumingMemoryBound(to: UInt16.self)
                HostVideoPixels.fillP010(pixels, width: width, height: height,
                                         knee: delivery.shoulderKnee, hdr: hdr,
                                         hdrTransfer: delivery.hdrTransfer, luma: luma,
                                         lumaStride: width, chroma: luma + width * height,
                                         chromaStride: width)
                rowBytes = width * 2
            }
            source = UnsafeRawPointer(base)
        }
        guard ffv_writer_append(writer, source, rowBytes, seconds) == 0 else {
            throw videoFailure("The video could not be written.")
        }
    }

    func finish() throws {
        guard let writer else { return }
        self.writer = nil
        guard ffv_writer_finish(writer) == 0 else {
            if let url = delivery?.url { try? FileManager.default.removeItem(at: url) }
            throw videoFailure("The video could not be finished.")
        }
    }

    func cancel() {
        if let writer { ffv_writer_cancel(writer) }
        writer = nil
    }
}
#endif
