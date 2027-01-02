import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

extension SceneGeometry {
    /// `edit.portrait`: the photograph taken again through another lens, before the film is exposed.
    struct Portrait: Decodable, Equatable {
        var enabled = false
        /// A lens file's name without its extension; nil is the first.
        var lens: String?
        /// Nil is wide open.
        var aperture: Double?
        /// A unit point of the photograph as decoded, before any geometry; nil finds the subject.
        var focus: [Double]?
        /// A depth model's `id`; nil is the default.
        var model: String?
        /// Nil is the model's own default.
        var effort: HostDepthEffort?
        /// The 35 mm equivalent the photograph was taken at, where its file does not say or is wrong.
        var focalLength: Double?
        /// How far around outlines the photograph's colours decide what belongs to the near side, 0 to 1;
        /// nil is the usual, halfway.
        var edges: Double?

        var edgeRefinement: Float { Float(min(max(edges ?? 0.5, 0), 1) * 2 - 1) }

        var focusPoint: SIMD2<Double>? {
            guard let focus, focus.count == 2, focus.allSatisfy({ (0...1).contains($0) }) else { return nil }
            return SIMD2(focus[0], focus[1])
        }
    }
}

extension HostCaptureSummary {
    /// The 35 mm equivalent the file states, or that its sensor's size gives.
    func equivalent35(_ sensor: SensorFrame?) -> Double? {
        if let focalLength35, focalLength35 > 0 { return focalLength35 }
        guard let focalLength, focalLength > 0, let sensor else { return nil }
        return focalLength * Double(SensorFrame.diagonal135MM)
            / Double((sensor.longSideMM * sensor.longSideMM + sensor.shortSideMM * sensor.shortSideMM).squareRoot())
    }
}

/// What a render says of its portrait, for the editor to show.
struct HostPortraitReport {
    /// Unit point of the photograph as decoded.
    var focus: SIMD2<Double>
    var foundFocus: Bool
    var metres: Double
    /// The 35 mm equivalent used, and whether the file stated it.
    var focalLength: Double
    var statedFocalLength: Bool
}

#if FOTUFILM_VOGEL_ENABLED
import CFilmEngineVogel

/// Portrait mode: runs the depth model, and keeps one photograph ready on the GPU so a change of focus
/// or aperture only fires rays again. A photograph leaves here as a `HostImage` that renders itself at
/// whatever size is asked for, and the rest of the host treats it as any other.
final class HostPortraits {
    struct Lens {
        var id: String
        var name: String
        var focalLength: Double
        var maxAperture: Double
        fileprivate var handle: ff_taking_lens_t
    }
    /// How many rays a pixel is worth, in whole sets of the 13 wavelengths.
    enum Quality: UInt32 { case draft = 130, preview = 520, finished = 1040 }
    /// What an export's lens blur has over the preview of the same photograph: a larger picture, or no
    /// larger with more rays. `plain` is one no preview was made of.
    enum Finish: String { case detail, smooth, plain }

    /// Hears an export's lens blur being rendered, and nil once it is done, on the thread rendering it.
    @TaskLocal static var finishing: ((Finish?) -> Void)?

    /// The long edge outlines are worked out at; larger copies follow them.
    private static let outlineEdge = 2400
    private static let resultBytes = 192 << 20
    /// A photograph that says nothing of its lens is taken for one from a phone.
    static let assumedFocalLength = 26.0

    static let shared = HostPortraits()

    let lenses: [Lens]
    /// Settable for tests, which bring a model of their own.
    var models: HostDepthModels?
    private let lock = NSLock()
    private var renderer: ff_portrait_t?

    private struct PhotoKey: Equatable {
        var image: ObjectIdentifier
        var model: String
        var effort: HostDepthEffort
        var turns: Int
        var focalLength: Double
        var edgeRefinement: Float
    }
    /// The photograph on the GPU, and the long edge it is held at.
    private var held: (key: PhotoKey, image: HostService.Weak<HostImage>, edge: Int, width: Int, height: Int)?
    /// Distances the models have answered, small enough to keep for a whole session's photographs.
    private var readings: [(image: HostService.Weak<HostImage>, model: String, effort: HostDepthEffort, turns: Int,
                            depth: [Float], width: Int, height: Int)] = []
    private var found: [(image: HostService.Weak<HostImage>, point: SIMD2<Double>)] = []
    /// The long edge of the largest preview made of each photograph.
    private var previewed: [(image: HostService.Weak<HostImage>, edge: Int)] = []
    private var pictures: [(source: HostService.Weak<HostImage>, key: String, picture: HostImage)] = []
    private var results: [(key: String, width: Int, height: Int, rgba: [Float])] = []

