// stream_bench — times the Vogel stream session the way a live camera or video player drives it:
// bi-planar 10-bit HLG planes in, an RGBA16F Display P3 master out, one caller-owned command buffer
// per frame, two frames in flight. The same file builds a macOS command-line tool and an iPad or
// iPhone app (see build-device.sh); the app takes the same arguments and prints to the console.
//
//   stream_bench --resources <dir with full_catalog.ffpack and shaders/metal>
//                [--case name]... [--size 3840x2160] [--frames 600] [--dump <dir>] [--profile]
//
// --dump writes frame 12 of each case as raw little-endian RGBA float16, to compare two builds.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

#include "film/capi/film_capi.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

namespace {

struct Case {
    const char*      name;
    const char*      stock;
    const char*      print;
    ff_medium_kind_t medium;
    uint32_t         digitalStyle;
    uint32_t         printTone;
    bool             grain;
};

const Case kCases[] = {
    {"portra400-screen",   "portra400",      nullptr,          FF_MEDIUM_DIGITAL_OUTPUT,         1u, 0u, true},
    {"portra400-lab",      "portra400",      nullptr,          FF_MEDIUM_DIGITAL_OUTPUT,         1u, 1u, true},
    {"gold200-2383",       "gold200",        "vision2383",     FF_MEDIUM_TRANSMISSION_PRINT,     0u, 1u, true},
    {"gold200-paper",      "gold200",        "ektacolor-edge", FF_MEDIUM_REFLECTION_PAPER_COLOR, 0u, 1u, true},
    {"cinestill-2383",     "cinestill800t",  "vision2383",     FF_MEDIUM_TRANSMISSION_PRINT,     0u, 1u, true},
    {"ektar100-screen-ng", "ektar100",       nullptr,          FF_MEDIUM_DIGITAL_OUTPUT,         1u, 0u, false},
    {"provia100f-slide",   "provia100f",     nullptr,          FF_MEDIUM_DIRECT_VIEW,            0u, 0u, true},
    {"hp5-screen",         "hp5plus400",     nullptr,          FF_MEDIUM_DIGITAL_OUTPUT,         1u, 0u, true},
};

struct Options {
    std::string              resources;
    std::string              dump;
    std::vector<std::string> cases;
    uint32_t                 width = 3840, height = 2160, frames = 600;
    bool                     profile = false;
    uint32_t                 meterInterval = 4;   // what a 120 fps camera asks for
    bool                     writableTarget = false;
    bool                     mtf = true, halation = true, dir = true, grain = true;
    std::string              overlay;             // folder of metallibs that take the place of the engine's
};

double nowMs() {
    return std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

float hlgEncode(float scene) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    const float e = std::clamp(scene, 0.0f, 1.0f);
    return e <= 1.0f / 12.0f ? std::sqrt(3.0f * e) : a * std::log(12.0f * e - b) + c;
}

// A synthetic scene with what the engine responds to: smooth ramps, saturated patches, fine detail,
// deep shadow and small highlights well over white.
void scenePixel(float u, float v, uint32_t x, uint32_t y, float rgb[3]) {
    const float ramp = 0.004f * std::pow(2.0f, 9.0f * u);
    float r = ramp, g = ramp, b = ramp;
    const int band = static_cast<int>(v * 9.0f);
    const float hue = 6.2831853f * (u * 2.0f + 0.13f * static_cast<float>(band));
    const float sat = 0.12f * static_cast<float>(band % 7);
    const float level = 0.05f + 0.22f * v;
    if (band % 3 != 0) {
        r = level * (1.0f + sat * std::cos(hue));
        g = level * (1.0f + sat * std::cos(hue - 2.0943951f));
        b = level * (1.0f + sat * std::cos(hue + 2.0943951f));
    }
    if (band == 4) {
        const float f = 0.5f + 0.5f * std::sin(static_cast<float>(x) * (0.2f + 1.2f * u))
                                    * std::cos(static_cast<float>(y) * 0.35f);
        r *= 0.4f + 1.2f * f; g *= 0.4f + 1.2f * f; b *= 0.4f + 1.2f * f;
    }
    const float cx = std::fmod(u * 11.0f, 1.0f) - 0.5f, cy = std::fmod(v * 6.0f, 1.0f) - 0.5f;
    if (cx * cx + cy * cy < 0.004f) { r += 2.6f; g += 2.2f; b += 1.7f; }
    rgb[0] = r; rgb[1] = g; rgb[2] = b;
}

void makePlanes(id<MTLDevice> device, uint32_t w, uint32_t h, float headroom,
                id<MTLTexture> __strong& luma, id<MTLTexture> __strong& chroma) {
    std::vector<uint16_t> yp(size_t(w) * h), cp(size_t(w / 2) * (h / 2) * 2);
    std::vector<float> cb(size_t(w / 2) * (h / 2), 0.0f), cr(cb.size(), 0.0f);
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            float rgb[3];
            scenePixel((x + 0.5f) / w, (y + 0.5f) / h, x, y, rgb);
            float s[3];
            for (int c = 0; c < 3; ++c) s[c] = hlgEncode(rgb[c] / headroom);
            const float Y = 0.2627f * s[0] + 0.6780f * s[1] + 0.0593f * s[2];
            yp[size_t(y) * w + x] = static_cast<uint16_t>(std::lround(64.0f + 876.0f * Y)) << 6;
            const size_t ci = size_t(std::min(y / 2, h / 2 - 1)) * (w / 2) + std::min(x / 2, w / 2 - 1);
            cb[ci] += 0.25f * (s[2] - Y) / 1.8814f;
            cr[ci] += 0.25f * (s[0] - Y) / 1.4746f;
        }
    }
    for (size_t i = 0; i < cb.size(); ++i) {
        cp[2 * i]     = static_cast<uint16_t>(std::lround(std::clamp(512.0f + 896.0f * cb[i], 64.0f, 960.0f))) << 6;
        cp[2 * i + 1] = static_cast<uint16_t>(std::lround(std::clamp(512.0f + 896.0f * cr[i], 64.0f, 960.0f))) << 6;
    }
    auto make = [&](MTLPixelFormat f, uint32_t tw, uint32_t th, const void* bytes, size_t row) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:tw height:th mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [device newTextureWithDescriptor:d];
        [t replaceRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
        return t;
    };
    luma   = make(MTLPixelFormatR16Unorm,  w,     h,     yp.data(), size_t(w) * 2);
    chroma = make(MTLPixelFormatRG16Unorm, w / 2, h / 2, cp.data(), size_t(w / 2) * 4);
}

