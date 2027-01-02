import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs a depth model of this platform's own kind.
protocol HostDepthRunner {
    /// Ready to read distances from the model kept at `url`; `neural` allows a chip made for such models.
    func open(_ url: URL, neural: Bool) throws -> HostDepthReader
    /// Unpacks a downloaded archive into a folder.
    func unpack(_ archive: URL, into folder: URL) throws
}

/// An open depth model. Any will do that answers, for a picture in 0...1 sRGB, distance in metres
/// for a focal length of one picture width, square pixels given; what it is built from is its own affair.
protocol HostDepthReader: AnyObject {
    /// The picture it takes for a photograph that is taller than wide, or wider than tall.
    func pictureSize(tall: Bool, effort: HostDepthEffort) -> (width: Int, height: Int)
    /// Distances over such a picture, given as three planes.
    func distances(_ planes: [Float], tall: Bool, effort: HostDepthEffort) throws -> [Float]
    /// Whether someone is waiting while the system makes the model ready for the first time.
    var preparing: Bool { get }
    /// Starts making it ready for a shape of picture, ahead of being asked.
    func warm(tall: Bool, effort: HostDepthEffort)
}

extension HostDepthReader {
    var preparing: Bool { false }
    func warm(tall: Bool, effort: HostDepthEffort) {}
}

/// How closely a depth model looks: fast is sooner, fine draws sharper outlines.
enum HostDepthEffort: String, Codable { case fast, fine }

/// The depth models portrait mode offers, from `depth-models.json`, the preferred first. One comes with the
/// app, is downloaded when a person asks for it, or is only listed as yet. A model is one entry in that
/// file, and a new version of one only has to take and answer what `HostDepthReader` says.
final class HostDepthModels {
    struct Model: Decodable {
        struct Download: Decodable {
            var url: URL
            var bytes: Int64
            var sha256: String
        }
        var id: String
        var name: String
        var file: String
        /// The choices it gives, its default first; none where there is only one way to run it.
        var efforts: [HostDepthEffort]?
        /// Whether its answers stay true on a Neural Engine.
        var neuralEngine: Bool?
        /// Whether it answers for a focal length of the picture's longer side, and not of its width.
        var focalOverLongerSide: Bool?
        var download: Download?

        func effort(_ wanted: HostDepthEffort?) -> HostDepthEffort {
            let efforts = efforts ?? []
            return wanted.flatMap { efforts.contains($0) ? $0 : nil } ?? efforts.first ?? .fine
        }
    }
    private struct Catalogue: Decodable { var models: [Model] }

    let models: [Model]
    private let runner: HostDepthRunner
    private let digest: HostFileDigest?
    /// Where models that come with the app are, and where downloaded ones go.
    private let bundled: [URL]
    private let installed: URL
    private let lock = NSLock()
    /// Held while a model is opened, so it is opened once.
    private let opening = NSLock()
    private var readers: [(id: String, reader: HostDepthReader)] = []
    private var tasks: [String: URLSessionTask] = [:]
    private var outcomes: [String: [String: Any]] = [:]

    init(catalogue: Data, bundled: [URL], installed: URL, runner: HostDepthRunner,
         digest: HostFileDigest?) throws {
        models = try JSONDecoder().decode(Catalogue.self, from: catalogue).models
        self.bundled = bundled
        self.installed = installed
        self.runner = runner
        self.digest = digest
    }

    /// The model asked for. One that cannot be had here gives way to the first that is here, or else to the
    /// first that can be downloaded.
    func model(_ id: String?) -> Model? {
        let offered = models.filter { $0.download != nil || location($0) != nil }
        return offered.first { $0.id == id } ?? offered.first { location($0) != nil } ?? offered.first
    }

    func isReady(_ model: Model) -> Bool { location(model) != nil }

