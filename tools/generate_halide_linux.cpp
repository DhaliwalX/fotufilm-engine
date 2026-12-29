// The kernels Linux's plug-in runs beside the frame variants of generate_halide_ios.cpp: the host's
// colour decoded into scene light, a camera's curve decoded into it, and the tone measurement, each
// for CUDA and for Vulkan.
//   generate_halide_linux OUTPUT_DIRECTORY
#define FOTUFILM_HALIDE_ENABLED 1
#define FOTUFILM_HALIDE_AOT_GENERATOR 1
#include "../Sources/FotufilmHalide/Pipeline/Gpu.h"

#include <cmath>
#include <cstdlib>
#include <iostream>
#include <string>

using namespace fotufilm;
using namespace fotufilm::pipelines;
using namespace fotufilm::gpu;

namespace {

/// `GpuDecodePipeline`'s step for the camera curves its transfer does not carry, chosen by
/// FOTUFILM_DECODE_TRANSFER: FotufilmCore's `AppleLogCurve` and `CameraLogCurve` in the same terms.
void compile_camera_decode(const std::string &path, const std::string &name, DeviceAPI device,
                           const Halide::Target &frame_target) {
    using Halide::Expr;
    ImageParam input(Float(32), 3, "camera_input"), parameters(Float(32), 1, "camera_parameters");
    Var x("camera_x"), y("camera_y"), channel("camera_channel");
    input.dim(0).set_stride(4).dim(2).set_stride(1).set_bounds(0, 4);
    parameters.dim(0).set_bounds(0, FOTUFILM_DECODE_PARAMETER_COUNT);
    const auto repaired = [](Expr value, float instead) {
        return Halide::select(Halide::is_finite(value), value, instead);
    };
    const auto exp2 = [](Expr value) { return Halide::exp(value * 0.69314718056f); };
    const Expr shape = parameters(FOTUFILM_DECODE_TRANSFER);
    const auto scene_light = [&](Expr code) {
        const Expr apple = Halide::select(
            code >= 0.20855531595f, exp2((code - 0.69336945f) / 0.08550479f) - 0.00964052f,
            Halide::sqrt(Halide::max(code, 0.0f) / 47.28711236f) - 0.05641088f);
        const Expr signal = Halide::clamp(code, 0.0f, 1.0f);
        const auto hlg_scene = [](Expr signal) {
            return (Halide::exp((signal - 0.55991073f) / 0.17883277f) + 0.28466892f) / 12.0f;
        };
        const Expr hlg = Halide::select(signal <= 0.5f, signal * signal / 3.0f, hlg_scene(signal))
            * (0.9f / hlg_scene(0.75f));
        const float gain = float(475.0 / (std::exp2(16.285770761945304) - 1.0));
        const Expr dlog2 = Halide::select(
            code >= 0.304985337243402f, gain * (exp2(16.285770761945304f * code) - 1.0f),
            code >= 0.148314799066323f,
            exp2((code - 0.304985337243402f) / 0.059439938321493f) * 0.18f,
            (code - 0.148314799066323f) / 2.960935245492250f + 0.028961695254132f);
        const Expr toe = code * (1023.0f / 650.0f);
        const Expr nlog = Halide::select(code * 1023.0f < 452.0f, toe * toe * toe - 0.0075f,
                                         Halide::exp((code * 1023.0f - 619.0f) / 150.0f));
        return Halide::select(shape < 3.5f, apple, shape < 4.5f, hlg, shape < 5.5f, dlog2, nlog);
    };
    const Expr alpha = repaired(input(x, y, 3), 1.0f);
    const Expr straight = Halide::select(
        parameters(FOTUFILM_DECODE_PREMULTIPLIED) != 0.0f && alpha > 0.0f, 1.0f / alpha, 1.0f);
    std::vector<Expr> light, scene;
    for (int c = 0; c < 3; ++c)
        light.push_back(repaired(
            scene_light(repaired(repaired(input(x, y, c), 0.0f) * straight, 0.0f)), 0.0f));
    for (int row = 0; row < 3; ++row) {
        const auto m = [&](int c) { return parameters(FOTUFILM_DECODE_MATRIX + 3 * row + c); };
        scene.push_back(repaired(m(0) * light[0] + m(1) * light[1] + m(2) * light[2], 0.0f));
    }
    scene.push_back(alpha);
    Func decoded("camera_scene");
    decoded(x, y, channel) = Halide::mux(channel, scene);
    decoded.output_buffer().dim(0).set_stride(4).dim(2).set_stride(1).set_bounds(0, 4);
    Var block_x, block_y, thread_x, thread_y;
    decoded.bound(channel, 0, 4).reorder(channel, x, y).unroll(channel)
        .gpu_tile(x, y, block_x, block_y, thread_x, thread_y, 16, 16,
                  Halide::TailStrategy::GuardWithIf, device);
    auto target = frame_target;
    target.set_feature(Halide::Target::NoRuntime);
    decoded.compile_to_static_library(path, {input, parameters}, name, target);
}

}  // namespace

int main(int argc, char **argv) {
    if (argc != 2) {
        std::cerr << "usage: generate_halide_linux OUTPUT_DIRECTORY\n";
        return 2;
    }
    // LLVM's search for a checksum in the report's loop walks every path through the transfer
    // curves, and does not come back. This is the switch for that search alone.
    setenv("HL_LLVM_ARGS", "-disable-loop-idiom-hashrecognize", 0);
    const std::string directory = std::string(argv[1]) + "/";
    try {
        for (const auto device : {Halide::DeviceAPI::CUDA, Halide::DeviceAPI::Vulkan}) {
            GpuConfiguration defaults;
            defaults.half_blur = false;
            defaults.half_lut = false;
            defaults.device = device;
            const auto configuration = resolve_gpu_configuration(defaults);
            const auto target = GpuFramePipeline::linux_aot_target(device);
            const std::string prefix = device == Halide::DeviceAPI::CUDA
                ? "fotufilm_aot_cuda_" : "fotufilm_aot_vulkan_";
            // The transfer's exact curves, at every quality: they cost the device next to nothing.
            GpuDecodePipeline decode(false, "_d0", configuration);
            decode.compile_aot(directory + prefix + "decode", prefix + "decode", target);
            compile_camera_decode(directory + prefix + "decode_camera", prefix + "decode_camera",
                                  device, target);
            GpuMeasurePipeline tone(GpuMeasurePipeline::Quantity::Tone, false, "_m0",
                                    configuration);
            tone.compile_aot(directory + prefix + "measure_tone", prefix + "measure_tone", target);
        }
    } catch (const Halide::Error &error) {
        std::cerr << error.what() << "\n";
        return 1;
    }
    return 0;
}
