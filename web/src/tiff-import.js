import { assetUrl } from "./engine.js";
import { LinearImage } from "./linear-image.js";
import { decodeImageWorker } from "./image-worker.js";
import { attachLinearPreview } from "./linear-preview.js";
import { readPhotoMetadata } from "./photo-metadata.js";

export function isTIFF(header) {
  return (
    header.length >= 4 &&
    ((header[0] === 73 &&
      header[1] === 73 &&
      (header[2] === 42 || header[2] === 43) &&
      header[3] === 0) ||
      (header[0] === 77 &&
        header[1] === 77 &&
        header[2] === 0 &&
        (header[3] === 42 || header[3] === 43)))
  );
}
// The TIFF's pixels: `{pixels, width, height, bitDepth}`, interleaved linear Rec. 2020 RGBA.
export function decodeTIFF(file, options = {}) {
  return decodeImageWorker(
    file,
    () =>
      new Worker(new URL("./tiff-import-worker.js", import.meta.url), {
        type: "module",
      }),
    {
      ...options,
      label: "TIFF",
      message: {
        decoderURL: assetUrl("tiff/decoder.mjs"),
        linearSamples: !!options.linearSamples,
      },
    },
  );
}
function readAscii(bytes, offset, length) {
  if (offset < 0 || length <= 0 || offset >= bytes.byteLength) return "";
  const end = Math.min(bytes.byteLength, offset + Math.min(length, 256));
  let out = "";
  for (let i = offset; i < end; i++) {
    const c = bytes[i];
    if (c === 0) break;
    if (c >= 32 && c < 127) out += String.fromCharCode(c);
  }
  return out;
}

function readIccDescription(bytes, offset, length) {
  if (offset < 0 || length < 132 || offset + 132 > bytes.byteLength) return "";
  const view = new DataView(bytes.buffer, bytes.byteOffset + offset, Math.min(length, bytes.byteLength - offset));
  const tagCount = Math.min(view.getUint32(128, false), 64);
  for (let i = 0; i < tagCount; i++) {
    const pos = 132 + i * 12;
    if (pos + 12 > view.byteLength) break;
    // "desc" = 0x64657363
    if (view.getUint32(pos, false) === 0x64657363) {
      const tOff = view.getUint32(pos + 4, false);
      const tSize = view.getUint32(pos + 8, false);
      if (tOff + 12 >= view.byteLength) return "";
      const type = view.getUint32(tOff, false);
      // ICC v2 'desc' (0x64657363) starts ASCII at +12; v4 'mluc' (0x6d6c7563) holds UTF-16BE.
      if (type === 0x64657363) {
        return readAscii(bytes, offset + tOff + 12, Math.min(tSize - 12, 128));
      }
      if (type === 0x6d6c7563 && tOff + 28 <= view.byteLength) {
        const strLen = view.getUint32(tOff + 20, false);
        const strOff = view.getUint32(tOff + 24, false);
        let s = "";
        const lim = Math.min(view.byteLength, tOff + strOff + Math.min(strLen, 128));
        for (let p = tOff + strOff; p + 1 < lim; p += 2) {
          const ch = view.getUint16(p, false);
          if (ch >= 32 && ch < 127) s += String.fromCharCode(ch);
        }
        return s;
      }
    }
  }
  return "";
}

function isMisleadingLinearScanner(bitDepth, isFloat, software, imageDescription, iccDesc) {
  if (isFloat || bitDepth < 16) return false;
  if (/silverfast/i.test(software) && /^SF(?:_T|profT)/i.test(iccDesc)) return true;
  if (imageDescription.startsWith("RAW-WB:")) return true;
  return false;
}