    private init() {
        var lenses: [Lens] = []
        if let folder = Self.locate("portrait/lenses", or: "film-engine/lenses"),
           let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "json" {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                var handle: ff_taking_lens_t?
                var info = ff_taking_lens_info_t()
                guard ff_taking_lens_create(text, text.utf8.count, &handle) == FF_OK, let handle,
                      ff_taking_lens_info(handle, &info) == FF_OK else { continue }
                let name = withUnsafePointer(to: &info.name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
                }
                lenses.append(Lens(id: file.deletingPathExtension().lastPathComponent, name: name,
                                   focalLength: Double(info.focal_length),
                                   maxAperture: Double(info.max_aperture), handle: handle))
            }
        }
        self.lenses = lenses
        models = Self.openModels()
    }

    /// A resource in the bundle, or in the source tree a test runs from.
    private static func locate(_ bundled: String, or source: String) -> URL? {
        VogelDeveloper.candidateSearchRoots().lazy
            .flatMap { root in [bundled, "Resources/" + bundled, source].map(root.appendingPathComponent) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func openModels() -> HostDepthModels? {
        guard let runner = HostPlatform.current.depth,
              let file = locate("portrait/depth-models.json", or: "film-engine/depth-models.json"),
              let catalogue = try? Data(contentsOf: file) else { return nil }
        let environment = ProcessInfo.processInfo.environment
        var bundled = [file.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)]
        if let folder = environment["FOTUFILM_DEPTH_MODELS"], !folder.isEmpty {
            bundled.insert(URL(fileURLWithPath: folder, isDirectory: true), at: 0)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return try? HostDepthModels(
            catalogue: catalogue, bundled: bundled,
            installed: support.appendingPathComponent("Fotufilm/Depth Models", isDirectory: true),
            runner: runner, digest: HostPlatform.current.fileDigest)
    }

    /// Whether portrait mode can run here at all.
    var available: Bool { !lenses.isEmpty && models != nil }

    /// What the editor offers, in `capabilities.portrait`.
    var capability: [String: Any] {
        ["lenses": lenses.map { ["id": $0.id, "name": $0.name, "focalLength": $0.focalLength, "maxAperture": $0.maxAperture] },
         "assumedFocalLength": Self.assumedFocalLength]
    }

    func lens(_ id: String?) -> Lens { lenses.first { $0.id == id } ?? lenses[0] }

    private static func error() -> HostEngine.Failure {
        HostEngine.Failure(description: ff_portrait_last_error().map { String(cString: $0) } ?? "The portrait failed.")
    }

    // MARK: Pictures

    /// The photograph through the lens, as an image that renders what it is asked for. `turns` are the
    /// quarter turns the edit gives it, which stand it upright for the model.
    func picture(of source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int, quality: Quality,
                 continuing: @escaping () -> () -> Bool) -> HostImage {
        let key = "\(settings)|\(turns)|\(quality)"
        lock.lock()
        defer { lock.unlock() }
        pictures.removeAll { $0.source.object == nil }
        if let index = pictures.firstIndex(where: { $0.source.object === source && $0.key == key }) {
            let hit = pictures.remove(at: index)
            pictures.append(hit)
            return hit.picture
        }
        let failure = Failure()
        let name = "\(ObjectIdentifier(source))|\(key)"
        let working = source.workingSize
        let picture = HostImage(width: source.width, height: source.height, working: working,
                                contentHeadroom: source.contentHeadroom) { [weak self, weak source] width, height in
            let blank = { [Float](repeating: 0, count: width * height * 4) }
            guard let self, let source else { return blank() }
            do {
                return try self.render(source, settings, turns: turns, quality: quality, name: name,
                                       width: width, height: height, continues: continuing())
            } catch {
                failure.set(error)
                return blank()
            }
        }
        picture.takeFailure = failure.take
        picture.describe(as: source)
        pictures.append((.init(source), key, picture))
        if pictures.count > 6 { pictures.removeFirst() }
        return picture
    }

    private final class Failure {
        private let lock = NSLock()
        private var error: Error?
        func set(_ next: Error) { lock.lock(); error = next; lock.unlock() }
        func take() -> Error? { lock.lock(); defer { error = nil; lock.unlock() }; return error }
    }

    private static let depthColors = ["rainbow": FF_DEPTH_RAINBOW, "heat": FF_DEPTH_HEAT, "ocean": FF_DEPTH_OCEAN,
                                      "focus": FF_DEPTH_FOCUS]

    /// The distances as a picture, with what the lens holds sharp marked.
    func depthPicture(of source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int, colors: String?) throws -> HostImage {
        let key = "\(settings)|\(turns)|depth|\(colors ?? "")"
        lock.lock()
        defer { lock.unlock() }
        if let hit = pictures.first(where: { $0.source.object === source && $0.key == key }) { return hit.picture }
        let renderer = try hold(source, settings, turns: turns, edge: 0)
        let lens = lens(settings.lens), (width, height) = outline(source)
        let focus = try focus(source, settings, turns: turns, renderer)
        let pupil = lens.focalLength / max(settings.aperture ?? 0, lens.maxAperture) / 1000
        var rgba = [Float](repeating: 1, count: width * height * 4)
        guard ff_portrait_depth_picture(renderer, Float(focus.metres), Float(pupil),
                                        Self.depthColors[colors ?? ""] ?? FF_DEPTH_GREY, &rgba) == FF_OK else { throw Self.error() }
        let picture = HostImage(rgba: rgba, width: width, height: height, contentHeadroom: 1, alreadyOpaque: true)
        pictures.append((.init(source), key, picture))
        if pictures.count > 6 { pictures.removeFirst() }
        return picture
    }

    /// Where the picture is focused and how far that is, without rendering it.
    func report(_ source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int) throws -> HostPortraitReport {
        lock.lock()
        defer { lock.unlock() }
        let renderer = try hold(source, settings, turns: turns, edge: 0)
        let focus = try focus(source, settings, turns: turns, renderer)
        let stated = source.captureSummary?.equivalent35(source.sensorFrame)
        return HostPortraitReport(focus: focus.point, foundFocus: settings.focusPoint == nil, metres: focus.metres,
                                  focalLength: settings.focalLength ?? stated ?? Self.assumedFocalLength,
                                  statedFocalLength: stated != nil)
    }

    /// Lets go of what is kept of photographs no longer open, or of everything.
    func trim(all: Bool) {
        lock.lock()
        defer { lock.unlock() }
        readings.removeAll { $0.image.object == nil }
        found.removeAll { $0.image.object == nil }
        previewed.removeAll { $0.image.object == nil }
        pictures.removeAll { $0.source.object == nil }
        guard all || held?.image.object == nil else { return }
        results.removeAll()
        if let renderer { ff_portrait_destroy(renderer) }
        renderer = nil
        held = nil
    }

    // MARK: Work, under the lock

    private func outline(_ source: HostImage) -> (Int, Int) {
        let size = AreaResample.size(width: source.width, height: source.height, maxEdge: Self.outlineEdge)
        return (size.width, size.height)
    }

    private func focalOverWidth(_ source: HostImage, _ settings: SceneGeometry.Portrait) -> Double {
        let mm = settings.focalLength ?? source.captureSummary?.equivalent35(source.sensorFrame) ?? Self.assumedFocalLength
        let (w, h) = (Double(source.width), Double(source.height))
        return min(max(mm, 8), 1200) / Double(SensorFrame.diagonal135MM) * (w * w + h * h).squareRoot() / w
    }

    /// The photograph on the GPU as its layers, at least `edge` long.
    private func hold(_ source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int, edge: Int) throws -> ff_portrait_t {
        guard let models, let model = models.model(settings.model), !lenses.isEmpty else {
            throw HostEngine.Failure(description: "This build has no portrait mode.")
        }
        let effort = model.effort(settings.effort)
        let focal = focalOverWidth(source, settings)
        let key = PhotoKey(image: ObjectIdentifier(source), model: model.id, effort: effort, turns: turns, focalLength: focal,
                           edgeRefinement: settings.edgeRefinement)
        let working = source.workingSize, full = max(source.width, source.height)
        // The resident copy serves previews; an export or a deep zoom takes the photograph's own pixels.
        let whole = edge > max(working.width, working.height) + 1
        if let held, held.key == key, held.image.object === source, held.edge >= (whole ? full : 0), let renderer { return renderer }

        if renderer == nil {
            guard let shaders = VogelDeveloper.locateShaderDirectory() else {
                throw HostEngine.Failure(description: "The portrait shaders are missing from this build.")
            }
            var made: ff_portrait_t?
            guard ff_portrait_create(VogelDeveloper.gpuBackend, shaders, &made) == FF_OK, let made else { throw Self.error() }
            renderer = made
        }
        guard let renderer else { throw Self.error() }
        let (ow, oh) = outline(source)
        let small = source.scene(width: ow, height: oh)
        let asked = DispatchTime.now().uptimeNanoseconds
        let reading = try read(source, small, width: ow, height: oh, model: model, effort: effort, turns: turns, models)
        let answered = DispatchTime.now().uptimeNanoseconds
        // The model saw the photograph fitted into its own shape; what it takes for the focal length is the
        // mean of the two that gives, across and down.
        let (across, down) = turns % 2 == 0 ? (ow, oh) : (oh, ow)
        let seen = focal * (Double(across * reading.height) / Double(down * reading.width)).squareRoot()
        var inverse = [Float](repeating: 0, count: reading.depth.count)
        guard ff_portrait_inverse_depth(reading.depth, UInt32(reading.width), UInt32(reading.height), UInt32(turns),
                                        Float(seen), &inverse) == FF_OK else { throw Self.error() }
        let (w, h) = whole ? (source.width, source.height) : working
        let light = (w, h) == (ow, oh) ? small : source.scene(width: w, height: h)
        // Ready for any lens, so changing it keeps the layers.
        let pupil = lenses.map { $0.focalLength / $0.maxAperture }.max()! / 2000
        held = nil
        let turned = turns % 2 != 0
        let status = light.withUnsafeBufferPointer { light in
            small.withUnsafeBufferPointer { small in
                inverse.withUnsafeBufferPointer { inverse -> ff_status_t in
                    var photo = ff_portrait_photo_t()
                    (photo.rgba, photo.width, photo.height) = (light.baseAddress, UInt32(w), UInt32(h))
                    (photo.outline_rgba, photo.outline_width, photo.outline_height) = (small.baseAddress, UInt32(ow), UInt32(oh))
                    photo.inverse_depth = inverse.baseAddress
                    photo.depth_width = UInt32(turned ? reading.height : reading.width)
                    photo.depth_height = UInt32(turned ? reading.width : reading.height)
                    photo.focal_over_width = Float(focal)
                    photo.pupil_radius = Float(pupil)
                    photo.edge_refinement = settings.edgeRefinement
                    return ff_portrait_set_photo(renderer, &photo)
                }
            }
        }
        guard status == FF_OK else { throw Self.error() }
        held = (key, .init(source), max(w, h), w, h)
        if HostService.logsTimings {
            FileHandle.standardError.write(Data(String(
                format: "fotufilm portrait depth %.0f ms, layers %.0f ms\n", Double(answered - asked) / 1e6,
                Double(DispatchTime.now().uptimeNanoseconds - answered) / 1e6).utf8))
        }
        return renderer
    }

    private func read(_ source: HostImage, _ small: [Float], width: Int, height: Int, model: HostDepthModels.Model,
                      effort: HostDepthEffort, turns: Int, _ models: HostDepthModels) throws -> (depth: [Float], width: Int, height: Int) {
        if let hit = readings.first(where: { $0.image.object === source && $0.model == model.id && $0.effort == effort && $0.turns == turns }) {
            return (hit.depth, hit.width, hit.height)
        }
        let reader = try models.reader(model)
        let tall = turns % 2 == 0 ? height > width : width > height
        let size = reader.pictureSize(tall: tall, effort: effort)
        var planes = [Float](repeating: 0, count: size.width * size.height * 3)
        guard ff_portrait_depth_input(small, UInt32(width), UInt32(height), UInt32(turns),
                                      UInt32(size.width), UInt32(size.height), &planes) == FF_OK else { throw Self.error() }
        var depth = try reader.distances(planes, tall: tall, effort: effort)
        var (w, h) = size
        if effort == .fine {
            // A closer look at each corner, for outlines and hair the whole picture is too small to show.
            var crops: [Float] = []
            for crop in 0..<UInt32(FF_PORTRAIT_DEPTH_CROPS) {
                guard ff_portrait_depth_crop_input(small, UInt32(width), UInt32(height), UInt32(turns), crop,
                                                   UInt32(w), UInt32(h), &planes) == FF_OK else { throw Self.error() }
                crops += try reader.distances(planes, tall: tall, effort: effort)
            }
            var merged = [Float](repeating: 0, count: depth.count * 4)
            guard ff_portrait_merge_depth(depth, crops, UInt32(w), UInt32(h), &merged) == FF_OK else { throw Self.error() }
            (depth, w, h) = (merged, w * 2, h * 2)
        }
        if model.focalOverLongerSide == true, h > w {
            let scale = Float(w) / Float(h)
            for i in depth.indices { depth[i] *= scale }
        }
        readings.removeAll { $0.image.object == nil }
        readings.append((.init(source), model.id, effort, turns, depth, w, h))
        if readings.count > 16 { readings.removeFirst() }
        return (depth, w, h)
    }

    private func focus(_ source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int,
                       _ renderer: ff_portrait_t) throws -> (point: SIMD2<Double>, metres: Double) {
        let point = settings.focusPoint ?? subject(of: source, turns: turns)
        var metres: Float = 0
        guard ff_portrait_distance(renderer, Float(point.x), Float(point.y), &metres) == FF_OK else { throw Self.error() }
        return (point, Double(metres))
    }

    /// The face nearest the camera's interest, another subject, or the middle.
    private func subject(of source: HostImage, turns: Int) -> SIMD2<Double> {
        if let hit = found.first(where: { $0.image.object === source }) { return hit.point }
        let (ow, oh) = outline(source), turned = turns % 2 != 0
        let scale = min(1, 1280 / Double(max(ow, oh)))
        let (a, b) = (max(1, Int(Double(ow) * scale)), max(1, Int(Double(oh) * scale)))
        let (w, h) = turned ? (b, a) : (a, b)
        var planes = [Float](repeating: 0, count: w * h * 3)
        var point = SIMD2(0.5, 0.5)
        if ff_portrait_depth_input(source.scene(width: ow, height: oh), UInt32(ow), UInt32(oh), UInt32(turns),
                                   UInt32(w), UInt32(h), &planes) == FF_OK,
           let upright = HostPlatform.current.subjects?.focusPoint(planes, width: w, height: h) {
            var geometry = SceneGeometry()
            geometry.rotation = turns
            point = geometry.uprightPoint(upright, orientedSize: (w, h))
        }
        found.removeAll { $0.image.object == nil }
        found.append((.init(source), point))
        return point
    }

    private func render(_ source: HostImage, _ settings: SceneGeometry.Portrait, turns: Int, quality: Quality,
                        name: String, width: Int, height: Int, continues: @escaping () -> Bool) throws -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        if let index = results.firstIndex(where: { $0.key == name && $0.width == width && $0.height == height }) {
            let hit = results.remove(at: index)
            results.append(hit)
            return hit.rgba
        }
        let edge = max(width, height), seen = previewed.first { $0.image.object === source }?.edge
        if quality == .finished {
            Self.finishing?(seen.map { edge > $0 ? .detail : .smooth } ?? .plain)
        } else if edge > seen ?? 0 {
            previewed.removeAll { $0.image.object == nil || $0.image.object === source }
            previewed.append((.init(source), edge))
        }
        defer { if quality == .finished { Self.finishing?(nil) } }
        let started = DispatchTime.now().uptimeNanoseconds
        let renderer = try hold(source, settings, turns: turns, edge: edge)
        let held = DispatchTime.now().uptimeNanoseconds
        let focus = try focus(source, settings, turns: turns, renderer), lens = lens(settings.lens)
        var wanted = ff_portrait_settings_t()
        wanted.f_number = Float(settings.aperture ?? 0)
        wanted.focus_metres = Float(focus.metres)
        wanted.flare = -1
        wanted.rays = quality.rawValue
        (wanted.width, wanted.height) = (UInt32(width), UInt32(height))
        var result = ff_portrait_result_t()
        final class Asked { let continues: () -> Bool; init(_ continues: @escaping () -> Bool) { self.continues = continues } }
        let asked = Asked(continues)
        // Every pixel is written before it is read.
        var status = FF_OK
        let rgba = [Float](unsafeUninitializedCapacity: width * height * 4) { buffer, count in
            status = ff_portrait_render(renderer, lens.handle, &wanted, buffer.baseAddress!, { _, user in
                Unmanaged<Asked>.fromOpaque(user!).takeUnretainedValue().continues() ? 1 : 0
            }, Unmanaged.passUnretained(asked).toOpaque(), &result)
            if status != FF_OK || result.cancelled != 0 { buffer.initialize(repeating: 0) }
            count = width * height * 4
        }
        guard status == FF_OK else { throw Self.error() }
        guard result.cancelled == 0 else { throw HostEngine.Failure(description: "Cancelled.", cancelled: true) }
        if HostService.logsTimings {
            FileHandle.standardError.write(Data(String(
                format: "fotufilm portrait %dx%d %d rays: photograph %.0f ms, rays %.0f ms\n", width, height,
                Int(quality.rawValue), Double(held - started) / 1e6,
                Double(DispatchTime.now().uptimeNanoseconds - held) / 1e6).utf8))
        }
        results.append((name, width, height, rgba))
        while results.count > 1, results.reduce(0, { $0 + $1.rgba.count * 4 }) > Self.resultBytes { results.removeFirst() }
        return rgba
    }
}
#endif
