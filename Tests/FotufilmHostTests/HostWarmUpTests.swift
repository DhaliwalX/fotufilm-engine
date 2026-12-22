import XCTest
@testable import FotufilmHost

/// Warm-up prepares the films only for an editor that develops on Halide, and between its develops.
final class HostWarmUpTests: XCTestCase {
    private func makeEngine() throws -> HostEngine {
        do { return try HostEngine() } catch { throw XCTSkip("\(error)") }
    }

    func testNothingIsWarmedUntilTheEditorHasChosenItsEngine() throws {
        let engine = try makeEngine()
        XCTAssertFalse(engine.warmUpState.running)
        _ = try engine.service.call("prepare", params: Data("{}".utf8), payload: nil)
        XCTAssertTrue(engine.warmUpState.running)
    }

    func testVogelWarmsNoHalideFilms() throws {
        let engine = try makeEngine()
        do { try engine.setRenderEngine("vogel") } catch { throw XCTSkip("\(error)") }
        let films = engine.warmUpState.left
        _ = try engine.service.call("prepare", params: Data("{}".utf8), payload: nil)
        XCTAssertFalse(engine.warmUpState.running)
        XCTAssertEqual(engine.warmUpState.left, films)
    }

    func testWarmUpWaitsWhileTheEditorDevelops() throws {
        let engine = try makeEngine()
        let films = engine.warmUpState.left
        // Taking the render lock is what each frame of a playing movie does.
        for _ in 0..<30 {
            try engine.setRenderEngine("halide")
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTAssertTrue(engine.warmUpState.running)
        XCTAssertEqual(engine.warmUpState.left, films, "no film is taken up meanwhile")

        let end = Date().addingTimeInterval(10)
        while engine.warmUpState.left == films, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertLessThan(engine.warmUpState.left, films, "it begins once the editor rests")
    }
}