bool runCase(const Case& c, const Options& o, id<MTLDevice> device, id<MTLCommandQueue> queue, ff_context_t ctx,
             id<MTLTexture> luma, id<MTLTexture> chroma, float headroom) {
    @autoreleasepool {
        MTLTextureDescriptor* od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                     width:o.width height:o.height mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead
                 | (o.writableTarget ? MTLTextureUsageShaderWrite : 0);  // a writable target is stored uncompressed
        od.storageMode = o.dump.empty() ? MTLStorageModePrivate : MTLStorageModeShared;
        id<MTLTexture> outs[3] = {[device newTextureWithDescriptor:od], [device newTextureWithDescriptor:od],
                                  [device newTextureWithDescriptor:od]};

        ff_session_stream_t session = nullptr;
        if (ff_session_stream_create(ctx, &session) != FF_OK) return false;
        ff_stream_desc_t d;
        ff_stream_desc_init_default(&d);
        d.stock_id = c.stock;
        d.print_id = c.print;
        d.medium = c.medium;
        d.enable_mtf = o.mtf; d.enable_halation = o.halation; d.enable_dir = o.dir;
        d.enable_grain = c.grain && o.grain;
        d.digital_reference_style = c.digitalStyle;
        if (c.digitalStyle != 0u) { d.digital_paper_grade = 2.0f; d.digital_base_read = 0.62f; }
        d.print_tone_mode = c.printTone;
        d.delivery_intent = c.printTone ? FF_DELIVERY_SDR_BOUNDED : FF_DELIVERY_LEGACY;
        d.display_gamut = FF_GAMUT_DISPLAY_P3;
        d.display_transfer = FF_TRANSFER_LINEAR;
        d.enable_temporal_stats = c.printTone ? 1 : 0;
        d.apply_ema_auto_exposure = 0;
        d.ema_alpha = 0.2f;
        d.ring_depth = 3;
        d.meter_interval_frames = o.meterInterval;
        d.realtime = 1;
        const double p0 = nowMs();
        if (ff_stream_prepare(session, o.width, o.height, FF_FMT_RGBA16_FLOAT, &d) != FF_OK) {
            std::printf("[stream_bench] %s: prepare failed: %s\n", c.name, ff_last_error_message());
            ff_session_stream_destroy(session);
            return false;
        }
        const double prepareMs = nowMs() - p0;

        ff_ycbcr_input_desc_t in{};
        in.luma = {FF_GPU_METAL, (__bridge void*)luma, o.width, o.height, FF_FMT_R16_UNORM, 0};
        in.chroma = {FF_GPU_METAL, (__bridge void*)chroma, o.width / 2, o.height / 2, FF_FMT_RG16_UNORM, 0};
        in.scene_scale = headroom;
        in.input_gain = 1.0f;
        in.mat_to_rec2020[0] = in.mat_to_rec2020[4] = in.mat_to_rec2020[8] = 1.0f;

        dispatch_semaphore_t gate = dispatch_semaphore_create(2);
        std::vector<double> gpu(o.frames, 0.0), done(o.frames, 0.0);
        std::vector<double>* gpuP = &gpu; std::vector<double>* doneP = &done;
        double cpuMs = 0.0;
        bool ok = true;
        id<MTLCommandBuffer> last = nil;
        for (uint32_t f = 0; f < o.frames && ok; ++f) {
            @autoreleasepool {
                dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                ff_external_gpu_surface_t target{FF_GPU_METAL, (__bridge void*)outs[f % 3], o.width, o.height,
                                                 FF_FMT_RGBA16_FLOAT, 2};
                ff_stream_frame_result_t r{};
                const double e0 = nowMs();
                ok = ff_stream_encode_metal_ycbcr_command_buffer(session, (__bridge void*)cb, &in, &d, &target, &r) == FF_OK;
                cpuMs += nowMs() - e0;
                if (!ok) {
                    std::printf("[stream_bench] %s: encode failed: %s\n", c.name, ff_last_error_message());
                    dispatch_semaphore_signal(gate);
                    break;
                }
                [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                    (*gpuP)[f] = (b.GPUEndTime - b.GPUStartTime) * 1000.0;
                    (*doneP)[f] = b.GPUEndTime * 1000.0;
                    dispatch_semaphore_signal(gate);
                }];
                [cb commit];
                last = cb;
                if (!o.dump.empty() && f == 12u) {
                    [cb waitUntilCompleted];
                    std::vector<uint8_t> px(size_t(o.width) * o.height * 8);
                    [outs[f % 3] getBytes:px.data() bytesPerRow:size_t(o.width) * 8
                               fromRegion:MTLRegionMake2D(0, 0, o.width, o.height) mipmapLevel:0];
                    NSString* path = [NSString stringWithFormat:@"%s/%s.rgba16f", o.dump.c_str(), c.name];
                    [[NSData dataWithBytes:px.data() length:px.size()] writeToFile:path atomically:YES];
                }
            }
        }
        [last waitUntilCompleted];
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        dispatch_semaphore_signal(gate);
        dispatch_semaphore_signal(gate);
        if (ok && o.frames > 40u) {
            // Frame rate is completion to completion, after 20 warm-up frames; `tail` is the last quarter,
            // where a device that throttles shows it.
            auto fps = [&](uint32_t a, uint32_t b) { return 1000.0 * (b - a) / (done[b] - done[a]); };
            std::vector<double> g(gpu.begin() + 20, gpu.end());
            std::sort(g.begin(), g.end());
            const uint32_t n = o.frames - 1u;
            std::printf("[stream_bench] %-20s %ux%u  fps %6.1f (tail %6.1f)  gpu median %6.2f p95 %6.2f ms  "
                        "encode %.2f ms  prepare %.0f ms\n",
                        c.name, o.width, o.height, fps(20u, n), fps(n - n / 4u, n), g[g.size() / 2],
                        g[g.size() * 95 / 100], cpuMs / o.frames, prepareMs);
        }

        if (ok && o.frames >= 2400u) {
            // How long the device keeps it up: the rate of every 600 frames.
            std::printf("[stream_bench] %s every 600 frames:", c.name);
            for (uint32_t f = 0; f + 600u < o.frames; f += 600u) std::printf(" %.0f", 600000.0 / (done[f + 600u] - done[f]));
            std::printf(" fps, thermal %ld\n", static_cast<long>(NSProcessInfo.processInfo.thermalState));
        }
        std::fflush(stdout);
        ff_session_stream_destroy(session);
        return ok;
    }
}

