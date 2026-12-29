import XCTest
import FotufilmCore
@testable import FotufilmEditModel

final class WebNativeEditNegativeReadingTests: XCTestCase {
    private typealias Negative = WebNativeEdit.Negative

    private let border = SIMD3<Float>(0.4, 0.6, 0.2)
    private let dense = SIMD3<Float>(1.1, 1.0, 0.9)
    private let roll = ApproximateNegativeScan.RollBalance(
        colour: [0.94, 1.08], frames: 12, level: 1.2, slopes: [0.9, 1.1])

    private func stock(_ id: String = "gold200") throws -> FilmStock {
        try XCTUnwrap(FilmStock.presets[id], "stock \(id) is not installed")
    }

    func testAnEditSavedWithTheFirstReadingKeepsIt() throws {
        let stock = try stock()
        let edits = [
            Negative(), Negative(crosstalk: 0.6, scanLight: .screen),
            Negative(roll: roll, crosstalk: 1),
            // What only the current reading takes changes nothing of the first.
            Negative(roll: roll, crosstalk: 0.4, reading: 1, camera: "scanner",
                     balance: ApproximateNegativeScan.BalanceMode.none, neutral: [0.05, 0.06, 0.03]),
        ]
        for edit in edits {
            XCTAssertFalse(edit.readsModel)
            let rolled = ApproximateNegativeScan.denseEnd(dense, roll: edit.roll)
            XCTAssertEqual(
                edit.balance(stock: stock, border: border, denseEnd: dense),
                ApproximateNegativeScan.balance(stock: stock, denseEnd: rolled, correction: edit.correction))
            XCTAssertEqual(edit.plain(border: border, denseEnd: dense),
                           PlainNegativeScan(border: border, denseEnd: rolled, correction: edit.correction))
            XCTAssertEqual(
                edit.balance(stock: stock, border: border, denseEnd: nil),
                ApproximateNegativeScan.balance(stock: stock, denseEnd: nil, correction: edit.correction))
        }
    }

    /// The film camera's lens keeps what was set of it, and an edit made before it has none.
    func testTheFilmCamerasLensIsKept() throws {
        let edit = Negative(filmLens: .init(profileID: "a", focalLength: 35, aperture: 2.8,
                                            distortion: 0.2))
        XCTAssertEqual(try JSONDecoder().decode(Negative.self, from: JSONEncoder().encode(edit)), edit)
        XCTAssertNil(try JSONDecoder().decode(Negative.self, from: Data("{}".utf8)).filmLens)
        // As the editor writes it, with what was not set as null.
        let written = #"{"filmLens": {"enabled": true, "amount": 1, "profileID": null, "aperture": null, "distortion": 0.2}}"#
        XCTAssertEqual(try JSONDecoder().decode(Negative.self, from: Data(written.utf8)).filmLens,
                       .init(amount: 1, distortion: 0.2))
    }

