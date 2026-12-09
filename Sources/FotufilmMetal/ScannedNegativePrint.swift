#if canImport(Metal)
import Foundation
#if canImport(FotufilmCore)
import FotufilmCore
#endif

extension HalideMetalFilmRenderer {
    /// Prints a scanned negative a band at a time. `readScan` fills rows of linear scan RGBA,
    /// which the kernels read as the film's record densities by the border calibration
    /// (`FotufilmEngine.Options.scanReading`) and print, so neither the densities nor the print
    /// is ever held whole. Samples too dark to be film, commonly the holder, print white, and
    /// brighter than its clear base black.
    @discardableResult
    public func printScan(
        width: Int, height: Int, stock: FilmStock,
        options: FotufilmEngine.Options, calibration: ApproximateNegativeScan,
        shouldContinue: (() -> Bool)? = nil,
        readScan: (_ rows: Range<Int>, _ into: UnsafeMutableBufferPointer<Float>) -> Void,
        writeRows: (_ rows: Range<Int>, _ from: UnsafeBufferPointer<Float>) -> Void
    ) -> Bool {
        var options = options
        options.stage = .print
        // Exposure and development already happened to the scanned film.
        var film = stock
        film.layeredTransport = nil
        if calibration.needsDenoise {
            let halo = NegativeScanDenoise.haloRadius(
                fullWidth: width, fullHeight: height,
                size: calibration.denoiseSize,
                chroma: calibration.chromaDenoise, luma: calibration.lumaDenoise,
                isMonochrome: film.isMonochrome)
            options.scanReading = nil
            // Sparse lock-protected bare-light row mask (only populated for rows containing bare light)
            // so 48 MP iPhone exports use ~60-100 MB banded scratch RAM instead of 2.5 GB full-frame!
            let bareLock = NSLock()
            var bareRows: [Int: [UInt8]] = [:]
            return developStreaming(
                width: width, height: height, stock: film, options: options,
                shouldContinue: shouldContinue,
                readRows: { rows, into in
                    let srcY0 = max(0, rows.lowerBound - halo)
                    let srcY1 = min(height, rows.upperBound + halo)
                    let bandH = srcY1 - srcY0
                    var scanBand = [Float](repeating: 0, count: width * bandH * 4)
                    scanBand.withUnsafeMutableBufferPointer { readScan(srcY0..<srcY1, $0) }
                    var localBare: [Int: [UInt8]] = [:]
                    scanBand.withUnsafeBufferPointer { src in
                        NegativeScanDenoise.filterScanBandToGrossDensities(
                            rgba: src, width: width, bandHeight: bandH,
                            fullWidth: width, fullHeight: height,
                            cropRows: (rows.lowerBound - srcY0)..<(rows.upperBound - srcY0),
                            stock: film, calibration: calibration,
                            into: into,
                            bareLightRow: { localY, x in
                                let absY = rows.lowerBound + localY
                                if localBare[absY] == nil {
                                    localBare[absY] = [UInt8](repeating: 0, count: width)
                                }
                                localBare[absY]![x] = 1
                            })
                    }
                    if !localBare.isEmpty {
                        bareLock.lock()
                        for (absY, mask) in localBare { bareRows[absY] = mask }
                        bareLock.unlock()
                    }
                },
                writeRows: { rows, from in
                    bareLock.lock()
                    let hasBare = rows.contains { bareRows[$0] != nil }
                    let matching: [(Int, [UInt8])] = hasBare
                        ? rows.compactMap { y in bareRows[y].map { (y - rows.lowerBound, $0) } }
                        : []
                    bareLock.unlock()
                    if !matching.isEmpty {
                        var out = Array(from)
                        for (localY, mask) in matching {
                            let localStart = localY * width
                            for x in 0..<width where mask[x] != 0 {
                                let off = (localStart + x) * 4
                                out[off] = 0; out[off + 1] = 0; out[off + 2] = 0; out[off + 3] = 1
                            }
                        }
                        out.withUnsafeBufferPointer { writeRows(rows, $0) }
                    } else {
                        writeRows(rows, from)
                    }
                })
        }
        options.scanReading = calibration
        return developStreaming(width: width, height: height, stock: film, options: options,
                                shouldContinue: shouldContinue, readRows: readScan,
                                writeRows: writeRows)
    }
}
#endif
