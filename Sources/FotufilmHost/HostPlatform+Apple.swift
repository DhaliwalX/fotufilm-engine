#if canImport(ImageIO) && canImport(CoreImage)
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

extension HostPlatform {
    /// macOS (and iOS): Core Image and ImageIO for files, the pasteboard, Vision subjects, Core
    /// Graphics frames, the Metal developer, AVFoundation movies, CryptoKit file digests, the Mac
    /// app's film packs and, on the Mac, the Resolve and Final Cut plug-ins.
    static var apple: HostPlatform {
        var platform = HostPlatform(decoder: CoreImageDecoder(), encoder: ImageIOStillEncoder())
        platform.scans = CoreImageScanDecoder()
        platform.resampler = CoreImageResampler()
        platform.thumbnails = ImageIOThumbnailer()
        #if canImport(AppKit)
        platform.clipboard = PasteboardClipboard()
        #endif
        #if canImport(Vision)
        platform.subjects = VisionSubjectDetector()
        #endif
        #if canImport(CoreML) && canImport(AppleArchive)
        if #available(macOS 15.0, iOS 18.0, *) { platform.depth = CoreMLDepthRunner() }
        #endif
        #if canImport(CoreGraphics)
        platform.frames = CoreGraphicsFrameCompositor()
        #endif
        #if canImport(Metal)
        platform.developer = MetalDeveloper()
        platform.videoDeveloper = MetalVideoDeveloper()
        #if FOTUFILM_VOGEL_ENABLED
        platform.vogelDeveloper = VogelDeveloper()
        #endif
        #endif
        #if canImport(CryptoKit)
        platform.fileDigest = CryptoKitFileDigest()
        #endif
        #if os(macOS)
        platform.plugins = MacPluginInstaller()
        platform.updates = BundleUpdateChannel()
        platform.cameras = USBCameraTether()
        #endif
        #if canImport(AVFoundation)
        platform.videoSource = AVFoundationVideoSources()
        platform.videoWriter = AVFoundationVideoWriters()
        #endif
        // The Mac app's custom store: a pack added in either app shows in both, and in the
        // plugins, which read the same directory.
        platform.filmPacks = HostFilmPackLibrary(
            directory: FilmPackLibrary.directory,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "")
        #if os(macOS)
        platform.filmPacks?.addedNote =
            "Restart Resolve or Final Cut Pro to use this pack in the Fotufilm plugin."
        #endif
        return platform
    }
}
#endif
