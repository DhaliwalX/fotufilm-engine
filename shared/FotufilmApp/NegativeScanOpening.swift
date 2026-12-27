#if canImport(UIKit)
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

#if canImport(FotufilmCore)
import FotufilmCore
#endif
#if canImport(FotufilmEditModel)
import FotufilmEditModel
#endif
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// Where a scan comes from.
enum NegativeScanSource {
    /// A scan just picked, not yet on the shelf.
    case picked(Data, typeHint: String?)
    /// A scan already on the shelf.
    case stored(id: String)
}

/// Picks a scan from Photos or Files. The phone's gallery and the iPad session both offer it, and
/// each opens the scan in its own editor.
@MainActor
enum NegativeScanOpening {
    /// The delegate of the picker on screen, which the picker itself does not keep.
    private static var pending: NSObject?

    typealias Picked = (data: Data, typeHint: String?)
    /// Reads a photograph chosen from the library, by its asset's identifier and by what loads the
    /// picker's own copy. An app that can read the library may prefer the asset's RAW, as the
    /// picker can hand over a finished picture for one stored in the cloud.
    static var readPicked: (_ asset: String?, _ load: @escaping @Sendable () async -> Picked?) async
        -> Picked? = { _, load in await load() }

    static func menu(from presenter: @escaping () -> UIViewController?,
                     editor: @escaping (NegativeScanSource) -> UIViewController) -> UIMenu {
        menu(from: presenter) { source in
            guard let presenter = presenter() else { return }
            open(editor(source), from: presenter)
        }
    }

    /// The same menu, handing what is picked to `open` to show as it shows scans.
    static func menu(from presenter: @escaping () -> UIViewController?,
                     opening open: @escaping (NegativeScanSource) -> Void) -> UIMenu {
        UIMenu(title: "Convert Negative", children: [
            UIAction(title: "From Photos", image: Glyph.image(Glyph.photos)) { _ in
                guard let presenter = presenter() else { return }
                pickFromPhotos(from: presenter, then: open)
            },
            UIAction(title: "From Files", image: Glyph.image(Glyph.folder)) { _ in
                guard let presenter = presenter() else { return }
                pickFromFiles(from: presenter, then: open)
            },
            UIAction(title: "Trichromatic Scan", image: Glyph.image(Glyph.lamp)) { _ in
                guard let presenter = presenter() else { return }
                mergeExposures(from: presenter, then: open)
            },
        ])
    }

