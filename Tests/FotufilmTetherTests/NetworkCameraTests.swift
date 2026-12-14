#if os(macOS)
import XCTest
import dnssd
@testable import FotufilmTether

final class PTPIPCodingTests: XCTestCase {
    func testPacketIsItsLengthItsTypeAndItsPayload() {
        XCTAssertEqual([UInt8](PTPIP.packet(.ping)), [8, 0, 0, 0, 13, 0, 0, 0])
        XCTAssertEqual([UInt8](PTPIP.packet(.initEventRequest, Data([7, 0, 0, 0]))),
                       [12, 0, 0, 0, 3, 0, 0, 0, 7, 0, 0, 0])
    }

    func testConnectingSaysWhoThisComputerIs() {
        let initiator = PTPIPInitiator(guid: [UInt8](1...16), name: "Mac")
        let bytes = [UInt8](PTPIP.initCommand(initiator))
        XCTAssertEqual(bytes.count, 8 + 16 + 8 + 4)
        XCTAssertEqual(Array(bytes[0..<8]), [36, 0, 0, 0, 1, 0, 0, 0])
        XCTAssertEqual(Array(bytes[8..<24]), [UInt8](1...16))
        XCTAssertEqual(Array(bytes[24...]), [0x4D, 0, 0x61, 0, 0x63, 0, 0, 0, 0, 0, 1, 0])
    }

    func testNameIsWhatACameraCanShow() {
        XCTAssertEqual(PTPIPInitiator(guid: [], name: "Ana\u{2019}s MacBook Pro").name, "Ana's MacBook Pro")
        XCTAssertEqual(PTPIPInitiator(guid: [], name: "暗室").name, "Fotufilm")
        XCTAssertEqual(PTPIPInitiator(guid: [1], name: String(repeating: "a", count: 80)).name.count, 31)
        XCTAssertEqual(PTPIPInitiator(guid: [1], name: "a").guid.count, 16)
    }

    func testCommandSaysWhetherDataFollows() {
        let plain = [UInt8](PTPIP.command(code: 0x9203, transaction: 5, parameters: [], sendsData: false))
        XCTAssertEqual(plain, [18, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 0x03, 0x92, 5, 0, 0, 0])
        let sending = [UInt8](PTPIP.command(code: 0x1016, transaction: 6, parameters: [0xD1AC], sendsData: true))
        XCTAssertEqual(sending, [22, 0, 0, 0, 6, 0, 0, 0, 2, 0, 0, 0, 0x16, 0x10, 6, 0, 0, 0, 0xAC, 0xD1, 0, 0])
    }

    func testDataIsAnnouncedThenSentWithItsEndMarked() {
        let small = PTPIP.dataPackets(transaction: 9, payload: Data([3]))
        XCTAssertEqual(small.map { [UInt8]($0) }, [
            [20, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],
            [13, 0, 0, 0, 12, 0, 0, 0, 9, 0, 0, 0, 3],
        ])
        let large = PTPIP.dataPackets(transaction: 1, payload: Data(count: PTPIP.dataChunk + 10))
        XCTAssertEqual(large.count, 3)
        XCTAssertEqual([UInt8](large[1])[4], 10)
        XCTAssertEqual([UInt8](large[2])[4], 12)
        XCTAssertEqual(large[2].count, 12 + 10)
    }

    func testAddressesAreReadAsAPersonWritesThem() {
        XCTAssertEqual(NetworkCameraAddress(" 192.168.1.1 "), NetworkCameraAddress(host: "192.168.1.1", port: 15740))
        XCTAssertEqual(NetworkCameraAddress("camera.local:5000"), NetworkCameraAddress(host: "camera.local", port: 5000))
        XCTAssertEqual(NetworkCameraAddress("fe80::1"), NetworkCameraAddress(host: "fe80::1"))
        XCTAssertEqual(NetworkCameraAddress("[fe80::1]:5000"), NetworkCameraAddress(host: "fe80::1", port: 5000))
        for wrong in ["", "  ", "a b", "host:", "host:0", "host:port", ":15740", "http://camera"] {
            XCTAssertNil(NetworkCameraAddress(wrong), wrong)
        }
        let address = NetworkCameraAddress(host: "10.0.0.7")
        XCTAssertEqual(address.id, "net:10.0.0.7:15740")
        XCTAssertEqual(NetworkCameraAddress(id: address.id), address)
        XCTAssertNil(NetworkCameraAddress(id: "usb:00100000"))
    }