// Removes TIFF tag 34675 (ICCProfile) from IFD0 in a copy of `buffer` while keeping all other
// tags sorted and all file offsets intact, so linear HDR scanner TIFFs with misleading gamma ICC
// profiles (SilverFast HDR48 SF_T / ColorPerfect MakeTiff) decode as true linear samples.
export function stripTiffIccProfile(buffer) {
  const src = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  if (src.byteLength < 8) return src;
  const bytes = src.slice();
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const le = bytes[0] === 73 && bytes[1] === 73;
  const be = bytes[0] === 77 && bytes[1] === 77;
  if (!le && !be) return src;
  const magic = view.getUint16(2, le);
  const big = magic === 43;
  if (magic !== 42 && !big) return src;
  const readU64 = (off) => {
    const lo = view.getUint32(off, le);
    const hi = view.getUint32(off + 4, le);
    return le ? hi * 4294967296 + lo : lo * 4294967296 + hi;
  };
  const ifd = big ? (bytes.byteLength >= 16 ? readU64(8) : 0) : view.getUint32(4, le);
  const countBytes = big ? 8 : 2;
  const entrySize = big ? 20 : 12;
  const nextIfdBytes = big ? 8 : 4;
  if (ifd < 0 || ifd + countBytes > bytes.byteLength) return src;
  const count = big ? readU64(ifd) : view.getUint16(ifd, le);
  const firstEntry = ifd + countBytes;
  const ifdEnd = firstEntry + count * entrySize + nextIfdBytes;
  if (ifdEnd > bytes.byteLength) return src;
  for (let i = 0; i < count; i++) {
    const pos = firstEntry + i * entrySize;
    if (view.getUint16(pos, le) === 34675) {
      bytes.copyWithin(pos, pos + entrySize, ifdEnd);
      bytes.fill(0, ifdEnd - entrySize, ifdEnd);
      const nextCount = count - 1;
      if (big) {
        view.setUint32(ifd, le ? nextCount >>> 0 : Math.floor(nextCount / 4294967296), le);
        view.setUint32(ifd + 4, le ? Math.floor(nextCount / 4294967296) : nextCount >>> 0, le);
      } else {
        view.setUint16(ifd, nextCount, le);
      }
      return bytes;
    }
  }
  return src;
}

