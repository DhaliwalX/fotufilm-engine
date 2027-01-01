/* A RAW decoder for tools/test-raw-codec.sh: each pixel says where on the sensor it is. It leaves
 * previews to the other decoder. */
#include "fotufilm_raw.h"
#include <stdlib.h>

static uint16_t half(uint32_t whole) { /* whole / 1024, for whole below 1024 */
    if (!whole) return 0;
    int top = 31 - __builtin_clz(whole);
    return (uint16_t)((top + 5) << 10 | ((whole << (10 - top)) & 0x3ff));
}

static void release(void *owner) { free(owner); }

static int32_t develop(const uint8_t *bytes, size_t size, const fotufilm_raw_request *request,
                       fotufilm_raw_picture *picture) {
    if (!bytes || !size || request->long_edge) return 0;
    uint16_t *pixels = malloc((size_t)request->width * request->height * 8);
    for (uint32_t y = 0; y < request->height; ++y)
        for (uint32_t x = 0; x < request->width; ++x) {
            uint16_t *pixel = pixels + ((size_t)y * request->width + x) * 4;
            pixel[0] = half(x + request->x);
            pixel[1] = half(y + request->y);
            pixel[2] = request->recovers_highlights ? half(512) : 0;
            pixel[3] = 0x3c00;
        }
    *picture = (fotufilm_raw_picture){pixels, request->width, request->height, 0, release, pixels};
    return 1;
}

static int32_t readNothing(const uint8_t *bytes, size_t size, fotufilm_raw_reading *reading) {
    (void)bytes, (void)size, (void)reading;
    return 0;
}

const fotufilm_raw_decoder *fotufilm_raw_decoder_v1(void) {
    static const fotufilm_raw_decoder decoder = {"test", "Test", readNothing, develop};
    return &decoder;
}
