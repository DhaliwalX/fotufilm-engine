import XCTest
@testable import FotufilmTether

final class PTPCodingTests: XCTestCase {
    func testCommandContainerIsLittleEndianWithItsLength() {
        let bytes = [UInt8](PTP.commandContainer(code: 0x9204, transaction: 7, parameters: [2, 300]))
        XCTAssertEqual(bytes, [20, 0, 0, 0, 1, 0, 0x04, 0x92, 7, 0, 0, 0, 2, 0, 0, 0, 0x2C, 1, 0, 0])
    }

    func testDataContainerCarriesItsPayload() {
        let bytes = [UInt8](PTP.dataContainer(code: 0x1016, transaction: 3, payload: Data([9, 8])))
        XCTAssertEqual(bytes, [14, 0, 0, 0, 2, 0, 0x16, 0x10, 3, 0, 0, 0, 9, 8])
    }

    func testShortAnswerNeverTraps() {
        var reader = PTP.Reader(Data([1, 2]))
        XCTAssertEqual(reader.u32(), 0)
        XCTAssertTrue(reader.truncated)
        var arrays = PTP.Reader(Data([0xFF, 0xFF, 0xFF, 0x7F, 1, 0]))
        XCTAssertEqual(arrays.array16(), [])
        XCTAssertTrue(arrays.truncated)
    }

    func testDeviceInfoReadsWhatTheCameraIs() throws {
        let info = try PTPDeviceInfo(ScriptedNikon().transact(
            code: PTP.Operation.getDeviceInfo, transaction: 0, parameters: [], dataOut: nil, timeout: 1).data)
        XCTAssertEqual(info.manufacturer, "Nikon Corporation")
        XCTAssertEqual(info.model, "Z6_3")
        XCTAssertTrue(info.operations.contains(NikonDriver.Operation.mfDrive))
        XCTAssertThrowsError(try PTPDeviceInfo(Data([1, 2, 3])))
    }

    func testLiveViewPictureIsCutFromItsHeader() {
        let jpeg = ScriptedNikon.picture
        // A header that happens to hold the two bytes of a start-of-image marker.
        let answer = Data([0x00, 0xFF, 0xD8, 0x00, 0x01]) + jpeg + Data([0, 0, 0])
        XCTAssertEqual(JPEGStream.picture(in: answer), jpeg)
        XCTAssertNil(JPEGStream.picture(in: Data([0, 1, 2, 3, 4, 5])))
    }
}

final class NikonDriverTests: XCTestCase {
    private func open(_ camera: ScriptedNikon) throws -> (PTPSession, NikonDriver) {
        let session = PTPSession(transport: camera)
        let info = try session.start()
        return (session, NikonDriver(session: session, info: info))
    }

    func testSessionOpensWithNumberedTransactions() throws {
        let camera = ScriptedNikon()
        _ = try open(camera)
        XCTAssertEqual(camera.transactions, [0, 1])
    }

    func testSessionAnotherProgramLeftOpenIsReopened() throws {
        let camera = ScriptedNikon()
        camera.staleSession = true
        _ = try open(camera)
        XCTAssertEqual(camera.operations(PTP.Operation.openSession).count, 2)
        XCTAssertEqual(camera.operations(PTP.Operation.closeSession).count, 1)
    }

