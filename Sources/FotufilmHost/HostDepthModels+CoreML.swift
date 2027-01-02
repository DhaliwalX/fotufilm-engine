#if canImport(CoreML) && canImport(AppleArchive)
import Accelerate
import AppleArchive
import CoreML
import Foundation
import System

/// Depth models as Core ML programs with a function for each shape of picture, `wide` and `upright`, or
/// one for both, and the same with `_fast` where they can look less closely. They take `image` as three planes and answer `canonical_depth`.
struct CoreMLDepthRunner: HostDepthRunner {
    func open(_ url: URL, neural: Bool) throws -> HostDepthReader { try CoreMLDepthReader(url, neural: neural) }

    func unpack(_ archive: URL, into folder: URL) throws {
        guard let source = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly,
                                                        options: [], permissions: FilePermissions(rawValue: 0o644)),
              let plain = ArchiveByteStream.decompressionStream(readingFrom: source),
              let decoder = ArchiveStream.decodeStream(readingFrom: plain),
              let writer = ArchiveStream.extractStream(extractingTo: FilePath(folder.path),
                                                       flags: [.ignoreOperationNotPermitted])
        else { throw HostEngine.Failure(description: "The downloaded depth model cannot be opened.") }
        defer { for stream in [writer, decoder] { try? stream.close() }; try? plain.close(); try? source.close() }
        _ = try ArchiveStream.process(readingFrom: decoder, writingTo: writer)
    }
}

/// What is known of a model on this Mac, kept in the app's settings: which of its functions macOS has made
/// ready, and the chip that runs it sooner. A model that moved or changed, and a new macOS, start over.
private final class CoreMLDepthMemory {
    private static let prefix = "portrait.depth."
    private let key: String
    private let lock = NSLock()
    private var kept: [String: Any]

    init(_ url: URL) {
        key = Self.prefix + url.lastPathComponent
        let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let stamp = "\(url.path) \(changed?.timeIntervalSince1970 ?? 0) \(ProcessInfo.processInfo.operatingSystemVersionString)"
        let settings = UserDefaults.standard
        kept = settings.dictionary(forKey: key) ?? [:]
        guard kept["stamp"] as? String != stamp else { return }
        if !kept.isEmpty { Self.startOver() }
        kept = ["stamp": stamp]
        settings.set(kept, forKey: key)
    }

    /// macOS keeps about 100 MB for every function of every model an app has opened, old versions of it too.
    private static func startOver() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        guard let app = Bundle.main.bundleIdentifier,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("\(app)/com.apple.e5rt.e5bundlecache"))
    }

    private func change(_ body: (inout [String: Any]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&kept)
        UserDefaults.standard.set(kept, forKey: key)
    }

    func isPrepared(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (kept["prepared"] as? [String])?.contains(name) == true
    }

    func prepared(_ name: String) {
        guard !isPrepared(name) else { return }
        change { $0["prepared"] = ($0["prepared"] as? [String] ?? []) + [name] }
    }

    var units: String? {
        get { lock.lock(); defer { lock.unlock() }; return kept["units"] as? String }
        set { change { $0["units"] = newValue } }
    }
}

final class CoreMLDepthReader: HostDepthReader {
    private enum Units: String { case gpu, neural }
    /// A shape of picture and how closely to look at it, each a function of the program.
    private struct Way: Hashable {
        var tall: Bool, effort: HostDepthEffort
        /// `wide`, `upright`, or the same with `_fast`.
        var name: String { (tall ? "upright" : "wide") + (effort == .fast ? "_fast" : "") }
    }
    private struct Place: Hashable {
        var way: Way, units: Units
        var name: String { "\(units.rawValue) \(way.name)" }
    }
    private final class Program {
        let lock = NSLock()
        var model: MLModel?
    }

