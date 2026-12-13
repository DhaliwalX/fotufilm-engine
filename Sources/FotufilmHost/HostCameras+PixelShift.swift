import Foundation
#if canImport(FotufilmImaging)
import FotufilmImaging
#endif

/// A capture that is a pixel shift series: a camera set to shift its sensor takes four frames
/// at one release, which are kept as the camera made them and merged into one picture of the
/// roll (`PixelShiftMerge`).
extension HostCameras {
    /// The folder, inside a roll's, where the frames of its merged pictures are kept.
    static let pixelShiftFolder = "Pixel Shift Frames"

    /// Each picture's place in a pixel shift series, nil of one that is not a frame of one.
    static func shifts(_ pictures: [HostCameraPicture]) -> [NikonRawFrame.Shift?] {
        pictures.map { (try? NikonRawFrame.header(of: $0.data))?.shift }
    }

    /// Whether the pictures that have come of a capture begin a series whose other frames are
    /// to come (`HostCamera.capture`).
    static func awaitsSeries(_ pictures: [HostCameraPicture]) -> Bool {
        guard let last = shifts(pictures).compactMap({ $0 }).last else { return false }
        return last.frame < PixelShiftMerge.frames
    }

    /// Saves one capture's pictures into `folder` and answers `cameraCapture`'s reply: `files`,
    /// what the session shows of the capture. A picture is its file, or files; a pixel shift
    /// series is the one picture merged from it, with `pixelShift.frames` the frames it was
    /// merged from, kept in a folder of their own.
    static func store(_ pictures: [HostCameraPicture], in folder: URL) throws -> [String: Any] {
        let shifts = shifts(pictures)
        #if canImport(CoreImage)
        if let series = shifts.compactMap({ $0 }).first?.series {
            return try store(series: series, of: pictures, shifts: shifts, in: folder)
        }
        #endif
        return ["files": try numbered(pictures, in: folder).map { try save($0, into: folder).path }]
    }

    #if canImport(CoreImage)
    /// Merges the series its frames' files hold into a picture saved at a place. Tests merge
    /// their own way.
    nonisolated(unsafe) static var mergeSeries: ([URL], URL) throws -> Void = {
        try PixelShiftMerge.save(series: $0, to: $1)
    }

    private static func store(series: UInt32, of pictures: [HostCameraPicture],
                              shifts: [NikonRawFrame.Shift?], in folder: URL) throws -> [String: Any] {
        // The series is one frame of the roll, named as a picture would be.
        var stem = nextFrame(in: folder)
        if let first = zip(pictures, shifts).first(where: { $0.1 != nil })?.0, first.counted {
            let name = (first.name as NSString).lastPathComponent
            if !name.isEmpty, !name.hasPrefix(".") { stem = (name as NSString).deletingPathExtension }
        }
        // Its frames are saved first, as the camera made them: whatever becomes of the merge,
        // they are kept. A JPEG the camera made of each frame goes with them.
        let kept = folder.appendingPathComponent(pixelShiftFolder, isDirectory: true)
        var frames: [URL] = [], others: [String: Int] = [:]
        for (picture, shift) in zip(pictures, shifts) {
            let kind = (picture.name as NSString).pathExtension
            let number: Int
            if let shift, shift.series == series {
                number = shift.frame
            } else {
                others[kind.lowercased(), default: 0] += 1
                number = others[kind.lowercased()]!
            }
            let name = kind.isEmpty ? "\(stem)-\(number)" : "\(stem)-\(number).\(kind)"
            let file = try save(HostCameraPicture(name: name, data: picture.data), into: kept)
            if shift?.series == series { frames.append(file) }
        }
        var merged = folder.appendingPathComponent("\(stem).tif")
        var number = 2
        while FileManager.default.fileExists(atPath: merged.path) {
            merged = folder.appendingPathComponent("\(stem) \(number).tif")
            number += 1
        }
        do {
            try HostActivity.during("Merging a pixel shift series") {
                try mergeSeries(frames, merged)
            }
        } catch {
            let why = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            throw HostEngine.Failure(description: "\(why) Its frames are in the roll's "
                                     + "\(pixelShiftFolder) folder.")
        }
        return ["files": [merged.path], "pixelShift": ["frames": frames.map(\.path)]]
    }
    #endif
}
