#if os(Windows)
import Foundation

extension HostPlatform {
    /// Windows: Vogel on Vulkan, with photographs, scans, stills and thumbnails through the portable
    /// codecs, and print frames drawn without a graphics library. There is no Halide engine to fall back to. Movies, the clipboard and the other
    /// services are still to come; until then their features stay off.
    static var windows: HostPlatform {
        var platform = HostPlatform()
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
        return platform
    }
}
#endif
