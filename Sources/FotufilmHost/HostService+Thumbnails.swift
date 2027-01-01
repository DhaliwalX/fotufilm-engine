import Foundation

/// The photo strip's pictures of files opened together but not yet decoded: only the photograph
/// being edited is decoded, the others show these until they are chosen. The photo library's grid
/// draws the files of the folders the host reads from these too.
extension HostService {
    /// The kept pictures, brought within their limit as the first is asked for.
    private static let thumbnailCache: ThumbnailCache? = {
        let cache = ThumbnailCache.shared
        DispatchQueue.global(qos: .utility).async { cache?.trim() }
        return cache
    }()

    func thumbnail(_ parameters: [String: Any], payload: UnsafeRawBufferPointer?) throws -> Answer {
        let maxEdge = max(16, min(1024, parameters["maxEdge"] as? Int ?? 256))
        let picture: (pixels: [UInt8], width: Int, height: Int)
        var away = false
        if let path = parameters["path"] as? String, !path.isEmpty {
            let url = URL(fileURLWithPath: path), time = (parameters["time"] as? NSNumber)?.doubleValue
            if HostFileReach.isAway(url) {
                // Any reading would download the whole file. This picture is not kept, for the
                // file's own to take its place once it is here.
                let thumbnails = HostPlatform.current.thumbnails
                if let kept = Self.thumbnailCache?.kept(of: url, maxEdge: maxEdge, packing: thumbnails) {
                    picture = kept
                } else if let thumbnails {
                    picture = try thumbnails.thumbnail(ofAway: url, maxEdge: maxEdge)
                    away = true
                } else {
                    throw HostEngine.Failure(description: "This host draws no thumbnails.")
                }
            } else if time == nil, let cache = Self.thumbnailCache {
                picture = try cache.picture(of: url, maxEdge: maxEdge, packing: HostPlatform.current.thumbnails) {
                    try thumbnail(of: url, maxEdge: maxEdge)
                }
            } else {
                picture = try thumbnail(of: url, maxEdge: maxEdge, time: time)
            }
        } else if let payload, payload.count > 0 {
            // Bytes handed over (a photo-library file): read from a private copy, whose extension
            // is the decoders' hint.
            let name = parameters["name"] as? String ?? "photo"
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("fotufilm-import", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(
                UUID().uuidString + "." + URL(fileURLWithPath: name).pathExtension)
            try Data(bytes: payload.baseAddress!, count: payload.count).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            picture = try thumbnail(of: file, maxEdge: maxEdge)
        } else {
            throw HostEngine.Failure(description: "No file was named.")
        }
        var description: [String: Any] = ["width": picture.width, "height": picture.height]
        if away { description["away"] = true }
        // Pixels as they are for a caller that draws them itself (the Flutter editor), else a PNG.
        if parameters["pixels"] as? Bool == true {
            description["format"] = "rgba"
            return try answer(description, images: ["thumbnail": picture.pixels])
        }
        let png = picture.pixels.withUnsafeBytes {
            StoredPNG.encode($0.baseAddress!, width: picture.width, height: picture.height,
                             rowBytes: picture.width * 4)
        }
        return try answer(description, images: ["thumbnail": png])
    }

    /// A movie's frame about `time`, or its first, decoded small; a still's embedded or reduced preview.
    private func thumbnail(of url: URL, maxEdge: Int, time: Double? = nil) throws
        -> (pixels: [UInt8], width: Int, height: Int) {
        if let videos = HostPlatform.current.videoSource, videos.isMovie(url) {
            let source = try videos.open(url)
            let size = AreaResample.size(width: source.width, height: source.height, maxEdge: maxEdge)
            let frame = try source.still(near: time ?? source.start, width: size.width, height: size.height)
            if let codes = frame.display8 { return (codes.bytes, frame.width, frame.height) }
            let image = HostImage(rgba: frame.rgba, width: frame.width, height: frame.height,
                                  contentHeadroom: 1)
            return (image.display(image.scene(width: frame.width, height: frame.height),
                                  width: frame.width, height: frame.height),
                    frame.width, frame.height)
        }
        guard let thumbnails = HostPlatform.current.thumbnails else {
            throw HostEngine.Failure(description: "This host draws no thumbnails.")
        }
        return try thumbnails.thumbnail(url, maxEdge: maxEdge)
    }
}
