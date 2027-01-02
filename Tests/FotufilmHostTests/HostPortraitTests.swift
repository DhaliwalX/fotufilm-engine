import FotufilmCore
import XCTest
@testable import FotufilmHost

/// Answers a near square in the middle of a far wall, for any picture.
private final class SquareReader: HostDepthReader {
    var asked: [Bool] = [], efforts: [HostDepthEffort] = []
    func pictureSize(tall: Bool, effort: HostDepthEffort) -> (width: Int, height: Int) { tall ? (48, 64) : (64, 48) }
    func distances(_ planes: [Float], tall: Bool, effort: HostDepthEffort) throws -> [Float] {
        asked.append(tall)
        efforts.append(effort)
        let (w, h) = pictureSize(tall: tall, effort: effort)
        XCTAssertEqual(planes.count, w * h * 3)
        return (0..<(w * h)).map { i in
            abs(i % w - w / 2) < w / 6 && abs(i / w - h / 2) < h / 6 ? 2 : 12
        }
    }
}

private struct FakeRunner: HostDepthRunner {
    let reader = SquareReader()
    func open(_ url: URL, neural: Bool) throws -> HostDepthReader { reader }
    func unpack(_ archive: URL, into folder: URL) throws {
        try FileManager.default.copyItem(at: archive, to: folder.appendingPathComponent("extra.model"))
    }
}