    func testPairingCodeIsTheDigitsTheCameraShows() {
        XCTAssertEqual(NikonPairing.code(Data([6, 0, 0, 0, 4, 0, 7, 1, 9, 2])), "407192")
        XCTAssertEqual(NikonPairing.code(Data([2, 0, 0, 0, 0x31, 0x32])), "12")
        XCTAssertNil(NikonPairing.code(Data([6, 0, 0, 0, 1])))
        XCTAssertNil(NikonPairing.code(Data([1, 0, 0, 0, 0x41])))
    }
}

final class NetworkCameraTests: XCTestCase {
    private let initiator = PTPIPInitiator(guid: [UInt8](repeating: 0xAB, count: 16), name: "Test Mac")
    private var suite = ""
    private var memory = NetworkCameraMemory()

    override func setUp() {
        suite = "fotufilm-tether-tests-\(UUID().uuidString)"
        memory = NetworkCameraMemory(defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() {
        memory.defaults.removePersistentDomain(forName: suite)
    }

    private func open(_ nikon: NetworkNikon) throws -> TetherCamera {
        try NetworkCameras.open(nikon.address, initiator: initiator, memory: memory, pause: 0.02)
    }

    func testSessionRunsOverTheNetworkAsOverUSB() throws {
        let nikon = NetworkNikon()
        nikon.chunk = 5
        let transport = try PTPIPTransport(address: nikon.address, initiator: initiator)
        XCTAssertEqual(transport.cameraName, "Z6_3")
        XCTAssertEqual(transport.cameraGUID, [UInt8](1...16))
        XCTAssertEqual(nikon.initiators, [initiator])
        let session = PTPSession(transport: transport)
        let info = try session.start()
        XCTAssertEqual(info.model, "Z6_3")
        XCTAssertEqual(nikon.body.transactions, [0, 1])
        // Data goes to the camera, and a picture comes back whole from many packets.
        XCTAssertEqual(try session.setProperty(NikonDriver.Property.liveViewImageSize, to: 3, type: 0x0002),
                       PTP.Response.ok)
        XCTAssertEqual(nikon.body.imageSize, 3)
        try session.expect(NikonDriver.Operation.startLiveView, doing: "start")
        let frame = try session.expect(NikonDriver.Operation.getLiveViewImage, doing: "show")
        XCTAssertEqual(frame.data.count, 384 + ScriptedNikon.picture.count)
        XCTAssertEqual(frame.data.suffix(ScriptedNikon.picture.count), ScriptedNikon.picture)
        // A refusal is an answer, not a lost connection.
        XCTAssertEqual(try session.send(0x9999).code, PTP.Response.operationNotSupported)
        session.close()
        XCTAssertEqual(nikon.body.operations(PTP.Operation.closeSession).count, 1)
    }

    func testCameraOnTheNetworkShowsItsLiveView() throws {
        let nikon = NetworkNikon()
        let camera = try open(nikon)
        XCTAssertEqual(camera.name, "Nikon Z6III")
        XCTAssertEqual(camera.connection, .network)
        let first = try XCTUnwrap(camera.frame(after: 0, timeout: 2))
        XCTAssertEqual(first.jpeg, ScriptedNikon.picture)
        XCTAssertFalse(try camera.focus(steps: 3))
        XCTAssertEqual(nikon.body.lens, 3)
        camera.close()
        XCTAssertFalse(nikon.body.liveView)
        // Asked once whether it waits to be paired, on the one connection it was opened on.
        XCTAssertEqual(nikon.commandConnections, 1)
        XCTAssertEqual(nikon.body.operations(NikonPairing.getPairingCode).count, 1)
        XCTAssertTrue(memory.isPaired(nikon.guid))
        XCTAssertEqual(memory.addresses, [nikon.address])
    }

    func testPictureComesOverTheNetworkHoweverLongItTakes() throws {
        let nikon = NetworkNikon()
        // A raw file in many packets, slower in all than one operation is given.
        nikon.body.files = [("DSC_0001.NEF", Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0) }))]
        nikon.chunk = 20_000
        nikon.pause = 0.05
        let session = PTPSession(transport: try PTPIPTransport(address: nikon.address, initiator: initiator))
        let driver = NikonDriver(session: session, info: try session.start())
        try driver.start()
        session.timeout = 0.4
        let pictures = try driver.capture(more: nil)
        XCTAssertEqual(pictures, [TetherPicture(name: "DSC_0001.NEF", data: nikon.body.files[0].data, counted: false)])
        session.close()
    }

    func testCameraUsedBeforeIsNotAskedAboutPairing() throws {
        let nikon = NetworkNikon()
        try open(nikon).close()
        try open(nikon).close()
        XCTAssertEqual(nikon.body.operations(NikonPairing.getPairingCode).count, 1)
        XCTAssertEqual(nikon.commandConnections, 2)
    }

    func testCameraWaitingToBePairedIsPairedOnTheWay() throws {
        for (onAccept, onComplete) in [(true, false), (false, false), (true, true)] {
            let nikon = NetworkNikon()
            nikon.guid = [UInt8](repeating: onAccept ? 1 : 2, count: 15) + [onComplete ? 1 : 2]
            nikon.pairing = .waiting
            nikon.hangsUpOnAccept = onAccept
            nikon.hangsUpOnComplete = onComplete
            let camera = try open(nikon)
            XCTAssertEqual(nikon.pairing, .done)
            XCTAssertNotNil(try camera.frame(after: 0, timeout: 2))
            camera.close()
            XCTAssertEqual(nikon.body.operations(NikonPairing.completePairing),
                           [[NikonPairing.authenticated], [NikonPairing.complete]])
            // One connection to accept, one to complete, one to use; each as the same computer.
            XCTAssertEqual(nikon.commandConnections, 3)
            XCTAssertEqual(Set(nikon.initiators.map(\.name)), ["Test Mac"])
            XCTAssertTrue(memory.isPaired(nikon.guid))
        }
    }

    func testCameraThatForgotThisComputerIsPairedAgain() throws {
        let nikon = NetworkNikon()
        memory.setPaired(nikon.guid, true)
        nikon.pairing = .waiting
        let camera = try open(nikon)
        XCTAssertEqual(nikon.pairing, .done)
        camera.close()
        XCTAssertTrue(memory.isPaired(nikon.guid))
    }

    func testCameraThatIsNotPairedAndNotWaitingSaysWhatToDo() {
        let nikon = NetworkNikon()
        nikon.deniesStrangers = true
        XCTAssertThrowsError(try open(nikon)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .notReady)
            XCTAssertTrue("\(error)".contains("start pairing on it"), "\(error)")
        }
        XCTAssertFalse(memory.isPaired(nikon.guid))
        XCTAssertEqual(memory.addresses, [])
    }

    func testCameraThatTurnsThisComputerAwaySaysWhatToDo() {
        let nikon = NetworkNikon()
        nikon.refuses = true
        XCTAssertThrowsError(try open(nikon)) { error in
            XCTAssertEqual(error as? TetherError, PTPIPTransport.turnedAway)
        }
    }

    func testNothingAtTheAddressIsSaidSoon() {
        let nikon = NetworkNikon()
        let address = nikon.address
        nikon.stop()
        let began = Date()
        XCTAssertThrowsError(try NetworkCameras.open(address, initiator: initiator, memory: memory)) { error in
            XCTAssertEqual(error as? TetherError, PTPIPTransport.unreachable)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }

    func testOtherMakesAreRefusedByName() {
        let nikon = NetworkNikon()
        nikon.body.manufacturer = "Canon Inc."
        nikon.body.model = "EOS R5"
        XCTAssertThrowsError(try open(nikon)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .unsupported)
            XCTAssertTrue("\(error)".contains("Canon EOS R5"), "\(error)")
        }
    }

    func testCameraThatLeavesTheNetworkEndsTheLiveView() throws {
        let nikon = NetworkNikon()
        let camera = try open(nikon)
        var sequence = try XCTUnwrap(camera.frame(after: 0, timeout: 2)).sequence
        nikon.drop()
        var failure: Error?
        let deadline = Date().addingTimeInterval(3)
        while failure == nil, Date() < deadline {
            do {
                if let frame = try camera.frame(after: sequence, timeout: 0.2) { sequence = frame.sequence }
            } catch {
                failure = error
            }
        }
        XCTAssertEqual((failure as? TetherError)?.kind, .disconnected)
        XCTAssertEqual((failure as? TetherError)?.description, "The camera's network connection was lost.")
        XCTAssertThrowsError(try camera.focus(steps: 1))
        camera.close()
    }

    func testCameraThatStopsAnsweringIsNotWaitedForForever() throws {
        let nikon = NetworkNikon()
        let session = PTPSession(transport: try PTPIPTransport(address: nikon.address, initiator: initiator))
        _ = try session.start()
        nikon.silentAfter = 0
        session.timeout = 0.2
        let began = Date()
        XCTAssertThrowsError(try session.send(NikonDriver.Operation.deviceReady)) { error in
            XCTAssertEqual(error as? TetherError, TetherError(.transport, "The camera stopped answering."))
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        // Half an answer is not picked up again.
        XCTAssertThrowsError(try session.send(NikonDriver.Operation.deviceReady)) { error in
            XCTAssertEqual((error as? TetherError)?.kind, .disconnected)
        }
        session.close()
    }

    func testCameraAskingWhetherTheComputerIsThereIsAnswered() throws {
        let nikon = NetworkNikon()
        nikon.pings = true
        let session = PTPSession(transport: try PTPIPTransport(address: nikon.address, initiator: initiator))
        _ = try session.start()
        for _ in 0..<3 { XCTAssertTrue(try session.send(NikonDriver.Operation.deviceReady).isOK) }
        let deadline = Date().addingTimeInterval(2)
        while nikon.pongs < 3, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertGreaterThanOrEqual(nikon.pongs, 3)
        session.close()
    }

    func testWhatIsKeptOfCamerasIsShort() {
        let guid = [UInt8](repeating: 7, count: 16)
        XCTAssertFalse(memory.isPaired(guid))
        memory.setPaired(guid, true)
        XCTAssertTrue(memory.isPaired(guid))
        memory.setPaired(guid, false)
        XCTAssertFalse(memory.isPaired(guid))
        // A camera that names itself with nothing is not told from another.
        memory.setPaired([UInt8](repeating: 0, count: 16), true)
        XCTAssertFalse(memory.isPaired([UInt8](repeating: 0, count: 16)))
        for last in 1...6 { memory.remember(NetworkCameraAddress(host: "10.0.0.\(last)")) }
        memory.remember(NetworkCameraAddress(host: "10.0.0.4"))
        XCTAssertEqual(memory.addresses.map(\.host), ["10.0.0.4", "10.0.0.6", "10.0.0.5", "10.0.0.3"])
        memory.remember(NetworkCameraAddress(host: "fe80::1", port: 5000))
        XCTAssertEqual(memory.addresses.first, NetworkCameraAddress(host: "fe80::1", port: 5000))
    }

    func testThisComputerIsTheSameEachTime() {
        XCTAssertEqual(PTPIPInitiator.guid(ofMachine: "A"), PTPIPInitiator.guid(ofMachine: "A"))
        XCTAssertNotEqual(PTPIPInitiator.guid(ofMachine: "A"), PTPIPInitiator.guid(ofMachine: "B"))
        XCTAssertEqual(PTPIPInitiator.thisComputer.guid.count, 16)
        XCTAssertFalse(PTPIPInitiator.thisComputer.name.isEmpty)
    }
}

