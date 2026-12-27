// One library for several FFmpeg major versions. Their structs are laid out differently, so the
// other sources are compiled once against each version's headers (Versioned.h), and this forwards
// the interface to the copy whose libraries the machine has. FFV_VERSIONS is defined where that is
// done; a build against one version needs none of this.
#ifdef FFV_VERSIONS
#include "fotufilm_video.h"

#define FFV_INTERFACE(X, version)                                                      \
    X(ffv_available, version) X(ffv_last_error, version) X(ffv_free, version)          \
    X(ffv_open, version) X(ffv_close, version) X(ffv_seek, version)                    \
    X(ffv_seek_key, version) X(ffv_peek, version) X(ffv_step, version)                 \
    X(ffv_current, version) X(ffv_convert, version) X(ffv_hold, version)               \
    X(ffv_release, version) X(ffv_convert_held, version) X(ffv_managed_colour, version) \
    X(ffv_audio, version) X(ffv_codecs, version) X(ffv_writer_open, version)           \
    X(ffv_writer_pixels, version) X(ffv_writer_encoder, version)                       \
    X(ffv_writer_append, version) X(ffv_writer_finish, version)                        \
    X(ffv_writer_cancel, version)

#define FFV_DECLARE(name, version) extern "C" decltype(::name) name##_ffmpeg##version;
FFV_INTERFACE(FFV_DECLARE, 6)
FFV_INTERFACE(FFV_DECLARE, 7)
FFV_INTERFACE(FFV_DECLARE, 8)

namespace {

struct Interface {
#define FFV_MEMBER(name, version) decltype(&::name) name;
    FFV_INTERFACE(FFV_MEMBER, )
#undef FFV_MEMBER
};

#define FFV_ENTRY(name, version) name##_ffmpeg##version,
const Interface interfaces[] = {
    {FFV_INTERFACE(FFV_ENTRY, 6)},
    {FFV_INTERFACE(FFV_ENTRY, 7)},
    {FFV_INTERFACE(FFV_ENTRY, 8)},
};

/// The first version whose libraries all load; with none, the first, which says so.
const Interface &ffmpeg() {
    static const Interface &found = []() -> const Interface & {
        for (const Interface &candidate : interfaces)
            if (candidate.ffv_available()) return candidate;
        return interfaces[0];
    }();
    return found;
}

}  // namespace

extern "C" {

int32_t ffv_available(void) { return ffmpeg().ffv_available(); }
const char *ffv_last_error(void) { return ffmpeg().ffv_last_error(); }
void ffv_free(void *pointer) { ffmpeg().ffv_free(pointer); }

ffv_reader *ffv_open(const char *path, int32_t decoder, ffv_info *info) {
    return ffmpeg().ffv_open(path, decoder, info);
}
void ffv_close(ffv_reader *reader) { ffmpeg().ffv_close(reader); }
int32_t ffv_seek(ffv_reader *reader, double seconds) { return ffmpeg().ffv_seek(reader, seconds); }
int32_t ffv_seek_key(ffv_reader *reader, double seconds) {
    return ffmpeg().ffv_seek_key(reader, seconds);
}
int32_t ffv_peek(ffv_reader *reader, double *time) { return ffmpeg().ffv_peek(reader, time); }
int32_t ffv_step(ffv_reader *reader) { return ffmpeg().ffv_step(reader); }
void ffv_current(const ffv_reader *reader, double *time, double *duration) {
    ffmpeg().ffv_current(reader, time, duration);
}
int32_t ffv_convert(ffv_reader *reader, int32_t format, int32_t width, int32_t height, void *pixels,
                    size_t row_bytes) {
    return ffmpeg().ffv_convert(reader, format, width, height, pixels, row_bytes);
}
int32_t ffv_hold(ffv_reader *reader, ffv_planes *planes) {
    return ffmpeg().ffv_hold(reader, planes);
}
void ffv_release(ffv_planes *planes) { ffmpeg().ffv_release(planes); }
int32_t ffv_convert_held(ffv_reader *reader, const ffv_planes *planes, int32_t format, int32_t width,
                         int32_t height, void *pixels, size_t row_bytes) {
    return ffmpeg().ffv_convert_held(reader, planes, format, width, height, pixels, row_bytes);
}
void ffv_managed_colour(const ffv_reader *reader, float *curve, int32_t entries, float first,
                        float last, float to_display_p3[9], float to_rec2020[9]) {
    ffmpeg().ffv_managed_colour(reader, curve, entries, first, last, to_display_p3, to_rec2020);
}
int32_t ffv_audio(const char *path, int32_t rate, int16_t **samples, size_t *count) {
    return ffmpeg().ffv_audio(path, rate, samples, count);
}

int32_t ffv_codecs(void) { return ffmpeg().ffv_codecs(); }
ffv_writer *ffv_writer_open(const ffv_writer_config *config) {
    return ffmpeg().ffv_writer_open(config);
}
int32_t ffv_writer_pixels(const ffv_writer *writer) { return ffmpeg().ffv_writer_pixels(writer); }
const char *ffv_writer_encoder(const ffv_writer *writer) {
    return ffmpeg().ffv_writer_encoder(writer);
}
int32_t ffv_writer_append(ffv_writer *writer, const void *pixels, size_t row_bytes, double seconds) {
    return ffmpeg().ffv_writer_append(writer, pixels, row_bytes, seconds);
}
int32_t ffv_writer_finish(ffv_writer *writer) { return ffmpeg().ffv_writer_finish(writer); }
void ffv_writer_cancel(ffv_writer *writer) { ffmpeg().ffv_writer_cancel(writer); }

}  // extern "C"
#endif
