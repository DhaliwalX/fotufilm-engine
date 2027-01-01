import Foundation

/// A small picture of a still that has not been opened, for the photo strip
/// (`HostPlatform.thumbnails`): the file's embedded preview where it has one, so a batch of
/// photographs shows at once and only the one being edited is decoded.
protocol HostThumbnailer {
    /// Upright RGBA8 Display P3 codes, no longer than `maxEdge` on the long edge.
    func thumbnail(_ url: URL, maxEdge: Int) throws -> (pixels: [UInt8], width: Int, height: Int)

    /// Such a picture of a file a cloud disk has not downloaded, without downloading it. It may be
    /// smaller and softer than one of the file itself.
    func thumbnail(ofAway url: URL, maxEdge: Int) throws -> ThumbnailPixels.Picture

    /// Such a picture in a file's few bytes, to be kept, and drawn from them again; nil where the
    /// host has no way to.
    func packed(_ picture: ThumbnailPixels.Picture) -> Data?
    func unpacked(_ data: Data) -> ThumbnailPixels.Picture?
}

extension HostThumbnailer {
    func thumbnail(ofAway url: URL, maxEdge: Int) throws -> ThumbnailPixels.Picture {
        throw HostEngine.Failure(description: "\(url.lastPathComponent) is not downloaded.")
    }
    func packed(_ picture: ThumbnailPixels.Picture) -> Data? { nil }
    func unpacked(_ data: Data) -> ThumbnailPixels.Picture? { nil }
}