int runBench(const Options& o) {
    @autoreleasepool {
        // The engine reads this once, on its first frame.
        if (o.profile) setenv("FOTUFILM_VOGEL_STREAM_PROFILE", "1", 1);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        const std::string pack = o.resources + "/full_catalog.ffpack";
        std::string shaders = o.resources + "/shaders/metal";
        if (!o.overlay.empty()) {
            NSFileManager* fm = NSFileManager.defaultManager;
            NSString* dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"stream_bench_shaders"];
            [fm removeItemAtPath:dir error:nil];
            [fm copyItemAtPath:@(shaders.c_str()) toPath:dir error:nil];
            NSString* over = [@(o.resources.c_str()) stringByAppendingPathComponent:@(o.overlay.c_str())];
            for (NSString* f in [fm contentsOfDirectoryAtPath:over error:nil]) {
                NSString* to = [dir stringByAppendingPathComponent:f];
                [fm removeItemAtPath:to error:nil];
                [fm copyItemAtPath:[over stringByAppendingPathComponent:f] toPath:to error:nil];
            }
            shaders = dir.UTF8String;
        }
        ff_context_desc_t cd{};
        cd.backend = FF_GPU_METAL;
        cd.compiled_shader_dir = shaders.c_str();
        cd.initial_pack_path = pack.c_str();
        cd.lut_cache_entries = 8;
        cd.transient_pool_bytes = 48u * 1024u * 1024u;
        ff_context_t ctx = nullptr;
        if (ff_context_create_metal(&cd, (__bridge void*)device, (__bridge void*)queue, &ctx) != FF_OK) {
            std::printf("[stream_bench] context failed: %s\n", ff_last_error_message());
            return 1;
        }
        std::printf("[stream_bench] %s, thermal %ld\n", device.name.UTF8String,
                    static_cast<long>(NSProcessInfo.processInfo.thermalState));
        const float headroom = 3.7743f;
        id<MTLTexture> luma = nil, chroma = nil;
        makePlanes(device, o.width, o.height, headroom, luma, chroma);
        int failures = 0;
        for (const Case& c : kCases) {
            if (!o.cases.empty() && std::find(o.cases.begin(), o.cases.end(), c.name) == o.cases.end()) continue;
            failures += runCase(c, o, device, queue, ctx, luma, chroma, headroom) ? 0 : 1;
        }
        std::printf("[stream_bench] done, failures %d, thermal %ld\n", failures,
                    static_cast<long>(NSProcessInfo.processInfo.thermalState));
        std::fflush(stdout);
        ff_context_destroy(ctx);
        return failures ? 1 : 0;
    }
}