    func testLiveViewStartsAndSendsPictures() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertTrue(camera.liveView)
        XCTAssertEqual(try driver.frame(), ScriptedNikon.picture)
        XCTAssertTrue(driver.movesFocusPoint)
    }

    func testLiveViewAlreadyOnIsLeftOn() throws {
        let camera = ScriptedNikon()
        camera.liveView = true
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(camera.operations(NikonDriver.Operation.startLiveView).count, 0)
    }

    func testWithoutACardPicturesAreSentToTheComputerAndPutBack() throws {
        let camera = ScriptedNikon()
        camera.prohibitCondition = 1 << 14
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(camera.recordingMedia, 1)
        XCTAssertTrue(camera.liveView)
        driver.stop()
        XCTAssertEqual(camera.recordingMedia, 0)
        XCTAssertFalse(camera.liveView)
    }

    func testWhatForbidsTheLiveViewIsSaid() throws {
        let camera = ScriptedNikon()
        camera.prohibitCondition = 1 << 17
        let (_, driver) = try open(camera)
        XCTAssertThrowsError(try driver.start()) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .notReady)
            XCTAssertTrue("\(error)".contains("too hot"), "\(error)")
        }
    }

    func testCameraSwitchedOffIsNotReady() throws {
        let camera = ScriptedNikon()
        camera.awake = false
        let (_, driver) = try open(camera)
        XCTAssertThrowsError(try driver.start()) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .notReady)
            XCTAssertTrue("\(error)".contains("Switch the camera on"), "\(error)")
        }
    }

    func testLiveViewTheCameraEndedIsStartedAgain() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        // `start` has already taken a picture, for its header.
        camera.dropLiveViewAfter = camera.framesSent + 1
        XCTAssertNotNil(try driver.frame())
        XCTAssertNil(try driver.frame())
        XCTAssertTrue(camera.liveView)
        XCTAssertNotNil(try driver.frame())
    }

    func testFocusDrivesTowardsInfinityWhenPositive() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertFalse(try driver.focus(steps: 12))
        XCTAssertFalse(try driver.focus(steps: -5))
        XCTAssertEqual(camera.operations(NikonDriver.Operation.mfDrive), [[2, 12], [1, 5]])
        XCTAssertEqual(camera.lens, 7)
    }

    func testLongDriveIsSentInPartsTheCameraTakes() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertFalse(try driver.focus(steps: 40_000))
        XCTAssertEqual(camera.operations(NikonDriver.Operation.mfDrive), [[2, 32767], [2, 7233]])
    }

    func testEndOfTheLensIsReported() throws {
        let camera = ScriptedNikon()
        camera.travel = -10...10
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertTrue(try driver.focus(steps: 50))
        XCTAssertEqual(camera.lens, 10)
    }

    func testZoomAreaMagnifiesFromWidestToNarrowest() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(driver.magnifications, 3)
        try driver.setMagnification(1)
        XCTAssertEqual(camera.zoom, 1440)
        try driver.setMagnification(3)
        XCTAssertEqual(camera.zoom, 360)
        XCTAssertThrowsError(try driver.setMagnification(4))
        driver.stop()
        XCTAssertEqual(camera.zoom, 0)
    }

    func testZoomRatioMagnifiesWithItsValue() throws {
        let camera = ScriptedNikon()
        camera.zoomProperty = NikonDriver.Property.liveViewImageZoomRatio
        camera.zoomChoices = [0, 2, 4, 6]
        let (_, driver) = try open(camera)
        try driver.start()
        try driver.setMagnification(2)
        XCTAssertEqual(camera.zoom, 4)
    }

    func testFocusPointIsReadAndPlacedInTheSensorsPixels() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        // Known with the first picture, which `start` waits for.
        XCTAssertTrue(driver.movesFocusPoint)
        let point = try XCTUnwrap(driver.focusPoint)
        XCTAssertEqual(point.x, 3284.0 / 6047, accuracy: 1e-9)
        XCTAssertEqual(point.y, 2016.0 / 4031, accuracy: 1e-9)

        try driver.setFocusPoint(x: 1, y: 0)
        XCTAssertEqual(camera.focusPoint.0, 6047)
        XCTAssertEqual(camera.focusPoint.1, 0)
        // Magnified, the header gives the focus area as the centre of what is shown.
        try driver.setMagnification(2)
        _ = try driver.frame()
        XCTAssertEqual(driver.focusPoint?.x, 1)
        XCTAssertEqual(driver.focusPoint?.y, 0)
    }

    func testCameraSetToManualFocusIsDrivenAndPutBack() throws {
        let camera = ScriptedNikon()
        camera.focusMode = 4
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(camera.focusMode, 4, "left alone until the lens is driven")
        XCTAssertFalse(try driver.focus(steps: 8))
        XCTAssertEqual(camera.lens, 8)
        XCTAssertEqual(camera.focusMode, 0)

        // Set back to manual on the camera meanwhile, it is taken out again.
        camera.focusMode = 4
        XCTAssertFalse(try driver.focus(steps: -3))
        XCTAssertEqual(camera.lens, 5)

        driver.stop()
        XCTAssertEqual(camera.focusMode, 4)
        XCTAssertEqual(camera.lens, 5)
    }

    func testLensSwitchedToManualFocusSaysSo() throws {
        let camera = ScriptedNikon()
        camera.focusMode = 4
        camera.focusModes = [4]
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertThrowsError(try driver.focus(steps: 8)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .unsupported)
            XCTAssertTrue("\(error)".contains("focus switch on autofocus"), "\(error)")
        }
        XCTAssertEqual(camera.lens, 0)
    }

    func testHeaderOfAnOlderBodyBeginsAtTheSizes() throws {
        let camera = ScriptedNikon()
        camera.oldHeader = true
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(try XCTUnwrap(driver.focusPoint).x, 3284.0 / 6047, accuracy: 1e-9)
    }

    func testHeaderThatReadsAsNoPictureIsNotTrusted() {
        XCTAssertNil(LiveViewHeader(Data(count: 384)))
        XCTAssertNil(LiveViewHeader(Data([0xFF, 0xD8, 0xFF, 0xD9])))
    }

    func testBodyThatDoesNotMoveItsFocusAreaSaysSo() throws {
        let camera = ScriptedNikon()
        camera.movesFocusArea = false
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertFalse(driver.movesFocusPoint)
        XCTAssertThrowsError(try driver.setFocusPoint(x: 0.5, y: 0.5))
    }

    func testLiveViewIsAskedForAtItsLargestAndPutBack() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(camera.imageSize, 3)
        driver.stop()
        XCTAssertEqual(camera.imageSize, 2)

        // A body without the choice is left alone.
        let plain = ScriptedNikon()
        plain.imageSize = 0
        let (_, other) = try open(plain)
        try other.start()
        XCTAssertTrue(plain.liveView)
    }

    func testPictureIsTakenAsTheLensStandsAndComesAsTheCamerasFile() throws {
        let camera = ScriptedNikon()
        camera.busyBeforeCapture = 2
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertTrue(driver.captures)
        let pictures = try driver.capture(more: nil)
        // A picture kept in the camera's memory has a name the camera does not count by.
        XCTAssertEqual(pictures, [TetherPicture(name: "DSC_0042.NEF", data: camera.files[0].data, counted: false)])
        // No autofocus, and into the camera's memory rather than onto its card.
        XCTAssertEqual(camera.operations(NikonDriver.Operation.initiateCaptureRecInMedia),
                       Array(repeating: [0xFFFF_FFFF, 1], count: 3))
        XCTAssertEqual(camera.taken, 1)
        // Its memory is given back; the live view the picture ended starts again.
        XCTAssertEqual(camera.released, [NikonDriver.pictureInMemory])
        XCTAssertFalse(camera.liveView)
        Thread.sleep(forTimeInterval: 1.05)
        _ = try driver.frame()
        XCTAssertEqual(try driver.frame(), ScriptedNikon.picture)
    }

    func testRawWithAJPEGIsTwoFiles() throws {
        let camera = ScriptedNikon()
        camera.files = [("DSC_0007.NEF", Data([1, 2, 3])), ("DSC_0007.JPG", Data([4, 5]))]
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(try driver.capture(more: nil).map(\.name), ["DSC_0007.NEF", "DSC_0007.JPG"])
        XCTAssertEqual(camera.released.count, 2)
    }

    func testSeriesIsWaitedForFrameByFrameWhileMoreAreToCome() throws {
        for completesFrames in [false, true] {
            let camera = ScriptedNikon()
            camera.series = (1...4).map { ("DSC_0000.NEF", Data([UInt8($0), 7, 7])) }
            camera.completesFrames = completesFrames
            let (_, driver) = try open(camera)
            try driver.start()
            var asked: [Int] = []
            let pictures = try driver.capture { pictures in
                asked.append(pictures.count)
                return pictures.count < 4 ? .more : .over
            }
            XCTAssertEqual(pictures.map(\.data), camera.series.map(\.data), "\(completesFrames)")
            XCTAssertTrue(pictures.allSatisfy { !$0.counted })
            // Each frame was let go before the next was asked for: the camera holds one.
            XCTAssertEqual(camera.released, Array(repeating: NikonDriver.pictureInMemory, count: 4))
            XCTAssertEqual(camera.taken, 1, "one release takes the series")
            XCTAssertEqual(asked.last, 4)
            XCTAssertEqual(asked, asked.sorted(), "asked once of each number of pictures")
        }
    }

    func testFramesThatMayBeAllOfASeriesAreGivenAWhileForMore() throws {
        // Four frames may be a series of four or the beginning of one of eight. A camera that
        // says its capture is complete once, after the last frame, has all but said which, and
        // is listened to a moment longer; one that says so after every frame is given a while
        // to send another.
        for (frames, completesFrames) in [(4, false), (4, true), (8, false), (8, true)] {
            let camera = ScriptedNikon()
            camera.series = (1...frames).map { ("DSC_0000.NEF", Data([UInt8($0), 7, 7])) }
            camera.completesFrames = completesFrames
            let (_, driver) = try open(camera)
            try driver.start()
            driver.seriesPause = 0.6
            driver.seriesSettle = 0.1
            var asked: [Int] = []
            let began = Date()
            let pictures = try driver.capture { pictures in
                asked.append(pictures.count)
                return pictures.count == 8 ? .over : pictures.count % 4 == 0 ? .perhaps : .more
            }
            let took = Date().timeIntervalSince(began)
            XCTAssertEqual(pictures.map(\.data), camera.series.map(\.data), "\(frames) \(completesFrames)")
            XCTAssertEqual(asked, Array(1...frames), "told of each frame as it came")
            if frames == 4, completesFrames {
                XCTAssertGreaterThan(took, 0.6)
            } else if !completesFrames {
                XCTAssertLessThan(took, 0.6, "\(frames): the camera said the series was over")
            }
            XCTAssertLessThan(took, 3)
        }
    }

    func testCamerasOnUSBAndOnTheNetworkAreOfferedTogether() {
        let phone = TetherCameraDescription(id: "usb:00000001", name: "Phone")
        let body = TetherCameraDescription(id: "usb:00000002", name: "Z6_3")
        let wireless = TetherCameraDescription(id: "ip:192.168.1.1", name: "Z8", connection: .network)
        let network = { [wireless] }
        // Every camera that can be tethered is offered, for the person to choose among; a phone
        // charging beside them is not one of them.
        XCTAssertEqual(TetherCameras.offered(attached: [(phone, false), (body, true)], network: network),
                       [body, wireless])
        XCTAssertEqual(TetherCameras.offered(attached: [(body, true)], network: { [] }), [body])
        // A phone alone is no camera to tether: the one on the network is offered.
        XCTAssertEqual(TetherCameras.offered(attached: [(phone, false)], network: network), [wireless])
        XCTAssertEqual(TetherCameras.offered(attached: [], network: network), [wireless])
        // With nothing else, what is attached is listed and says why it cannot be used.
        XCTAssertEqual(TetherCameras.offered(attached: [(phone, false)], network: { [] }), [phone])
    }

    func testSeriesThatIsLongInComingIsWaitedForToItsEnd() throws {
        // Over a network each frame is seconds in coming, and a series many times that: only
        // the camera's silence ends the wait, never how long the pictures have taken.
        let camera = ScriptedNikon()
        camera.series = (1...8).map { ("DSC_0000.NEF", Data([UInt8($0), 7, 7])) }
        camera.pictureDelay = 0.15
        let (_, driver) = try open(camera)
        try driver.start()
        driver.captureWait = 0.4
        driver.seriesWait = 0.3
        driver.seriesPause = 0.2
        let pictures = try driver.capture { pictures in
            pictures.count == 8 ? .over : pictures.count % 4 == 0 ? .perhaps : .more
        }
        XCTAssertEqual(pictures.map(\.data), camera.series.map(\.data))
    }

    func testCaptureSaysHowFarAlongItIs() throws {
        let camera = ScriptedNikon()
        camera.series = (1...2).map { ("DSC_0000.NEF", Data([UInt8($0), 7, 7, 7])) }
        let (_, driver) = try open(camera)
        try driver.start()
        var steps: [TetherCaptureStep] = []
        _ = try driver.capture(told: { steps.append($0) }, more: { $0.count < 2 ? .more : .over })
        XCTAssertEqual(steps, [
            .exposing,
            .receiving(picture: 1, fraction: 0), .receiving(picture: 1, fraction: 0.5),
            .receiving(picture: 1, fraction: 1), .receiving(picture: 1, fraction: 1),
            .receiving(picture: 2, fraction: 0), .receiving(picture: 2, fraction: 0.5),
            .receiving(picture: 2, fraction: 1), .receiving(picture: 2, fraction: 1),
        ])
    }

    func testCaptureLeavesTheLiveViewShowingTheWholePicture() throws {
        let camera = ScriptedNikon()
        let (_, driver) = try open(camera)
        try driver.start()
        try driver.setMagnification(2)
        XCTAssertEqual(camera.zoom, camera.zoomChoices[2])
        _ = try driver.capture(more: nil)
        XCTAssertEqual(camera.zoom, 0)
    }

    func testSeriesNobodyWaitsForIsNotLeftInTheCamerasMemory() throws {
        let camera = ScriptedNikon()
        camera.series = (1...4).map { ("DSC_0000.NEF", Data([UInt8($0)])) }
        camera.completesFrames = true
        let (_, driver) = try open(camera)
        try driver.start()
        // Without a say on what is to come, a capture is its first picture.
        XCTAssertEqual(try driver.capture(more: nil).map(\.data), [Data([1])])
        // The frame that came meanwhile is let go when the next picture is taken.
        camera.series = [("DSC_0000.NEF", Data([9]))]
        let next = try driver.capture(more: nil)
        XCTAssertEqual(next.map(\.data), [Data([9])])
    }

    func testSeriesThatStopsComingIsNotWaitedForForever() throws {
        let camera = ScriptedNikon()
        camera.series = (1...2).map { ("DSC_0000.NEF", Data([UInt8($0)])) }
        let (_, driver) = try open(camera)
        try driver.start()
        driver.seriesWait = 0.3
        let began = Date()
        let pictures = try driver.capture { _ in .more }
        XCTAssertEqual(pictures.count, 2)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
    }

    func testPictureTheCameraPutOnItsCardIsFetchedAndLeftThere() throws {
        let camera = ScriptedNikon()
        camera.recordsToCard = true
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertEqual(try driver.capture(more: nil), [TetherPicture(name: "DSC_0042.NEF", data: camera.files[0].data)])
        XCTAssertEqual(camera.released, [])
        XCTAssertEqual(camera.operations(PTP.Operation.deleteObject).count, 0)
    }

    func testPictureThatNeverComesIsNotWaitedForForever() throws {
        let camera = ScriptedNikon()
        camera.silentAfterCapture = true
        let (_, driver) = try open(camera)
        try driver.start()
        driver.captureWait = 0.3
        XCTAssertThrowsError(try driver.capture(more: nil)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .transport)
            XCTAssertTrue("\(error)".contains("took no picture"), "\(error)")
        }
    }

    func testBodyThatTakesNoPicturesFromAComputerSaysSo() throws {
        let camera = ScriptedNikon()
        camera.takesPictures = false
        let (_, driver) = try open(camera)
        try driver.start()
        XCTAssertFalse(driver.captures)
        XCTAssertThrowsError(try driver.capture(more: nil)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .unsupported)
        }
        XCTAssertEqual(camera.taken, 0)
    }

    func testOtherMakesAreRefusedByName() {
        let camera = ScriptedNikon()
        camera.manufacturer = "Acme Optical"
        camera.model = "A1"
        XCTAssertThrowsError(try TetherCameras.open(transport: camera, fallbackName: "Camera")) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .unsupported)
            XCTAssertTrue("\(error)".contains("Acme A1"), "\(error)")
        }
        XCTAssertTrue(camera.closed)
    }
}

