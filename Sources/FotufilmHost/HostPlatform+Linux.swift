#if os(Linux) || os(Android)
import Foundation
#if canImport(CFotufilmVideo)
import CFotufilmVideo
#endif

extension HostPlatform {
    /// Linux: Vogel on Vulkan, the Halide GPU developer on CUDA or Vulkan, photographs,
    /// scans, stills and thumbnails through the portable codecs, print frames drawn without a
    /// graphics library, and movies through the system's FFmpeg where it is installed, developed on
    /// the same device three frames at a time. Android is the same with Vogel alone, which develops
    /// a movie frame by frame. The clipboard and the other services are still to come; until then
    /// their features stay off.
    static var linux: HostPlatform {
        var platform = HostPlatform()
        #if !FOTUFILM_VOGEL_ONLY
        platform.developer = HalideGPUDeveloper()
        platform.videoDeveloper = HalideGPUVideoDeveloper()
        #endif
        #if FOTUFILM_VOGEL_ENABLED
        platform.vogelDeveloper = VogelDeveloper()
        #endif
        platform.frames = PixelFrameCompositor()
        #if canImport(CFotufilmCodecs)
        platform.decoder = PortableImageDecoder()
        platform.scans = PortableScanDecoder()
        platform.encoder = PortableStillEncoder()
        platform.thumbnails = PortableThumbnailer()
        #endif
        #if canImport(CFotufilmVideo)
        if ffv_available() != 0 {
            platform.videoSource = FFmpegVideoSources()
            platform.videoWriter = FFmpegVideoWriters()
        } else {
            platform.videoSource = MissingFFmpeg()
        }
        #endif
        return platform
    }
}
#endif