final class HostPortraitTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("portrait-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bundled"), withIntermediateDirectories: true)
        try Data("model".utf8).write(to: folder.appendingPathComponent("bundled/own.model"))
        try Data("another model".utf8).write(to: folder.appendingPathComponent("extra.archive"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func models(sha256: String? = nil, runner: FakeRunner = FakeRunner()) throws -> HostDepthModels {
        let archive = folder.appendingPathComponent("extra.archive")
        let digest = try XCTUnwrap(HostPlatform.current.fileDigest), published = try sha256 ?? digest.sha256(of: archive)
        let catalogue: [String: Any] = ["models": [
            ["id": "own", "name": "Own", "file": "own.model", "efforts": ["fine", "fast"]],
            ["id": "side", "name": "Side", "file": "own.model", "focalOverLongerSide": true],
            ["id": "extra", "name": "Extra", "file": "extra.model",
             "download": ["url": archive.absoluteString, "bytes": 13,
                          "sha256": published] as [String: Any]],
            ["id": "later", "name": "Later", "file": "later.model"],
        ]]
        return try HostDepthModels(catalogue: JSONSerialization.data(withJSONObject: catalogue),
                                   bundled: [folder.appendingPathComponent("bundled")],
                                   installed: folder.appendingPathComponent("installed"), runner: runner, digest: digest)
    }

    private func settled(_ models: HostDepthModels, _ id: String) -> [String: Any] {
        for _ in 0..<500 {
            let answer = models.status().first { $0["id"] as? String == id }!
            if !["downloading", "installing"].contains(answer["state"] as? String) { return answer }
            usleep(10_000)
        }
        return [:]
    }

    func testDepthModelDownloadsOnlyWhenPicked() throws {
        let models = try models()
        XCTAssertEqual(models.model(nil)?.id, "own")
        XCTAssertEqual(models.model("gone")?.id, "own")
        XCTAssertEqual(models.model("later")?.id, "own", "one that is only listed gives way")
        XCTAssertEqual(models.status().map { $0["state"] as? String }, ["ready", "ready", "absent", "unavailable"])
        XCTAssertThrowsError(try models.install("later"))
        XCTAssertThrowsError(try models.reader(models.model("extra")!))
        try models.install("extra")
        XCTAssertEqual(settled(models, "extra")["state"] as? String, "ready")
        XCTAssertNoThrow(try models.reader(models.model("extra")!))
        try models.remove("extra")
        XCTAssertEqual(models.status()[2]["state"] as? String, "absent")
        try models.remove("own")
        XCTAssertEqual(models.status()[0]["state"] as? String, "ready")
    }

    func testDamagedDownloadIsNotKept() throws {
        let models = try models(sha256: String(repeating: "0", count: 64))
        try models.install("extra")
        let answer = settled(models, "extra")
        XCTAssertEqual(answer["state"] as? String, "failed")
        XCTAssertNotNil(answer["message"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("installed/extra.model").path))
    }

    func testShippedCatalogueDownloadsItsModel() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let models = try HostDepthModels(
            catalogue: Data(contentsOf: root.appendingPathComponent("film-engine/depth-models.json")),
            bundled: [], installed: folder, runner: FakeRunner(), digest: nil)
        XCTAssertEqual(models.models.map(\.id), ["da3", "fotudepth"])
        XCTAssertEqual(models.model(nil)?.id, "da3")
        XCTAssertEqual(models.model("fotudepth")?.id, "da3")
        XCTAssertEqual(models.status().map { $0["state"] as? String }, ["absent", "unavailable"])
    }

    func testFocalLengthFromASensorThatStatesNoEquivalent() {
        var capture = HostCaptureSummary()
        capture.focalLength = 50
        XCTAssertNil(capture.equivalent35(nil))
        let sensor = SensorFrame(longSideMM: 23.5, shortSideMM: 15.7, derivation: .focalPlane)
        XCTAssertEqual(try XCTUnwrap(capture.equivalent35(sensor)), 76.5, accuracy: 0.3)
        capture.focalLength35 = 75
        XCTAssertEqual(capture.equivalent35(sensor), 75)
    }

    #if FOTUFILM_VOGEL_ENABLED
    private func withService(_ width: Int = 480, _ height: Int = 360,
                             _ body: (HostService, Int, SquareReader) throws -> Void) throws {
        let portraits = HostPortraits.shared, runner = FakeRunner()
        try XCTSkipIf(portraits.lenses.isEmpty || VogelDeveloper.locateShaderDirectory() == nil, "No Vogel shaders here.")
        let kept = portraits.models
        portraits.models = try models(runner: runner)
        defer { portraits.models = kept; portraits.trim(all: true) }
        let engine = try HostEngine(), (w, h) = (width, height)
        var rgba = [Float](repeating: 1, count: w * h * 4)
        // Fine stripes everywhere, so what is blurred loses contrast.
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { rgba[(y * w + x) * 4 + c] = x / 2 % 2 == 0 ? 0.05 : 0.6 } } }
        let image = HostImage(rgba: rgba, width: w, height: h, contentHeadroom: 1)
        try body(engine.service, engine.service.register(image), runner.reader)
    }

    private func call(_ service: HostService, _ method: String, _ body: [String: Any]) throws -> (json: [String: Any], payload: [UInt8]) {
        let answer = try service.call(method, params: JSONSerialization.data(withJSONObject: body), payload: nil)
        return (try XCTUnwrap(JSONSerialization.jsonObject(with: answer.json) as? [String: Any]), answer.payload)
    }

    private func request(_ handle: Int, _ edit: [String: Any], _ more: [String: Any] = [:]) -> [String: Any] {
        ["handle": handle, "pixels": "rgba8", "original": false, "profileRequest": ["controls": [:] as [String: Any]], "edit": edit]
            .merging(more) { $1 }
    }

    /// Mean step between neighbours in a window of the picture.
    private func detail(_ pixels: [UInt8], _ width: Int, x: Range<Int>, y: Range<Int>) -> Double {
        var sum = 0.0
        for row in y { for column in x { sum += abs(Double(pixels[(row * width + column) * 4 + 1]) - Double(pixels[(row * width + column + 1) * 4 + 1])) } }
        return sum / Double(x.count * y.count)
    }

    /// The model is shown 4:3 or 3:4 whatever the photograph's shape, and distances allow for that.
    func testDistancesOfEveryShapeOfPhotograph() throws {
        for (width, height) in [(480, 360), (360, 480), (400, 400), (480, 270), (270, 480)] {
            try withService(width, height) { service, handle, _ in
                let answer = try call(service, "render", request(handle, ["portrait": ["enabled": true, "focus": [0.5, 0.5]]]))
                let (w, h) = (Double(width), Double(height)), focal = 26 / 43.2666 * (w * w + h * h).squareRoot()
                // Square pixels in the 4:3 picture keep the photograph's mean focal length.
                let mean = height > width ? focal / (w * h * 0.75).squareRoot() : focal / (w * h / 0.75).squareRoot()
                let metres = try XCTUnwrap((answer.json["portrait"] as? [String: Any])?["metres"] as? Double)
                XCTAssertEqual(metres, 2 * mean, accuracy: 0.02, "\(width) x \(height)")
            }
        }
    }

    func testEdgesAreUsuallyHalfway() {
        var portrait = SceneGeometry.Portrait()
        XCTAssertEqual(portrait.edgeRefinement, 0)
        for (edges, wanted) in [(0, -1), (0.5, 0), (1, 1), (7, 1)] as [(Double, Float)] {
            portrait.edges = edges
            XCTAssertEqual(portrait.edgeRefinement, wanted)
        }
    }

    func testDistancesOverTheLongerSide() throws {
        try withService(360, 480) { service, handle, _ in
            var metres: [Double] = []
            for model in ["own", "side"] {
                let answer = try call(service, "render", request(handle, ["portrait": ["enabled": true, "focus": [0.5, 0.5], "model": model]]))
                metres.append(try XCTUnwrap((answer.json["portrait"] as? [String: Any])?["metres"] as? Double))
            }
            XCTAssertEqual(metres[1] / metres[0], 0.75, accuracy: 0.01)
        }
    }

    func testEffortIsTheModelsDefaultUntilOneIsPicked() throws {
        XCTAssertEqual(try models().status()[0]["efforts"] as? [String], ["fine", "fast"])
        XCTAssertNil(try models().status()[2]["efforts"])
        XCTAssertEqual(try models().model("extra")?.effort(.fast), .fine)
        try withService { service, handle, reader in
            for effort in [nil, "fast", "fine", "fast"] {
                var portrait: [String: Any] = ["enabled": true, "focus": [0.5, 0.5]]
                portrait["effort"] = effort
                _ = try call(service, "render", request(handle, ["portrait": portrait]))
            }
            XCTAssertEqual(reader.efforts, [.fine, .fine, .fine, .fine, .fine, .fast],
                           "Each is read once and kept, fine with four closer looks.")
        }
    }

    func testExportsSayWhenTheyRenderTheLensBlur() throws {
        try withService { service, handle, _ in
            func exported(_ method: String, _ body: [String: Any]) throws -> [String?] {
                var heard: [String?] = []
                let here = Thread.current
                _ = try service.call(method, params: JSONSerialization.data(withJSONObject: body), payload: nil) {
                    XCTAssertEqual(Thread.current, here)
                    heard.append($0["lensBlur"] as? String)
                }
                return heard
            }
            func still(_ enabled: Bool, aperture: Double = 2, maxEdge: Int? = nil) -> [String: Any] {
                var body = request(handle, ["portrait": ["enabled": enabled, "focus": [0.5, 0.5], "aperture": aperture]],
                                   ["type": "image/png", "path": folder.appendingPathComponent("\(UUID()).png").path])
                body["maxEdge"] = maxEdge
                return body
            }
            XCTAssertEqual(try exported("export", still(false)), [])
            XCTAssertEqual(try exported("export", still(true)), ["plain", ""])
            _ = try call(service, "render", request(handle, ["portrait": ["enabled": true, "focus": [0.5, 0.5]]], ["maxEdge": 240]))
            XCTAssertEqual(try exported("export", still(true, aperture: 2.8)), ["detail", ""])
            XCTAssertEqual(try exported("export", still(true, aperture: 2.8, maxEdge: 200)), ["smooth", ""])
            let batch = try exported("exportBatch", [
                "directory": folder.path, "type": "image/png",
                "items": [still(true, aperture: 4).merging(["name": "a", "filename": "a.png"]) { $1 }],
            ])
            XCTAssertTrue(batch.allSatisfy { $0 == nil || $0 == "detail" })
        }
    }

    func testPortraitBlursWhatIsOutOfFocusAheadOfTheFilm() throws {
        try withService { service, handle, _ in
            func shot(_ focus: [Double], _ more: [String: Any] = [:]) throws -> (json: [String: Any], payload: [UInt8]) {
                try call(service, "render", request(handle, ["portrait": ["enabled": true, "lens": "planar-50-1.4", "focus": focus]], more))
            }
            let plain = try call(service, "render", request(handle, ["portrait": ["enabled": false]]))
            XCTAssertNil(plain.json["portrait"])
            let near = try shot([0.5, 0.5]), far = try shot([0.1, 0.1])
            let middle = (x: 220..<260, y: 160..<200), wall = (x: 40..<80, y: 40..<80)
            XCTAssertGreaterThan(detail(near.payload, 480, x: middle.x, y: middle.y), 3 * detail(near.payload, 480, x: wall.x, y: wall.y))
            XCTAssertGreaterThan(detail(far.payload, 480, x: wall.x, y: wall.y), 3 * detail(far.payload, 480, x: middle.x, y: middle.y))
            let report = try XCTUnwrap(near.json["portrait"] as? [String: Any])
            XCTAssertEqual(report["found"] as? Bool, false)
            XCTAssertEqual(report["focalLengthStated"] as? Bool, false)
            let distance = try XCTUnwrap(report["metres"] as? Double), other = try XCTUnwrap((far.json["portrait"] as? [String: Any])?["metres"] as? Double)
            XCTAssertEqual(other / distance, 6, accuracy: 0.2)

            let depth = try shot([0.5, 0.5], ["portraitDepth": true])
            XCTAssertEqual(depth.json["width"] as? Int, 480)
            XCTAssertGreaterThan(depth.payload[(180 * 480 + 240) * 4 + 1], depth.payload[(40 * 480 + 40) * 4 + 1])
            let coloured = try shot([0.5, 0.5], ["portraitDepth": true, "portraitDepthColors": "ocean"])
            let wallAt = (40 * 480 + 40) * 4
            XCTAssertEqual(Int(depth.payload[wallAt]), Int(depth.payload[wallAt + 2]), accuracy: 2, "gray")
            XCTAssertGreaterThan(coloured.payload[wallAt + 2], coloured.payload[wallAt + 1], "violet far away")
        }
    }

    func testFocusIsKeptOnThePhotographUnderAnyFraming() throws {
        try withService { service, handle, reader in
            let crop = [[0.5, 0.5], [1, 0.5], [1, 1], [0.5, 1]]
            let cropped = try call(service, "portraitPoint", ["point": [0.5, 0.5], "render": request(handle, ["crop": crop])])
            XCTAssertEqual(cropped.json["point"] as? [Double], [0.75, 0.75])
            let turned = try call(service, "portraitPoint", ["point": [0.25, 0.1], "render": request(handle, ["rotation": 1, "flip": true])])
            let point = try XCTUnwrap(turned.json["point"] as? [Double])
            // The marker comes back to where the click was.
            let shown = try call(service, "render", request(handle, ["rotation": 1, "flip": true, "portrait": ["enabled": true, "focus": point]]))
            let framed = try XCTUnwrap((shown.json["portrait"] as? [String: Any])?["framed"] as? [Double])
            XCTAssertEqual(framed[0], 0.25, accuracy: 1e-6)
            XCTAssertEqual(framed[1], 0.1, accuracy: 1e-6)
            XCTAssertEqual(Set(reader.asked), [true], "a turned photograph is shown to the model upright")
        }
    }

    func testAMissingModelSaysSo() throws {
        try withService { service, handle, _ in
            let edit = ["portrait": ["enabled": true, "model": "extra"] as [String: Any]]
            let shown = try call(service, "render", request(handle, edit))
            XCTAssertNil(shown.json["portrait"], "the editor shows the photograph without the lens")
            XCTAssertEqual(shown.payload, try call(service, "render", request(handle, [:])).payload)
            let path = folder.appendingPathComponent("missing.png").path
            XCTAssertThrowsError(try call(service, "export", request(handle, edit, ["type": "image/png", "path": path]))) {
                XCTAssertTrue("\($0)".contains("needs the Extra depth model"), "\($0)")
            }
            let status = try call(service, "depthModels", [:])
            XCTAssertEqual((status.json["models"] as? [[String: Any]])?.count, 4)
        }
    }
    #endif
}