final class TetherCameraTests: XCTestCase {
    func testLiveViewRunsBetweenCommandsAndEndsWithTheCamera() throws {
        let scripted = ScriptedNikon()
        let camera = try TetherCameras.open(transport: scripted, fallbackName: "Camera")
        XCTAssertEqual(camera.name, "Nikon Z6III")
        XCTAssertEqual(try XCTUnwrap(camera.focusPoint).x, 3284.0 / 6047, accuracy: 1e-9)
        let first = try XCTUnwrap(camera.frame(after: 0, timeout: 2))
        XCTAssertEqual(first.jpeg, ScriptedNikon.picture)
        XCTAssertEqual(first.view, "640x424 of 6048x4032 at 3024,2016")
        XCTAssertFalse(try camera.focus(steps: 3))
        let later = try XCTUnwrap(camera.frame(after: first.sequence, timeout: 2))
        XCTAssertGreaterThan(later.sequence, first.sequence)
        camera.close()
        XCTAssertFalse(scripted.liveView)
        XCTAssertTrue(scripted.closed)
        XCTAssertThrowsError(try camera.focus(steps: 1))
        XCTAssertThrowsError(try camera.frame(after: later.sequence, timeout: 0.1))
    }

    func testPictureIsTakenBetweenTheLiveViewsPicturesWhichGoOnAfter() throws {
        let scripted = ScriptedNikon()
        let camera = try TetherCameras.open(transport: scripted, fallbackName: "Camera")
        XCTAssertTrue(camera.captures)
        let before = try XCTUnwrap(camera.frame(after: 0, timeout: 2))
        XCTAssertEqual(try camera.capture().map(\.name), ["DSC_0042.NEF"])
        let after = try XCTUnwrap(camera.frame(after: before.sequence + 2, timeout: 4))
        XCTAssertGreaterThan(after.sequence, before.sequence)
        camera.close()
    }

