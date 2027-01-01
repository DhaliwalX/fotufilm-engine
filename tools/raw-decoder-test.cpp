// A RAW decoder of the app's own behind ffc_decode_raw: its frame, its turn upright, and the files it
// leaves (tools/test-raw-codec.sh).
#include "fotufilm_codecs.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>

static void require(bool value, const std::string &message) {
    if (!value) { std::fprintf(stderr, "%s\n", message.c_str()); std::exit(1); }
}

int main(int argc, char **argv) {
    require(argc == 2, "Pass the synthetic fixture directory.");
    const ffc_raw_limits limits{512ull << 20, 120000000, 1ull << 30};
    auto decode = [&](const std::string &name, uint32_t options, uint32_t edge, ffc_image &image) {
        char error[512] = "";
        uint32_t width, height;
        const std::string path = std::string(argv[1]) + "/" + name;
        require(ffc_decode_raw(path.c_str(), options, edge, &limits, &image, &width, &height, error,
                               sizeof error) == FFC_RAW_OK, name + ": " + error);
    };
    for (int orientation = 1; orientation <= 8; ++orientation) for (bool cropped : {false, true}) {
        const std::string name = std::string(cropped ? "crop-" : "orientation-") + std::to_string(orientation);
        const uint32_t w = cropped ? 282 : 320, h = cropped ? 166 : 192, left = cropped ? 11 : 0, top = cropped ? 7 : 0;
        ffc_image image{};
        decode(name, FFC_DECODE_SCENE, 0, image);
        require(image.width == (orientation >= 5 ? h : w) && image.height == (orientation >= 5 ? w : h),
                name + ": size");
        require(image.as_shot_kelvin > 6000 && image.camera_matrix[0] != 0, name + ": colours");
        for (uint32_t y = 0; y < h; ++y) for (uint32_t x = 0; x < w; ++x) {
            uint32_t tx = x, ty = y;
            switch (orientation) {
            case 2: tx = w - 1 - x; break;
            case 3: tx = w - 1 - x; ty = h - 1 - y; break;
            case 4: ty = h - 1 - y; break;
            case 5: tx = y; ty = x; break;
            case 6: tx = h - 1 - y; ty = x; break;
            case 7: tx = h - 1 - y; ty = w - 1 - x; break;
            case 8: tx = y; ty = w - 1 - x; break;
            }
            const float *pixel = image.rgba + (size_t(ty) * image.width + tx) * 4;
            require(pixel[0] == (x + left) / 1024.0f && pixel[1] == (y + top) / 1024.0f
                    && pixel[2] == 0.5f && pixel[3] == 1, name + ": place");
        }
        ffc_image_free(&image);
    }
    ffc_image scan{}, left{};
    decode("orientation-1", FFC_DECODE_SCAN, 0, scan);
    require(scan.rgba[2] == 0, "a scan's highlights are left alone");
    decode("orientation-1", FFC_DECODE_SCENE, 101, left);
    require(left.width == 101 && left.rgba[4] != 1 / 1024.0f && std::isfinite(left.rgba[4]),
            "a file the decoder leaves");
    ffc_image_free(&scan);
    ffc_image_free(&left);
    std::puts("RAW decoder interface: ok");
}
