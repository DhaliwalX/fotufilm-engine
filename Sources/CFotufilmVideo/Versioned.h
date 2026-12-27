// Compiled in ahead of every source here when they are built once for each of several FFmpeg major
// versions (tools/build-desktop-engine-linux.sh): FFV_FFMPEG is that version, and everything the
// sources define carries it in its name, so the copies link into one library. Versions.cpp gives
// the plain names back.
#pragma once

#define FFV_VERSIONED_JOIN(name, version) name##_ffmpeg##version
#define FFV_VERSIONED_NAME(name, version) FFV_VERSIONED_JOIN(name, version)

// The namespace, then the types with members of their own.
#define fotufilm FFV_VERSIONED_NAME(fotufilm, FFV_FFMPEG)
#define ffv_reader FFV_VERSIONED_NAME(ffv_reader, FFV_FFMPEG)
#define ffv_writer FFV_VERSIONED_NAME(ffv_writer, FFV_FFMPEG)

#define ffv_available FFV_VERSIONED_NAME(ffv_available, FFV_FFMPEG)
#define ffv_last_error FFV_VERSIONED_NAME(ffv_last_error, FFV_FFMPEG)
#define ffv_free FFV_VERSIONED_NAME(ffv_free, FFV_FFMPEG)
#define ffv_open FFV_VERSIONED_NAME(ffv_open, FFV_FFMPEG)
#define ffv_close FFV_VERSIONED_NAME(ffv_close, FFV_FFMPEG)
#define ffv_seek FFV_VERSIONED_NAME(ffv_seek, FFV_FFMPEG)
#define ffv_seek_key FFV_VERSIONED_NAME(ffv_seek_key, FFV_FFMPEG)
#define ffv_peek FFV_VERSIONED_NAME(ffv_peek, FFV_FFMPEG)
#define ffv_step FFV_VERSIONED_NAME(ffv_step, FFV_FFMPEG)
#define ffv_current FFV_VERSIONED_NAME(ffv_current, FFV_FFMPEG)
#define ffv_convert FFV_VERSIONED_NAME(ffv_convert, FFV_FFMPEG)
#define ffv_hold FFV_VERSIONED_NAME(ffv_hold, FFV_FFMPEG)
#define ffv_release FFV_VERSIONED_NAME(ffv_release, FFV_FFMPEG)
#define ffv_convert_held FFV_VERSIONED_NAME(ffv_convert_held, FFV_FFMPEG)
#define ffv_managed_colour FFV_VERSIONED_NAME(ffv_managed_colour, FFV_FFMPEG)
#define ffv_audio FFV_VERSIONED_NAME(ffv_audio, FFV_FFMPEG)
#define ffv_codecs FFV_VERSIONED_NAME(ffv_codecs, FFV_FFMPEG)
#define ffv_writer_open FFV_VERSIONED_NAME(ffv_writer_open, FFV_FFMPEG)
#define ffv_writer_pixels FFV_VERSIONED_NAME(ffv_writer_pixels, FFV_FFMPEG)
#define ffv_writer_encoder FFV_VERSIONED_NAME(ffv_writer_encoder, FFV_FFMPEG)
#define ffv_writer_append FFV_VERSIONED_NAME(ffv_writer_append, FFV_FFMPEG)
#define ffv_writer_finish FFV_VERSIONED_NAME(ffv_writer_finish, FFV_FFMPEG)
#define ffv_writer_cancel FFV_VERSIONED_NAME(ffv_writer_cancel, FFV_FFMPEG)
