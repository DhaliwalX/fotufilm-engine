#if canImport(ImageIO)
import CoreGraphics
import Foundation
import ImageIO

/// A camera that is not there, for checking the scan session without one
/// (`FOTUFILM_TETHER_SIMULATOR=1`): a chart of grain and line pairs that blurs as its lens is
/// driven away from focus, magnifies, and has a lens with ends to reach.
final class SimulatedDriver: TetherDriver {
    static let cameraID = "simulated"
    static let cameraName = "Simulated Camera"

    /// The lens's travel in steps from where it starts, and the step at which it is in focus.
    static let travel = -600...600
    static let focused = 37

    let magnifications = 3
    let movesFocusPoint = true
    var focusPoint: (x: Double, y: Double)? { point }
    var view: String { "\(level) at \(point.x),\(point.y)" }

    private let scene = SimulatedDriver.makeScene(width: 1920, height: 1280)
    private var position = 0
    private var level = 0
    private var point = (x: 0.5, y: 0.5)
    private var live = false
    private var taken = 0
    let captures = true

    /// The whole chart as the lens stands, as a camera's JPEG.
    func capture(told: ((TetherCaptureStep) -> Void)?,
                 more: (([TetherPicture]) -> TetherSeries)?) throws -> [TetherPicture] {
        guard live, let scene else {
            throw TetherError(.notReady, "The simulated camera is not showing its live view.")
        }
        level = 0
        told?(.exposing)
        let blur = 1 + Double(abs(position - Self.focused)) * 0.06
        guard let soft = Self.draw(scene, width: max(8, Int(Double(scene.width) / blur)),
                                   height: max(8, Int(Double(scene.height) / blur))),
              let picture = Self.draw(soft, width: scene.width, height: scene.height),
              let jpeg = Self.jpeg(picture) else {
            throw TetherError(.transport, "The simulated camera could not make its picture.")
        }
        taken += 1
        told?(.receiving(picture: 1, fraction: 1))
        return [TetherPicture(name: String(format: "SIM_%04d.JPG", taken), data: jpeg)]
    }

    private static func jpeg(_ picture: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, picture, [
            kCGImageDestinationLossyCompressionQuality: 0.85,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    func start() throws {
        live = true
    }

    func frame() throws -> Data? {
        guard live, let scene else { return nil }
        let width = 960, height = 640
        // The part of the chart shown: all of it, or a part about the focus point.
        let zoom = Double(1 << level)
        let shownWidth = Double(scene.width) / zoom, shownHeight = Double(scene.height) / zoom
        let left = min(max(point.x * Double(scene.width) - shownWidth / 2, 0), Double(scene.width) - shownWidth)
        let top = min(max(point.y * Double(scene.height) - shownHeight / 2, 0), Double(scene.height) - shownHeight)
        guard let shown = scene.cropping(to: CGRect(x: left, y: top, width: shownWidth, height: shownHeight)
            .integral) else { return nil }
        // Out of focus, the chart is drawn small and enlarged again: the further, the smaller.
        let blur = 1 + Double(abs(position - Self.focused)) * 0.06 * zoom
        guard let soft = Self.draw(shown, width: max(8, Int(Double(width) / blur)),
                                   height: max(8, Int(Double(height) / blur))),
              let picture = Self.draw(soft, width: width, height: height) else { return nil }
        return Self.jpeg(picture)
    }

    func focus(steps: Int) throws -> Bool {
        let wanted = position + steps
        position = min(max(wanted, Self.travel.lowerBound), Self.travel.upperBound)
        return position != wanted
    }

    func setMagnification(_ level: Int) throws {
        guard (0...magnifications).contains(level) else {
            throw TetherError(.unsupported, "The simulated camera has no such magnification.")
        }
        self.level = level
    }

    func setFocusPoint(x: Double, y: Double) throws {
        point = (min(max(x, 0), 1), min(max(y, 0), 1))
    }

    func stop() {
        live = false
    }

    private static func draw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Film grain over a grey ground, with blocks of line pairs from coarse to fine.
    private static func makeScene(width: Int, height: Int) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        var seed: UInt32 = 0x2545_F491
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                var value = 118 + Int(seed >> 26) - 32
                // Five blocks across the middle, their lines 32, 16, 8, 4 and 2 pixels wide.
                let block = x * 5 / width
                let inBand = abs(y - height / 2) < height / 5
                let inBlock = abs(x - (block * 2 + 1) * width / 10) < width / 14
                if inBand, inBlock {
                    value = (x >> (5 - block)) & 1 == 0 ? 28 : 226
                }
                pixels[y * width + x] = UInt8(min(max(value, 0), 255))
            }
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
        }
    }
}
#endif