final class NetworkCameraFinderTests: XCTestCase {
    private var suite = ""
    private var memory = NetworkCameraMemory()

    override func setUp() {
        suite = "fotufilm-tether-tests-\(UUID().uuidString)"
        memory = NetworkCameraMemory(defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() {
        memory.defaults.removePersistentDomain(forName: suite)
    }

    private func finder(only: NetworkCameraAddress? = nil, router: String? = nil) -> NetworkCameraFinder {
        var options = NetworkCameraFinder.Options()
        options.only = only
        options.listens = false
        options.router = { router }
        options.memory = memory
        options.every = 0.05
        options.hold = 0.4
        return NetworkCameraFinder(options: options)
    }

    /// What the finder lists once `met` holds, asking as a session does; what it last listed
    /// when it never does.
    private func listed(_ finder: NetworkCameraFinder, address: String? = nil, within: TimeInterval = 3,
                        until met: ([TetherCameraDescription]) -> Bool) -> [TetherCameraDescription] {
        let deadline = Date().addingTimeInterval(within)
        var cameras = finder.cameras(address: address)
        while !met(cameras), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.03)
            cameras = finder.cameras(address: address)
        }
        return cameras
    }

    func testAskingNeverWaitsAndACameraThatAnswersIsListed() {
        let nikon = NetworkNikon()
        let finder = finder(only: nikon.address)
        let began = Date()
        XCTAssertEqual(finder.cameras(), [])
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.1)
        let cameras = listed(finder) { !$0.isEmpty }
        XCTAssertEqual(cameras, [TetherCameraDescription(id: nikon.address.id, name: "Camera at 127.0.0.1",
                                                         connection: .network)])
        // It was knocked at, not spoken to.
        XCTAssertEqual(nikon.commandConnections, 0)
    }

    func testAskingPatientlyHasTheCameraInTheFirstAnswer() {
        // Beside something on USB, the first answer already has the camera on the network: a
        // phone is then not taken for the camera, and the person chooses among all of them.
        let nikon = NetworkNikon()
        let finder = finder(only: nikon.address)
        XCTAssertEqual(finder.cameras(patient: true).map(\.id), [nikon.address.id])
        XCTAssertEqual(nikon.commandConnections, 0)
        // Only the first look after a while is waited for.
        let began = Date()
        XCTAssertEqual(finder.cameras(patient: true).count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.1)
    }

    func testCameraThatIsSwitchedOffLeavesTheList() {
        let nikon = NetworkNikon()
        let finder = finder(only: nikon.address)
        XCTAssertEqual(listed(finder) { !$0.isEmpty }.count, 1)
        nikon.stop()
        XCTAssertEqual(listed(finder) { $0.isEmpty }, [])
    }

    func testCameraIsLookedForWhereOneWasWhereThePersonSaidAndAtTheRouter() {
        let before = NetworkNikon(), said = NetworkNikon()
        memory.remember(before.address)
        let finder = finder(router: "127.0.0.1")
        let cameras = listed(finder, address: "127.0.0.1:\(said.port)") { $0.count == 2 }
        XCTAssertEqual(Set(cameras.map(\.id)), [before.address.id, said.address.id])
        // Nothing answers at the router's camera port, so it is not listed.
        XCTAssertFalse(cameras.contains { $0.id == NetworkCameraAddress(host: "127.0.0.1").id })
    }

    func testAnAddressThatIsNotOneIsPassedOver() {
        let finder = finder()
        XCTAssertEqual(listed(finder, address: "not an address", within: 0.3) { !$0.isEmpty }, [])
    }

    func testTheOneAddressNamedIsTheOnlyPlaceLooked() {
        let named = NetworkNikon(), other = NetworkNikon()
        memory.remember(other.address)
        let finder = finder(only: named.address)
        XCTAssertEqual(listed(finder) { !$0.isEmpty }.map(\.id), [named.address.id])
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(finder.cameras().map(\.id), [named.address.id])
        XCTAssertEqual(other.knocks, 0)
    }

    func testCameraThatAnnouncesItselfIsListedByItsName() throws {
        let nikon = NetworkNikon()
        var announcement: DNSServiceRef?
        let name = "Fotufilm test camera \(nikon.port)"
        guard DNSServiceRegister(&announcement, 0, 0, name, "_ptp._tcp", nil, nil, nikon.port.bigEndian, 0, nil,
                                 nil, nil) == kDNSServiceErr_NoError, let announcement else {
            throw XCTSkip("This computer does not let a service be announced.")
        }
        var options = NetworkCameraFinder.Options()
        options.router = { nil }
        options.memory = memory
        options.every = 0.05
        let finder = NetworkCameraFinder(options: options)
        let cameras = listed(finder, within: 8) { $0.contains { $0.name == name } }
        guard let camera = cameras.first(where: { $0.name == name }) else {
            DNSServiceRefDeallocate(announcement)
            throw XCTSkip("Announcements are not heard on this computer's network.")
        }
        XCTAssertEqual(camera.connection, .network)
        XCTAssertEqual(NetworkCameraAddress(id: camera.id)?.port, nikon.port)
        // It leaves the list when it stops announcing itself.
        DNSServiceRefDeallocate(announcement)
        XCTAssertFalse(listed(finder, within: 8) { !$0.contains { $0.name == name } }.contains { $0.name == name })
    }
}
#endif
