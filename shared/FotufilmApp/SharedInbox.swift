import Foundation

/// The one place the share extension and the app can both reach.
enum SharedInbox {
    static let groupIdentifier = "group.com.muastudio.fotufilm"

    /// Several pictures shared together, to be filed as one roll or album. `index` is the
    /// picture's place in the selection and `count` the size of the whole selection, so the app
    /// can tell a roll still being written from one that has fully arrived.
    struct Roll: Codable, Equatable, Sendable {
        let id: String
        let index: Int
        let count: Int
    }

    /// What the sender chose in the extension. Every field is optional so a handoff written by
    /// an older extension, which only ever carried a film, still reads.
    private struct Metadata: Codable {
        var preferredStockID: String?
        var opensAsNegative: Bool?
        var roll: Roll?
        /// The picture's name in the sending app, such as `IMG_0412`.
        var name: String?
        /// The sending app named a camera RAW, and handed over a finished picture for it.
        var offeredRAW: Bool?
    }

    private static let metadataSuffix = ".fotufilm-share.json"

    private static var container: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier)
    }

    private static var directory: URL? {
        guard let container else { return nil }
        let inbox = container.appendingPathComponent("Inbox", isDirectory: true)
        guard (try? FileManager.default.createDirectory(
            at: inbox, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        return inbox
    }

    /// Copies a file the extension has been handed onto the shared floor. The media appears in the
    /// inbox only after its optional choices have been written, so an already-running app cannot
    /// drain a half-published handoff. `asNegative` asks the app to open an image as a scanned
    /// negative rather than as a photograph.
    static func stage(_ url: URL, preferredStockID: String? = nil,
                      asNegative: Bool = false, roll: Roll? = nil,
                      name: String? = nil, offeredRAW: Bool = false) -> URL? {
        guard let directory else { return nil }
        let filename = stagedFilename(extension: url.pathExtension)
        let destination = directory.appendingPathComponent(filename)
        let pending = directory.appendingPathComponent(".\(filename).incoming")
        do {
            try FileManager.default.copyItem(at: url, to: pending)
            return try publish(pending, as: destination, metadata: Metadata(
                preferredStockID: preferredStockID, opensAsNegative: asNegative,
                roll: roll, name: name, offeredRAW: offeredRAW))
        } catch {
            try? FileManager.default.removeItem(at: pending)
            try? FileManager.default.removeItem(at: metadataURL(for: destination))
            return nil
        }
    }

    /// Writes bytes the extension was given in memory rather than as a file — an item provider is
    /// entitled to hand over either.
    static func stage(_ data: Data, extension pathExtension: String,
                      preferredStockID: String? = nil, asNegative: Bool = false,
                      roll: Roll? = nil, name: String? = nil,
                      offeredRAW: Bool = false) -> URL? {
        guard let directory else { return nil }
        let filename = stagedFilename(extension: pathExtension)
        let destination = directory.appendingPathComponent(filename)
        let pending = directory.appendingPathComponent(".\(filename).incoming")
        do {
            try data.write(to: pending, options: .atomic)
            return try publish(pending, as: destination, metadata: Metadata(
                preferredStockID: preferredStockID, opensAsNegative: asNegative,
                roll: roll, name: name, offeredRAW: offeredRAW))
        } catch {
            try? FileManager.default.removeItem(at: pending)
            try? FileManager.default.removeItem(at: metadataURL(for: destination))
            return nil
        }
    }

    private static func stagedFilename(extension pathExtension: String) -> String {
        let id = UUID().uuidString
        return pathExtension.isEmpty ? id : "\(id).\(pathExtension)"
    }

    private static func publish(_ pending: URL, as destination: URL,
                                metadata: Metadata) throws -> URL {
        var metadata = metadata
        if metadata.preferredStockID?.isEmpty == true { metadata.preferredStockID = nil }
        if metadata.opensAsNegative == false { metadata.opensAsNegative = nil }
        if metadata.name?.isEmpty == true { metadata.name = nil }
        if metadata.offeredRAW == false { metadata.offeredRAW = nil }
        if metadata.preferredStockID != nil || metadata.opensAsNegative != nil
            || metadata.roll != nil || metadata.name != nil || metadata.offeredRAW != nil {
            try JSONEncoder().encode(metadata)
                .write(to: metadataURL(for: destination), options: .atomic)
        }
        try FileManager.default.moveItem(at: pending, to: destination)
        return destination
    }

    private static func metadataURL(for media: URL) -> URL {
        media.deletingLastPathComponent().appendingPathComponent(
            media.lastPathComponent + metadataSuffix)
    }

    private static func metadata(for media: URL) -> Metadata? {
        guard let data = try? Data(contentsOf: metadataURL(for: media)) else { return nil }
        return try? JSONDecoder().decode(Metadata.self, from: data)
    }

    static func preferredStockID(for media: URL) -> String? {
        metadata(for: media)?.preferredStockID
    }

    /// Whether the sender asked for this image to open as a scanned negative.
    static func opensAsNegative(_ media: URL) -> Bool {
        metadata(for: media)?.opensAsNegative ?? false
    }

    /// The roll this picture was shared in, when it was one of several.
    static func roll(of media: URL) -> Roll? {
        metadata(for: media)?.roll
    }

    /// The picture's name in the app it was shared from, when that app gave one.
    static func name(of media: URL) -> String? {
        metadata(for: media)?.name
    }

    /// Whether a finished picture came in place of a camera RAW the sending app named.
    static func offeredRAW(_ media: URL) -> Bool {
        metadata(for: media)?.offeredRAW ?? false
    }

    /// Everything waiting, oldest first, so a share of several files opens in
    /// the order they were shared.
    static func waiting() -> [URL] {
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey])
        else { return [] }
        return urls.filter {
            !$0.lastPathComponent.hasPrefix(".")
                && !$0.lastPathComponent.hasSuffix(metadataSuffix)
        }.sorted { left, right in
            let l = (try? left.resourceValues(forKeys: [.creationDateKey]))?
                .creationDate ?? .distantPast
            let r = (try? right.resourceValues(forKeys: [.creationDateKey]))?
                .creationDate ?? .distantPast
            return l < r
        }
    }

    /// Takes a file off the shared floor once the app has its own copy.
    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: metadataURL(for: url))
    }
}