Options parse(int argc, char** argv) {
    Options o;
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        auto next = [&]() -> std::string { return i + 1 < argc ? argv[++i] : ""; };
        if (a == "--resources") o.resources = next();
        else if (a == "--case") o.cases.push_back(next());
        else if (a == "--frames") o.frames = static_cast<uint32_t>(std::max(atoi(next().c_str()), 1));
        else if (a == "--dump") o.dump = next();
        else if (a == "--profile") o.profile = true;
        else if (a == "--meter-interval") o.meterInterval = uint32_t(std::atoi(next().c_str()));
        else if (a == "--writable-target") o.writableTarget = true;
        else if (a == "--no-mtf") o.mtf = false;
        else if (a == "--no-halation") o.halation = false;
        else if (a == "--no-dir") o.dir = false;
        else if (a == "--no-grain") o.grain = false;
        else if (a == "--env") { const std::string kv = next(); const size_t e = kv.find("="); setenv(kv.substr(0, e).c_str(), kv.substr(e + 1).c_str(), 1); }
        else if (a == "--shader-overlay") o.overlay = next();
        else if (a == "--size") std::sscanf(next().c_str(), "%ux%u", &o.width, &o.height);
    }
    return o;
}

Options gOptions;

} // namespace

#if TARGET_OS_IPHONE
// iOS 27 ends an app that has not adopted scenes, so the window and the run belong to one.
@interface BenchScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow* window;
@end
@implementation BenchScene
- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session options:(UISceneConnectionOptions*)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
}
- (void)sceneDidBecomeActive:(UIScene*)scene {
    std::printf("[stream_bench] foreground\n");
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ exit(runBench(gOptions)); });
    });
}
// Without the foreground the system holds the GPU back, and the numbers of that run mean nothing.
- (void)sceneWillResignActive:(UIScene*)scene { std::printf("[stream_bench] LOST FOREGROUND, discard this run\n"); }
@end
@interface BenchDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation BenchDelegate
- (BOOL)application:(UIApplication*)app didFinishLaunchingWithOptions:(NSDictionary*)options {
    app.idleTimerDisabled = YES;
    return YES;
}
- (UISceneConfiguration*)application:(UIApplication*)app
    configurationForConnectingSceneSession:(UISceneSession*)session options:(UISceneConnectionOptions*)options {
    UISceneConfiguration* c = [UISceneConfiguration configurationWithName:nil sessionRole:session.role];
    c.delegateClass = BenchScene.class;
    return c;
}
@end
int main(int argc, char** argv) {
    // The device console drops lines or all of them; the file can be copied off once the app has ended.
    NSString* log = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"stream_bench.txt"];
    std::freopen(log.fileSystemRepresentation, "w", stdout);
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    gOptions = parse(argc, argv);
    if (gOptions.resources.empty()) gOptions.resources = NSBundle.mainBundle.resourcePath.UTF8String;
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(BenchDelegate.class)); }
}
#else
int main(int argc, char** argv) {
    gOptions = parse(argc, argv);
    return runBench(gOptions);
}
#endif