    func testCameraNobodyKeepsIsLetGo() throws {
        let scripted = ScriptedNikon()
        do {
            let camera = try TetherCameras.open(transport: scripted, fallbackName: "Camera")
            _ = try camera.frame(after: 0, timeout: 2)
        }
        let deadline = Date().addingTimeInterval(2)
        while !scripted.closed, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(scripted.closed)
    }

    func testCameraThatWillNotStartIsLetGo() {
        let scripted = ScriptedNikon()
        scripted.awake = false
        XCTAssertThrowsError(try TetherCameras.open(transport: scripted, fallbackName: "Camera"))
        XCTAssertTrue(scripted.closed)
    }
}

final class FocusMeasureTests: XCTestCase {
    private func sharpness(period: Int, contrast: Int, brightness: Int = 128) -> Double {
        let width = 256, height = 192
        var luma = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let high = (x / period + y / period) % 2 == 0
                luma[y * width + x] = UInt8(min(255, max(0, brightness + (high ? contrast : -contrast))))
            }
        }
        return luma.withUnsafeBufferPointer {
            FocusMeasure.sharpness(luma: $0, width: width, height: height, rowBytes: width)
        }
    }

    func testFineDetailReadsSharperThanCoarse() {
        XCTAssertGreaterThan(sharpness(period: 2, contrast: 60), sharpness(period: 16, contrast: 60) * 4)
        XCTAssertEqual(sharpness(period: 4, contrast: 0), 0)
    }

    func testExposureAloneDoesNotMoveIt() {
        // Twice the light doubles the contrast with the brightness.
        let dim = sharpness(period: 2, contrast: 20, brightness: 60)
        let bright = sharpness(period: 2, contrast: 40, brightness: 120)
        XCTAssertEqual(dim, bright, accuracy: dim * 0.02)
    }

    #if canImport(ImageIO)
    func testSimulatedLensIsSharpestAtItsFocus() throws {
        let driver = SimulatedDriver()
        try driver.start()
        func measured() throws -> Double {
            try XCTUnwrap(FocusMeasure.measure(jpeg: XCTUnwrap(driver.frame()))).sharpness
        }
        let away = try measured()
        XCTAssertFalse(try driver.focus(steps: SimulatedDriver.focused - 4))
        let near = try measured()
        XCTAssertFalse(try driver.focus(steps: 4))
        let focused = try measured()
        XCTAssertFalse(try driver.focus(steps: 4))
        let past = try measured()
        XCTAssertGreaterThan(near, away)
        XCTAssertGreaterThan(focused, near)
        XCTAssertGreaterThan(focused, past)
        XCTAssertTrue(try driver.focus(steps: 5000), "the lens has an end")
    }
    #endif
}

#if canImport(IOUSBHost)
final class USBTransportTests: XCTestCase {
    func testACameraAnotherProgramHoldsNamesIt() {
        XCTAssertEqual(USBStillImageTransport.programName(ofOwner: "pid 123, Tether App"), "Tether App")
        XCTAssertNil(USBStillImageTransport.programName(ofOwner: "pid 123"))
        XCTAssertNil(USBStillImageTransport.programName(ofOwner: ""))

        let held = USBStillImageTransport.heldBy("Tether App")
        XCTAssertEqual(held.kind, .inUse)
        XCTAssertEqual(held.description, "Tether App is using the camera. Quit Tether App, then try again.")
        XCTAssertTrue(USBStillImageTransport.heldBy("ptpcamerad").description.hasPrefix("macOS is using the camera."))
    }
}
#endif