// Inspects a TIFF file's first IFD for bit depth, floating-point sample format, embedded ICC
// profile, and misleading linear-HDR scanner signatures (SilverFast SF_T/SFprofT, MakeTiff)
// without decoding pixel strips. Supports Classic TIFF (42) and BigTIFF (43), II and MM.
export function inspectTiffEncoding(buffer, baseOffset = 0) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  const fallback = {
    bitDepth: 16,
    isFloat: false,
    hasICC: false,
    misleadingLinearHDR: false,
    untagged: false,
  };
  if (bytes.byteLength < 8) return fallback;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const le = bytes[0] === 73 && bytes[1] === 73;
  const be = bytes[0] === 77 && bytes[1] === 77;
  if (!le && !be) return fallback;
  const magic = view.getUint16(2, le);
  const big = magic === 43;
  if (magic !== 42 && !big) return fallback;
  const readU64 = (off) => {
    const lo = view.getUint32(off, le);
    const hi = view.getUint32(off + 4, le);
    return le ? hi * 4294967296 + lo : lo * 4294967296 + hi;
  };
  const ifdOffset = big ? (bytes.byteLength >= 16 ? readU64(8) : 0) : view.getUint32(4, le);
  const relIfd = ifdOffset - baseOffset;
  if (relIfd < 0 || relIfd + (big ? 8 : 2) > bytes.byteLength) {
    return { ...fallback, neededOffset: ifdOffset };
  }
  const count = big ? readU64(relIfd) : view.getUint16(relIfd, le);
  const entrySize = big ? 20 : 12;
  const firstEntry = relIfd + (big ? 8 : 2);
  const inlineBytes = big ? 8 : 4;
  let bitDepth = 8;
  let isFloat = false;
  let hasICC = false;
  let software = "";
  let imageDescription = "";
  let iccDesc = "";
  const maxEntries = Math.min(count, 256);
  for (let i = 0; i < maxEntries; i++) {
    const pos = firstEntry + i * entrySize;
    if (pos + entrySize > bytes.byteLength) break;
    const tag = view.getUint16(pos, le);
    const type = view.getUint16(pos + 2, le);
    const num = big ? readU64(pos + 4) : view.getUint32(pos + 4, le);
    const valOff = pos + (big ? 12 : 8);
    if (tag === 34675 && num > 0) {
      hasICC = true;
      const ptr = (big ? readU64(valOff) : view.getUint32(valOff, le)) - baseOffset;
      if (ptr >= 0 && ptr < bytes.byteLength) {
        iccDesc = readIccDescription(bytes, ptr, num);
      }
    } else if ((tag === 305 || tag === 270) && type === 2 && num > 0) {
      const ptr = num <= inlineBytes ? valOff : (big ? readU64(valOff) : view.getUint32(valOff, le)) - baseOffset;
      const text = readAscii(bytes, ptr, num);
      if (tag === 305) software = text;
      else imageDescription = text;
    } else if ((tag === 258 || tag === 339) && type === 3 && num >= 1) {
      let firstVal = null;
      if (num * 2 <= inlineBytes) {
        firstVal = view.getUint16(valOff, le);
      } else {
        const ptr = (big ? readU64(valOff) : view.getUint32(valOff, le)) - baseOffset;
        if (ptr >= 0 && ptr + 2 <= bytes.byteLength) {
          firstVal = view.getUint16(ptr, le);
        }
      }
      if (firstVal != null) {
        if (tag === 258 && firstVal > 0) bitDepth = firstVal;
        if (tag === 339 && firstVal === 3) isFloat = true;
      }
    }
  }
  const misleadingLinearHDR = isMisleadingLinearScanner(
    bitDepth,
    isFloat,
    software,
    imageDescription,
    iccDesc,
  );
  return {
    bitDepth,
    isFloat,
    hasICC,
    misleadingLinearHDR,
    untagged: (!hasICC && !isFloat) || misleadingLinearHDR,
  };
}