    private func location(_ model: Model) -> URL? {
        ([installed] + bundled).map { $0.appendingPathComponent(model.file) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Each model as the picker shows it. `state` is ready, absent, downloading, installing or failed, or
    /// unavailable for one that is neither here nor to be downloaded.
    func status() -> [[String: Any]] {
        models.map { model in
            var answer: [String: Any] = ["id": model.id, "name": model.name]
            if let download = model.download { answer["size"] = download.bytes }
            if let efforts = model.efforts { answer["efforts"] = efforts.map(\.rawValue) }
            lock.lock()
            let (task, outcome) = (tasks[model.id], outcomes[model.id])
            let reader = readers.first { $0.id == model.id }?.reader
            lock.unlock()
            if let task {
                answer["state"] = "downloading"
                answer["bytes"] = task.countOfBytesReceived
            } else if location(model) != nil {
                answer["state"] = "ready"
                if reader?.preparing == true { answer["preparing"] = true }
            } else {
                answer["state"] = model.download == nil ? "unavailable" : "absent"
                if let outcome { answer.merge(outcome) { $1 } }
            }
            return answer
        }
    }

    private func finish(_ id: String, _ outcome: [String: Any]?) {
        lock.lock()
        tasks[id] = nil
        outcomes[id] = outcome
        lock.unlock()
    }

    /// Starts a model's download; `status` says how it goes.
    func install(_ id: String) throws {
        guard let model = models.first(where: { $0.id == id }) else {
            throw HostEngine.Failure(description: "There is no depth model called \(id).")
        }
        guard location(model) == nil else { return }
        guard let download = model.download, let digest else {
            throw HostEngine.Failure(description: "\(model.name) cannot be downloaded in this build.")
        }
        lock.lock()
        defer { lock.unlock() }
        guard tasks[id] == nil else { return }
        outcomes[id] = nil
        let task = URLSession.shared.downloadTask(with: download.url) { [weak self] location, response, error in
            guard let self else { return }
            if let error {
                let cancelled = (error as? URLError)?.code == .cancelled
                return finish(id, cancelled ? nil : ["state": "failed", "message": error.localizedDescription])
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return finish(id, ["state": "failed",
                                   "message": "\(model.name) could not be downloaded (status \(http.statusCode))."])
            }
            guard let location else { return finish(id, nil) }
            finish(id, ["state": "installing"])
            do {
                guard try digest.sha256(of: location) == download.sha256.lowercased() else {
                    throw HostEngine.Failure(description:
                        "The download of \(model.name) did not arrive whole. Please try again.")
                }
                try place(location, model)
                finish(id, nil)
            } catch {
                finish(id, ["state": "failed", "message": "\(error)"])
            }
        }
        tasks[id] = task
        task.resume()
    }

    /// Unpacked beside its place first, so a model is there whole or not at all.
    private func place(_ archive: URL, _ model: Model) throws {
        let files = FileManager.default
        try files.createDirectory(at: installed, withIntermediateDirectories: true)
        let staging = installed.appendingPathComponent(".\(model.id)", isDirectory: true)
        try? files.removeItem(at: staging)  // one the app was quit in the middle of
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        try runner.unpack(archive, into: staging)
        let target = installed.appendingPathComponent(model.file)
        try? files.removeItem(at: target)
        try files.moveItem(at: staging.appendingPathComponent(model.file), to: target)
    }

    func cancel(_ id: String) {
        lock.lock()
        let task = tasks[id]
        lock.unlock()
        task?.cancel()
    }

    /// Removes a downloaded model; one that came with the app stays.
    func remove(_ id: String) throws {
        guard let model = models.first(where: { $0.id == id }) else { return }
        lock.lock()
        readers.removeAll { $0.id == id }
        lock.unlock()
        let file = installed.appendingPathComponent(model.file)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    /// The model opened, kept until another is asked for.
    func reader(_ model: Model) throws -> HostDepthReader {
        opening.lock()
        defer { opening.unlock() }
        lock.lock()
        let open = readers.first { $0.id == model.id }?.reader
        lock.unlock()
        if let open { return open }
        guard let url = location(model) else {
            throw HostEngine.Failure(description: "Portrait needs the \(model.name) depth model. Download it in the Portrait panel.")
        }
        let reader = try runner.open(url, neural: model.neuralEngine == true)
        lock.lock()
        readers = [(model.id, reader)]
        lock.unlock()
        return reader
    }
}
