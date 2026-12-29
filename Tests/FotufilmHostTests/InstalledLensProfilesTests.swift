import Foundation
import XCTest
@testable import FotufilmCore
@testable import FotufilmEditModel
@testable import FotufilmHost

/// The lens profiles the desktop app comes with, and those imported beside them.
final class InstalledLensProfilesTests: XCTestCase {
    private static let shipped = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("shared/LensProfiles/lensfun.json")
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func lens(_ model: String, k1: Float, source: String? = nil) -> LensProfile {
        LensProfile(maker: "Test", model: model, calibrations: [5.6, 8].map {
            LensCalibration(focalLength: 50, aperture: $0, distortion: .poly3(k1: k1))
        }, source: source)
    }

    private func write(_ name: String, _ profiles: [LensProfile]) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try LensCatalogue(profiles: profiles).encoded().write(to: url)
        return url
    }

    /// Those that came with the app are there with nothing imported. An import adds to them and
    /// replaces the one of the same lens; removing it leaves them as they were.
    func testImportedProfilesStandBesideTheBundledOnes() throws {
        let bundled = try write("bundled.json", [lens("50mm f/2", k1: 0.01), lens("35mm f/2", k1: 0.02)])
        let imported = folder.appendingPathComponent("imported.json")
        let installed = InstalledLensProfiles(bundled: bundled, imported: imported)
        func names() -> [String] { installed.current().catalogue.profiles.map(\.model) }
        XCTAssertEqual(names(), ["50mm f/2", "35mm f/2"])

        _ = try write("imported.json", [lens("50mm f/2", k1: 0.05), lens("85mm f/2", k1: 0.03)])
        XCTAssertEqual(names(), ["50mm f/2", "85mm f/2", "35mm f/2"])
        let matched = installed.current().catalogue.match(LensShot(lensModel: "Test 50mm f/2"))
        XCTAssertEqual(matched?.calibrations.first?.distortion, .poly3(k1: 0.05))
        let listing = installed.listing()
        XCTAssertEqual(listing.map { $0["bundled"] as? Bool }, [nil, nil, true])
        XCTAssertEqual(listing[0]["id"] as? String, "Test|50mm f/2|1.0")
        XCTAssertEqual(listing[0]["calibrations"] as? [[String: Double]],
                       [["focalLength": 50, "aperture": 5.6], ["focalLength": 50, "aperture": 8]])

        try FileManager.default.removeItem(at: imported)
        XCTAssertEqual(names(), ["50mm f/2", "35mm f/2"])
        XCTAssertTrue(InstalledLensProfiles(bundled: nil, imported: imported).listing().isEmpty)
    }

    /// A Lensfun catalogue converted before its radius was right is passed over for the app's own
    /// profiles, by id and by match, and a later conversion is not.
    func testAnEarlyLensfunConversionDoesNotReplaceABundledProfile() throws {
        let installed = InstalledLensProfiles(
            bundled: try write("bundled.json", [lens("50mm f/2", k1: 0.01)]),
            imported: try write("imported.json", [
                lens("50mm f/2", k1: 0.05, source: "lensfun/test.xml"),
                lens("f/2 50mm", k1: 0.05, source: "lensfun/test.xml"),
            ]))
        let profiles = installed.current().catalogue.profiles
        XCTAssertEqual(profiles.map(\.model), ["50mm f/2", "f/2 50mm"])
        XCTAssertEqual(profiles[0].calibrations[0].distortion, .poly3(k1: 0.01))
        let matched = installed.current().match(LensShot(lensModel: "Test f/2 50mm"))
        XCTAssertEqual(matched?.id, profiles[0].id)
        XCTAssertEqual(installed.listing().map { $0["inPlaceOfImport"] as? Bool }, [true, nil])

        let later = InstalledLensProfiles(
            bundled: folder.appendingPathComponent("bundled.json"),
            imported: try write("later.json", [
                lens("50mm f/2", k1: 0.02, source: "Lensfun database, test.xml")]))
        XCTAssertEqual(later.current().catalogue.profiles.map { $0.calibrations[0].distortion },
                       [.poly3(k1: 0.02)])
        for profile in try LensCatalogue.load(from: Data(contentsOf: Self.shipped)).profiles {
            XCTAssertFalse(InstalledLensProfiles.isEarlyConversion(profile))
        }
    }

    /// Every profile that ships can be corrected with, over the settings it was measured at.
    func testEveryShippedProfileCorrects() throws {
        let profiles = try LensCatalogue.load(from: Data(contentsOf: Self.shipped)).profiles
        XCTAssertGreaterThan(profiles.count, 1500)
        XCTAssertEqual(Set(profiles.map(\.id)).count, profiles.count)
        for profile in profiles {
            XCTAssertNoThrow(try WebLensCatalogueRequest.validated(profile), profile.id)
        }
    }

    /// A lens measured on two frames is matched on the photograph's own.
    func testANikon60mmMatchesTheProfileOfItsCamerasFrame() throws {
        let installed = InstalledLensProfiles(bundled: Self.shipped, imported: nil).current()
        func crop(_ shot: Float?) -> Float? {
            installed.match(LensShot(lensModel: "AF-S Micro Nikkor 60mm f/2.8G ED", lensMaker: "Nikon",
                                     focalLength: 60, aperture: 8, cropFactor: shot))?.cropFactor
        }
        XCTAssertEqual(crop(1), 1)
        XCTAssertEqual(crop(1.5), 1.523)
        XCTAssertEqual(crop(nil), 1)
    }

    /// Lensfun measures distortion in half heights and the app in half diagonals: the shipped file
    /// bends a line as Lensfun does (0.3.4, 6000 by 4000), but for the size of the picture.
    func testAShippedProfileBendsAsLensfunDoes() throws {
        let profiles = try LensCatalogue.load(from: Data(contentsOf: Self.shipped)).profiles
        let lens = try XCTUnwrap(profiles.first {
            $0.model == "Olympus M.Zuiko Digital ED 14-42mm f/3.5-5.6" })
        let bend = lens.correction(focalLength: 14, aperture: nil).distortion
        let lensfun: [(Float, Float)] = [(0.2, 0.2140), (0.4, 0.4175), (0.6, 0.5999), (0.8, 0.7507)]
        let size = try XCTUnwrap(stride(from: Float(0.9), to: 1.2, by: 0.0005).min { a, b in
            func miss(_ size: Float) -> Float {
                lensfun.map { abs(bend.sourceRadius($0.0 * size) - $0.1) }.max()!
            }
            return miss(a) < miss(b)
        })
        for (radius, read) in lensfun {
            XCTAssertEqual(bend.sourceRadius(radius * size), read, accuracy: 0.0005)
        }
    }
}