async function inspectTiffFile(file) {
  const headSize = Math.min(file.size, 262144);
  const headBuf = new Uint8Array(await file.slice(0, headSize).arrayBuffer());
  const first = inspectTiffEncoding(headBuf, 0);
  if (first.neededOffset == null || first.neededOffset >= file.size) return first;
  // IFD0 lies past the first 256 KB (common when TIFF writers append IFD after image strips).
  const start = first.neededOffset;
  const end = Math.min(file.size, start + 65536);
  const tail = new Uint8Array(await file.slice(start, end).arrayBuffer());
  const headView = new DataView(headBuf.buffer, headBuf.byteOffset, headBuf.byteLength);
  const le = headBuf[0] === 73 && headBuf[1] === 73;
  const big = headView.getUint16(2, le) === 43;
  const tv = new DataView(tail.buffer, tail.byteOffset, tail.byteLength);
  const readU64 = (off) => {
    const lo = tv.getUint32(off, le);
    const hi = tv.getUint32(off + 4, le);
    return le ? hi * 4294967296 + lo : lo * 4294967296 + hi;
  };
  if (tail.byteLength < (big ? 8 : 2)) return first;
  const count = big ? readU64(0) : tv.getUint16(0, le);
  const entrySize = big ? 20 : 12;
  const firstEntry = big ? 8 : 2;
  const inlineBytes = big ? 8 : 4;
  let bitDepth = 8;
  let isFloat = false;
  let hasICC = false;
  let software = "";
  let imageDescription = "";
  let iccDesc = "";
  for (let i = 0; i < Math.min(count, 256); i++) {
    const pos = firstEntry + i * entrySize;
    if (pos + entrySize > tail.byteLength) break;
    const tag = tv.getUint16(pos, le);
    const type = tv.getUint16(pos + 2, le);
    const num = big ? readU64(pos + 4) : tv.getUint32(pos + 4, le);
    const valOff = pos + (big ? 12 : 8);
    if (tag === 34675 && num > 0) {
      hasICC = true;
      const absPtr = big ? readU64(valOff) : tv.getUint32(valOff, le);
      const rel = absPtr - start;
      if (rel >= 0 && rel < tail.byteLength) {
        iccDesc = readIccDescription(tail, rel, num);
      } else if (absPtr >= 0 && absPtr < headBuf.byteLength) {
        iccDesc = readIccDescription(headBuf, absPtr, num);
      }
    } else if ((tag === 305 || tag === 270) && type === 2 && num > 0) {
      let text = "";
      if (num <= inlineBytes) {
        text = readAscii(tail, valOff, num);
      } else {
        const absPtr = big ? readU64(valOff) : tv.getUint32(valOff, le);
        const rel = absPtr - start;
        if (rel >= 0 && rel < tail.byteLength) text = readAscii(tail, rel, num);
        else if (absPtr >= 0 && absPtr < headBuf.byteLength) text = readAscii(headBuf, absPtr, num);
      }
      if (tag === 305) software = text;
      else imageDescription = text;
    } else if ((tag === 258 || tag === 339) && type === 3 && num >= 1) {
      let firstVal = null;
      if (num * 2 <= inlineBytes) {
        firstVal = tv.getUint16(valOff, le);
      } else {
        const absPtr = big ? readU64(valOff) : tv.getUint32(valOff, le);
        const rel = absPtr - start;
        if (rel >= 0 && rel + 2 <= tail.byteLength) {
          firstVal = tv.getUint16(rel, le);
        } else if (absPtr >= 0 && absPtr + 2 <= headBuf.byteLength) {
          firstVal = headView.getUint16(absPtr, le);
        }
      }
      if (firstVal != null) {
        if (tag === 258 && firstVal > 0) bitDepth = firstVal;
        if (tag === 339 && firstVal === 3) isFloat = true;
      }
    }
  }
  const misleadingLinearHDR = isMisleadingLinearScanner(
    bitDepth,
    isFloat,
    software,
    imageDescription,
    iccDesc,
  );
  return {
    bitDepth,
    isFloat,
    hasICC,
    misleadingLinearHDR,
    untagged: (!hasICC && !isFloat) || misleadingLinearHDR,
  };
}

export async function importTIFF(file, options = {}) {
  let decodeLinear = !!options.linearSamples;
  let untaggedScan = null;
  let decodeSource = file;
  if (options.linearSamples) {
    const info = await inspectTiffFile(file).catch(() => null);
    if (info?.untagged) {
      // Untagged 8-bit integer scans cannot physically encode linear film densities and always
      // decode as sRGB (γ2.2); untagged 16-bit integer scans (and SilverFast/MakeTiff linear HDR
      // TIFFs carrying misleading gamma ICC profiles) decode as linear initially so Auto-detection
      // or explicit Scan Encoding selection can adjust encoding in-memory.
      decodeLinear = info.bitDepth > 8;
      untaggedScan = { bitDepth: info.bitDepth, decodedAsLinear: decodeLinear };
      if (info.misleadingLinearHDR) {
        const rawBytes = new Uint8Array(await file.arrayBuffer());
        const stripped = stripTiffIccProfile(rawBytes);
        decodeSource = new Blob([stripped], { type: file.type || "image/tiff" });
      }
    }
  }
  const decoded = await decodeTIFF(decodeSource, { ...options, linearSamples: decodeLinear });
  const image = new LinearImage(decoded);
  image.deep = { format: "TIFF", bitDepth: decoded.bitDepth };
  if (untaggedScan) {
    untaggedScan.bitDepth = decoded.bitDepth || untaggedScan.bitDepth;
    image.untaggedScan = untaggedScan;
  }
  image.lensMetadata = await readPhotoMetadata(file, options);
  return attachLinearPreview(image, options);
}