    /// A frame whose roll measured the average its frames come to is balanced on the roll
    /// unless its edit says otherwise; a roll kept before that leaves it on itself, as it was.
    func testAFrameIsBalancedOnItsRollOnceTheRollKeepsItsAverage() throws {
        let stock = try stock()
        var measured = roll
        measured.average = [0.52, 0.6, 0.71]
        typealias Mode = ApproximateNegativeScan.BalanceMode
        XCTAssertEqual(Negative(reading: 2).balanceMode, .frame)
        XCTAssertEqual(Negative(roll: roll, reading: 2).balanceMode, .frame)
        XCTAssertEqual(Negative(roll: measured, reading: 2).balanceMode, .roll)
        XCTAssertEqual(Negative(roll: measured, reading: 2, balance: .frame).balanceMode, .frame)
        XCTAssertEqual(Negative(roll: measured, reading: 2, balance: Mode.none).balanceMode, Mode.none)
        // The frame's own average balances it off a roll, the roll's on one.
        let average = SIMD3<Float>(0.9, 0.7, 0.5)
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        XCTAssertEqual(
            Negative(roll: measured, reading: 2)
                .balance(stock: stock, border: border, denseEnd: dense, average: average),
            ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: 1, mode: .roll,
                tones: .init(denseEnd: dense, average: average), roll: measured))
        XCTAssertEqual(
            Negative(reading: 2).balance(stock: stock, border: border, denseEnd: dense, average: average),
            ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: 1, mode: .frame,
                tones: .init(denseEnd: dense, average: average)))
        XCTAssertNotEqual(
            Negative(reading: 2).balance(stock: stock, border: border, denseEnd: dense, average: average),
            Negative(reading: 2).balance(stock: stock, border: border, denseEnd: dense))
    }

    /// A frame on a roll is read against its own clear film in the roll's colour of it; one
    /// sampled on the frame stands, and the first reading takes the estimate as it is.
    func testAFramesClearFilmTakesItsRollsColourUnlessItWasSampled() {
        var measured = roll
        measured.clear = [0.7, 0.3]
        let estimated = SIMD3<Float>(0.4, 0.6, 0.2)
        let taken = Negative(roll: measured, reading: 2).clearFilm(estimated: estimated)
        XCTAssertEqual(taken.y, 0.6)
        XCTAssertEqual(taken.x, 0.42, accuracy: 1e-6)
        XCTAssertEqual(taken.z, 0.18, accuracy: 1e-6)
        XCTAssertEqual(Negative(roll: measured, reading: 2, balance: .frame)
            .clearFilm(estimated: estimated), taken)
        XCTAssertEqual(Negative(border: [0.5, 0.5, 0.5], roll: measured, reading: 2)
            .clearFilm(estimated: estimated), SIMD3(0.5, 0.5, 0.5))
        XCTAssertEqual(Negative(roll: measured).clearFilm(estimated: estimated), estimated)
        // A scan merged from an exposure under each LED has three exposures and keeps its own.
        XCTAssertEqual(Negative(roll: measured, scanLight: .rgb, reading: 2)
            .clearFilm(estimated: estimated), estimated)
        XCTAssertFalse(Negative(scanLight: .rgb, reading: 2).sharesClearFilm)
        XCTAssertTrue(Negative(scanLight: .screen, reading: 2).sharesClearFilm)
        XCTAssertFalse(Negative().sharesClearFilm)
        XCTAssertEqual(Negative(roll: roll, reading: 2).clearFilm(estimated: estimated), estimated)
        XCTAssertEqual(Negative(reading: 2).clearFilm(estimated: estimated), estimated)
        // Two edits whose rolls differ in either read differently.
        XCTAssertNotEqual(Negative(roll: measured, reading: 2).readingKey,
                          Negative(roll: roll, reading: 2).readingKey)
    }

    /// Density strength is kept with the reading and reaches a film's reading and Normal's;
    /// the first reading takes none.
    func testDensityStrengthIsKeptWithTheReading() throws {
        let stock = try stock()
        let strong = Negative(reading: 2, density: 1.25)
        XCTAssertEqual(try JSONDecoder().decode(Negative.self, from: JSONEncoder().encode(strong)), strong)
        XCTAssertNotEqual(strong.readingKey, Negative(reading: 2).readingKey)
        let setup = NegativeScanSetup(light: .white, camera: .generic)
        XCTAssertEqual(
            strong.balance(stock: stock, border: border, denseEnd: dense),
            ApproximateNegativeScan.balance(
                stock: stock, setup: setup, separation: 1, mode: .frame,
                tones: .init(denseEnd: dense), strength: 1.25))
        XCTAssertNotEqual(strong.balance(stock: stock, border: border, denseEnd: dense),
                          Negative(reading: 2).balance(stock: stock, border: border, denseEnd: dense))
        XCTAssertNotEqual(strong.plain(border: border, denseEnd: dense),
                          Negative(reading: 2).plain(border: border, denseEnd: dense))
        XCTAssertEqual(Negative(density: 1.25).balance(stock: stock, border: border, denseEnd: dense),
                       Negative().balance(stock: stock, border: border, denseEnd: dense))
        for bad in [#"{"reading":2,"density":0.2}"#, #"{"reading":2,"density":3}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(Negative.self, from: Data(bad.utf8)), bad)
        }
    }

    /// A picture area is kept with the reading as four corners of the frame, and read only
    /// where they make a shape a frame can be read on.
    func testAPickedPictureAreaIsKeptWithTheReading() throws {
        let corners: [[Double]] = [[0.1, 0.15], [0.9, 0.12], [0.88, 0.85], [0.12, 0.9]]
        let picked = Negative(reading: 2, area: corners)
        XCTAssertEqual(picked.pictureArea, corners)
        let kept = try JSONDecoder().decode(Negative.self, from: JSONEncoder().encode(picked))
        XCTAssertEqual(kept, picked)
        XCTAssertNotEqual(picked.readingKey, Negative(reading: 2).readingKey)
        XCTAssertNil(Negative(reading: 2).pictureArea)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(Negative(reading: 2)), as: UTF8.self)
            .contains("area"))
        // Three corners, one outside the frame, one that is no number, and a shape that folds
        // over or turns the other way are no area.
        for bad: [[Double]] in [
            Array(corners.prefix(3)), [[0.1, 0.15], [1.2, 0.12], [0.88, 0.85], [0.12, 0.9]],
            [[0.1, 0.15], [.nan, 0.12], [0.88, 0.85], [0.12, 0.9]],
            [[0.1, 0.15], [0.88, 0.85], [0.9, 0.12], [0.12, 0.9]], Array(corners.reversed()),
            [[0.1, 0.15, 0], [0.9, 0.12], [0.88, 0.85], [0.12, 0.9]],
        ] {
            XCTAssertNil(Negative(reading: 2, area: bad).pictureArea, "\(bad)")
        }
    }

    func testTheCurrentReadingIsTheScanModelsThroughTheEditsSetup() throws {
        let stock = try stock()
        let neutral: [Float] = [0.05, 0.06, 0.03]
        let picked = SIMD3<Float>((0..<3).map { -log10(neutral[$0] / border[$0]) })
        let source = NegativeScanCapture(kelvin: 5200)
        typealias Mode = ApproximateNegativeScan.BalanceMode
        let cases: [(Negative, NegativeScanSetup, Float, Mode, SIMD3<Float>?)] = [
            (Negative(reading: 2), NegativeScanSetup(light: .white, camera: .generic), 1, .frame, nil),
            (Negative(roll: roll, crosstalk: 0.5, scanLight: .screen, reading: 2, camera: "scanner",
                      balance: .roll, neutral: neutral),
             NegativeScanSetup(light: .screen, camera: .scanner), 0.5, .roll, picked),
            (Negative(roll: roll, crosstalk: 0, scanLight: .rgb, reading: 2,
                      balance: ApproximateNegativeScan.BalanceMode.none),
             NegativeScanSetup(light: .rgb, camera: .generic), 0, .none, nil),
            (Negative(reading: 2, neutral: neutral),
             NegativeScanSetup(light: .white, camera: .generic), 1, .frame, picked),
        ]
        for (edit, setup, separation, mode, picked) in cases {
            XCTAssertTrue(edit.readsModel)
            XCTAssertEqual(edit.setup(source: source), setup)
            XCTAssertEqual(edit.separation, separation)
            let tones = ApproximateNegativeScan.Tones(denseEnd: dense, picked: picked)
            XCTAssertEqual(edit.tones(border: border, denseEnd: dense), tones)
            XCTAssertEqual(
                edit.balance(stock: stock, border: border, denseEnd: dense, source: source),
                ApproximateNegativeScan.balance(stock: stock, setup: setup, separation: separation,
                                                mode: mode, tones: tones, roll: edit.roll))
            XCTAssertEqual(
                edit.plain(border: border, denseEnd: dense, source: source),
                PlainNegativeScan(border: border, setup: setup, separation: separation, mode: mode,
                                  tones: tones, roll: edit.roll))
        }
    }

    func testTheCurrentReadingIsNotTheFirst() throws {
        let stock = try stock()
        XCTAssertNotEqual(Negative(reading: 2).balance(stock: stock, border: border, denseEnd: dense),
                          Negative().balance(stock: stock, border: border, denseEnd: dense))
        XCTAssertNotEqual(Negative(reading: 2).plain(border: border, denseEnd: dense),
                          Negative().plain(border: border, denseEnd: dense))
    }

    func testTheSetupIsTheEditsLightAndCameraElseWhatTheFileSays() throws {
        XCTAssertEqual(Negative(reading: 2).setup(), NegativeScanSetup(light: .white, camera: .generic))
        XCTAssertEqual(Negative(scanLight: .halogen, reading: 2, camera: "scanner").setup(),
                       NegativeScanSetup(light: .halogen, camera: .scanner))
        // A file that names a measured camera and its decoder's matrix is read as that camera,
        // unless the edit says what took the scan.
        let profile = try XCTUnwrap(CameraSpectralProfileStore.profile(id: "sony-ilce-7cm2"))
        let source = NegativeScanCapture(
            camera: CameraIdentity(spectralProfileID: profile.id), kelvin: 5400, white: [0.34, 0.36],
            matrix: [1.18, -0.09, -0.09, -0.04, 1.52, -0.48, 0.01, -0.25, 1.24])
        XCTAssertEqual(Negative(reading: 2).setup(source: source).camera, .profile(profile.id))
        XCTAssertEqual(Negative(reading: 2).setup(source: source), source.setup(light: .white))
        XCTAssertEqual(Negative(reading: 2, camera: "generic").setup(source: source),
                       NegativeScanSetup(light: .white, camera: .generic))
    }

    func testANeutralThatCannotBeReadIsNotPicked() {
        for neutral in [[0.05, 0.06], [0.05, 0, 0.03], [0.05, .nan, 0.03]] as [[Float]] {
            XCTAssertNil(Negative(reading: 2, neutral: neutral).tones(border: border, denseEnd: dense).picked)
        }
        XCTAssertNil(Negative(reading: 2, neutral: [0.05, 0.06, 0.03])
            .tones(border: SIMD3(0.4, 0, 0.2), denseEnd: dense).picked)
        XCTAssertNil(Negative(reading: 2).tones(border: border, denseEnd: nil).denseEnd)
    }

    /// The stray light a reading takes off: the edit's share of the frame's light, or what
    /// the scan's holder shows where the edit leaves it to be measured.
    func testAnEditsFlareIsItsShareOfTheFramesLightElseTheHolders() throws {
        let border = SIMD3<Float>(0.8, 0.45, 0.2), light = SIMD3<Float>(0.2, 0.1, 0.04)
        let holder = SIMD3<Float>(0.001, 0.0006, 0.0002)
        typealias Negative = WebNativeEdit.Negative
        func stray(_ edit: Negative, holder: SIMD3<Float>? = holder) -> SIMD3<Float> {
            edit.strayLight(border: border, frameLight: light, holder: holder)
        }
        XCTAssertEqual(stray(Negative(reading: 2)), holder)
        XCTAssertEqual(stray(Negative(reading: 2), holder: nil), .zero)
        XCTAssertEqual(stray(Negative(reading: 2, flare: 0.01)), light * 0.01)
        XCTAssertEqual(stray(Negative(reading: 2, flare: 0)), .zero)
        XCTAssertEqual(Negative(reading: 2, flare: 0.01)
            .strayLight(border: border, frameLight: nil, holder: holder), .zero)
        // The first reading takes none off, whatever it is handed.
        XCTAssertEqual(stray(Negative(flare: 0.01)), .zero)
        XCTAssertEqual(stray(Negative()), .zero)
        // No more than a reading takes, and nothing that is not a number.
        XCTAssertEqual(stray(Negative(reading: 2), holder: SIMD3(0.7, .nan, -1)),
                       SIMD3(ApproximateNegativeScan.flareLimit * 0.8, 0, 0))

        // An edit keeps its flare, and one it could not have is refused.
        let kept = try JSONDecoder().decode(
            Negative.self, from: JSONEncoder().encode(Negative(reading: 2, flare: 0.0125)))
        XCTAssertEqual(kept.flare, 0.0125)
        XCTAssertNil(try JSONDecoder().decode(Negative.self, from: Data(#"{"flare":null}"#.utf8)).flare)
        for invalid in [#"{"flare":0.03}"#, #"{"flare":-0.01}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(Negative.self, from: Data(invalid.utf8)))
        }
        XCTAssertNotEqual(Negative(reading: 2, flare: 0.01).readingKey, Negative(reading: 2).readingKey)

        // A picked neutral is read net of the stray light, as the scan's samples are.
        let picked = Negative(reading: 2, neutral: [0.2, 0.1, 0.05])
        let tones = picked.tones(border: border, denseEnd: nil, flare: holder)
        let read = try XCTUnwrap(tones.picked)
        for c in 0..<3 {
            XCTAssertEqual(read[c], -log10(([0.2, 0.1, 0.05][c] - holder[c]) / (border[c] - holder[c])),
                           accuracy: 1e-6)
        }
        XCTAssertNil(picked.tones(border: border, denseEnd: nil, flare: SIMD3(0.3, 0, 0)).picked)
    }

    func testUpdateReadingMovesAnEditToTheCurrentReading() {
        typealias Negative = WebNativeEdit.Negative
        let roll = ApproximateNegativeScan.RollBalance(colour: [0.9, 1.2], frames: 4)
        let first = Negative(border: [0.8, 0.5, 0.2], roll: roll, scanLight: .rgb)
        XCTAssertFalse(first.isCurrentReading)
        let updated = first.updatedReading(separates: true)
        XCTAssertTrue(updated.isCurrentReading)
        XCTAssertEqual(updated.reading, Negative.currentReading)
        XCTAssertEqual(updated.crosstalk, 0)
        XCTAssertEqual(updated.balance, .roll)
        XCTAssertEqual(updated.border, first.border)
        XCTAssertEqual(updated.roll, roll)
        XCTAssertEqual(updated.scanLight, .rgb)
        // The Colour Separation the edit had is kept, whatever took the scan.
        XCTAssertEqual(Negative().updatedReading(separates: false).crosstalk, 0)
        XCTAssertNil(Negative().updatedReading(separates: false).balance)
        XCTAssertEqual(Negative(crosstalk: 0.4).updatedReading(separates: true).crosstalk, 0.4)
    }

    func testEditsThatReadAlikeShareAKeyAndOthersDoNot() {
        let base = Negative(roll: roll, crosstalk: 0.5, scanLight: .screen, reading: 2, camera: "scanner",
                            balance: .roll, neutral: [0.05, 0.06, 0.03])
        // What a reading does not turn on leaves the key alone.
        var same = base
        same.border = [0.4, 0.6, 0.2]
        same.lightFrame = "lamp"
        same.attachments = ["notes": Data([1])]
        XCTAssertEqual(same.readingKey, base.readingKey)
        var changes: [Negative] = []
        for change in [
            { $0.reading = nil }, { $0.camera = nil }, { $0.balance = .frame }, { $0.neutral = nil },
            { $0.neutral = [0.05, 0.06, 0.031] }, { $0.roll = nil }, { $0.roll?.colour = [0.94, 1.09] },
            { $0.roll?.level = 1.3 }, { $0.roll?.slopes = nil }, { $0.crosstalk = nil },
            { $0.crosstalk = 0.6 }, { $0.scanLight = nil },
        ] as [(inout Negative) -> Void] {
            var changed = base
            change(&changed)
            changes.append(changed)
        }
        XCTAssertEqual(Set(changes.map(\.readingKey) + [base.readingKey]).count, changes.count + 1)
    }

    func testDensitySpaceNeutralizerRespectsBalanceAuthority() throws {
        let colorStock = try XCTUnwrap(FilmStock.presets["gold200"])
        let border = SIMD3<Float>(0.52, 0.30, 0.16)
        let model = NegativeScanModel(stock: colorStock, setup: NegativeScanSetup(light: .white, camera: .generic))
        let log2Ten = log10(Float(2))
        // Physically forward-modeled 16x16 neutral density grid with a 0.78x broadband Red slope
        // deficit + green cast across neutral steps from -1.8 to +1.8 stops.
        var cells: [SIMD4<Float>] = []
        var midRaw = SIMD3<Float>(0.5, 0.7, 0.6)
        var hiRaw = SIMD3<Float>(0.9, 1.2, 1.1)
        for y in 0..<16 {
            let stops = Float(-1.8 + 3.6 * Double(y) / 15.0)
            let filmD = NegativeScanModel.density(
                stock: colorStock, logExposure: stops * log2Ten,
                shift: SIMD3(-0.08 * log2Ten, 0.25 * log2Ten, -0.05 * log2Ten))
            var raw = try XCTUnwrap(model.scannerDensity(density: filmD))
            raw.x *= 0.78
            if y == 8 { midRaw = raw }
            if y == 15 { hiRaw = raw }
            for _ in 0..<16 {
                cells.append(SIMD4(raw.x, raw.y, raw.z, 1.0))
            }
        }
        let grid = ApproximateNegativeScan.DensityGrid(width: 16, height: 16, cells: cells)
        let avg = midRaw
        let dense = hiRaw

        // Default reading 2 frame balance solves upstream red slope gain > 1.1 and neutralizes Duv.
        let v2 = Negative(reading: 2, balanceStrength: 0.68)
        let balAuto = v2.balance(stock: colorStock, border: border,
                                 denseEnd: dense, average: avg, midtone: avg, grid: grid)
        XCTAssertGreaterThan(balAuto.gains.x, 1.10)
        XCTAssertGreaterThan(balAuto.exposure.x, 0.02)

        // Balance none -> unity gains and zero exposure shift.
        var noBal = v2
        noBal.balance = ApproximateNegativeScan.BalanceMode.none
        let balNone = noBal.balance(stock: colorStock, border: border,
                                    denseEnd: dense, average: avg, midtone: avg, grid: grid)
        XCTAssertEqual(balNone.gains.x, 1, accuracy: 1e-5)
        XCTAssertEqual(balNone.gains.z, 1, accuracy: 1e-5)
        XCTAssertEqual(balNone.exposure, .zero)

        // Picked single neutral -> scales linearly with balanceStrength (eyedropper authority).
        var pickedFull = v2
        pickedFull.balanceStrength = 1.0
        pickedFull.neutral = [0.22, 0.14, 0.09]
        var pickedHalf = pickedFull
        pickedHalf.balanceStrength = 0.5
        let bFull = pickedFull.balance(stock: colorStock, border: border,
                                       denseEnd: dense, average: avg, midtone: avg, grid: grid)
        let bHalf = pickedHalf.balance(stock: colorStock, border: border,
                                       denseEnd: dense, average: avg, midtone: avg, grid: grid)
        XCTAssertEqual(bHalf.exposure.x, bFull.exposure.x * 0.5, accuracy: 1e-4)
        XCTAssertEqual(bHalf.exposure.z, bFull.exposure.z * 0.5, accuracy: 1e-4)
    }

    func testMeterRegionDecodesAndTakesPrecedenceOverPictureArea() throws {
        let json = """
        {
          "edit": { "stock": "gold200", "meterRegion": [0.25, 0.30, 0.40, 0.35] },
          "profileRequest": { "medium": "screen" }
        }
        """
        var decoded = try JSONDecoder().decode(WebNativeEdit.self, from: Data(json.utf8))
        decoded.pictureAreaInCrop = SIMD4<Float>(0.1, 0.1, 0.8, 0.8)
        let stock = try XCTUnwrap(FilmStock.presets["gold200"])
        let opts = try decoded.options(for: stock)
        XCTAssertEqual(opts.meterRegion, SIMD4<Float>(0.25, 0.30, 0.40, 0.35))
        XCTAssertTrue(opts.meterRectExplicit)

        decoded.edit.meterRegion = nil
        let fallbackOpts = try decoded.options(for: stock)
        XCTAssertEqual(fallbackOpts.meterRegion, SIMD4<Float>(0.1, 0.1, 0.8, 0.8))
        XCTAssertFalse(fallbackOpts.meterRectExplicit)
    }
}