    /// A trichromatic scan: exposures of negatives under red, green and blue light, chosen in
    /// Files and merged frame by frame (`TrichromaticRoll`). The first frame opens; the rest join
    /// the shelf as scans.
    static func mergeExposures(from presenter: UIViewController,
                               then open: @escaping (NegativeScanSource) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        picker.allowsMultipleSelection = true
        let delegate = ExposuresDelegate { urls in
            pending = nil
            guard !urls.isEmpty else { return }
            merge(urls, from: presenter, then: open)
        }
        pending = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    private static func merge(_ urls: [URL], from presenter: UIViewController,
                              then open: @escaping (NegativeScanSource) -> Void) {
        let working = UIAlertController(title: "Merging Exposures", message: "Reading…",
                                        preferredStyle: .alert)
        let cancelled = MergeCancel()
        working.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in cancelled.set() })
        presenter.present(working, animated: true)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trichromatic-\(UUID().uuidString)", isDirectory: true)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    return try TrichromaticRoll.merge(
                        urls,
                        decode: { url in
                            try NegativeScanImport.exposure(
                                data: Data(contentsOf: url),
                                identifierHint: UTType(filenameExtension: url.pathExtension)?.identifier)
                        },
                        store: { scan, red in
                            let url = folder.appendingPathComponent(
                                TrichromaticRoll.scanURL(red: red).lastPathComponent)
                            try scan.write(to: url)
                            return url
                        },
                        progress: { done, status in
                            Task { @MainActor in working.message = "\(status) · \(Int(done * 100))%" }
                        },
                        shouldContinue: { !cancelled.isSet })
                }
            }.value
            defer { try? FileManager.default.removeItem(at: folder) }
            let outcome: TrichromaticRoll.Outcome
            switch result {
            case let .success(merged):
                outcome = merged
            case .failure(let error):
                working.dismiss(animated: true) {
                    guard !(error is TrichromaticRoll.Cancelled) else { return }
                    alert("Exposures Not Merged", error.localizedDescription, from: presenter)
                }
                return
            }
            // Every frame but the first goes on the shelf; the first opens.
            for frame in outcome.frames.dropFirst() {
                guard let data = try? Data(contentsOf: frame.scan) else { continue }
                _ = await EditLibrary.shared.create(scan: data, rawTypeHint: UTType.tiff.identifier,
                                                    recipe: NegativeScanRecipe())
            }
            let first = outcome.frames.first.flatMap { try? Data(contentsOf: $0.scan) }
            let names = { (urls: [URL]) in urls.map(\.lastPathComponent).joined(separator: ", ") }
            let notes = outcome.failures.map { "\(names($0.sources)): \($0.reason)" }
                + (outcome.blanks.isEmpty ? [] : ["Left out as blank: \(names(outcome.blanks))."])
                + (outcome.others.isEmpty ? [] : ["Left out, not under one light: \(names(outcome.others))."])
                + (outcome.repeats.isEmpty ? []
                   : ["Left out, repeated by a later exposure: \(names(outcome.repeats))."])
                + (outcome.frames.contains(where: \.loose)
                   ? ["Lined up loosely, so colours may fringe: \(names(outcome.frames.filter(\.loose).map(\.sources[0])))."]
                   : [])
            working.dismiss(animated: true) {
                if let first { open(.picked(first, typeHint: UTType.tiff.identifier)) }
                if !notes.isEmpty {
                    alert(first == nil ? "Exposures Not Merged" : "Some Exposures Left Out",
                          notes.joined(separator: "\n"), from: presenter)
                }
            }
        }
    }

    private static func alert(_ title: String, _ message: String, from presenter: UIViewController) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        var top = presenter
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        top.present(alert, animated: true)
    }

    /// The Cancel of a merge in progress, read between its steps.
    private final class MergeCancel: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// Presents over whatever is already up, so a shelf or widget open lands on top.
    static func open(_ editor: UIViewController, from presenter: UIViewController) {
        var top = presenter
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        editor.modalPresentationStyle = .fullScreen
        top.present(editor, animated: true)
    }

    static func pickFromPhotos(from presenter: UIViewController,
                               then open: @escaping (NegativeScanSource) -> Void) {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        let delegate = LibraryDelegate { data, hint in
            pending = nil
            guard let data else { return }
            open(.picked(data, typeHint: hint))
        }
        pending = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    static func pickFromFiles(from presenter: UIViewController,
                              then open: @escaping (NegativeScanSource) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        picker.allowsMultipleSelection = false
        let delegate = FilesDelegate { url in
            pending = nil
            guard let url, let data = try? Data(contentsOf: url) else { return }
            let hint = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
            open(.picked(data, typeHint: hint))
        }
        pending = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    private final class LibraryDelegate: NSObject, PHPickerViewControllerDelegate {
        private let finish: @MainActor (Data?, String?) -> Void
        init(finish: @escaping @MainActor (Data?, String?) -> Void) { self.finish = finish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let finish = finish
            let asset = results.first?.assetIdentifier
            guard let provider = results.first?.itemProvider,
                  let type = provider.registeredTypeIdentifiers.compactMap(UTType.init)
                    .first(where: { $0.conforms(to: .rawImage) })
                    ?? provider.registeredTypeIdentifiers.compactMap(UTType.init)
                        .first(where: { $0.conforms(to: .image) })
            else {
                picker.dismiss(animated: true) { finish(nil, nil) }
                return
            }
            nonisolated(unsafe) let source = provider
            Task { @MainActor in
                let picked = await readPicked(asset) {
                    await withCheckedContinuation { continuation in
                        source.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                            continuation.resume(returning: data.map { ($0, type.identifier) })
                        }
                    }
                }
                picker.dismiss(animated: true) { finish(picked?.data, picked?.typeHint) }
            }
        }
    }

    private final class ExposuresDelegate: NSObject, UIDocumentPickerDelegate {
        private let finish: @MainActor ([URL]) -> Void
        init(finish: @escaping @MainActor ([URL]) -> Void) { self.finish = finish }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish([])
        }
    }

    private final class FilesDelegate: NSObject, UIDocumentPickerDelegate {
        private let finish: @MainActor (URL?) -> Void
        init(finish: @escaping @MainActor (URL?) -> Void) { self.finish = finish }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(nil)
        }
    }
}

#endif
