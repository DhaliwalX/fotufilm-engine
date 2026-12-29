import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

/// The lens profiles a photograph can be corrected with: those the desktop app comes with, from the
/// Lensfun database, and those imported beside them. An imported profile replaces the bundled one
/// of the same lens, and comes first where two match a photograph equally well, unless it is of an
/// early conversion of Lensfun, which bends lines by the wrong amount (`isEarlyConversion`).
final class InstalledLensProfiles {
    /// What is installed, and when the imported file was last written, which tells one state of it
    /// from another.
    struct Shelf {
        var modified: Date?
        var catalogue: LensCatalogue
        /// The profiles, by id, that came with the app.
        var bundled: Set<String>
        /// Those of them used in place of an imported one.
        var kept: Set<String>

        /// The profile a photograph matches: an early conversion's only where no other does.
        func match(_ shot: LensShot) -> LensProfile? {
            LensCatalogue(profiles: catalogue.profiles.filter { !isEarlyConversion($0) }).match(shot)
                ?? catalogue.match(shot)
        }
    }

    private let bundledURL: URL?
    let importedURL: URL?
    private let lock = NSLock()
    /// Read once: the app's own file does not change under it.
    private lazy var bundled = Self.read(bundledURL)
    private var shelf: Shelf?

    init(bundled: URL? = InstalledLensProfiles.bundledFile,
         imported: URL? = InstalledLensProfiles.importedFile) {
        bundledURL = bundled
        importedURL = imported
    }

    /// When the imported file was last written, nil while there is none.
    var modified: Date? {
        importedURL.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
    }

    /// Kept for the imported file as it was when read: each step of a lens slider asks again, and
    /// the whole database is too much to read at every one.
    func current() -> Shelf {
        let modified = modified
        return lock.withLock {
            if let shelf, shelf.modified == modified { return shelf }
            let all = Self.read(importedURL)
            let imported = all.filter { !Self.isEarlyConversion($0) }
            let early = all.filter(Self.isEarlyConversion)
            let replaced = Set(imported.map(\.id))
            let shipped = bundled.filter { !replaced.contains($0.id) }
            let shippedIDs = Set(shipped.map(\.id))
            // An early conversion is still the only profile of a lens the app has none for.
            let read = Shelf(
                modified: modified,
                catalogue: LensCatalogue(profiles: imported + shipped
                    + early.filter { !shippedIDs.contains($0.id) && !replaced.contains($0.id) }),
                bundled: shippedIDs,
                kept: shippedIDs.intersection(early.map(\.id)))
            shelf = read
            return read
        }
    }

    /// Whether a profile was converted from Lensfun before the conversion told Lensfun's radius, in
    /// half heights of the frame, from the app's, in half diagonals. Those name their source
    /// "lensfun/<file>"; later ones "Lensfun database, <file>".
    static func isEarlyConversion(_ profile: LensProfile) -> Bool {
        profile.source?.hasPrefix("lensfun/") ?? false
    }

    /// The profiles as an editor lists them: which lens each is of and the settings it was measured
    /// at, without the measurements, which the engine alone reads.
    func listing() -> [[String: Any]] {
        let shelf = current()
        return shelf.catalogue.profiles.map { profile in
            let settings = profile.calibrations.map { calibration in
                var setting = ["focalLength": Self.plain(calibration.focalLength)]
                if let aperture = calibration.aperture { setting["aperture"] = Self.plain(aperture) }
                return setting
            }
            var entry: [String: Any] = [
                "id": profile.id, "maker": profile.maker, "model": profile.model,
                "cropFactor": Self.plain(profile.cropFactor), "calibrations": settings,
            ]
            if let mount = profile.mount { entry["mount"] = mount }
            if shelf.bundled.contains(profile.id) { entry["bundled"] = true }
            if shelf.kept.contains(profile.id) { entry["inPlaceOfImport"] = true }
            return entry
        }
    }

    /// 5.6 as it was written, not the nearest Float's 5.599999904632568.
    private static func plain(_ value: Float) -> Double { Double("\(value)") ?? Double(value) }

    private static func read(_ url: URL?) -> [LensProfile] {
        url.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? LensCatalogue.load(from: $0) }?.profiles ?? []
    }

    /// The imported lens catalogue, shared with the Mac app (`LensCatalogueStore`).
    static var importedFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Fotufilm/lens-profiles.json")
    }

    /// The file `tools/copy-shipping-resources.sh --lens-profiles` puts among the desktop app's
    /// resources; nil in an app that ships without it.
    static var bundledFile: URL? {
        var roots: [URL] = []
        // Where the Linux and Windows apps keep the engine's resources.
        if let configured = ProcessInfo.processInfo.environment["FOTUFILM_RESOURCES"],
           !configured.isEmpty {
            roots.append(URL(fileURLWithPath: configured, isDirectory: true))
        }
        if let resources = Bundle.main.resourceURL { roots.append(resources) }
        return roots.map { $0.appendingPathComponent("LensProfiles/lensfun.json") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
