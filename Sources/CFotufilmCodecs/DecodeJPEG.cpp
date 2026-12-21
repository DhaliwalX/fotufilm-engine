// JPEG through libjpeg-turbo, with its ICC profile and Exif record; for thumbnails, decoded at a
// reduced DCT scale.
// Apple platforms decode and encode through ImageIO; this target builds empty there.
#if !defined(__APPLE__) || defined(FFC_PORTABLE_CODECS)
#include "Codecs.hpp"

#include <algorithm>
#include <cmath>
#include <csetjmp>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include <jpeglib.h>

namespace ffc {
namespace {

struct JPEGError {
    jpeg_error_mgr manager;
    std::jmp_buf jump;
    char message[JMSG_LENGTH_MAX];
};

void jpegExit(j_common_ptr info) {
    auto *error = reinterpret_cast<JPEGError *>(info->err);
    (*info->err->format_message)(info, error->message);
    std::longjmp(error->jump, 1);
}

void jpegQuiet(j_common_ptr, int) {}

struct ISO21496Metadata {
    bool valid = false;
    bool multichannel = false;
    bool useBaseColorSpace = true;
    float baseHdrHeadroom = 0.0f;
    float alternateHdrHeadroom = 0.0f;
    float gainMapMin[3]{0, 0, 0};
    float gainMapMax[3]{0, 0, 0};
    float gamma[3]{1, 1, 1};
    float baseOffset[3]{1.0f / 64.0f, 1.0f / 64.0f, 1.0f / 64.0f};
    float alternateOffset[3]{1.0f / 64.0f, 1.0f / 64.0f, 1.0f / 64.0f};
};

bool parseISO21496(const uint8_t *data, size_t len, ISO21496Metadata &out) {
    // APP2 ISO 21496-1 binary metadata after "urn:iso:std:iso:ts:21496:-1\0"
    size_t pos = 0;
    auto readU16 = [&](uint16_t &v) -> bool {
        if (pos + 2 > len) return false;
        v = uint16_t((uint16_t(data[pos]) << 8) | data[pos + 1]);
        pos += 2;
        return true;
    };
    auto readU32 = [&](uint32_t &v) -> bool {
        if (pos + 4 > len) return false;
        v = (uint32_t(data[pos]) << 24) | (uint32_t(data[pos + 1]) << 16)
            | (uint32_t(data[pos + 2]) << 8) | uint32_t(data[pos + 3]);
        pos += 4;
        return true;
    };
    auto readS32 = [&](int32_t &v) -> bool {
        uint32_t u = 0;
        if (!readU32(u)) return false;
        v = static_cast<int32_t>(u);
        return true;
    };
    auto readURat = [&](float &v) -> bool {
        uint32_t n = 0, d = 0;
        if (!readU32(n) || !readU32(d) || d == 0) return false;
        v = float(double(n) / double(d));
        return true;
    };
    auto readSRat = [&](float &v) -> bool {
        int32_t n = 0;
        uint32_t d = 0;
        if (!readS32(n) || !readU32(d) || d == 0) return false;
        v = float(double(n) / double(d));
        return true;
    };
    uint16_t minVer = 0, writerVer = 0;
    if (!readU16(minVer) || !readU16(writerVer) || minVer > 0) return false;
    if (pos >= len) return false;
    uint8_t flags = data[pos++];
    out.multichannel = (flags & 0x80) != 0;
    out.useBaseColorSpace = (flags & 0x40) != 0;
    if (!readURat(out.baseHdrHeadroom) || !readURat(out.alternateHdrHeadroom)) return false;
    const int count = out.multichannel ? 3 : 1;
    for (int c = 0; c < count; ++c) {
        if (!readSRat(out.gainMapMin[c]) || !readSRat(out.gainMapMax[c])
            || !readURat(out.gamma[c]) || !readSRat(out.baseOffset[c])
            || !readSRat(out.alternateOffset[c]))
            return false;
        if (out.gamma[c] <= 1e-6f) out.gamma[c] = 1.0f;
    }
    if (!out.multichannel) {
        for (int c = 1; c < 3; ++c) {
            out.gainMapMin[c] = out.gainMapMin[0];
            out.gainMapMax[c] = out.gainMapMax[0];
            out.gamma[c] = out.gamma[0];
            out.baseOffset[c] = out.baseOffset[0];
            out.alternateOffset[c] = out.alternateOffset[0];
        }
    }
    out.valid = out.alternateHdrHeadroom > 0.01f;
    return out.valid;
}

/// Scans the `fileSize` bytes at `file` for an embedded secondary JPEG carrying an ISO 21496-1 APP2 gain map.
bool findAndDecodeGainMap(const uint8_t *file, size_t fileSize, Raster &gmRaster, ISO21496Metadata &meta) {
    static constexpr char kISO21496[] = "urn:iso:std:iso:ts:21496:-1";
    static constexpr size_t kISOLen = sizeof(kISO21496); // includes NUL
    // Locate secondary SOI (FF D8 FF) after the primary image header.
    for (size_t offset = 2; offset + 16 < fileSize; ++offset) {
        if (file[offset] != 0xFF || file[offset + 1] != 0xD8 || file[offset + 2] != 0xFF)
            continue;
        jpeg_decompress_struct gmInfo;
        JPEGError gmError;
        gmInfo.err = jpeg_std_error(&gmError.manager);
        gmError.manager.error_exit = jpegExit;
        gmError.manager.emit_message = jpegQuiet;
        if (setjmp(gmError.jump)) {
            jpeg_destroy_decompress(&gmInfo);
            continue;
        }
        jpeg_create_decompress(&gmInfo);
        jpeg_mem_src(&gmInfo, file + offset, static_cast<unsigned long>(fileSize - offset));
        jpeg_save_markers(&gmInfo, JPEG_APP0 + 2, 0xFFFF);
        if (jpeg_read_header(&gmInfo, TRUE) != JPEG_HEADER_OK) {
            jpeg_destroy_decompress(&gmInfo);
            continue;
        }
        ISO21496Metadata parsed;
        for (auto *m = gmInfo.marker_list; m; m = m->next) {
            if (m->marker == JPEG_APP0 + 2 && m->data_length > kISOLen
                && std::memcmp(m->data, kISO21496, kISOLen) == 0) {
                if (parseISO21496(m->data + kISOLen, m->data_length - kISOLen, parsed)) break;
            }
        }
        if (!parsed.valid) {
            jpeg_destroy_decompress(&gmInfo);
            continue;
        }
        const bool grey = gmInfo.jpeg_color_space == JCS_GRAYSCALE;
        gmInfo.out_color_space = grey ? JCS_GRAYSCALE : JCS_RGB;
        jpeg_start_decompress(&gmInfo);
        gmRaster.width = gmInfo.output_width;
        gmRaster.height = gmInfo.output_height;
        gmRaster.channels = grey ? 1 : 3;
        gmRaster.samples = Samples::U8;
        const size_t rowBytes = size_t(gmRaster.width) * gmRaster.channels;
        gmRaster.data.resize(rowBytes * gmRaster.height);
        while (gmInfo.output_scanline < gmInfo.output_height) {
            JSAMPROW row = gmRaster.data.data() + rowBytes * gmInfo.output_scanline;
            jpeg_read_scanlines(&gmInfo, &row, 1);
        }
        jpeg_finish_decompress(&gmInfo);
        jpeg_destroy_decompress(&gmInfo);
        meta = parsed;
        return true;
    }
    return false;
}

} // namespace

Raster decodeJPEG(const std::string &path, ffc_capture &capture) {
    Raster raster;
    std::vector<uint8_t> file = readFile(path);
    jpeg_decompress_struct info;
    JPEGError error;
    info.err = jpeg_std_error(&error.manager);
    error.manager.error_exit = jpegExit;
    error.manager.emit_message = jpegQuiet;
    // Nothing with a destructor is created between here and the last libjpeg call.
    if (setjmp(error.jump)) {
        jpeg_destroy_decompress(&info);
        throw Failure(std::string("The JPEG could not be read: ") + error.message);
    }
    jpeg_create_decompress(&info);
    jpeg_mem_src(&info, file.data(), static_cast<unsigned long>(file.size()));
    jpeg_save_markers(&info, JPEG_APP0 + 1, 0xFFFF);
    jpeg_save_markers(&info, JPEG_APP0 + 2, 0xFFFF);
    jpeg_read_header(&info, TRUE);

    for (auto *marker = info.marker_list; marker; marker = marker->next) {
        if (marker->marker != JPEG_APP0 + 1 || marker->data_length <= 6
            || std::memcmp(marker->data, "Exif\0\0", 6) != 0)
            continue;
        try {
            raster.orientation = parseExif(marker->data + 6, marker->data_length - 6, capture).orientation;
            keepExif(marker->data + 6, marker->data_length - 6, capture);
        } catch (const Failure &) {
        }
        break;
    }
    JOCTET *icc = nullptr;
    unsigned int iccLength = 0;
    if (jpeg_read_icc_profile(&info, &icc, &iccLength) && icc) {
        raster.encoding.kind = Encoding::Profile;
        raster.encoding.icc.assign(icc, icc + iccLength);
        std::free(icc);
    }
    if (info.jpeg_color_space == JCS_CMYK || info.jpeg_color_space == JCS_YCCK) {
        jpeg_destroy_decompress(&info);
        throw Failure("CMYK JPEGs are not supported.");
    }
    bool grey = info.jpeg_color_space == JCS_GRAYSCALE;
    info.out_color_space = grey ? JCS_GRAYSCALE : JCS_RGB;
    jpeg_start_decompress(&info);
    raster.width = info.output_width;
    raster.height = info.output_height;
    raster.channels = grey ? 1 : 3;
    raster.samples = Samples::U8;
    capture.stored_width = raster.width;
    capture.stored_height = raster.height;
    size_t rowBytes = size_t(raster.width) * raster.channels;
    raster.data.resize(rowBytes * raster.height);
    while (info.output_scanline < info.output_height) {
        JSAMPROW row = raster.data.data() + rowBytes * info.output_scanline;
        jpeg_read_scanlines(&info, &row, 1);
    }
    jpeg_finish_decompress(&info);
    jpeg_destroy_decompress(&info);

    // Apply ISO 21496-1 / Ultra HDR secondary gain map when present in MPF JPEG.
    Raster gmRaster;
    ISO21496Metadata gmMeta;
    if (findAndDecodeGainMap(file.data(), file.size(), gmRaster, gmMeta) && gmRaster.width > 0 && gmRaster.height > 0) {
        std::vector<float> baseLinear = sceneLinear(raster, false);
        const uint32_t w = raster.width, h = raster.height;
        const uint32_t gw = gmRaster.width, gh = gmRaster.height;
        const int gc = gmRaster.channels;
        parallelRows(h, [&](uint32_t begin, uint32_t end) {
            for (uint32_t y = begin; y < end; ++y) {
                const float fy = (float(y) + 0.5f) * float(gh) / float(h) - 0.5f;
                const int y0 = std::max(0, std::min(int(gh) - 1, int(std::floor(fy))));
                const int y1 = std::min(int(gh) - 1, y0 + 1);
                const float ty = std::fmax(0.0f, std::fmin(1.0f, fy - float(y0)));
                for (uint32_t x = 0; x < w; ++x) {
                    const float fx = (float(x) + 0.5f) * float(gw) / float(w) - 0.5f;
                    const int x0 = std::max(0, std::min(int(gw) - 1, int(std::floor(fx))));
                    const int x1 = std::min(int(gw) - 1, x0 + 1);
                    const float tx = std::fmax(0.0f, std::fmin(1.0f, fx - float(x0)));
                    auto sampleGM = [&](int ch) -> float {
                        const int c = std::min(ch, gc - 1);
                        const float v00 = gmRaster.data[(size_t(y0) * gw + x0) * gc + c] / 255.0f;
                        const float v10 = gmRaster.data[(size_t(y0) * gw + x1) * gc + c] / 255.0f;
                        const float v01 = gmRaster.data[(size_t(y1) * gw + x0) * gc + c] / 255.0f;
                        const float v11 = gmRaster.data[(size_t(y1) * gw + x1) * gc + c] / 255.0f;
                        const float a = v00 + (v10 - v00) * tx;
                        const float b = v01 + (v11 - v01) * tx;
                        return a + (b - a) * ty;
                    };
                    float *px = &baseLinear[(size_t(y) * w + x) * 4];
                    for (int c = 0; c < 3; ++c) {
                        const float g = std::fmax(0.0f, std::fmin(1.0f, sampleGM(c)));
                        const float logGain = gmMeta.gainMapMin[c]
                            + std::pow(g, 1.0f / gmMeta.gamma[c])
                                * (gmMeta.gainMapMax[c] - gmMeta.gainMapMin[c]);
                        const float gained = (std::fmax(px[c], 0.0f) + gmMeta.baseOffset[c])
                                * std::exp2(logGain)
                            - gmMeta.alternateOffset[c];
                        px[c] = std::fmax(gained, 0.0f);
                    }
                }
            }
        });
        // `baseLinear` is already linear Rec. 2020 RGBA.
        Raster hdr;
        hdr.width = w;
        hdr.height = h;
        hdr.channels = 4;
        hdr.samples = Samples::F32;
        hdr.orientation = raster.orientation;
        hdr.encoding.kind = Encoding::Linear;
        hdr.encoding.chromaticities = {0.708f, 0.292f, 0.170f, 0.797f, 0.131f, 0.046f, 0.3127f, 0.3290f};
        hdr.contentHeadroom = std::fmax(1.0f, std::exp2(gmMeta.alternateHdrHeadroom));
        hdr.data.resize(baseLinear.size() * sizeof(float));
        std::memcpy(hdr.data.data(), baseLinear.data(), hdr.data.size());
        return hdr;
    }
    return raster;
}

Raster decodeJPEGReduced(const uint8_t *bytes, size_t length, uint32_t minEdge) {
    Raster raster;
    jpeg_decompress_struct info;
    JPEGError error;
    info.err = jpeg_std_error(&error.manager);
    error.manager.error_exit = jpegExit;
    error.manager.emit_message = jpegQuiet;
    // Nothing with a destructor is created between here and the last libjpeg call.
    if (setjmp(error.jump)) {
        jpeg_destroy_decompress(&info);
        throw Failure(std::string("The JPEG could not be read: ") + error.message);
    }
    jpeg_create_decompress(&info);
    jpeg_mem_src(&info, bytes, static_cast<unsigned long>(length));
    jpeg_save_markers(&info, JPEG_APP0 + 1, 0xFFFF);
    jpeg_save_markers(&info, JPEG_APP0 + 2, 0xFFFF);
    jpeg_read_header(&info, TRUE);
    for (auto *marker = info.marker_list; marker; marker = marker->next) {
        if (marker->marker != JPEG_APP0 + 1 || marker->data_length <= 6
            || std::memcmp(marker->data, "Exif\0\0", 6) != 0)
            continue;
        try {
            ffc_capture capture{};
            raster.orientation = parseExif(marker->data + 6, marker->data_length - 6, capture).orientation;
        } catch (const Failure &) {
        }
        break;
    }
    JOCTET *icc = nullptr;
    unsigned int iccLength = 0;
    if (jpeg_read_icc_profile(&info, &icc, &iccLength) && icc) {
        raster.encoding.kind = Encoding::Profile;
        raster.encoding.icc.assign(icc, icc + iccLength);
        std::free(icc);
    }
    if (info.jpeg_color_space == JCS_CMYK || info.jpeg_color_space == JCS_YCCK) {
        jpeg_destroy_decompress(&info);
        throw Failure("CMYK JPEGs are not supported.");
    }
    // The inverse DCT runs at 1/8, 1/4 or 1/2 scale: only the coefficients the picture needs.
    const uint32_t longEdge = std::max(info.image_width, info.image_height);
    unsigned denominator = 1;
    for (unsigned candidate : {8u, 4u, 2u}) {
        if ((longEdge + candidate - 1) / candidate >= minEdge) {
            denominator = candidate;
            break;
        }
    }
    info.scale_num = 1;
    info.scale_denom = denominator;
    info.dct_method = JDCT_IFAST;
    info.do_fancy_upsampling = FALSE;
    const bool grey = info.jpeg_color_space == JCS_GRAYSCALE;
    info.out_color_space = grey ? JCS_GRAYSCALE : JCS_RGB;
    jpeg_start_decompress(&info);
    raster.width = info.output_width;
    raster.height = info.output_height;
    raster.channels = grey ? 1 : 3;
    raster.samples = Samples::U8;
    const size_t rowBytes = size_t(raster.width) * raster.channels;
    raster.data.resize(rowBytes * raster.height);
    while (info.output_scanline < info.output_height) {
        JSAMPROW row = raster.data.data() + rowBytes * info.output_scanline;
        jpeg_read_scanlines(&info, &row, 1);
    }
    jpeg_finish_decompress(&info);
    jpeg_destroy_decompress(&info);

    // Apply ISO 21496-1 / Ultra HDR secondary gain map when present in MPF JPEG.
    Raster gmRaster;
    ISO21496Metadata gmMeta;
    if (findAndDecodeGainMap(bytes, length, gmRaster, gmMeta) && gmRaster.width > 0 && gmRaster.height > 0) {
        std::vector<float> baseLinear = sceneLinear(raster, false);
        const uint32_t w = raster.width, h = raster.height;
        const uint32_t gw = gmRaster.width, gh = gmRaster.height;
        const int gc = gmRaster.channels;
        parallelRows(h, [&](uint32_t begin, uint32_t end) {
            for (uint32_t y = begin; y < end; ++y) {
                const float fy = (float(y) + 0.5f) * float(gh) / float(h) - 0.5f;
                const int y0 = std::max(0, std::min(int(gh) - 1, int(std::floor(fy))));
                const int y1 = std::min(int(gh) - 1, y0 + 1);
                const float ty = std::fmax(0.0f, std::fmin(1.0f, fy - float(y0)));
                for (uint32_t x = 0; x < w; ++x) {
                    const float fx = (float(x) + 0.5f) * float(gw) / float(w) - 0.5f;
                    const int x0 = std::max(0, std::min(int(gw) - 1, int(std::floor(fx))));
                    const int x1 = std::min(int(gw) - 1, x0 + 1);
                    const float tx = std::fmax(0.0f, std::fmin(1.0f, fx - float(x0)));
                    auto sampleGM = [&](int ch) -> float {
                        const int c = std::min(ch, gc - 1);
                        const float v00 = gmRaster.data[(size_t(y0) * gw + x0) * gc + c] / 255.0f;
                        const float v10 = gmRaster.data[(size_t(y0) * gw + x1) * gc + c] / 255.0f;
                        const float v01 = gmRaster.data[(size_t(y1) * gw + x0) * gc + c] / 255.0f;
                        const float v11 = gmRaster.data[(size_t(y1) * gw + x1) * gc + c] / 255.0f;
                        const float a = v00 + (v10 - v00) * tx;
                        const float b = v01 + (v11 - v01) * tx;
                        return a + (b - a) * ty;
                    };
                    float *px = &baseLinear[(size_t(y) * w + x) * 4];
                    for (int c = 0; c < 3; ++c) {
                        const float g = std::fmax(0.0f, std::fmin(1.0f, sampleGM(c)));
                        const float logGain = gmMeta.gainMapMin[c]
                            + std::pow(g, 1.0f / gmMeta.gamma[c])
                                * (gmMeta.gainMapMax[c] - gmMeta.gainMapMin[c]);
                        const float gained = (std::fmax(px[c], 0.0f) + gmMeta.baseOffset[c])
                                * std::exp2(logGain)
                            - gmMeta.alternateOffset[c];
                        px[c] = std::fmax(gained, 0.0f);
                    }
                }
            }
        });
        // `baseLinear` is already linear Rec. 2020 RGBA.
        Raster hdr;
        hdr.width = w;
        hdr.height = h;
        hdr.channels = 4;
        hdr.samples = Samples::F32;
        hdr.orientation = raster.orientation;
        hdr.encoding.kind = Encoding::Linear;
        hdr.encoding.chromaticities = {0.708f, 0.292f, 0.170f, 0.797f, 0.131f, 0.046f, 0.3127f, 0.3290f};
        hdr.contentHeadroom = std::fmax(1.0f, std::exp2(gmMeta.alternateHdrHeadroom));
        hdr.data.resize(baseLinear.size() * sizeof(float));
        std::memcpy(hdr.data.data(), baseLinear.data(), hdr.data.size());
        return hdr;
    }
    return raster;
}

} // namespace ffc

#endif
