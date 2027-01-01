#if canImport(CoreGraphics)
import XCTest
import CoreGraphics
import ImageIO
import FotufilmCore
import FotufilmImaging

final class PrintFrameTests: XCTestCase {
    private func fixture(space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200,
            bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setFillColor(CGColor(colorSpace: space, components: [0.3, 0.5, 0.7, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        context.setFillColor(CGColor(colorSpace: space, components: [0.9, 0.1, 0.05, 1])!)
        context.fill(CGRect(x: 13, y: 27, width: 107, height: 89))
        context.setFillColor(CGColor(colorSpace: space, components: [0.07, 0.8, 0.3, 1])!)
        context.fill(CGRect(x: 213, y: 127, width: 47, height: 63))
        return try XCTUnwrap(context.makeImage())
    }

    private func configuration(_ frame: PrintFrame, format: String = "35mm",
                               paper: PrintPaper = .ektacolorEdge,
                               stock: String = "hp5plus400") -> PrintFrameConfiguration {
        PrintFrameConfiguration(frame: frame, formatID: format, stockID: stock, paper: paper)
    }

    /// A film and medium on which the frame is available.
    private func representative(_ frame: PrintFrame) -> PrintFrameConfiguration {
        configuration(frame, stock: frame == .slideMount ? "velvia50" : "hp5plus400")
    }

    /// The photograph's crop in top-left image coordinates; no frame touches it.
    private func untouched(layout: PrintFrameRenderer.Layout, width: Int, height: Int) -> CGRect {
        CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
               width: CGFloat(width), height: CGFloat(height))
    }

    /// A stand-in for the host's developed piece of film larger than the aperture: `image` in the
    /// middle and a flat developed tone as far beyond it as the gauge's emulsion reaches, at a
    /// 24 mm short side.
    private func film(around image: CGImage, format: String = "35mm",
                      tone: [CGFloat] = [0.05, 0.04, 0.03, 1]) throws
        -> (image: CGImage, margins: UnexposedEdge.Margins) {
        let margins = try XCTUnwrap(UnexposedEdge.Geometry.preset(format))
            .margins(photoWidth: image.width, photoHeight: image.height,
                     pixelsPerMM: Float(min(image.width, image.height)) / 24, carrier: false)
        let space = try XCTUnwrap(image.colorSpace)
        let width = image.width + margins.left + margins.right
        let height = image.height + margins.top + margins.bottom
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: tone)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: margins.left, y: margins.bottom,
                                       width: image.width, height: image.height))
        return (try XCTUnwrap(context.makeImage()), margins)
    }

    /// Renders any frame, handing the Emulsion Border the developed film around the photograph.
    private func render(_ image: CGImage, _ config: PrintFrameConfiguration) throws -> CGImage? {
        guard config.frame == .emulsion else {
            return PrintFrameRenderer.render(image, configuration: config)
        }
        let film = try film(around: image)
        return PrintFrameRenderer.render(film.image, configuration: config, edge: film.margins)
    }

    private func layout(_ image: CGImage, _ config: PrintFrameConfiguration) throws -> PrintFrameRenderer.Layout {
        PrintFrameRenderer.layout(width: image.width, height: image.height, configuration: config,
                                  edge: config.frame == .emulsion ? try film(around: image).margins : nil)
    }

    private func rgb(_ image: CGImage, _ data: Data, _ x: Int, _ y: Int) -> SIMD3<Float> {
        let offset = (y * image.width + x) * 8
        return SIMD3((0..<3).map { channel in
            let i = offset + channel * 2
            return Float(UInt16(data[i]) | UInt16(data[i + 1]) << 8) / 65535
        })
    }

    /// Film Border Positive's inverted scan sets one black point for the whole strip: film that
    /// saw no light inside the gate reads as the rebate beside it, with no step at the picture's
    /// rectangle, and the open perforations stay below both.
    func testFilmPositiveUnexposedPictureMatchesTheRebate() throws {
        let config = configuration(.filmPositive, stock: "portra400")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let (width, height) = (360, 240)
        let margins = try XCTUnwrap(PrintFramePlacement.filmStrip(width: width, height: height,
                                                                  configuration: config))
        let stripWidth = width + margins.left + margins.right
        let stripHeight = height + margins.top + margins.bottom
        let context = try XCTUnwrap(CGContext(data: nil, width: stripWidth, height: stripHeight,
            bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        // The developed strip: no light beyond the gate, and none on the picture's lowest rows.
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0, 0, 0, 1])))
        context.fill(CGRect(x: 0, y: 0, width: stripWidth, height: stripHeight))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0.5, 0.5, 0.5, 1])))
        context.fill(CGRect(x: margins.left, y: margins.bottom + 20, width: width, height: height - 20))
        let strip = try XCTUnwrap(context.makeImage())
        let framed = try XCTUnwrap(PrintFrameRenderer.render(strip, configuration: config, edge: margins))
        XCTAssertEqual(framed.width, stripWidth)
        let data = try XCTUnwrap(framed.dataProvider?.data as Data?)
        let middle = margins.left + width / 2
        let pixelsPerMM = Float(height) / 24
        let unexposed = rgb(framed, data, middle, margins.top + height - 1)
        // 0.3 mm past the gate, short of the perforations 0.7 mm away.
        let rebate = rgb(framed, data, middle, margins.top + height + Int(0.3 * pixelsPerMM))
        let picture = rgb(framed, data, middle, margins.top + height / 2)
        for channel in 0..<3 {
            XCTAssertEqual(unexposed[channel], rebate[channel], accuracy: 2 / 65535)
            // Linear 0.004 in Display P3's curve: near-black, about 13 of 255.
            XCTAssertEqual(rebate[channel], 0.051, accuracy: 0.005)
            // A mid-grey moves by a linear 0.004 of what it lacks of white, not the base's encoding.
            XCTAssertGreaterThan(picture[channel], 0.5)
            XCTAssertLessThan(picture[channel], 0.53)
        }
        // The lower perforations' row, 3.4 mm in from the edge: its open holes are the darkest.
        let row = stripHeight - 1 - Int(3.4 * pixelsPerMM)
        let hole = (0..<stripWidth).map { rgb(framed, data, $0, row) }.min { $0.max() < $1.max() }!
        XCTAssertLessThan(hole.max(), rebate.min() - 0.04)
    }

    func testNoneIsTheOriginalImage() throws {
        let source = try fixture()
        XCTAssertTrue(PrintFrameRenderer.render(source, configuration: configuration(.none)) === source)
    }

    func testEveryFrameAddsSpaceWithoutResizingOrChangingThePhotograph() throws {
        let source = try fixture()
        for frame in PrintFrame.allCases where frame != .none {
            let config = representative(frame)
            XCTAssertEqual(config.frame, frame)
            let layout = try layout(source, config)
            let result = try XCTUnwrap(render(source, config))
            XCTAssertEqual(result.width, Int(layout.size.width))
            XCTAssertEqual(result.height, Int(layout.size.height))
            XCTAssertGreaterThan(result.width, source.width)
            XCTAssertGreaterThan(result.height, source.height)
            XCTAssertEqual(layout.imageRect.size, CGSize(width: source.width, height: source.height))
            XCTAssertEqual(result.bitsPerComponent, 16)
            XCTAssertEqual(result.colorSpace, source.colorSpace)
            // CGImage cropping uses top-left coordinates; the layout uses bottom-left.
            let crop = untouched(layout: layout, width: source.width, height: source.height)
            XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(source),
                           "\(frame) changed the photograph")
        }
    }

    func testTextureIsRepeatableAndStylesAreDistinct() throws {
        let source = try fixture()
        var signatures = Set<Data>()
        for frame in PrintFrame.allCases {
            let a = try XCTUnwrap(render(source, representative(frame)))
            let b = try XCTUnwrap(render(source, representative(frame)))
            let bytes = try pixels(a)
            XCTAssertEqual(bytes, try pixels(b))
            signatures.insert(bytes)
        }
        XCTAssertEqual(signatures.count, PrintFrame.allCases.count)
    }

    func testPhysicalFilmSizesAndPerforationPatterns() throws {
        let still = try XCTUnwrap(FilmBorderGeometry.preset("35mm"))
        XCTAssertEqual(still.widthMM, 38)
        XCTAssertEqual(still.heightMM, 35)
        XCTAssertEqual(still.apertureWidth, 36)
        XCTAssertEqual(still.apertureHeight, 24)
        XCTAssertEqual(still.perforation, .kodakStandard)
        XCTAssertEqual(still.pitchMM, 4.75)
        XCTAssertEqual(still.rows, 2)
        let respooled = FilmBorderGeometry.preset("35mm", motionPictureStock: true)
        XCTAssertEqual(respooled?.perforation, .bellHowell)
        XCTAssertEqual(respooled?.pitchMM, 4.74)
        let cine = try XCTUnwrap(FilmBorderGeometry.preset("super35"))
        XCTAssertEqual(cine.widthMM, 35)
        XCTAssertEqual(cine.heightMM / cine.pitchMM, 4, accuracy: 0.001)
        XCTAssertEqual(cine.perforation, .bellHowell)
        XCTAssertEqual(FilmBorderGeometry.preset("16mm")?.rows, 1)
        XCTAssertEqual(FilmBorderGeometry.preset("super8")?.rows, 1)
        XCTAssertEqual(FilmBorderGeometry.preset("8mm")?.rows, 1)
        XCTAssertEqual(FilmBorderGeometry.preset("standard16")?.rows, 2)
        let large = try XCTUnwrap(FilmBorderGeometry.preset("65mm"))
        XCTAssertEqual(large.heightMM / large.pitchMM, 5, accuracy: 0.001)
        XCTAssertNil(FilmBorderGeometry.preset("120")?.perforation)
        XCTAssertNil(FilmBorderGeometry.preset("4x5")?.perforation)
    }

    /// Every movie gate stands clear of its film's perforations, but for the 8 mm ones, whose picture
    /// runs a little under them; and it is the gauge's own frame.
    func testMovieGatesStandByTheirPerforations() throws {
        for format in ["8mm", "super8", "16mm", "standard16", "academy35", "super35", "65mm"] {
            let film = try XCTUnwrap(FilmBorderGeometry.preset(format), format)
            let gauge = try XCTUnwrap(FilmFormat.preset(id: format), format)
            XCTAssertTrue(gauge.isMotionPicture, format)
            let hole = try XCTUnwrap(film.perforation, format).dimensions
            let under = hole.edge + hole.width - film.apertureX
            XCTAssertEqual(film.perforationsCutPicture, under > 0, format)
            if ["8mm", "super8"].contains(format) {
                XCTAssertGreaterThan(under, 0.03, format)
                XCTAssertLessThan(under, 0.11, format)
            } else {
                XCTAssertLessThanOrEqual(under, 0, format)
            }
            XCTAssertLessThanOrEqual(film.apertureX + film.apertureWidth,
                                     film.widthMM - (film.rows == 2 ? hole.edge + hole.width : 0), format)
            XCTAssertEqual(film.apertureY * 2 + film.apertureHeight, film.heightMM, accuracy: 0.001, format)
            XCTAssertEqual(film.apertureHeight, Double(gauge.frameHeightMM), accuracy: 0.05, format)
            XCTAssertEqual(film.apertureWidth / film.apertureHeight, Double(gauge.frameAspectRatio),
                           accuracy: 0.03, format)
        }
    }

    /// The hole is cut into the picture laid beside it, white over a scan bed and black in an
    /// inverted scan unless that is lit too.
    func testAnEightMillimetreHoleReachesIntoThePicture() throws {
        let width = 579, height = 401
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let picture = try XCTUnwrap(context.makeImage())
        let positive = configuration(.filmPositive, format: "super8", stock: "vision500t")
        for (frame, hole) in [(configuration(.film, format: "super8", stock: "vision500t"), 0.9 ... 1),
                              (positive, 0 ... 0.01), (positive.litThroughHoles(), 0.9 ... 1)]
            as [(PrintFrameConfiguration, ClosedRange<Double>)] {
            let framed = try XCTUnwrap(PrintFrameRenderer.render(picture, configuration: frame))
            let opening = PrintFrameRenderer.layout(width: width, height: height, configuration: frame).imageRect
            let read = try XCTUnwrap(CGContext(
                data: nil, width: framed.width, height: framed.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            read.draw(framed, in: CGRect(x: 0, y: 0, width: framed.width, height: framed.height))
            let bytes = try XCTUnwrap(read.data).assumingMemoryBound(to: UInt8.self)
            func red(_ x: CGFloat, _ y: CGFloat) -> Double {
                Double(bytes[(framed.height - 1 - Int(y)) * read.bytesPerRow + Int(x) * 4]) / 255
            }
            XCTAssertTrue(hole.contains(red(opening.minX + 1, opening.midY)), "\(red(opening.minX + 1, opening.midY))")
            XCTAssertEqual(red(opening.minX + 12, opening.midY), 0, accuracy: 0.02)
            XCTAssertEqual(red(opening.minX + 1, opening.minY + 20), 0, accuracy: 0.02)
        }
    }

    func testAnotherGateOnTheSameFilmKeepsItsEdgePrinting() {
        for (format, film) in [("standard16", "16mm"), ("academy35", "super35")] {
            let marks = configuration(.film, format: format, stock: "vision500t").edgePrinting?.marks
            XCTAssertNotNil(marks, format)
            XCTAssertEqual(marks, configuration(.film, format: film, stock: "vision500t").edgePrinting?.marks)
        }
    }

    func testCropsFitPhysicalAperturesWithoutStretchingTheFilm() {
        for format in ["35mm", "8mm", "standard16", "academy35", "65mm", "super35", "16mm", "super8", "120", "4x5"] {
            let config = configuration(.film, format: format)
            for (w, h) in [(200, 300), (300, 200), (1, 1), (300, 300), (500, 100)] {
                let layout = PrintFrameRenderer.layout(width: w, height: h, configuration: config)
                XCTAssertEqual(layout.imageRect.size, CGSize(width: w, height: h))
                XCTAssertTrue(CGRect(origin: .zero, size: layout.size).contains(layout.imageRect))
                let geometry = config.geometry!
                let expectedWidth = layout.rotated ? geometry.heightMM : geometry.widthMM
                let expectedHeight = layout.rotated ? geometry.widthMM : geometry.heightMM
                XCTAssertEqual(layout.size.width / layout.pixelsPerMM, expectedWidth,
                               accuracy: 1 / layout.pixelsPerMM)
                XCTAssertEqual(layout.size.height / layout.pixelsPerMM, expectedHeight,
                               accuracy: 1 / layout.pixelsPerMM)
            }
        }
    }

    func testPaperRequiresARealReflectionPaperAndFollowsItsBaseAndLamp() {
        for paper in [PrintPaper.screen, .negative, .labScan, .telecine, .vision2383, .vision2393, .eternaCP,
                      .exr5386, .agfaCP30, .eternaCP3521XD] {
            XCTAssertEqual(configuration(.paper, paper: paper).frame, .none)
        }
        let edge = configuration(.paper)
        let endura = configuration(.paper, paper: .enduraPremier)
        let warm = PrintFrameConfiguration(frame: .paper, formatID: "35mm", stockID: "hp5plus400",
                                          paper: .ektacolorEdge, viewingKelvin: 2856)
        // Clear paper is the print's own white, under whatever lamp the print is read by — the
        // same white the photograph's highlights reach.
        for base in [edge.baseRGB, endura.baseRGB, warm.baseRGB] {
            for channel in 0..<3 { XCTAssertEqual(base[channel], 1, accuracy: 1e-4) }
        }
        // The dye a fully exposed rebate carries is the paper's own and meets the lamp.
        func rebate(_ paper: PrintPaper, _ kelvin: Float?) -> SIMD3<Float> {
            PrintFrameConfiguration(frame: .carrier, formatID: "35mm", stockID: "hp5plus400",
                                    paper: paper, viewingKelvin: kelvin).rebateRGB
        }
        XCTAssertNotEqual(rebate(.ektacolorEdge, nil), rebate(.enduraPremier, nil))
        XCTAssertNotEqual(rebate(.ektacolorEdge, nil), rebate(.ektacolorEdge, 2856))
        XCTAssertTrue(edge.detail.contains(PrintPaper.ektacolorEdge.name))
        XCTAssertNil(edge.geometry)
    }

    func testEmulsionNeedsAFilmOnARollOrSheetGauge() {
        for format in ["35mm", "120", "4x5", "super35", "16mm"] {
            let config = configuration(.emulsion, format: format, paper: .screen, stock: "portra400")
            XCTAssertEqual(config.frame, .emulsion, format)
            XCTAssertNil(config.geometry)
            XCTAssertNil(config.sheetNotches)
            XCTAssertNil(config.edgePrinting)
            XCTAssertTrue(config.detail.hasSuffix("unexposed edge"), config.detail)
        }
        // No film means no emulsion; integral instant film has its mask there instead.
        for (format, stock) in [("35mm", "original"), ("instaxmini", "portra400"), ("unknown", "portra400"),
                                ("35mm", "invalid")] {
            let config = configuration(.emulsion, format: format, paper: .screen, stock: stock)
            XCTAssertEqual(config.frame, .none, "\(format) \(stock)")
            XCTAssertEqual(config.detail, "Choose a film and a roll or sheet film format.")
        }
        let none = PrintFrameConfiguration(frame: .emulsion, formatID: nil, stockID: "portra400", paper: .screen)
        XCTAssertEqual(none.frame, .none)
    }

    func testEmulsionMarginUsesPaperWhiteAndPreservesItsViewingLight() {
        for paper in [PrintPaper.ektacolorEdge, .enduraPremier, .crystalArchive] {
            for kelvin in [Float(2856), 5000, 6500] {
                let emulsion = PrintFrameConfiguration(frame: .emulsion, formatID: "35mm",
                    stockID: "portra400", paper: paper, viewingKelvin: kelvin)
                let sheet = PrintFrameConfiguration(frame: .paper, formatID: "35mm",
                    stockID: "portra400", paper: paper, viewingKelvin: kelvin)
                XCTAssertEqual(emulsion.frame, .emulsion)
                XCTAssertEqual(emulsion.baseRGB, sheet.baseRGB)
            }
        }
        for paper in [PrintPaper.screen, .negative, .labScan, .vision2383] {
            let config = configuration(.emulsion, paper: paper)
            XCTAssertEqual(config.frame, .emulsion)
            XCTAssertEqual(config.baseRGB, SIMD3(repeating: 0.91))
        }
    }

    func testEmulsionMarginIsThePaperBeyondTheCarrierAsDeveloped() throws {
        let source = try fixture()
        let config = configuration(.emulsion, paper: .screen)
        let developed = try film(around: source, tone: [0.9, 0.8, 0.7, 1])
        let band = developed.margins
        let carried = UnexposedEdge.Margins(left: band.left, right: band.right, top: band.top,
                                            bottom: band.bottom, carrier: 2)
        let result = try XCTUnwrap(PrintFrameRenderer.render(developed.image, configuration: config,
                                                             edge: carried))
        let data = try pixels(result)
        let paper = rgb(result, data, 0, 0)
        XCTAssertEqual(paper.x, 0.9, accuracy: 0.002)
        XCTAssertEqual(paper.z, 0.7, accuracy: 0.002)
        let layout = PrintFrameRenderer.layout(width: source.width, height: source.height,
                                               configuration: config, edge: carried)
        let left = Int(layout.imageRect.minX) - band.left
        XCTAssertEqual(rgb(result, data, left - 1, 100), rgb(result, data, left, 100),
                       "no seam where the developed film meets the margin")
    }

    func testEmulsionPrintsTheDevelopedFilmInsideTheMargin() throws {
        let source = try fixture()
        let config = configuration(.emulsion, paper: .screen)
        XCTAssertNil(PrintFrameRenderer.render(source, configuration: config),
                     "the band is the film's develop; the renderer does not draw one")
        // 300 × 200 at 24 mm: 1.0 mm along the roll is 8 px, 0.696 mm across is 6 px.
        let film = try film(around: source)
        XCTAssertEqual(film.margins, .init(left: 8, right: 8, top: 6, bottom: 6))
        let layout = try layout(source, config)
        let horizontal = ceil(200 * 0.07), vertical = ceil(200 * 0.11)
        XCTAssertEqual(layout.size, CGSize(width: 300 + 16 + 2 * horizontal, height: 200 + 12 + 2 * vertical))
        XCTAssertEqual(layout.imageRect, CGRect(x: horizontal + 8, y: vertical + 6, width: 300, height: 200))
        let result = try XCTUnwrap(render(source, config))
        XCTAssertEqual(result.width, Int(layout.size.width))
        let data = try pixels(result)
        let left = Int(layout.imageRect.minX), top = Int(layout.size.height - layout.imageRect.maxY)
        let tone = rgb(result, data, left - 8, top - 6)
        XCTAssertEqual(tone.x, 0.05, accuracy: 0.002)
        // The whole film goes down as developed: the band, corners included, and the photograph.
        for (x, y) in [(-8, -6), (-1, -1), (150, -6), (150, -1), (307, 100), (-8, 205), (307, 205),
                       (150, 200), (-1, 100), (300, 0)] {
            XCTAssertEqual(rgb(result, data, left + x, top + y), tone, "(\(x), \(y))")
        }
        let original = try pixels(source)
        XCTAssertEqual(rgb(result, data, left, top), rgb(source, original, 0, 0))
        XCTAssertEqual(rgb(result, data, left + 299, top + 199), rgb(source, original, 299, 199))
        // Beyond the film is the clean paper margin.
        let white = rgb(result, data, 0, 0)
        XCTAssertGreaterThan(white.x, 0.9)
        for (x, y) in [(left - 9, 100), (left + 308, 100), (150, top - 7), (150, top + 206)] {
            XCTAssertEqual(rgb(result, data, x, y), white, "(\(x), \(y))")
        }
        // A wider gauge's film widens the print by its own margins.
        let sheet = try self.film(around: source, format: "4x5")
        let wide = try XCTUnwrap(PrintFrameRenderer.render(sheet.image, configuration: config,
                                                           edge: sheet.margins))
        XCTAssertEqual(wide.width, 300 + sheet.margins.left + sheet.margins.right + 2 * Int(horizontal))
        XCTAssertGreaterThan(sheet.margins.left, film.margins.left)
    }

    func testNotchPatternsFollowTheStockOnlyOnSheetFilm() throws {
        let fp4 = configuration(.film, format: "4x5", stock: "fp4plus125")
        let hp5 = configuration(.film, format: "4x5")
        let fp4Code = try XCTUnwrap(fp4.sheetNotches)
        let hp5Code = try XCTUnwrap(hp5.sheetNotches)
        XCTAssertEqual(fp4Code.notches.count, 3)
        XCTAssertEqual(hp5Code.notches.count, 3)
        XCTAssertLessThan(fp4Code.notches[1].position, hp5Code.notches[1].position)
        XCTAssertEqual(fp4Code.notches[0], hp5Code.notches[0])
        XCTAssertEqual(fp4Code.notches[2], hp5Code.notches[2])
        XCTAssertNil(configuration(.film, format: "120").sheetNotches)
        let image = try fixture()
        XCTAssertNotEqual(try pixels(XCTUnwrap(PrintFrameRenderer.render(image, configuration: fp4))),
                          try pixels(XCTUnwrap(PrintFrameRenderer.render(image, configuration: hp5))))
    }

    func testFilmBorderColourFollowsTheStocksOwnBaseAndReversalDensity() throws {
        let portra = configuration(.film, stock: "portra400")
        let gold = configuration(.film, stock: "gold200")
        let monochrome = configuration(.film, stock: "hp5plus400")
        let reversal = configuration(.film, stock: "ektachromee100")
        XCTAssertNotEqual(portra.baseRGB, gold.baseRGB)
        XCTAssertNotEqual(portra.baseRGB, monochrome.baseRGB)
        XCTAssertGreaterThan(portra.baseRGB.x, portra.baseRGB.z)
        XCTAssertGreaterThan(monochrome.baseRGB.x, reversal.baseRGB.x)
        XCTAssertLessThan(reversal.baseRGB.x, 0.05)
        XCTAssertEqual(max(portra.baseRGB.x, portra.baseRGB.y, portra.baseRGB.z),
                       SpectralRuntime.lightBoxBaseLevel, accuracy: 0.00001)
        let warm = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                           paper: .ektacolorEdge, viewingKelvin: 2856)
        XCTAssertNotEqual(warm.baseRGB, portra.baseRGB)
        let scanner = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                              paper: .negative, negativeViewing: .scanner)
        XCTAssertEqual(scanner.baseRGB, SIMD3(repeating: 1))
        let image = try fixture()
        XCTAssertNotEqual(try pixels(XCTUnwrap(PrintFrameRenderer.render(image, configuration: portra))),
                          try pixels(XCTUnwrap(PrintFrameRenderer.render(image, configuration: gold))))
    }

    func testStockNotchMetadataSurvivesCodingAndRejectsInvalidGeometry() throws {
        let definition = try XCTUnwrap(FilmStock.presetDefinitions["hp5plus400"])
        let restored = try JSONDecoder().decode(FilmStockDefinition.self,
                                                from: JSONEncoder().encode(definition))
        XCTAssertEqual(restored.sheetNotches, definition.sheetNotches)
        try restored.validate()
        var invalid = restored
        invalid.sheetNotches?.notches[0].position = .nan
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.sheetNotches?.notches[1].position = 0
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.sheetNotches?.source = "not-a-source"
        XCTAssertThrowsError(try invalid.validate())
    }

    func testUnsupportedFilmDoesNotInventAGaugeOrNotches() {
        XCTAssertEqual(configuration(.film, format: "unknown").frame, .none)
        XCTAssertEqual(configuration(.film, stock: "no-film").frame, .none)
        XCTAssertEqual(configuration(.film, format: "instaxmini").frame, .none)
        XCTAssertEqual(configuration(.film, format: "35mm", stock: "instaxmini").frame, .none)
        XCTAssertNil(configuration(.film, format: "4x5", stock: "portra400").sheetNotches)
    }

    func testEdgeInscriptionsFollowStockAndGaugeWithoutInventingOtherMaterials() throws {
        // The stock's inscription leads its marks, which may letter it in more than one face.
        func inscription(_ config: PrintFrameConfiguration) -> String? {
            config.edgePrinting.map {
                $0.marks.prefix { !["1", "1A", "2"].contains($0.text) || $0.face == nil && $0.yMM > 10 && $0.text == "2" }
                    .map(\.text).filter { !["41", "►", "◄", "➤"].contains($0) }.joined().replacingOccurrences(of: " ", with: "")
            }
        }
        XCTAssertEqual(inscription(configuration(.film, stock: "portra400")), "KODAKPORTRA400")
        XCTAssertEqual(inscription(configuration(.film)), "ILFORDHP5PLUS")
        XCTAssertEqual(inscription(configuration(.film, stock: "velvia50")), "FUJIRVP50")
        for (stock, code, prefix) in [("vision500t", "5219", "EJ"), ("vision250d", "5207", "EN")] {
            XCTAssertEqual(inscription(configuration(.film, format: "super35", stock: stock)), code)
            XCTAssertEqual(inscription(configuration(.film, format: "16mm", stock: stock)), prefix)
            XCTAssertNil(configuration(.film, format: "120", stock: stock).edgePrinting)
        }
        for (stock, format, text) in [("gold200", "35mm", "KODAK GB 200-7"), ("gold200", "120", "KODAK 200"),
                                      ("ektachromee100", "120", "KODAK E100"), ("provia100f", "35mm", "FUJI RDPIII"),
                                      ("pro400h", "120", "FUJI PRO400H"), ("delta3200", "120", "ILFORD DELTA 3200 PRO"),
                                      ("eterna500", "16mm", "FN73"), ("verita200d", "super35", "5206"),
                                      ("fuji200", "35mm", "FUJI 200"), ("fuji400", "35mm", "FUJI 400"),
                                      ("vision50d", "16mm", "ER"), ("vision200t", "super35", "5213"),
                                      ("vision500t5279", "super35", "5279"), ("exr100t", "super35", "5248"),
                                      ("eternavivid160", "35mm", "FN43 FUJI 160"),
                                      ("vision500t5279", "16mm", "KU"), ("exr100t", "16mm", "KM"),
                                      ("vision2500t5218", "super35", "5218"), ("vision2500t5218", "16mm", "EH"),
                                      ("vision2expression500t", "super35", "5229"),
                                      ("vision2expression500t", "16mm", "EB"),
                                      ("hie", "35mm", "KODAK HIE"), ("f250", "35mm", "FN52 FUJI F-250"), ("f250", "16mm", "FN52")] {
            XCTAssertEqual(inscription(configuration(.film, format: format, stock: stock)),
                           text.replacingOccurrences(of: " ", with: ""), stock)
        }
        for (stock, name) in [("portra160", "KODAKPORTRA160"), ("portra800", "KODAKPORTRA800"),
                              ("portra160nc", "KODAKPORTRA160NC"), ("portra160vc", "KODAKPORTRA160VC"),
                              ("portra400nc", "KODAKPORTRA400NC"), ("portra400vc", "KODAKPORTRA400VC"),
                              ("ultracolor400", "KODAKPORTRA400UC"), ("panfplus50", "ILFORDPANFPLUS"),
                              ("sfx200", "ILFORDSFX200")] {
            for format in ["35mm", "120"] {
                XCTAssertEqual(inscription(configuration(.film, format: format, stock: stock)), name, stock)
            }
        }
        // Ultra Color 100UC's legend is not documented: numbers and a DX code, no name.
        XCTAssertEqual(inscription(configuration(.film, stock: "ultracolor100")), "")
        XCTAssertNotNil(configuration(.film, stock: "ultracolor100").edgePrinting?.dx)
        // Stocks without a documented inscription, and respools sold without one, stay unlettered.
        for stock in ["acros100", "aerocolor2460", "aerochrome1443", "cinestill400d", "agfachrome50"] {
            XCTAssertNil(configuration(.film, stock: stock).edgePrinting, stock)
        }
        XCTAssertNil(configuration(.film, format: "120", stock: "superia400").edgePrinting)
        XCTAssertNil(configuration(.film, format: "4x5", stock: "portra400").edgePrinting)
        XCTAssertNil(configuration(.film, format: "super8", stock: "vision500t").edgePrinting)
        XCTAssertNil(configuration(.film, stock: "no-film").edgePrinting)
        XCTAssertNil(configuration(.paper, stock: "portra400").edgePrinting)
        XCTAssertNil(configuration(.none, stock: "portra400").edgePrinting)
        XCTAssertNil(configuration(.film, format: "instaxmini", stock: "instaxmini").edgePrinting)
    }

    func testPositiveFilmBorderIsTheInvertedScanOfANegativeStrip() throws {
        for id in ["portra400", "hp5plus400", "vision500t", "gold200"] {
            let negative = configuration(.film, stock: id)
            let positive = configuration(.filmPositive, stock: id)
            XCTAssertEqual(positive.frame, .filmPositive, id)
            XCTAssertEqual(positive.geometry, negative.geometry)
            XCTAssertEqual(positive.edgePrinting, negative.edgePrinting)
            XCTAssertNil(positive.margin)
            // A dark neutral rebate, lettering among the picture's tones and holes clipped to
            // black. The printer's light scans amber on a colour film and neutral on silver.
            XCTAssertEqual(positive.baseRGB, PrintFrameConfiguration.invertedBaseRGB)
            XCTAssertEqual(positive.cutoutRGB, .zero)
            XCTAssertEqual(negative.cutoutRGB, PrintFrameConfiguration.scanBedRGB)
            for channel in 0..<3 {
                XCTAssertGreaterThan(positive.edgeRGB[channel], 0.1, id)
                XCTAssertLessThan(positive.edgeRGB[channel], 0.8, id)
            }
            if id == "hp5plus400" {
                XCTAssertEqual(positive.edgeRGB.x, positive.edgeRGB.z, id)
            } else {
                XCTAssertGreaterThan(positive.edgeRGB.x, positive.edgeRGB.y * 1.5, id)
                XCTAssertGreaterThan(positive.edgeRGB.y, positive.edgeRGB.z * 1.5, id)
            }
            XCTAssertTrue(positive.detail.contains("inverted scan"))
        }
        // A transparency's Film Border is already positive; instant film has no rebate.
        XCTAssertEqual(configuration(.filmPositive, stock: "velvia50").frame, .none)
        XCTAssertEqual(configuration(.filmPositive, format: "instaxmini", stock: "instaxmini").frame, .none)
        XCTAssertEqual(configuration(.filmPositive, stock: "no-film").frame, .none)
        XCTAssertEqual(configuration(.filmPositive, format: "120", stock: "portra400").frame, .filmPositive)
        XCTAssertNotNil(configuration(.filmPositive, format: "4x5", stock: "hp5plus400").sheetNotches)
        // The scan does not follow the paper's viewing lamp.
        let warm = PrintFrameConfiguration(frame: .filmPositive, formatID: "35mm", stockID: "portra400",
                                           paper: .ektacolorEdge, viewingKelvin: 2856)
        XCTAssertEqual(warm.edgeRGB, configuration(.filmPositive, stock: "portra400").edgeRGB)

        let config = configuration(.filmPositive, stock: "portra400")
        let photo = try fixture()
        let layout = PrintFrameRenderer.layout(width: photo.width, height: photo.height, configuration: config)
        let result = try XCTUnwrap(PrintFrameRenderer.render(photo, configuration: config))
        let crop = CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
                          width: CGFloat(photo.width), height: CGFloat(photo.height))
        XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(photo))
        let g = try XCTUnwrap(config.geometry)
        let hole = try XCTUnwrap(g.perforation?.dimensions)
        // The middle of the first lower perforation, in image pixels from the top left.
        let x = (g.pitchMM / 2) * layout.pixelsPerMM, y = layout.size.height - (hole.edge + hole.height / 2) * layout.pixelsPerMM
        let holePixel = try pixels(XCTUnwrap(result.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))))
        XCTAssertEqual(holePixel.prefix(6), Data(repeating: 0, count: 6))
    }

    func testFilmBorderDevelopsItsWholeStripAndLettersAndPunchesIt() throws {
        // The strip is the frame's whole canvas around the photograph, at both orientations.
        for (width, height) in [(300, 200), (200, 300), (150, 150)] {
            for format in ["35mm", "120", "super35", "16mm", "4x5"] {
                let config = configuration(.film, format: format, stock: "portra400")
                let margins = try XCTUnwrap(PrintFramePlacement.filmStrip(width: width, height: height,
                                                                         configuration: config))
                let placement = PrintFramePlacement.layout(width: width, height: height, configuration: config)
                XCTAssertEqual(Double(width + margins.left + margins.right), placement.size.width)
                XCTAssertEqual(Double(height + margins.top + margins.bottom), placement.size.height)
                XCTAssertEqual(Double(margins.left), placement.image.x)
                XCTAssertEqual(Double(margins.bottom), placement.image.y)
                XCTAssertEqual(margins.carrier, 0)
            }
        }
        XCTAssertNotNil(PrintFramePlacement.filmStrip(width: 300, height: 200,
                                                      configuration: configuration(.filmPositive, stock: "portra400")))
        for config in [configuration(.paper), configuration(.emulsion), configuration(.none),
                       configuration(.film, format: "instaxmini", stock: "instaxmini")] {
            XCTAssertNil(PrintFramePlacement.filmStrip(width: 300, height: 200, configuration: config))
        }

        // A developed strip: noise standing for grain over the whole piece of film.
        let config = configuration(.film, stock: "portra400")
        let margins = try XCTUnwrap(PrintFramePlacement.filmStrip(width: 300, height: 200, configuration: config))
        let (width, height) = (300 + margins.left + margins.right, 200 + margins.top + margins.bottom)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        var state: UInt32 = 1
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1664525 &+ 1013904223
                let grain = 0.6 + 0.1 * CGFloat(state >> 24) / 255
                context.setFillColor(CGColor(colorSpace: space, components: [grain, grain * 0.8, grain * 0.6, 1])!)
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let developed = try XCTUnwrap(context.makeImage())
        let framed = try XCTUnwrap(PrintFrameRenderer.render(developed, configuration: config, edge: margins))
        XCTAssertEqual([framed.width, framed.height], [width, height])
        let layout = PrintFrameRenderer.layout(width: 300, height: 200, configuration: config)
        let photo = CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
                           width: 300, height: 200)
        XCTAssertEqual(try pixels(XCTUnwrap(framed.cropping(to: photo))),
                       try pixels(XCTUnwrap(developed.cropping(to: photo))))
        // The rebate keeps the developed grain; the holes are punched to the scan bed.
        let corner = CGRect(x: 0, y: framed.height - 4, width: 12, height: 4)
        XCTAssertEqual(try pixels(XCTUnwrap(framed.cropping(to: corner))),
                       try pixels(XCTUnwrap(developed.cropping(to: corner))))
        let g = try XCTUnwrap(config.geometry), hole = try XCTUnwrap(g.perforation?.dimensions)
        let x = (g.pitchMM / 2) * layout.pixelsPerMM
        let y = layout.size.height - (hole.edge + hole.height / 2) * layout.pixelsPerMM
        let holePixel = try pixels(XCTUnwrap(framed.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))))
        XCTAssertGreaterThan(holePixel[1], 0xF0)
        // The lettering darkens the developed rebate under it.
        let printing = try XCTUnwrap(config.edgePrinting?.marks.first)
        let letters = CGRect(x: printing.xMM * layout.pixelsPerMM,
                             y: layout.size.height - (printing.yMM + printing.heightMM) * layout.pixelsPerMM,
                             width: printing.widthMM * layout.pixelsPerMM,
                             height: printing.heightMM * layout.pixelsPerMM).integral
        func mean(_ image: CGImage) throws -> Double {
            let bytes = try pixels(image)
            var total = 0.0
            for i in stride(from: 0, to: bytes.count, by: 8) { total += Double(bytes[i + 3]) }
            return total / Double(bytes.count / 8)
        }
        XCTAssertLessThan(try mean(XCTUnwrap(framed.cropping(to: letters))),
                          try mean(XCTUnwrap(developed.cropping(to: letters))) - 2)
        // A develop that is not the strip's size is refused rather than misplaced.
        XCTAssertNil(PrintFrameRenderer.render(try fixture(), configuration: config, edge: margins))
    }

    func testDXEdgeBarcodeEncodesTheStocksNumberAndFrame() throws {
        func string(_ cells: [Bool]) -> String { String(cells.map { $0 ? "1" : "0" }) }
        // The worked examples of the published decoders: 79-15 at frame 23, 95-14 at frame 5.
        let wiki = DXEdgeCode(part1: 79, part2: 15, source: "https://en.wikipedia.org/wiki/DX_number")
        XCTAssertEqual(string(wiki.cells(frame: 23, half: false).data), "1010101001111011110101110010101")
        let portra160 = DXEdgeCode(part1: 95, part2: 14, source: "https://example.com")
        XCTAssertEqual(string(portra160.cells(frame: 5, half: false).data), "1010101011111011100001010010101")
        XCTAssertEqual(string(portra160.cells(frame: 5, half: true).clock), "1111101010101010101010101010111")
        // The half-frame flag flips the even parity over the data bits.
        let half = portra160.cells(frame: 5, half: true).data
        XCTAssertEqual(half.count, 31)
        XCTAssertTrue(half[24])
        XCTAssertFalse(half[26])

        let config = configuration(.film, stock: "portra400")
        XCTAssertEqual(config.edgePrinting?.dx?.part1, 95)
        XCTAssertFalse(config.edgeBars.isEmpty)
        let printing = try XCTUnwrap(config.edgePrinting)
        for bar in config.edgeBars {
            // The bars run from the film's edge up between the lower perforations, whose holes
            // are punched through them, and stay clear of the rail's numbers.
            XCTAssertGreaterThanOrEqual(bar.yMM, 0)
            XCTAssertLessThanOrEqual(bar.yMM + bar.heightMM, 2.2)
            for mark in printing.marks where mark.yMM < 2.01 {
                XCTAssertTrue(bar.xMM >= mark.xMM + mark.widthMM || bar.xMM + bar.widthMM <= mark.xMM,
                              "\(bar) crosses \(mark.text)")
            }
        }
        // The two tracks touch, and the half frame's code is half a frame on.
        XCTAssertEqual(DXEdgeCode.dataTrackMM.upperBound, DXEdgeCode.clockTrackMM.lowerBound)
        let clock = config.edgeBars.filter { $0.yMM == DXEdgeCode.clockTrackMM.lowerBound }
        XCTAssertEqual(clock[clock.count / 2].xMM - clock[0].xMM, 19, accuracy: 1e-9)
        for (stock, part1, part2) in [("gold200", 96, 12), ("fuji400", 95, 7)] {
            let dx = configuration(.film, stock: stock).edgePrinting?.dx
            XCTAssertEqual([dx?.part1, dx?.part2], [part1, part2], stock)
        }
        XCTAssertNotNil(config.barcodeTransmission)
        XCTAssertFalse(configuration(.filmPositive, stock: "portra400").edgeBars.isEmpty)
        // Only 135 negatives with a documented number carry one.
        XCTAssertTrue(configuration(.film, format: "120", stock: "portra400").edgeBars.isEmpty)
        XCTAssertTrue(configuration(.film, stock: "velvia50").edgeBars.isEmpty)
        XCTAssertTrue(configuration(.film, stock: "trix400").edgeBars.isEmpty)
        XCTAssertTrue(configuration(.paper, stock: "portra400").edgeBars.isEmpty)

        var invalid = try XCTUnwrap(FilmStock.presetDefinitions["portra400"])
        try invalid.validate()
        invalid.edgePrinting?[0].dx?.part1 = 128
        XCTAssertThrowsError(try invalid.validate())
        invalid = try XCTUnwrap(FilmStock.presetDefinitions["portra400"])
        invalid.edgePrinting?[1].dx = DXEdgeCode(part1: 95, part2: 13, source: "https://example.com")
        XCTAssertThrowsError(try invalid.validate()) // 120 carries no DX barcode

        // The bars are drawn on the rail.
        let photo = try fixture()
        let layout = PrintFrameRenderer.layout(width: photo.width, height: photo.height, configuration: config)
        let framed = try XCTUnwrap(PrintFrameRenderer.render(photo, configuration: config))
        let bar = try XCTUnwrap(config.edgeBars.max { $0.widthMM < $1.widthMM })
        let box = CGRect(x: (bar.xMM + bar.widthMM / 2) * layout.pixelsPerMM,
                         y: layout.size.height - (bar.yMM + bar.heightMM / 2) * layout.pixelsPerMM,
                         width: 1, height: 1)
        let base = CGRect(x: 1, y: layout.size.height - 1.0 * layout.pixelsPerMM, width: 1, height: 1)
        XCTAssertLessThan(try pixels(XCTUnwrap(framed.cropping(to: box)))[3],
                          try pixels(XCTUnwrap(framed.cropping(to: base)))[3])
    }

    func testFrameNumberRenumbersTheCutAndItsBarcodeAndEdgePrintingCanBeHidden() throws {
        let recorded = configuration(.film, stock: "portra400")
        XCTAssertEqual(recorded.frameNumber, 1)
        let twelve = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                             paper: .ektacolorEdge, frameNumber: 12)
        XCTAssertEqual(twelve.frameNumber, 12)
        let before = try XCTUnwrap(recorded.edgePrinting?.marks)
        let after = try XCTUnwrap(twelve.edgePrinting?.marks)
        XCTAssertEqual(after.map(\.text), before.map {
            switch $0.text { case "1": "12"; case "1A": "12A"; default: $0.text }
        })
        for (old, new) in zip(before, after) {
            // A wider number grows back from its right edge, clear of the barcode after it.
            XCTAssertEqual(new.xMM + new.widthMM, old.xMM + old.widthMM, accuracy: 1e-9)
            XCTAssertEqual(new.yMM, old.yMM)
            XCTAssertEqual(new.widthMM, old.widthMM * Double(new.text.count) / Double(old.text.count),
                           accuracy: 1e-9)
        }
        // The DX barcode encodes the same frame.
        let dx = try XCTUnwrap(twelve.edgePrinting?.dx)
        XCTAssertEqual(twelve.edgeBars, twelve.edgePrinting?.barcode(frame: 12))
        XCTAssertNotEqual(twelve.edgeBars, recorded.edgeBars)
        XCTAssertEqual(dx.cells(frame: 12, half: false).data[18..<24].map { $0 ? 1 : 0 }, [0, 0, 1, 1, 0, 0])
        // Wider numbers stay clear of their codes.
        for number in [12, 23, 38] {
            let config = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                                 paper: .ektacolorEdge, frameNumber: number)
            let marks = try XCTUnwrap(config.edgePrinting?.marks)
            for bar in config.edgeBars {
                for mark in marks where mark.yMM < 2.01 {
                    XCTAssertTrue(bar.xMM >= mark.xMM + mark.widthMM || bar.xMM + bar.widthMM <= mark.xMM,
                                  "frame \(number): \(bar) crosses \(mark.text)")
                }
            }
        }
        // The range is clamped; frame 0 reads 0 and 0A.
        XCTAssertEqual(PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                               paper: .ektacolorEdge, frameNumber: 99).frameNumber, 38)
        let zero = PrintFrameConfiguration(frame: .filmPositive, formatID: "35mm", stockID: "portra400",
                                           paper: .ektacolorEdge, frameNumber: 0)
        XCTAssertTrue(zero.edgePrinting?.marks.contains { $0.text == "0A" } == true)
        // Motion-picture codes carry no frame number and stay as they are.
        let motion = PrintFrameConfiguration(frame: .film, formatID: "super35", stockID: "vision500t",
                                             paper: .ektacolorEdge, frameNumber: 7)
        XCTAssertEqual(motion.edgePrinting?.marks,
                       configuration(.film, format: "super35", stock: "vision500t").edgePrinting?.marks)

        // Hidden, the rebate is blank: no letters, numbers or barcode.
        let blank = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                            paper: .ektacolorEdge, showsEdgePrinting: false)
        XCTAssertNil(blank.edgePrinting)
        XCTAssertNil(blank.frameNumber)
        XCTAssertTrue(blank.edgeBars.isEmpty)
        XCTAssertNil(blank.edgeTransmission)
        XCTAssertEqual(blank.geometry, recorded.geometry)
        XCTAssertEqual(blank.baseRGB, recorded.baseRGB)
        let photo = try fixture()
        let framed = try XCTUnwrap(PrintFrameRenderer.render(photo, configuration: blank))
        let printed = try XCTUnwrap(PrintFrameRenderer.render(photo, configuration: recorded))
        XCTAssertNotEqual(try pixels(framed), try pixels(printed))
    }

    func testFilmBorderCropsAPhotographOfAnotherShapeToFillItsAperture() throws {
        func crop(_ width: Int, _ height: Int, frame: PrintFrame = .film, format: String = "35mm",
                  framing: SIMD2<Double> = .zero) -> PrintFramePlacement.Rect? {
            let config = PrintFrameConfiguration(frame: frame, formatID: format, stockID: "portra400",
                                                 paper: .ektacolorEdge, framing: framing)
            return PrintFramePlacement.photoCrop(width: width, height: height, configuration: config)
        }
        // A 4:3 photograph keeps its width and loses height to the 3:2 aperture, centred.
        let centred = try XCTUnwrap(crop(400, 300))
        XCTAssertEqual([centred.x, centred.y, centred.width, centred.height], [0, 17, 400, 267])
        XCTAssertEqual(crop(400, 300, framing: SIMD2(0, -1))?.y, 0)
        XCTAssertEqual(crop(400, 300, framing: SIMD2(0, 1))?.y, 33)
        // Across has nowhere to go; the framing is clamped.
        XCTAssertEqual(crop(400, 300, framing: SIMD2(1, 5))?.x, 0)
        XCTAssertEqual(crop(400, 300, framing: SIMD2(1, 5))?.y, 33)
        // A portrait photograph turns the aperture with it; a panorama loses width.
        XCTAssertEqual(crop(300, 400).map { [$0.width, $0.height] }, [267, 400])
        let wide = try XCTUnwrap(crop(1600, 900, framing: SIMD2(-1, 0)))
        XCTAssertEqual([wide.x, wide.y, wide.width, wide.height], [0, 0, 1350, 900])
        XCTAssertEqual(crop(1600, 900, framing: SIMD2(1, 0))?.x, 250)
        // A square gauge crops to a square; the positive variant crops the same way.
        XCTAssertEqual(crop(400, 300, format: "120").map { [$0.width, $0.height] }, [300, 300])
        XCTAssertEqual(crop(400, 300, frame: .filmPositive), centred)
        // A photograph already of the aperture's shape, and every other frame, show it whole.
        XCTAssertNil(crop(300, 200))
        XCTAssertNil(crop(301, 200))
        XCTAssertNil(crop(400, 300, frame: .paper))
        XCTAssertNil(crop(400, 300, frame: .mount))
        XCTAssertNil(PrintFrameConfiguration(frame: .paper, formatID: "35mm", stockID: "portra400",
                                             paper: .ektacolorEdge, framing: SIMD2(1, 1)).framing)

        // The crop fills the aperture of the frame laid out around it.
        let config = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                             paper: .ektacolorEdge)
        let layout = PrintFramePlacement.layout(width: Int(centred.width), height: Int(centred.height),
                                                configuration: config)
        let aperture = PrintFramePlacement.materialGeometry(config).aperture
        XCTAssertEqual(aperture.width * layout.scale, centred.width, accuracy: 1)
        XCTAssertEqual(aperture.height * layout.scale, centred.height, accuracy: 1)
        XCTAssertNil(PrintFramePlacement.photoCrop(width: Int(centred.width), height: Int(centred.height),
                                                   configuration: config))

        // Cropping a plane keeps the rows and columns asked for.
        let plane = (0..<(4 * 3 * 4)).map(Float.init)
        let part = PrintFramePlacement.cropped(plane, width: 4,
                                               to: PrintFramePlacement.Rect(x: 1, y: 1, width: 2, height: 2))
        XCTAssertEqual(part, [20, 21, 22, 23, 24, 25, 26, 27, 36, 37, 38, 39, 40, 41, 42, 43])
    }

    func testAPanoramaIsOneExposureAcrossSeveralFramesOfTheRoll() throws {
        func film(_ frames: Int, format: String = "35mm", stock: String = "portra400",
                  frame: PrintFrame = .film) -> PrintFrameConfiguration {
            PrintFrameConfiguration(frame: frame, formatID: format, stockID: stock,
                                    paper: .ektacolorEdge, frameNumber: 12, frames: frames)
        }
        // 135 runs on by its 38 mm frame advance, the aperture unbroken across it.
        let three = try XCTUnwrap(film(3).geometry)
        XCTAssertEqual(three.frames, 3)
        XCTAssertEqual(three.widthMM, 114, accuracy: 1e-9)
        XCTAssertEqual(three.apertureWidth, 112, accuracy: 1e-9)
        XCTAssertEqual(three.apertureHeight, 24)
        XCTAssertEqual(three.apertureX, 1, accuracy: 1e-9)
        XCTAssertEqual(three.frameLengthMM, 38, accuracy: 1e-9)
        XCTAssertEqual(film(2).geometry?.apertureWidth ?? 0, 74, accuracy: 1e-9)
        // 120 runs along its length, 60 mm a 6 × 6 frame: 6 × 12 and 6 × 17.
        let two = try XCTUnwrap(film(2, format: "120").geometry)
        XCTAssertEqual([two.widthMM, two.heightMM, two.apertureWidth, two.apertureHeight], [61, 120, 56, 116])
        XCTAssertEqual(film(3, format: "120").geometry?.apertureHeight, 176)
        // Spanning is from the one-frame cut, whatever it was run to before.
        XCTAssertEqual(three.spanning(2), film(2).geometry)
        XCTAssertEqual(three.spanning(1), film(1).geometry)
        // Motion-picture gates, sheets and instant film keep one frame; the count is clamped.
        XCTAssertEqual(film(3, format: "super35", stock: "vision500t").geometry?.frames, 1)
        XCTAssertEqual(film(3, format: "4x5", stock: "portra400").geometry?.frames ?? 1, 1)
        XCTAssertEqual(film(9).geometry?.frames, FilmBorderGeometry.frameCountRange.upperBound)
        XCTAssertEqual(film(3, frame: .filmPositive).geometry, three)
        XCTAssertNil(film(3, frame: .paper).geometry)

        // The roll's edge printing runs along: each frame's length its own numbers and DX code.
        let one = film(1), run = film(3)
        let stock = try XCTUnwrap(FilmStock.presetDefinitions["portra400"]?.edgePrinting?
            .first { $0.formatID == "35mm" })
        let single = try XCTUnwrap(one.edgePrinting?.marks)
        let marks = try XCTUnwrap(run.edgePrinting?.marks)
        XCTAssertEqual(marks.count, 3 * single.count)
        for index in 0..<3 {
            let numbered = stock.numbered(12 + index).marks
            let cut = Array(marks[(index * single.count)..<((index + 1) * single.count)])
            XCTAssertEqual(cut.map(\.text), numbered.map(\.text))
            XCTAssertEqual(cut.map(\.xMM), numbered.map { $0.xMM + 38 * Double(index) })
        }
        XCTAssertTrue(marks.contains { $0.text == "14A" })
        XCTAssertEqual(run.frameNumber, 12)
        var expected: [FilmEdgePrinting.Bar] = []
        for index in 0..<3 {
            let offset = 38 * Double(index)
            for bar in stock.numbered(12 + index).barcode(frame: 12 + index) {
                var moved = bar
                moved.xMM += offset
                expected.append(moved)
            }
        }
        XCTAssertEqual(run.edgeBars, expected)
        XCTAssertEqual(Array(run.edgeBars.prefix(one.edgeBars.count)), one.edgeBars)

        // The photograph is cropped to the long aperture; a landscape picture turns 120 across.
        let crop = try XCTUnwrap(PrintFramePlacement.photoCrop(width: 6000, height: 4000, configuration: run))
        XCTAssertEqual([crop.width, crop.height], [6000, 1286])
        XCTAssertNil(PrintFramePlacement.photoCrop(width: 1120, height: 240, configuration: run))
        XCTAssertTrue(PrintFramePlacement.layout(width: 1160, height: 560,
                                                 configuration: film(2, format: "120")).rotated)

        // Drawn, the photograph fills the whole aperture, unbroken, inside a strip 114 mm long.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(data: nil, width: 1120, height: 240, bitsPerComponent: 16,
            bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setFillColor(CGColor(colorSpace: space, components: [0.9, 0.2, 0.1, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 1120, height: 240))
        let framed = try XCTUnwrap(PrintFrameRenderer.render(try XCTUnwrap(context.makeImage()),
                                                             configuration: run))
        XCTAssertEqual([framed.width, framed.height], [1140, 350])
        let data = try pixels(framed)
        func pixel(_ x: Int, _ y: Int) -> [UInt16] {
            data.withUnsafeBytes { raw in
                let values = raw.bindMemory(to: UInt16.self)
                return (0..<3).map { values[(y * framed.width + x) * 4 + $0] }
            }
        }
        // Where frames would meet, 38 mm along, the picture carries on.
        XCTAssertEqual(pixel(380, 175), pixel(200, 175))
        XCTAssertEqual(pixel(760, 175), pixel(200, 175))
        XCTAssertNotEqual(pixel(380, 303), pixel(200, 175))
    }

    func testAMediumFormatBackExposes135ToItsEdges() throws {
        func film(_ frames: Int, camera: FilmBorderCamera, format: String = "35mm",
                  frame: PrintFrame = .film) -> PrintFrameConfiguration {
            PrintFrameConfiguration(frame: frame, formatID: format, stockID: "portra400",
                                    paper: .ektacolorEdge, frames: frames, camera: camera)
        }
        // The aperture runs across the film's whole width, along the same length.
        let back = film(3, camera: .mediumFormatBack)
        let geometry = try XCTUnwrap(back.geometry)
        XCTAssertTrue(geometry.exposesEdges)
        XCTAssertEqual([geometry.apertureY, geometry.apertureHeight], [0, 35])
        XCTAssertEqual(geometry.apertureWidth, 112, accuracy: 1e-9)
        XCTAssertEqual(back.camera, .mediumFormatBack)
        XCTAssertEqual(geometry.spanning(1).apertureHeight, 35)
        XCTAssertEqual(film(1, camera: .mediumFormatBack).geometry?.apertureWidth, 36)
        // The default camera keeps the gate between the perforations.
        XCTAssertEqual(film(3, camera: .panoramic).geometry?.apertureHeight, 24)
        XCTAssertEqual(film(3, camera: .panoramic).camera, .panoramic)
        // 120 already fills a medium-format gate: it offers no choice and keeps its aperture.
        let medium = film(2, camera: .mediumFormatBack, format: "120")
        XCTAssertNil(medium.camera)
        XCTAssertEqual(medium.geometry?.apertureWidth, 56)
        XCTAssertNil(film(1, camera: .mediumFormatBack, frame: .paper).camera)
        // The photograph is cropped to the whole width, and the strip reaches no further across.
        let crop = try XCTUnwrap(PrintFramePlacement.photoCrop(width: 6000, height: 4000, configuration: back))
        XCTAssertEqual([crop.width, crop.height], [6000, 1875])
        let strip = try XCTUnwrap(PrintFramePlacement.filmStrip(width: 1120, height: 350, configuration: back))
        XCTAssertEqual([strip.top, strip.bottom, strip.left, strip.right], [0, 0, 10, 10])

        // Drawn, the picture reaches the film's edge; the holes are punched through it and the
        // barcode's exposure darkens the negative where it is denser.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(data: nil, width: 1120, height: 350, bitsPerComponent: 16,
            bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setFillColor(CGColor(colorSpace: space, components: [0.9, 0.8, 0.7, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 1120, height: 350))
        let framed = try XCTUnwrap(PrintFrameRenderer.render(try XCTUnwrap(context.makeImage()),
                                                             configuration: back))
        XCTAssertEqual([framed.width, framed.height], [1140, 350])
        let data = try pixels(framed)
        func pixel(_ x: Int, _ y: Int) -> [UInt16] {
            data.withUnsafeBytes { raw in
                let values = raw.bindMemory(to: UInt16.self)
                return (0..<3).map { values[(y * framed.width + x) * 4 + $0] }
            }
        }
        let picture = pixel(600, 175)
        // 1 mm from the lower edge, past the DX code, and 4.7 mm up, inside the old rebate.
        XCTAssertEqual(pixel(222, 340), picture)
        XCTAssertEqual(pixel(380, 303), picture)
        // A perforation, 2.375 mm along and 3 mm up, shows the scan bed through the picture.
        let hole = pixel(24, 320)
        XCTAssertNotEqual(hole, picture)
        XCTAssertEqual(hole[0], hole[2])
        // The DX clock track's first cells, 8.5 mm along and 1.55 mm up.
        let bar = pixel(95, 334)
        XCTAssertNotEqual(bar, picture)
        XCTAssertTrue(zip(bar, picture).allSatisfy { $0 <= $1 })
    }

    func testPerforationsAreCutCleanAndAlikeAlongTheRoll() throws {
        let config = configuration(.filmPositive, stock: "portra400")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1440, height: 960,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let source = try XCTUnwrap(context.makeImage())
        let strip = try XCTUnwrap(PrintFrameRenderer.render(source, configuration: config))
        let data = try pixels(strip)
        // At 40 px/mm the upper KS holes are exactly 190 pixels apart. Compare the same
        // straight section on two cuts, well away from the printing and rounded corners.
        func section(_ x: Int) -> [Float] {
            (119..<151).map { rgb(strip, data, x, $0).x }
        }
        let rim = section(55)
        // The cut is the die's straight edge: one level down its length, the same at every hole.
        XCTAssertEqual(rim, section(55 + 190))
        XCTAssertEqual(Set(rim).count, 1)
        XCTAssertEqual(section(95).max(), 0)
        XCTAssertEqual(section(95 + 190).max(), 0)
        XCTAssertEqual(Set(section(45)).count, 1)
    }

    func testNominalPerforationDieFollowsTheSpecifiedProfile() {
        // The browser traces the same edge (web/test/editor/print-frame.test.js).
        let ks = PrintFrameRenderer.perforationOutline(x: 2, centre: 7.125, width: 1.98, height: 2.794,
                                                       radius: 0.5, bellHowell: false)
        XCTAssertEqual(ks.count, 220)
        // Every point on the die's rounded rectangle: no burr, chip or wander.
        let centre = SIMD2(2.99, 7.125), half = SIMD2(0.99, 1.397)
        for p in ks {
            let q = SIMD2(abs(p.x - centre.x), abs(p.y - centre.y)) - (half - 0.5)
            let outside = SIMD2(max(q.x, 0), max(q.y, 0))
            XCTAssertEqual((outside * outside).sum().squareRoot() + min(max(q.x, q.y), 0) - 0.5, 0,
                           accuracy: 1e-9, "\(p)")
        }
        // The next hole along is the same cut, a pitch on.
        let next = PrintFrameRenderer.perforationOutline(x: 2, centre: 7.125 + 4.75, width: 1.98,
                                                         height: 2.794, radius: 0.5, bellHowell: false)
        for (a, b) in zip(ks, next) {
            XCTAssertEqual(b.x, a.x, accuracy: 1e-12)
            XCTAssertEqual(b.y - a.y, 4.75, accuracy: 1e-12)
        }
        // Bell & Howell: a circle clipped by two flats.
        let bh = PrintFrameRenderer.perforationOutline(x: 2, centre: 7.125, width: 2.794, height: 1.854,
                                                       radius: 0, bellHowell: true)
        XCTAssertEqual(bh.count, 208)
        for p in bh {
            let d = p - SIMD2(3.397, 7.125)
            let onArc = abs((d * d).sum().squareRoot() - 1.397) < 1e-9
            let onFlat = abs(abs(d.y) - 0.927) < 1e-9 && abs(d.x) <= 1.397
            XCTAssertTrue(onArc || onFlat, "\(p)")
        }
    }

    func testEdgeExposureUsesNegativeAndReversalDensityWithTheSameViewingLamp() {
        for id in ["portra400", "hp5plus400", "vision500t"] {
            let config = configuration(.film, stock: id)
            XCTAssertLessThan(config.edgeRGB.x, config.baseRGB.x)
            XCTAssertLessThan(config.edgeRGB.y, config.baseRGB.y)
            XCTAssertLessThan(config.edgeRGB.z, config.baseRGB.z)
        }
        let reversal = configuration(.film, stock: "velvia50")
        XCTAssertGreaterThan(reversal.edgeRGB.x, reversal.baseRGB.x)
        XCTAssertGreaterThan(reversal.edgeRGB.y, reversal.baseRGB.y)
        XCTAssertGreaterThan(reversal.edgeRGB.z, reversal.baseRGB.z)
        let warm = PrintFrameConfiguration(frame: .film, formatID: "35mm", stockID: "portra400",
                                           paper: .negative, viewingKelvin: 2856)
        XCTAssertNotEqual(warm.edgeRGB, configuration(.film, stock: "portra400").edgeRGB)
    }

    func testEdgeMetadataRoundTripsAndRejectsUnprintableGeometry() throws {
        let definition = try XCTUnwrap(FilmStock.presetDefinitions["portra400"])
        let restored = try JSONDecoder().decode(FilmStockDefinition.self,
                                                from: JSONEncoder().encode(definition))
        XCTAssertEqual(restored.edgePrinting, definition.edgePrinting)
        try restored.validate()
        var invalid = restored
        invalid.edgePrinting?[0].marks[0].xMM = .nan
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.edgePrinting?[0].marks[0].yMM = 10 // photograph aperture
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.edgePrinting?[0].marks[0].yMM = 3 // perforations
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.edgePrinting?[0].sources = ["not-a-source"]
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.edgePrinting?[0].formatID = "instaxmini"
        XCTAssertThrowsError(try invalid.validate())
        invalid = restored
        invalid.edgePrinting?.append(restored.edgePrinting![0])
        XCTAssertThrowsError(try invalid.validate())
        // Old packs still decode and validate without markings.
        invalid = restored
        invalid.edgePrinting = nil
        let old = try JSONDecoder().decode(FilmStockDefinition.self, from: JSONEncoder().encode(invalid))
        XCTAssertNil(old.edgePrinting)
        try old.validate()
    }

    func testLetteringIsVisibleInItsPhysicalBoxForBothImageOrientations() throws {
        let source = try fixture()
        let lettered = FilmStock.presetDefinitions.filter { $0.value.edgePrinting != nil }.keys.sorted()
        XCTAssertGreaterThanOrEqual(lettered.count, 39)
        for id in lettered {
            let definition = try XCTUnwrap(FilmStock.presetDefinitions[id])
            for printing in try XCTUnwrap(definition.edgePrinting) {
                try definition.validate()
                for portrait in [false, true] {
                    let photo = portrait ? try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: 0, width: 100, height: 200))) : source
                    let config = configuration(.film, format: printing.formatID, stock: id)
                    let g = try XCTUnwrap(config.geometry)
                    let layout = PrintFrameRenderer.layout(width: photo.width, height: photo.height, configuration: config)
                    let result = try XCTUnwrap(PrintFrameRenderer.render(photo, configuration: config))
                    let length = g.horizontalTransport ? g.widthMM : g.heightMM
                    // On 120 some marks run off the cut.
                    for mark in try XCTUnwrap(config.edgePrinting).marks
                    where mark.xMM >= 0 && mark.xMM + mark.widthMM <= length {
                        var box = CGRect(x: mark.xMM, y: mark.yMM, width: mark.widthMM, height: mark.heightMM)
                        if !g.horizontalTransport {
                            box = CGRect(x: g.widthMM - box.maxY, y: box.minX, width: box.height, height: box.width)
                        }
                        if layout.rotated {
                            box = CGRect(x: g.heightMM - box.maxY, y: box.minX, width: box.height, height: box.width)
                        }
                        box = box.applying(CGAffineTransform(scaleX: layout.pixelsPerMM, y: layout.pixelsPerMM))
                        box.origin.y = layout.size.height - box.maxY
                        let patch = try XCTUnwrap(result.cropping(to: box.integral))
                        let bytes = try pixels(patch)
                        let colours = Set(stride(from: 0, to: bytes.count, by: 8).map { bytes.subdata(in: $0..<($0 + 8)) })
                        XCTAssertGreaterThan(colours.count, 2, "Missing \(id) \(printing.formatID) \(mark.text), portrait=\(portrait)")
                    }
                    let crop = CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
                                      width: CGFloat(photo.width), height: CGFloat(photo.height))
                    XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(photo))
                }
            }
        }
    }

    /// 120 is printed by length: the pairs of numbers, and what falls between them, are those of
    /// developed rolls.
    func testRollFilmMarksFallWhereTheRollPutsThem() throws {
        func marks(_ stock: String, _ frame: Int, frames: Int = 1) throws -> [FilmEdgePrinting.Mark] {
            try XCTUnwrap(PrintFrameConfiguration(frame: .film, formatID: "120", stockID: stock, paper: .ektacolorEdge,
                                                  frameNumber: frame, frames: frames).edgePrinting?.marks)
        }
        func row(_ marks: [FilmEdgePrinting.Mark], top: Bool) -> [String] {
            marks.filter { ($0.yMM > 10) == top }.sorted { $0.xMM < $1.xMM }.map(\.text)
        }
        // Kodak's numbers from 41 come every 50.8 mm and its frames every 62.8 mm.
        XCTAssertEqual(row(try marks("gold200", 9), top: true), ["200", "51", "KODAK", "200"])
        XCTAssertEqual(row(try marks("gold200", 9), top: false), ["►", "9"])
        XCTAssertTrue(row(try marks("ektachromee100", 8), top: true).contains("50"))
        XCTAssertTrue(row(try marks("portra400", 1), top: true).contains("41"))
        XCTAssertFalse(try marks("portra400", 1).contains { $0.text == "40" })
        // Fujifilm numbers sixteen to the roll and signs the even ones.
        XCTAssertEqual(row(try marks("velvia50", 14), top: true), ["FUJI", "14", "◄", "RVP50"])
        XCTAssertEqual(row(try marks("velvia50", 3), top: true).prefix(2), ["3", "◄"])
        XCTAssertTrue(row(try marks("agfachrome200", 12), top: true).contains("60"))
        // The frame number keeps its place whichever it is, and a longer cut carries the next ones.
        for stock in ["portra400", "delta3200", "velvia50"] {
            let one = try XCTUnwrap(try marks(stock, 1).first { $0.text == "1" })
            let nine = try XCTUnwrap(try marks(stock, 9).first { $0.text == "9" })
            XCTAssertEqual(one.xMM, nine.xMM, accuracy: 1e-9, stock)
        }
        XCTAssertTrue(try marks("portra400", 4, frames: 2).contains { $0.text == "5" })
        // The dot printer's marks carry their dots, inside the mark's box but for the 6's full stop.
        for mark in try marks("velvia50", 14) {
            let dots = try XCTUnwrap(mark.dots)
            XCTAssertFalse(dots.isEmpty)
            for i in stride(from: 0, to: dots.count, by: 2) {
                XCTAssertTrue((mark.xMM...(mark.xMM + mark.widthMM)).contains(dots[i]), mark.text)
                XCTAssertTrue((mark.yMM...(mark.yMM + mark.heightMM)).contains(dots[i + 1]), mark.text)
            }
        }
        // Only 120 repeats, and only the dot printer's own characters can be dots.
        var invalid = try XCTUnwrap(FilmStock.presetDefinitions["velvia50"])
        let gauge = try XCTUnwrap(invalid.edgePrinting?.firstIndex { $0.formatID == "120" })
        invalid.edgePrinting?[gauge].marks[0].text = "FUJI?"
        XCTAssertThrowsError(try invalid.validate())
        invalid = try XCTUnwrap(FilmStock.presetDefinitions["portra400"])
        invalid.edgePrinting?[0].frameMM = 38
        XCTAssertThrowsError(try invalid.validate())
    }

    func testInstantBorderUsesTheActualIntegralFilmDimensions() throws {
        for (id, width) in [("instaxmini", 54.0), ("instaxsquare", 72.0), ("instaxwide", 108.0)] {
            let g = try XCTUnwrap(FilmBorderGeometry.preset(id))
            XCTAssertEqual(g.widthMM, width)
            XCTAssertEqual(g.heightMM, 86)
            XCTAssertNil(g.perforation)
            XCTAssertTrue(g.isInstant)
            let config = configuration(.film, format: id, stock: id)
            XCTAssertEqual(config.frame, FilmStock.presetDefinitions[id] == nil ? .none : .film)
        }
    }

    func testP3AndHLGProfilesAndDepthSurviveFraming() throws {
        for name in [CGColorSpace.displayP3, CGColorSpace.itur_2100_HLG] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let source = try fixture(space: space)
            for frame in [PrintFrame.paper, .emulsion] {
                let result = try XCTUnwrap(render(source, configuration(frame)))
                XCTAssertEqual(result.colorSpace, space)
                XCTAssertEqual(result.bitsPerComponent, 16)
                let layout = try layout(source, configuration(frame))
                let crop = untouched(layout: layout, width: source.width, height: source.height)
                XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(source))
            }
        }
    }

    func testPlainMountsFollowTheCropOnEveryOutput() throws {
        for frame in [PrintFrame.mount, .darkMount] {
            for paper in [PrintPaper.screen, .negative, .labScan, .vision2383, .ektacolorEdge, .ilfochromeCPS1K] {
                for stock in ["original", "portra400", "velvia50"] {
                    let config = configuration(frame, format: "unknown", paper: paper, stock: stock)
                    XCTAssertEqual(config.frame, frame)
                    XCTAssertNil(config.geometry)
                    XCTAssertNil(config.sheet)
                    XCTAssertNil(config.slideMount)
                    for (w, h) in [(200, 300), (300, 200), (200, 200), (1000, 1)] {
                        let layout = PrintFrameRenderer.layout(width: w, height: h, configuration: config)
                        let margin = ceil(Double(min(w, h)) * 0.08)
                        XCTAssertEqual(layout.imageRect, CGRect(x: margin, y: margin, width: Double(w), height: Double(h)))
                        XCTAssertEqual(layout.size, CGSize(width: Double(w) + 2 * margin, height: Double(h) + 2 * margin))
                    }
                }
            }
        }
        // The white mount is the selected paper's own base where there is one; the black
        // mount is a neutral presentation board everywhere.
        let sheet = configuration(.paper)
        XCTAssertEqual(configuration(.mount).baseRGB, sheet.baseRGB)
        XCTAssertEqual(configuration(.mount, paper: .screen).baseRGB, SIMD3(repeating: 0.91))
        XCTAssertEqual(configuration(.darkMount).baseRGB, SIMD3(repeating: 0.02))
        XCTAssertEqual(configuration(.darkMount, paper: .screen).baseRGB, SIMD3(repeating: 0.02))
        let source = try fixture()
        for frame in [PrintFrame.mount, .darkMount] {
            let result = try XCTUnwrap(PrintFrameRenderer.render(source, configuration: configuration(frame, paper: .screen)))
            let data = try pixels(result)
            let corner = rgb(result, data, 0, 0)
            for point in [(result.width - 1, 0), (0, result.height - 1), (result.width / 2, 2), (2, result.height / 2)] {
                XCTAssertEqual(rgb(result, data, point.0, point.1), corner, "\(frame) mount is not uniform")
            }
            XCTAssertEqual(corner.x > 0.5, frame == .mount)
        }
    }

    func testPaperSizesAreRealSheetsOnTheSameEasel() throws {
        let expected: [(PrintFrame, Double, Double)] = [
            (.paper, 152.4, 101.6), (.paper5x7, 177.8, 127), (.paper8x10, 254, 203.2), (.paper5x5, 127, 127)]
        for (frame, width, height) in expected {
            let config = configuration(frame)
            XCTAssertEqual(config.frame, frame)
            let sheet = try XCTUnwrap(config.sheet)
            XCTAssertEqual(sheet.widthMM, width)
            XCTAssertEqual(sheet.heightMM, height)
            XCTAssertEqual(sheet.marginMM, 3)
            XCTAssertEqual(sheet.rebateMM, 0)
            XCTAssertNil(config.geometry)
            XCTAssertEqual(config.baseRGB, configuration(.paper).baseRGB)
            XCTAssertTrue(config.detail.contains(PrintPaper.ektacolorEdge.name))
            for (w, h) in [(300, 200), (200, 300), (300, 300)] {
                let layout = PrintFrameRenderer.layout(width: w, height: h, configuration: config)
                let rotated = layout.rotated
                XCTAssertEqual(layout.size.width / layout.pixelsPerMM, rotated ? height : width,
                               accuracy: 1 / layout.pixelsPerMM)
                XCTAssertEqual(layout.size.height / layout.pixelsPerMM, rotated ? width : height,
                               accuracy: 1 / layout.pixelsPerMM)
                XCTAssertTrue(CGRect(origin: .zero, size: layout.size).contains(layout.imageRect))
            }
            for paper in [PrintPaper.screen, .negative, .labScan, .telecine, .vision2383] {
                XCTAssertEqual(configuration(frame, paper: paper).frame, .none)
            }
        }
        // A square sheet never rotates; a 3 × 2 crop leaves paper above and below it.
        let square = PrintFrameRenderer.layout(width: 300, height: 200, configuration: configuration(.paper5x5))
        XCTAssertFalse(square.rotated)
        XCTAssertEqual(square.size.width, square.size.height)
        XCTAssertGreaterThan(square.imageRect.minY, square.imageRect.minX)
    }

    func testCarrierPrintsTheNegativeRebateInsideTheEaselMargin() throws {
        for stock in ["hp5plus400", "portra400", "vision500t"] {
            let config = configuration(.carrier, stock: stock)
            XCTAssertEqual(config.frame, .carrier, stock)
            let sheet = try XCTUnwrap(config.sheet)
            XCTAssertEqual(sheet.widthMM, 254)
            XCTAssertEqual(sheet.heightMM, 203.2)
            XCTAssertEqual(sheet.marginMM, 12.7)
            XCTAssertEqual(sheet.rebateMM, 2.5)
            XCTAssertLessThan(config.rebateRGB.x, config.baseRGB.x * 0.2)
            XCTAssertLessThan(config.rebateRGB.y, config.baseRGB.y * 0.2)
            XCTAssertLessThan(config.rebateRGB.z, config.baseRGB.z * 0.2)
        }
        XCTAssertEqual(configuration(.carrier, stock: "velvia50").frame, .none)
        XCTAssertEqual(configuration(.carrier, stock: "no-film").frame, .none)
        XCTAssertEqual(configuration(.carrier, stock: "original").frame, .none)
        XCTAssertEqual(configuration(.carrier, paper: .ilfochromeCPS1K).frame, .none)
        XCTAssertEqual(configuration(.carrier, paper: .screen).frame, .none)
        XCTAssertEqual(configuration(.carrier, paper: .negative).frame, .none)
        XCTAssertEqual(configuration(.carrier, format: "instaxmini", stock: "instaxmini").frame, .none)
        XCTAssertNotEqual(configuration(.carrier).rebateRGB, configuration(.carrier, paper: .enduraPremier).rebateRGB)
        XCTAssertEqual(configuration(.paper).rebateRGB, .zero)

        // Enlarge the fixture so the 8 × 10 sheet renders at about 4 px/mm.
        let source = try enlarged(fixture(), by: 3)
        let config = configuration(.carrier)
        let layout = PrintFrameRenderer.layout(width: source.width, height: source.height, configuration: config)
        let result = try XCTUnwrap(PrintFrameRenderer.render(source, configuration: config))
        let data = try pixels(result)
        let white = rgb(result, data, 0, 0)
        XCTAssertGreaterThan(white.y, 0.6)
        // The printed rebate wraps the photograph; the easel margin beyond it stays paper white.
        let rebate = Int((1.25 * layout.pixelsPerMM).rounded())
        let top = Int(layout.size.height - layout.imageRect.maxY)
        let left = Int(layout.imageRect.minX)
        // Pixel values are read in the fixture's encoded sRGB, as in the emulsion test.
        let inside = rgb(result, data, left - rebate, top + source.height / 2)
        XCTAssertLessThan(max(inside.x, inside.y, inside.z), 0.15)
        let above = rgb(result, data, left + source.width / 2, top - rebate)
        XCTAssertLessThan(max(above.x, above.y, above.z), 0.15)
        let margin = rgb(result, data, left - Int(6 * layout.pixelsPerMM), top + source.height / 2)
        XCTAssertGreaterThan(min(margin.x, margin.y, margin.z), 0.8, "the easel margin beyond the rebate is paper")
        // The filed outer edge is uneven; the inner edge follows the photograph exactly.
        let outerEdge = (0..<source.width).map { x -> Float in
            let column = left + x
            var run = 0
            while rgb(result, data, column, top - 1 - run).x < 0.15 { run += 1 }
            return Float(run)
        }
        XCTAssertGreaterThan(outerEdge.max()! - outerEdge.min()!, 0.5)
        let crop = CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
                          width: CGFloat(source.width), height: CGFloat(source.height))
        XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(source))
    }

    func testSlideMountHoldsAReversalTransparencyInADocumentedAperture() throws {
        let mounted = configuration(.slideMount, stock: "velvia50")
        XCTAssertEqual(mounted.frame, .slideMount)
        let mount = try XCTUnwrap(mounted.slideMount)
        XCTAssertEqual(mount.mountMM, 50.8)
        XCTAssertEqual(mount.apertureWidth, 34.5)
        XCTAssertEqual(mount.apertureHeight, 23)
        XCTAssertNil(mounted.geometry)
        XCTAssertNil(mounted.sheet)
        XCTAssertTrue(mounted.detail.contains("2 × 2 in"))
        let medium = try XCTUnwrap(configuration(.slideMount, format: "120", stock: "velvia50").slideMount)
        XCTAssertEqual(medium.mountMM, 70)
        XCTAssertEqual(medium.apertureWidth, 56)
        XCTAssertEqual(medium.apertureHeight, 56)
        for (format, stock) in [("35mm", "portra400"), ("35mm", "hp5plus400"), ("super35", "velvia50"),
                                ("4x5", "velvia50"), ("instaxmini", "instaxmini"), ("35mm", "no-film")] {
            XCTAssertEqual(configuration(.slideMount, format: format, stock: stock).frame, .none, "\(format) \(stock)")
        }
        // The transparency is viewed through the mount regardless of the chosen paper.
        for paper in [PrintPaper.screen, .negative, .ektacolorEdge, .ilfochromeCPS1K, .vision2383] {
            XCTAssertEqual(configuration(.slideMount, paper: paper, stock: "velvia50").frame, .slideMount)
        }
        // The rebate visible around a nonmatching crop is the stock's own maximum density.
        XCTAssertEqual(mounted.baseRGB, configuration(.film, stock: "velvia50").baseRGB)
        XCTAssertNotEqual(mounted.baseRGB, configuration(.slideMount, stock: "ektachromee100").baseRGB)

        let source = try fixture()
        for (w, h) in [(300, 200), (200, 300), (200, 200)] {
            let layout = PrintFrameRenderer.layout(width: w, height: h, configuration: mounted)
            XCTAssertEqual(layout.size.width, layout.size.height)
            XCTAssertEqual(layout.size.width / layout.pixelsPerMM, 50.8, accuracy: 1 / layout.pixelsPerMM)
            XCTAssertEqual(layout.rotated, h >= w, "a square crop turns with the landscape aperture, as on film")
        }
        // A square crop leaves the 3 : 2 aperture open on both sides of the photograph.
        let square = try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 200)))
        let layout = PrintFrameRenderer.layout(width: square.width, height: square.height, configuration: mounted)
        let result = try XCTUnwrap(PrintFrameRenderer.render(square, configuration: mounted))
        let data = try pixels(result)
        let card = rgb(result, data, 0, 0)
        XCTAssertGreaterThan(card.y, 0.6)
        XCTAssertEqual(rgb(result, data, result.width - 1, result.height - 1), card)
        XCTAssertEqual(rgb(result, data, result.width / 2, 2), card)
        // The square crop turns with the 3 : 2 aperture, so dark rebate shows above and below it.
        XCTAssertTrue(layout.rotated)
        let top = Int(layout.size.height - layout.imageRect.maxY)
        let rebate = rgb(result, data, Int(layout.imageRect.minX) + square.width / 2, top - 2)
        XCTAssertLessThan(max(rebate.x, rebate.y, rebate.z), 0.1)
        let crop = CGRect(x: layout.imageRect.minX, y: layout.size.height - layout.imageRect.maxY,
                          width: CGFloat(square.width), height: CGFloat(square.height))
        XCTAssertEqual(try pixels(XCTUnwrap(result.cropping(to: crop))), try pixels(square))
    }

    func testSocialCanvasesHoldTheirAspectAndMarginOnEveryOutput() throws {
        let expected: [(PrintFrame, Double)] = [(.socialSquare, 1), (.socialPortrait, 0.8), (.socialStory, 9.0 / 16)]
        for (frame, aspect) in expected {
            for paper in [PrintPaper.screen, .negative, .labScan, .ektacolorEdge, .ilfochromeCPS1K, .vision2383] {
                for stock in ["original", "portra400", "velvia50"] {
                    let config = configuration(frame, format: "unknown", paper: paper, stock: stock)
                    XCTAssertEqual(config.frame, frame)
                    XCTAssertEqual(config.baseRGB, SIMD3(repeating: 1), "a post's margin is display white")
                    let canvas = try XCTUnwrap(config.canvas)
                    for (w, h) in [(300, 200), (200, 300), (200, 200), (1000, 1), (1, 1000)] {
                        let layout = PrintFrameRenderer.layout(width: w, height: h, configuration: config)
                        XCTAssertFalse(layout.rotated)
                        XCTAssertEqual(layout.size.width / layout.size.height, aspect, accuracy: 0.01,
                                       "\(frame) \(w)x\(h)")
                        let short = min(layout.size.width, layout.size.height)
                        let margin = short * canvas.margin - 1
                        XCTAssertGreaterThanOrEqual(layout.imageRect.minX, margin)
                        XCTAssertGreaterThanOrEqual(layout.imageRect.minY, margin)
                        XCTAssertGreaterThanOrEqual(layout.size.width - layout.imageRect.maxX, margin)
                        XCTAssertGreaterThanOrEqual(layout.size.height - layout.imageRect.maxY, margin)
                        // The photograph binds on one side: the canvas is no larger than it must be.
                        let slackX = layout.size.width - 2 * short * canvas.margin - CGFloat(w)
                        let slackY = layout.size.height - 2 * short * canvas.margin - CGFloat(h)
                        XCTAssertLessThan(min(slackX, slackY), 2)
                        XCTAssertEqual(layout.imageRect.midX, layout.size.width / 2, accuracy: 1)
                        XCTAssertEqual(layout.imageRect.midY, layout.size.height / 2, accuracy: 1)
                    }
                }
            }
        }
        let source = try fixture()
        let result = try XCTUnwrap(PrintFrameRenderer.render(source, configuration: configuration(.socialStory, paper: .screen)))
        let data = try pixels(result)
        let corner = rgb(result, data, 0, 0)
        XCTAssertGreaterThan(corner.y, 0.95)
        XCTAssertEqual(rgb(result, data, result.width / 2, 2), corner)
    }

    func testNewFramesRoundTripAndOldNamesStillDecode() throws {
        for frame in PrintFrame.allCases {
            let data = try JSONEncoder().encode([frame])
            XCTAssertEqual(try JSONDecoder().decode([PrintFrame].self, from: data), [frame])
        }
        XCTAssertEqual(try JSONDecoder().decode([PrintFrame].self, from: Data("[\"contact\"]".utf8)), [.paper])
        XCTAssertThrowsError(try JSONDecoder().decode([PrintFrame].self, from: Data("[\"polaroid\"]".utf8)))
    }

    private func enlarged(_ image: CGImage, by factor: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width * factor, height: image.height * factor,
            bitsPerComponent: 16, bytesPerRow: 0, space: image.colorSpace!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width * factor, height: image.height * factor))
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 16, bytesPerRow: image.width * 8, space: image.colorSpace!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: image.width * image.height * 8)
    }
}
#endif
