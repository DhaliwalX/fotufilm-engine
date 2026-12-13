import Cocoa
import FlutterMacOS
import XCTest
@testable import Fotufilm

class RunnerTests: XCTestCase {

  func testEaseInOutCubicSymmetryAndBounds() {
    XCTAssertEqual(EnginePresenter.easeInOutCubic(-0.5), 0.0, accuracy: 1e-9)
    XCTAssertEqual(EnginePresenter.easeInOutCubic(0.0), 0.0, accuracy: 1e-9)
    XCTAssertEqual(EnginePresenter.easeInOutCubic(0.5), 0.5, accuracy: 1e-9)
    XCTAssertEqual(EnginePresenter.easeInOutCubic(1.0), 1.0, accuracy: 1e-9)
    XCTAssertEqual(EnginePresenter.easeInOutCubic(1.5), 1.0, accuracy: 1e-9)
    // Odd symmetry ensures smooth mid-flight reversal with zero jump.
    for step in stride(from: 0.05, through: 0.95, by: 0.1) {
      let forward = EnginePresenter.easeInOutCubic(step)
      let mirrored = 1.0 - EnginePresenter.easeInOutCubic(1.0 - step)
      XCTAssertEqual(forward, mirrored, accuracy: 1e-9)
    }
  }

  func testCompareTransitionStepsSmoothlyAndReversesWithoutJump() {
    let presenter = EnginePresenter()
    presenter.setComparing(true, duration: 0.2)
    XCTAssertEqual(presenter.compareMix, 0.0, accuracy: 1e-6)

    // Stepping halfway produces an intermediate eased blend (neither 0 nor 1).
    XCTAssertFalse(presenter.stepCompare(dt: 0.1))
    let midpoint = presenter.compareMix
    XCTAssertEqual(midpoint, 0.5, accuracy: 1e-3)

    // Reversing mid-flight starts smoothly from the current progress with zero jump.
    presenter.setComparing(false, duration: 0.2)
    XCTAssertEqual(presenter.compareMix, midpoint, accuracy: 1e-6)
    XCTAssertFalse(presenter.stepCompare(dt: 0.05))
    XCTAssertLessThan(presenter.compareMix, midpoint)
    XCTAssertGreaterThan(presenter.compareMix, 0.0)
    XCTAssertTrue(presenter.stepCompare(dt: 0.1))
    XCTAssertEqual(presenter.compareMix, 0.0, accuracy: 1e-6)

    // Zero duration jumps immediately (reduced motion / new document).
    presenter.setComparing(true, duration: 0)
    XCTAssertEqual(presenter.compareMix, 1.0, accuracy: 1e-6)
  }

  func testPhotoLayerDrawerCompilesBlendMetalShader() {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    XCTAssertNotNil(PhotoLayerDrawer(), "PhotoLayerDrawer blend shader should compile on Metal")
  }
}