    private let url: URL
    private let memory: CoreMLDepthMemory
    private let sizes: [Way: (width: Int, height: Int)]
    private let lock = NSLock()
    private var programs: [Place: Program] = [:]
    /// Since when somebody has waited for a place to open.
    private var waits: [Place: Date] = [:]
    /// The chip in use, and whether the other has been tried.
    private var units = Units.gpu
    private var settled: Bool

    /// `neural` allows the Neural Engine, for a model whose answers it keeps.
    init(_ url: URL, neural: Bool) throws {
        guard #available(macOS 15.0, iOS 18.0, *) else {
            throw HostEngine.Failure(description: "Portrait needs macOS 15 or later.")
        }
        self.url = url
        var sizes: [Way: (width: Int, height: Int)] = [:]
        let asset = try MLModelAsset(url: url)
        let names = try Self.wait { try await asset.functionNames }
        for way in [false, true].flatMap({ [Way(tall: $0, effort: .fine), Way(tall: $0, effort: .fast)] }) {
            let name = way.name
            guard names.contains(name) || way.effort == .fine else { continue }
            let description = try Self.wait {
                names.contains(name) ? try await asset.modelDescription(of: name) : try await asset.modelDescription
            }
            guard let shape = description.inputDescriptionsByName["image"]?.multiArrayConstraint?.shape.map(\.intValue),
                  shape.count == 4 else {
                throw HostEngine.Failure(description: "\(url.lastPathComponent) is not a depth model.")
            }
            sizes[way] = (shape[3], shape[2])
        }
        self.sizes = sizes
        memory = CoreMLDepthMemory(url)
        settled = !neural || !MLComputeDevice.allComputeDevices.contains {
            if case .neuralEngine = $0 { return true } else { return false }
        }
        if !settled, let known = memory.units.flatMap(Units.init) { (units, settled) = (known, true) }
    }

    private static func wait<T>(_ work: @escaping () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
    private final class Box<T>: @unchecked Sendable { var result: Result<T, Error>? }

    /// What was asked for, or the one way this model has.
    private func way(_ tall: Bool, _ effort: HostDepthEffort) -> Way {
        let way = Way(tall: tall, effort: effort)
        return sizes[way] == nil ? Way(tall: tall, effort: .fine) : way
    }

    func pictureSize(tall: Bool, effort: HostDepthEffort) -> (width: Int, height: Int) { sizes[way(tall, effort)]! }

    /// Whether someone is waiting for macOS to make the model ready, which takes seconds and is kept. Opening
    /// one that is ready takes a fraction of a second.
    var preparing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waits.values.contains { $0.timeIntervalSinceNow < -1 }
    }

    /// Runs `input` at `place`, opening the model there first. `awaited` is false for work of its own.
    private func run(_ input: MLMultiArray, at place: Place, awaited: Bool) throws -> MLMultiArray {
        lock.lock()
        let program = programs[place] ?? Program()
        programs[place] = program
        if awaited, program.model == nil { waits[place] = waits[place] ?? Date() }
        lock.unlock()
        defer { lock.lock(); waits[place] = nil; lock.unlock() }
        program.lock.lock()
        defer { program.lock.unlock() }
        let model = try program.model ?? open(place)
        program.model = model
        let answer = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": input]))
        memory.prepared(place.name)
        let (width, height) = sizes[place.way]!
        guard let depth = answer.featureValue(for: "canonical_depth")?.multiArrayValue, depth.shape.count == 4,
              depth.shape[2].intValue == height, depth.shape[3].intValue == width, depth.dataType == .float16 else {
            throw HostEngine.Failure(description: "The depth model gave no distances.")
        }
        return depth
    }

    private func open(_ place: Place) throws -> MLModel {
        let settings = MLModelConfiguration()
        settings.computeUnits = place.units == .gpu ? .cpuAndGPU : .cpuAndNeuralEngine
        if #available(macOS 15.0, iOS 18.0, *) {
            let asset = try MLModelAsset(url: url), name = place.way.name
            if try Self.wait({ try await asset.functionNames }).contains(name) { settings.functionName = name }
        }
        return try MLModel(contentsOf: url, configuration: settings)
    }

    /// Once for a model on a Mac, behind everything else: runs the same picture on the Neural Engine and on
    /// the graphics chip, and keeps to the one that is done sooner. Then makes photographs of the other
    /// shape ready too, so nobody waits for them.
    private func settle(_ input: MLMultiArray, _ way: Way) {
        lock.lock()
        let first = !settled
        settled = true
        lock.unlock()
        guard first else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            func soonest(_ units: Units) -> Double? {
                let place = Place(way: way, units: units)
                guard (try? self.run(input, at: place, awaited: false)) != nil else { return nil }
                return (0..<5).compactMap { _ -> Double? in
                    let start = DispatchTime.now().uptimeNanoseconds
                    guard (try? self.run(input, at: place, awaited: false)) != nil else { return nil }
                    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                }.min()
            }
            let gpu = soonest(.gpu), neural = soonest(.neural)
            let best = neural.map { $0 <= gpu ?? .infinity } == true ? Units.neural : .gpu
            self.lock.lock()
            self.units = best
            self.programs = self.programs.filter { $0.key.units == best }
            self.lock.unlock()
            self.memory.units = best.rawValue
            if HostService.logsTimings {
                FileHandle.standardError.write(Data("fotufilm depth: graphics chip \(gpu ?? -1) ms, Neural Engine \(neural ?? -1) ms\n".utf8))
            }
            self.ready(Way(tall: !way.tall, effort: way.effort), keep: false)
        }
    }

    /// Has macOS make the model ready for a shape of picture, and lets go of it again unless it is to be used.
    private func ready(_ way: Way, keep: Bool) {
        lock.lock()
        let place = Place(way: way, units: units), opened = programs[place] != nil
        lock.unlock()
        guard let (width, height) = sizes[way], !opened, keep || !memory.isPrepared(place.name),
              let blank = try? MLMultiArray(shape: [1, 3, height as NSNumber, width as NSNumber], dataType: .float16)
        else { return }
        blank.withUnsafeMutableBytes { bytes, _ in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
        _ = try? run(blank, at: place, awaited: keep)
        guard !keep else { return }
        lock.lock()
        programs[place] = nil
        lock.unlock()
    }

    func warm(tall: Bool, effort: HostDepthEffort) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.ready(self.way(tall, effort), keep: true)
        }
    }

    func distances(_ planes: [Float], tall: Bool, effort: HostDepthEffort) throws -> [Float] {
        let way = way(tall, effort), (width, height) = sizes[way]!
        let input = try MLMultiArray(shape: [1, 3, height as NSNumber, width as NSNumber], dataType: .float16)
        try planes.withUnsafeBufferPointer { planes in
            guard planes.count == width * height * 3 else {
                throw HostEngine.Failure(description: "The depth model was given another picture than it takes.")
            }
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: planes.baseAddress!), height: 1,
                                     width: vImagePixelCount(planes.count), rowBytes: planes.count * 4)
            input.withUnsafeMutableBytes { bytes, _ in
                var to = vImage_Buffer(data: bytes.baseAddress!, height: 1,
                                       width: vImagePixelCount(planes.count), rowBytes: planes.count * 2)
                vImageConvert_PlanarFtoPlanar16F(&from, &to, 0)
            }
        }
        lock.lock()
        let place = Place(way: way, units: units)
        lock.unlock()
        let depth = try run(input, at: place, awaited: true)
        settle(input, way)
        var distances = [Float](repeating: 0, count: width * height)
        let stride = depth.strides[2].intValue
        depth.withUnsafeBytes { bytes in
            distances.withUnsafeMutableBytes { out in
                var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                                         height: vImagePixelCount(height), width: vImagePixelCount(width),
                                         rowBytes: stride * 2)
                var to = vImage_Buffer(data: out.baseAddress!, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
                vImageConvert_Planar16FtoPlanarF(&from, &to, 0)
            }
        }
        return distances
    }
}
#endif
