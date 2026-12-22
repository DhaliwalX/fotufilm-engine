import Cocoa
import FlutterMacOS
import XCTest
@testable import Fotufilm

class RunnerTests: XCTestCase {

  func testCompareSpringsOverAndTurnsBackWithoutAJump() {
    let presenter = EnginePresenter()
    presenter.setComparing(true, period: 0.2)
    XCTAssertEqual(presenter.compareMix, 0.0, accuracy: 1e-6)

    // From rest it gathers speed.
    XCTAssertFalse(presenter.stepCompare(dt: 0.02))
    let early = presenter.compareMix
    XCTAssertGreaterThan(early, 0)
    XCTAssertFalse(presenter.stepCompare(dt: 0.02))
    let later = presenter.compareMix
    XCTAssertGreaterThan(later - early, early)
    XCTAssertLessThan(later, 0.9)

    // Wanted back on the way, it starts from where it is and never leaves 0...1.
    presenter.setComparing(false, period: 0.2)
    XCTAssertEqual(presenter.compareMix, later, accuracy: 1e-9)
    var steps = 0
    while !presenter.stepCompare(dt: 1.0 / 120), steps < 240 {
      XCTAssertGreaterThanOrEqual(presenter.compareMix, 0)
      XCTAssertLessThanOrEqual(presenter.compareMix, 1)
      steps += 1
    }
    XCTAssertLessThan(steps, 60)
    XCTAssertEqual(presenter.compareMix, 0.0, accuracy: 1e-9)

    // The path does not depend on how often it is stepped.
    let once = EnginePresenter(), often = EnginePresenter()
    once.setComparing(true, period: 0.2)
    often.setComparing(true, period: 0.2)
    once.stepCompare(dt: 0.05)
    for _ in 0..<5 { often.stepCompare(dt: 0.01) }
    XCTAssertEqual(once.compareMix, often.compareMix, accuracy: 1e-6)

    // No period jumps at once (reduced motion, a new document).
    presenter.setComparing(true, period: 0)
    XCTAssertEqual(presenter.compareMix, 1.0, accuracy: 1e-6)
  }

  func testPhotoLayerDrawerCompilesBlendMetalShader() {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    XCTAssertNotNil(PhotoLayerDrawer(), "PhotoLayerDrawer blend shader should compile on Metal")
  }
}
