import Foundation

/// Bounds checking for a stock that arrived from outside.
public extension FilmStockDefinition {
    struct ValidationFailure: Error, CustomStringConvertible {
        public var field: String
        public var reason: String

        public var description: String { "\(field): \(reason)" }
    }

    /// Throws on the first problem, naming the field.
    func validate() throws {
        func fail(_ field: String, _ reason: String) -> ValidationFailure {
            ValidationFailure(field: "\(id.isEmpty ? "<no id>" : id).\(field)",
                              reason: reason)
        }
        func check(_ field: String, _ value: Float,
                   _ range: ClosedRange<Float>) throws {
            guard value.isFinite else { throw fail(field, "is not a finite number") }
            guard range.contains(value) else {
                throw fail(field, "is \(value); expected \(range.lowerBound)...\(range.upperBound)")
            }
        }
        func check(_ field: String, _ values: [Float], count: Int,
                   _ range: ClosedRange<Float>) throws {
            guard values.count == count else {
                throw fail(field, "has \(values.count) entries; expected \(count)")
            }
            for value in values { try check(field, value, range) }
        }
        func check(_ field: String, _ rows: [[Float]], shape: (Int, Int),
                   _ range: ClosedRange<Float>) throws {
            guard rows.count == shape.0 else {
                throw fail(field, "has \(rows.count) rows; expected \(shape.0)")
            }
            for row in rows { try check(field, row, count: shape.1, range) }
        }

        guard (1...FilmStockDefinition.dirChemistrySchemaVersion).contains(schemaVersion) else {
            throw fail("schemaVersion",
                       "is \(schemaVersion); this build requires "
                           + "1, 2, 3 or 4")
        }
        if schemaVersion <= FilmStockDefinition.currentSchemaVersion && layeredTransport != nil {
            throw fail("layeredTransport", "layered transport requires schema 3 or 4")
        }
        if schemaVersion == FilmStockDefinition.layeredTransportSchemaVersion && layeredTransport == nil {
            throw fail("layeredTransport", "schema 3 requires a transport definition")
        }
        if let layeredTransport {
            if (donorLayers?.count ?? 0) > 1 {
                throw fail("donorLayers", "layered transport supports at most one donor layer")
            }
            do { try layeredTransport.validate() }
            catch { throw fail("layeredTransport", error.localizedDescription) }
            // Model selection chooses the optical operator. Retain the independently
            // validated Legacy fields so adding a construction does not change its look.
        }
        try Self.checkIdentifier(id, field: "id", limit: 64, fail: fail)
        try Self.checkText(name, field: "name", limit: 64, required: true, fail: fail)
        try Self.checkText(subtitle, field: "subtitle", limit: 128, required: false, fail: fail)
        if let nativeFormatID {
            try Self.checkIdentifier(nativeFormatID, field: "nativeFormatID",
                                     limit: 32, fail: fail)
        }
        if let code = sheetNotches {
            guard let url = URL(string: code.source), url.scheme == "https", url.host != nil,
                  code.notches.count > 0, code.notches.count <= 8 else {
                throw fail("sheetNotches", "requires a source URL and one to eight notches")
            }
            var previousEnd = 0.0
            for notch in code.notches {
                guard notch.position.isFinite, notch.width.isFinite, notch.depth.isFinite,
                      notch.width > 0, notch.depth > 0, notch.depth <= 0.25,
                      notch.position >= previousEnd, notch.position + notch.width <= 1 else {
                    throw fail("sheetNotches", "notches must be finite, ordered and inside the code span")
                }
                previousEnd = notch.position + notch.width
            }
        }
        if let edgePrinting {
            guard !edgePrinting.isEmpty, edgePrinting.count <= 4,
                  Set(edgePrinting.map(\.formatID)).count == edgePrinting.count else {
                throw fail("edgePrinting", "requires one to four unique gauge records")
            }
            for printing in edgePrinting {
                guard let g = FilmBorderGeometry.preset(printing.formatID), !g.isInstant, !g.isSheet,
                      !printing.sources.isEmpty, printing.sources.count <= 4,
                      printing.sources.allSatisfy({ source in
                          guard let url = URL(string: source) else { return false }
                          return source.count <= 512 && url.scheme == "https" && url.host != nil
                      }), !printing.marks.isEmpty, printing.marks.count <= 12 else {
                    throw fail("edgePrinting", "requires a roll gauge, source URLs and one to twelve inscriptions")
                }
                if let dx = printing.dx {
                    // A DX number's two parts, on 135 film, with a documented source.
                    guard printing.formatID == "35mm", (1...127).contains(dx.part1),
                          (0...15).contains(dx.part2), dx.source.count <= 512,
                          let url = URL(string: dx.source), url.scheme == "https", url.host != nil else {
                        throw fail("edgePrinting.dx", "requires 135 film, a DX number and a source URL")
                    }
                }
                // Only 120 is printed by length; its marks come again at their own pitch.
                if let frameMM = printing.frameMM {
                    guard printing.formatID == "120", (10...200).contains(frameMM),
                          printing.marks.allSatisfy({ (10...200).contains($0.repeatMM ?? frameMM) }),
                          printing.marks.allSatisfy({ $0.counts != true || Int($0.text) != nil }) else {
                        throw fail("edgePrinting.frameMM", "requires 120 film, pitches of 10-200 mm and numbers that count")
                    }
                } else {
                    guard printing.marks.allSatisfy({ $0.repeatMM == nil && $0.counts == nil }) else {
                        throw fail("edgePrinting", "repeating inscriptions require frameMM")
                    }
                }
                guard printing.marks.allSatisfy({ $0.dots == nil
                    && ($0.face != .dots || printing.frameMM != nil && EdgeDotFont.covers($0.text)) }) else {
                    throw fail("edgePrinting.face", "dot lettering requires frameMM and the dot printer's characters")
                }
                if let density = printing.density {
                    guard density.count == 3, density.allSatisfy({ (0...4).contains($0) }) else {
                        throw fail("edgePrinting.density", "requires three densities of 0-4")
                    }
                }
                let along = g.horizontalTransport ? g.widthMM : g.heightMM
                let across = g.horizontalTransport ? g.heightMM : g.widthMM
                // Text lives outside the perforations (or in the unperforated 120 rebate).
                let rail = printing.formatID == "120" ? 2.5
                    : printing.formatID == "super8" ? 0.51
                    : ["8mm", "16mm", "standard16"].contains(printing.formatID) ? 0.8 : 2.01
                for mark in printing.marks {
                    try Self.checkText(mark.text, field: "edgePrinting.text", limit: 48, required: true, fail: fail)
                    guard [mark.xMM, mark.yMM, mark.widthMM, mark.heightMM].allSatisfy(\.isFinite),
                          mark.xMM >= 0, mark.yMM >= 0, mark.widthMM > 0, mark.heightMM > 0,
                          mark.xMM + mark.widthMM <= max(along, printing.frameMM ?? 0) * (printing.frameMM == nil ? 1 : 2),
                          mark.yMM + mark.heightMM <= across else {
                        throw fail("edgePrinting", "inscriptions must fit the outer film rebate in millimetres")
                    }
                    let onRail = mark.yMM + mark.heightMM <= rail || mark.yMM >= across - rail
                    // 16 mm human-readable signing also occupies the space between holes
                    // on the perforated edge; a Super 16 aperture starts 2.85 mm inboard.
                    let betweenSixteenPerfs = printing.formatID == "16mm"
                        && mark.yMM >= across - 2.85 && mark.xMM >= 0.635
                        && mark.xMM + mark.widthMM <= along - 0.635
                    guard onRail || betweenSixteenPerfs else {
                        throw fail("edgePrinting", "inscriptions cannot cross the aperture or perforations")
                    }
                }
            }
        }
        try check("referenceIlluminantKelvin",
                  referenceIlluminantKelvin ?? 5500, 2000...12000)
        if let spectralLineage {
            // A loaded id: a stock id, possibly behind a pack qualifier and a dot.
            try Self.checkIdentifier(spectralLineage, field: "spectralLineage",
                                     limit: 130, fail: fail)
        }

        try check("sensitivity", sensitivity, shape: (3, 3), -10...10)
        for (index, row) in sensitivity.enumerated() where abs(row.reduce(0, +)) < 1e-6 {
            throw fail("sensitivity", "row \(index) sums to zero and cannot be normalised")
        }

        try spectral.validate(schemaVersion: schemaVersion, fail: fail)

        // `curves` declares how many capture layers the emulsion has; every other per-layer
        // field is then checked against that count rather than against a literal, so a stock
        // that coats a different number is rejected once, here, with a reason — instead of
        // decoding cleanly and tripping a `precondition` somewhere inside the renderer.
        let layers = curves.count
        guard FilmStock.supportedCaptureLayerCounts.contains(layers) else {
            let supported = FilmStock.supportedCaptureLayerCounts
            throw fail("curves",
                       "declares \(layers) dye-forming capture layers; this build renders "
                       + (supported.lowerBound == supported.upperBound
                          ? "\(supported.lowerBound)"
                          : "\(supported.lowerBound)-\(supported.upperBound)")
                       + ". A layer that develops without forming a dye (REALA 500D's 4th "
                       + "Color Layer, say) belongs in donorLayers; a fourth *dye-forming* "
                       + "layer needs an N-to-dye forming step and an image pipeline that "
                       + "carries N planes; see FilmStock.supportedCaptureLayerCounts")
        }
        for (index, curve) in curves.enumerated() {
            if curve.sampled != nil && schemaVersion < 2 {
                throw fail("schemaVersion", "sampled characteristic curves require schema version 2")
            }
            try curve.validate(field: "curves[\(index)]", fail: fail)
        }

        let donors = donorLayers ?? []
        guard FilmStock.supportedDonorLayerCounts.contains(donors.count) else {
            throw fail("donorLayers",
                       "declares \(donors.count) donor layers; the packed kernel "
                       + "configuration carries at most "
                       + "\(FilmStock.supportedDonorLayerCounts.upperBound); see "
                       + "FilmStock.supportedDonorLayerCounts")
        }
        if donors.count > 1 && schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
            throw fail("donorLayers", "multiple donor layers require schema version 4")
        }
        let releaseGammaRange: ClosedRange<Float> =
            schemaVersion >= FilmStockDefinition.dirChemistrySchemaVersion ? 1...4 : 0.25...4
        for (index, donor) in donors.enumerated() {
            let field = "donorLayers[\(index)]"
            try Self.checkText(donor.name, field: "\(field).name", limit: 16,
                               required: true, fail: fail)
            guard donor.sensitivity.count == SpectralGrid.count else {
                throw fail("\(field).sensitivity",
                           "has \(donor.sensitivity.count) samples; expected "
                           + "\(SpectralGrid.count), 380...780 nm at 5 nm")
            }
            for value in donor.sensitivity {
                guard value.isFinite, (0...1e4).contains(value) else {
                    throw fail("\(field).sensitivity",
                               "holds \(value); expected 0...10000.0")
                }
            }
            guard donor.sensitivity.max() ?? 0 > 0 else {
                throw fail("\(field).sensitivity", "is zero at every wavelength")
            }
            try donor.curve.validate(field: "\(field).curve", fail: fail)
            guard donor.curve.sampled == nil else {
                throw fail("\(field).curve.sampled", "sampled records are supported only for dye-forming film curves")
            }
            // The same bound as `couplerInhibition`: a release row is the same physical
            // quantity, stated for a donor record instead of a dye-forming one.
            try check("\(field).inhibition", donor.inhibition, count: layers, 0...4)
            if schemaVersion >= FilmStockDefinition.dirChemistrySchemaVersion {
                // Schema 4 routes each non-dye donor through a single driving optical record `r_m`
                // (`<= 1` positive receiver entry). Zero active entries (`[0, 0, 0]`) remain legal
                // so Film Designer and calibration packs can dial a coated donor's amplitude down
                // to zero without tearing down its spectral sensitivity or curve slot.
                let activeReceivers = donor.inhibition.filter { $0 > 0 }.count
                guard activeReceivers <= 1 else {
                    throw fail("\(field).inhibition",
                               "schema 4 donor layers may target at most one receiver layer")
                }
            }
            try check("\(field).releaseGamma", donor.releaseGamma ?? 1, releaseGammaRange)
            if let releaseKappa = donor.releaseKappa, releaseKappa != 1,
               schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
                throw fail("\(field).releaseKappa",
                           "non-unit donor releaseKappa requires schema version 4")
            }
            try check("\(field).releaseKappa", donor.releaseKappa ?? 1, 0.05...20)
            if let depth = donor.depthUM {
                try check("\(field).depthUM", depth, -1000...1000)
            }
        }
        try paperCurve.validate(field: "paperCurve", fail: fail)
        guard paperCurve.sampled == nil else {
            throw fail("paperCurve.sampled", "sampled records are supported only for dye-forming film curves")
        }
        // A gamma inside its own bound still describes a print nothing can
        // make — 20 over the default gap is 18 D — so bound the density scale
        // too. 3.0 clears the measured sheet's 2.10 and every carried value.
        let paperRange = paperCurve.gamma * (paperCurve.shoulder - paperCurve.toe)
        guard paperRange <= 3.0 else {
            throw fail("paperCurve", "spans \(paperRange) D above base; expected at most 3.0")
        }
        try check("paperMidDensity", paperMidDensity ?? 0.744, 0.01...4)
        // The loader turns an unrecognised id into "no preference", so an id that is merely
        // misspelled would print on the default sheet and look deliberate. Name it here instead.
        if let medium = nativePrintMedium, PrintPaper.preset(id: medium) == nil {
            throw fail("nativePrintMedium",
                       "is \"\(medium)\"; expected one of "
                        + PrintPaper.allCases.map(\.id).joined(separator: ", "))
        }

        try check("flare", flare ?? 0, 0...1)
        // A tenth of the peak everywhere is already a layer seeing the whole spectrum three and a
        // third stops under its own band; nothing measured asks for more.
        try check("sensitivityFloor", sensitivityFloor ?? 0, 0...0.1)
        try check("emulsionDiffusionMM",
                  emulsionDiffusionMM ?? [Float](repeating: 0, count: layers),
                  count: layers, 0...2)
        try check("emulsionDiffusionSecondaryMM",
                  emulsionDiffusionSecondaryMM ?? [Float](repeating: 0, count: layers),
                  count: layers, 0...2)
        try check("emulsionDiffusionPrimaryShare",
                  emulsionDiffusionPrimaryShare ?? [Float](repeating: 1, count: layers),
                  count: layers, 0...1)
        try check("mtfLumaShare", mtfLumaShare ?? 0, 0...1)
        try check("lumaDiffusionMM", lumaDiffusionMM ?? 0, 0...2)

        try check("couplerInhibition", couplerInhibition, shape: (layers, layers), 0...4)
        try check("couplerReleaseGamma", couplerReleaseGamma ?? [1, 1, 1],
                  count: layers, releaseGammaRange)
        if let couplerReleaseKappa, couplerReleaseKappa != [1, 1, 1],
           schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
            throw fail("couplerReleaseKappa", "couplerReleaseKappa requires schema version 4")
        }
        try check("couplerReleaseKappa", couplerReleaseKappa ?? [1, 1, 1],
                  count: layers, 0.05...20)
        func checkCouplerGeometry(_ geometry: CouplerGeometry, field: String) throws {
            try check("\(field).layerDepthUM", geometry.layerDepthUM,
                      count: layers, -1000...1000)
            // Gaps are read off neighbouring array entries, so a stack listed out of order would
            // silently pair the wrong layers across the wrong interlayer.
            let depths = geometry.layerDepthUM
            let rising = zip(depths, depths.dropFirst()).allSatisfy { $0 < $1 }
            let falling = zip(depths, depths.dropFirst()).allSatisfy { $0 > $1 }
            guard rising || falling else {
                throw fail("\(field).layerDepthUM",
                           "must be strictly monotonic so neighbouring entries are "
                           + "neighbouring layers; got \(depths)")
            }
            let transmissionUpper: Float = schemaVersion >= FilmStockDefinition.dirChemistrySchemaVersion
                ? 0.88 : 1
            try check("\(field).interlayerTransmission",
                      geometry.interlayerTransmission,
                      count: depths.count - 1, 0...transmissionUpper)
            // Non-negative: a negative release would have a layer *develop* its neighbours, which
            // `releaseSolvedFromInterImage` refuses to return in the first place.
            try check("\(field).release", geometry.release, count: layers, 0...4)
            try check("\(field).selfRetention", geometry.selfRetention, 0...1)
            if geometry.receiverSusceptibility != [1, 1, 1],
               schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
                throw fail("\(field).receiverSusceptibility",
                           "receiverSusceptibility requires schema version 4")
            }
            try check("\(field).receiverSusceptibility",
                      geometry.receiverSusceptibility, count: layers, 0...4)
        }
        if let couplerGeometry {
            try checkCouplerGeometry(couplerGeometry, field: "couplerGeometry")
        }
        try check("couplerDiffusionMM", couplerDiffusionMM, 0...2)
        try check("chromaticFringeAmount", chromaticFringeAmount ?? 0, 0...1)
        try check("chromaticFringeRadiusMM", chromaticFringeRadiusMM ?? 0.1, 0...2)
        try check("adjacencyStrength", adjacencyStrength ?? 0, 0...4)
        try check("adjacencyRadiusMM", adjacencyRadiusMM ?? 0, 0...2)

        try check("grainStrength", grainStrength, 0...1)
        try check("grainSizeMM", grainSizeMM, 0.0005...0.5)
        try check("grainLayerWeights", grainLayerWeights, count: layers, 0...10)
        try check("grainLumaCorrelation", grainLumaCorrelation ?? 0, 0...1)
        try check("grainMottleShare", grainMottleShare ?? 0, 0...0.9)
        try check("grainMottleSizeRatio", grainMottleSizeRatio ?? 3, 1...8)
        // The two density scales must stay well inside the film's own scale: a toe wider than
        // the whole curve would move the peak off the end of it, and a decay that long would
        // leave the coarse population never handing over to the fine one, which is the
        // measurement's one unambiguous feature.
        // The hump is likewise held inside the scale, and no narrower than the printed curves
        // can resolve.
        for (record, row) in (grainDensityProfile ?? FilmStock.defaultGrainDensityProfile)
            .records.enumerated() {
            let name = "grainDensityProfile[\(record)]"
            try check(name, row, count: GrainDensityProfile.coefficientCount, 0...100)
            try check("\(name).toeDensity", row[1], 0.001...1)
            try check("\(name).decayDensity", row[2], 0.01...4)
            try check("\(name).humpAmplitude", row[3], 0...20)
            try check("\(name).humpDensity", row[4], 0...4)
            try check("\(name).humpWidth", row[5], 0.05...2)
        }
        if let profile = grainReversalProfile {
            try check("grainReversalProfile", profile, count: 2, 0.1...10)
            try check("grainReversalProfile.exponent", profile[0], 0.1...2)
        }
        try check("halationStrength", halationStrength, count: layers, 0...1)
        try check("halationLookScale", halationLookScale ?? 1, 0...100)
        try check("halationHazeMM", halationHazeMM ?? 0, 0...0.5)
        for (field, profile) in [("halationProfile", halationProfile),
                                 ("estimatedHalationProfile", estimatedHalationProfile)] {
            guard let profile else { continue }
            try check("\(field).roundTripOpticalDepth",
                      profile.roundTripOpticalDepth, count: layers, 0...20)
            try check("\(field).angularExponent",
                      profile.angularExponent, count: layers, 0...16)
            try check("\(field).diffuseShare",
                      profile.diffuseShare, count: layers, 0...1)
            try check("\(field).diffuseSigmaMM",
                      profile.diffuseSigmaMM, count: layers, 0...1)
            try check("\(field).bounceRetention",
                      profile.bounceRetention, count: layers, 0...1)
            if let depths = profile.recordDepthMM {
                try check("\(field).recordDepthMM", depths, count: layers, 0...0.1)
            }
            for layer in 0..<layers
            where profile.diffuseShare[layer] > 0
                && profile.diffuseSigmaMM[layer] <= 0 {
                throw fail("\(field).diffuseSigmaMM",
                           "layer \(layer) must be positive when diffuseShare is non-zero")
            }
        }
        if let matrix = halationReturnMatrix {
            guard matrix.count == layers else {
                throw fail("halationReturnMatrix",
                           "expects \(layers) receiver rows, found \(matrix.count)")
            }
            for row in matrix {
                try check("halationReturnMatrix", row, count: layers, 0...1)
            }
        }

        if let reciprocityFailure {
            try check("reciprocityFailure.thresholdSeconds",
                      reciprocityFailure.thresholdSeconds, 0.01...100_000)
            try check("reciprocityFailure.lostStopsPerDecade",
                      reciprocityFailure.lostStopsPerDecade, 0...4)
            if let statedThrough = reciprocityFailure.statedThroughSeconds {
                try check("reciprocityFailure.statedThroughSeconds", statedThrough,
                          reciprocityFailure.thresholdSeconds...100_000)
            }
            if let weights = reciprocityFailure.layerWeights {
                try check("reciprocityFailure.layerWeights", weights,
                          count: 3, 0...4)
            }
        }

        if let development {
            try Self.checkText(development.developer, field: "development.developer",
                               limit: 96, required: true, fail: fail)
            try Self.checkText(development.dilution, field: "development.dilution",
                               limit: 32, required: false, fail: fail)
            try Self.checkText(development.agitation, field: "development.agitation",
                               limit: 128, required: true, fail: fail)
            try Self.checkText(development.source, field: "development.source",
                               limit: 192, required: true, fail: fail)
            try check("development.temperatureC", development.temperatureC, 0...50)
            guard (1...10_000).contains(development.sourcePage) else {
                throw fail("development.sourcePage",
                           "is \(development.sourcePage); expected 1...10000")
            }
            guard !development.conditions.isEmpty else {
                throw fail("development.conditions", "is empty")
            }
            let sortedStops = development.conditions.map(\.stops).sorted()
            for pair in zip(sortedStops, sortedStops.dropFirst())
            where abs(pair.0 - pair.1) <= 1e-4 {
                throw fail("development.conditions", "repeats \(pair.0) stops")
            }
            for (index, condition) in development.conditions.enumerated() {
                let field = "development.conditions[\(index)]"
                try check("\(field).stops", condition.stops, -6...6)
                guard abs(condition.stops) > 1e-4 else {
                    throw fail("\(field).stops",
                               "reference development is already the stock and must not be repeated")
                }
                try Self.checkText(condition.label, field: "\(field).label",
                                   limit: 64, required: true, fail: fail)
                try check("\(field).timeMinutes", condition.timeMinutes, 0.1...120)
                guard condition.resolvedBasis != nil else {
                    throw fail("\(field).basis", "is \(condition.basis); expected measured, "
                               + "transferred with basisStock, or estimated without it")
                }
                try Self.checkText(condition.basisStock, field: "\(field).basisStock",
                                   limit: 64, required: condition.basis == "transferred", fail: fail)
                if let exposureIndex = condition.exposureIndex {
                    try check("\(field).exposureIndex", exposureIndex, 1...1_000_000)
                }
                guard condition.curves.count == layers else {
                    throw fail("\(field).curves",
                               "has \(condition.curves.count) entries; expected \(layers)")
                }
                for (curveIndex, curve) in condition.curves.enumerated() {
                    if curve.sampled != nil && schemaVersion < 2 {
                        throw fail("schemaVersion", "sampled characteristic curves require schema version 2")
                    }
                    try curve.validate(field: "\(field).curves[\(curveIndex)]", fail: fail)
                }
                if let donorCurves = condition.donorCurves {
                    guard donorCurves.count == donors.count else {
                        throw fail("\(field).donorCurves",
                                   "has \(donorCurves.count) entries; expected \(donors.count)")
                    }
                    for (curveIndex, curve) in donorCurves.enumerated() {
                        guard curve.sampled == nil else {
                            throw fail("\(field).donorCurves[\(curveIndex)].sampled", "sampled records are supported only for dye-forming film curves")
                        }
                        try curve.validate(field: "\(field).donorCurves[\(curveIndex)]", fail: fail)
                    }
                }
                if let value = condition.grainStrength {
                    try check("\(field).grainStrength", value, 0...1)
                }
                if let value = condition.grainSizeMM {
                    try check("\(field).grainSizeMM", value, 0.0005...0.5)
                }
                if let values = condition.grainLayerWeights {
                    try check("\(field).grainLayerWeights", values, count: layers, 0...10)
                }
                if let value = condition.grainFogDensity {
                    try check("\(field).grainFogDensity", value, 0...6)
                }
                if let value = condition.adjacencyStrength {
                    try check("\(field).adjacencyStrength", value, 0...4)
                }
                if let value = condition.couplerScale {
                    if schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
                        throw fail("\(field).couplerScale",
                                   "condition couplerScale requires schema version 4")
                    }
                    try check("\(field).couplerScale", value, 0...2)
                }
                if let geometry = condition.couplerGeometry {
                    if schemaVersion < FilmStockDefinition.dirChemistrySchemaVersion {
                        throw fail("\(field).couplerGeometry",
                                   "condition couplerGeometry requires schema version 4")
                    }
                    try checkCouplerGeometry(geometry, field: "\(field).couplerGeometry")
                }
            }
        }

        if schemaVersion >= FilmStockDefinition.dirChemistrySchemaVersion {
            let resolvedCurves = curves.map(\.curve)
            let resolvedDonors = donors.map(\.layer)
            let resolvedKappa = couplerReleaseKappa ?? [1, 1, 1]
            let resolvedGamma = couplerReleaseGamma ?? [1, 1, 1]
            let referenceInhibition = couplerGeometry?.matrix() ?? couplerInhibition
            let referenceLoopGain = FilmEngineInvocation.loopGainGamma1(
                curves: resolvedCurves,
                couplerReleaseKappa: resolvedKappa,
                couplerReleaseGamma: resolvedGamma,
                inhibition: referenceInhibition,
                donors: resolvedDonors)
            guard referenceLoopGain <= FilmEngineInvocation.maximumLoopGain else {
                throw fail("couplerInhibition",
                           "loop gain \(referenceLoopGain) exceeds \(FilmEngineInvocation.maximumLoopGain)")
            }
            for (index, condition) in (development?.conditions ?? []).enumerated() {
                let field = "development.conditions[\(index)]"
                let condCurves = condition.curves.map(\.curve)
                let condDonors: [DonorCaptureLayer]
                if let explicitDonorCurves = condition.donorCurves?.map(\.curve) {
                    condDonors = zip(resolvedDonors, explicitDonorCurves).map { donor, curve in
                        var updated = donor
                        updated.curve = curve
                        return updated
                    }
                } else {
                    condDonors = resolvedDonors
                }
                let condInhibition = (condition.couplerGeometry ?? couplerGeometry)?.matrix()
                    ?? couplerInhibition
                let rawCondLoopGain = FilmEngineInvocation.loopGainGamma1(
                    curves: condCurves,
                    couplerReleaseKappa: resolvedKappa,
                    couplerReleaseGamma: resolvedGamma,
                    inhibition: condInhibition,
                    donors: condDonors)
                if let explicitScale = condition.couplerScale {
                    let condLoopGain = explicitScale * rawCondLoopGain
                    guard condLoopGain <= FilmEngineInvocation.maximumLoopGain else {
                        throw fail("\(field).couplerInhibition",
                                   "loop gain \(condLoopGain) exceeds \(FilmEngineInvocation.maximumLoopGain)")
                    }
                } else {
                    // Unscaled push conditions rely on runtime per-receiver-row clamping
                    // (`effectiveCouplerRowScales`) so steeper push curves do not require baking a
                    // collateral global `couplerScale < 1`; bound raw unscaled gain against runaway curves.
                    guard rawCondLoopGain <= FilmEngineInvocation.maximumUnscaledConditionLoopGain else {
                        throw fail("\(field).couplerInhibition",
                                   "unscaled condition loop gain \(rawCondLoopGain) exceeds \(FilmEngineInvocation.maximumUnscaledConditionLoopGain)")
                    }
                }
            }
        }

        if case let .separatedBase(_, imageDyeDensity, minimumDensity) = spectral,
           imageDyeDensity.contains(where: { $0.contains { $0 < 0 } }) {
            var maxRanges = (0..<layers).map { k -> Float in
                let c = curves[k].curve
                return max(c.dMax - c.dMin, 0)
            }
            if let development {
                for condition in development.conditions {
                    for k in 0..<layers {
                        let c = condition.curves[k].curve
                        maxRanges[k] = max(maxRanges[k], c.dMax - c.dMin)
                    }
                }
            }
            let dFloor = minimumDensity.min() ?? 0
            let fogHeadroom = FilmStock.maskFogHeadroom
            for i in 0..<SpectralGrid.count {
                var maxDepletion: Float = 0
                for k in 0..<layers {
                    maxDepletion += (maxRanges[k] + fogHeadroom[k]) * max(-imageDyeDensity[k][i], 0)
                }
                if minimumDensity[i] - maxDepletion < dFloor - 0.005 {
                    throw fail("spectral.imageDyeDensity",
                               "mask depletion at \(SpectralGrid.wavelengths[i]) nm drops density below support floor (\(dFloor))")
                }
            }
            if !(isMonochrome ?? false) {
                for light in NegativeScanCrosstalk.Light.allCases {
                    let diag = NegativeScanCrosstalk.unmixDiagnostics(
                        dyes: imageDyeDensity, light: light)
                    guard diag.determinant.isFinite, diag.determinant >= 1e-3,
                          let rowSums = diag.equalDensityRowSums,
                          rowSums.allSatisfy({
                              $0.isFinite && (0.5...2).contains($0)
                                  && (0.5...2).contains(1 / $0)
                          }) else {
                        throw fail("spectral.imageDyeDensity",
                                   "signed dye spectra fail scan crosstalk conditioning under \(light.rawValue) light")
                    }
                }
            }
        }
    }

    /// `self` if it passes, for use in a decode chain.
    func validated() throws -> FilmStockDefinition {
        try validate()
        return self
    }

    private static func checkIdentifier(
        _ value: String, field: String, limit: Int,
        fail: (String, String) -> ValidationFailure) throws {
        guard !value.isEmpty else { throw fail(field, "is empty") }
        guard value.count <= limit else {
            throw fail(field, "is longer than \(limit) characters")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw fail(field, "may hold only letters, digits, '-', '_' and '.'")
        }
    }

    private static func checkText(
        _ value: String?, field: String, limit: Int, required: Bool,
        fail: (String, String) -> ValidationFailure) throws {
        guard let value else {
            if required { throw fail(field, "is missing") }
            return
        }
        if required && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw fail(field, "is empty")
        }
        guard value.count <= limit else {
            throw fail(field, "is longer than \(limit) characters")
        }
    }
}

extension FilmStockDefinition.CurveSpec {
    func validate(field: String,
                  fail: (String, String) -> FilmStockDefinition.ValidationFailure) throws {
        for (name, value) in [("dMin", dMin), ("gamma", gamma), ("toe", toe),
                              ("toeWidth", toeWidth), ("shoulder", shoulder),
                              ("shoulderWidth", shoulderWidth)] {
            guard value.isFinite else {
                throw fail("\(field).\(name)", "is not a finite number")
            }
        }
        guard (-1...6).contains(dMin) else {
            throw fail("\(field).dMin", "is \(dMin); expected -1...6")
        }
        guard (0.01...20).contains(gamma) else {
            throw fail("\(field).gamma", "is \(gamma); expected 0.01...20")
        }
        guard (-12...12).contains(toe), (-12...12).contains(shoulder) else {
            throw fail(field, "puts toe or shoulder outside -12...12 log exposure")
        }
        guard shoulder > toe else {
            throw fail(field, "has its shoulder at or below its toe")
        }
        guard (0.001...20).contains(toeWidth), (0.001...20).contains(shoulderWidth) else {
            throw fail(field, "has a toe or shoulder width outside 0.001...20")
        }
        if let secondary {
            try secondary.validate(field: "\(field).secondary", fail: fail)
        }
        if let sampled {
            guard sampled.logExposure.allSatisfy({ (-12...12).contains($0) }),
                  sampled.density.allSatisfy({ $0 >= dMin && $0 <= 20 }),
                  sampled.density.first == dMin else {
                throw fail("\(field).sampled", "requires bounded densities and a dMin first endpoint")
            }
        }
    }
}

extension FilmStockDefinition.CurveSpec.ComponentSpec {
    func validate(field: String,
                  fail: (String, String) -> FilmStockDefinition.ValidationFailure) throws {
        for (name, value) in [("gamma", gamma), ("toe", toe),
                              ("toeWidth", toeWidth), ("shoulder", shoulder),
                              ("shoulderWidth", shoulderWidth)] {
            guard value.isFinite else {
                throw fail("\(field).\(name)", "is not a finite number")
            }
        }
        guard (0.001...20).contains(gamma) else {
            throw fail("\(field).gamma", "is \(gamma); expected 0.001...20")
        }
        guard (-12...12).contains(toe), (-12...12).contains(shoulder), shoulder > toe else {
            throw fail(field, "has invalid toe/shoulder positions")
        }
        guard (0.001...20).contains(toeWidth), (0.001...20).contains(shoulderWidth) else {
            throw fail(field, "has a toe or shoulder width outside 0.001...20")
        }
    }
}

extension FilmStockDefinition.SpectralSpec {
    func validate(schemaVersion: Int = FilmStockDefinition.currentSchemaVersion,
                  fail: (String, String) -> FilmStockDefinition.ValidationFailure) throws {
        func checkSamples(_ rows: [[Float]], field: String,
                          range: ClosedRange<Float>, needsSignal: Bool) throws {
            guard rows.count == 3 else {
                throw fail(field, "has \(rows.count) layers; expected 3, in R, G, B order")
            }
            for (index, row) in rows.enumerated() {
                guard row.count == SpectralGrid.count else {
                    throw fail("\(field)[\(index)]",
                               "has \(row.count) samples; expected \(SpectralGrid.count), "
                                   + "380...780 nm at 5 nm")
                }
                for value in row {
                    guard value.isFinite else {
                        throw fail("\(field)[\(index)]", "holds a value that is not finite")
                    }
                    guard range.contains(value) else {
                        throw fail("\(field)[\(index)]",
                                   "holds \(value); expected \(range.lowerBound)..."
                                       + "\(range.upperBound)")
                    }
                }
                if needsSignal, row.max() ?? 0 <= 0 {
                    throw fail("\(field)[\(index)]", "is zero at every wavelength")
                }
            }
        }

        switch self {
        case let .separatedBase(layerSensitivity, imageDyeDensity, minimumDensity):
            try checkSamples(layerSensitivity, field: "spectral.layerSensitivity",
                             range: 0...1e4, needsSignal: true)
            let dyeRange: ClosedRange<Float> =
                schemaVersion >= FilmStockDefinition.dirChemistrySchemaVersion ? -1...100 : 0...100
            try checkSamples(imageDyeDensity, field: "spectral.imageDyeDensity",
                             range: dyeRange, needsSignal: false)
            guard minimumDensity.count == SpectralGrid.count,
                  minimumDensity.allSatisfy({ $0.isFinite && (0...100).contains($0) }) else {
                throw fail("spectral.minimumDensity",
                           "requires 81 finite densities in 0...100 on the 380...780 nm grid")
            }
        case let .samples(layerSensitivity, imageDyeDensity):
            try checkSamples(layerSensitivity, field: "spectral.layerSensitivity",
                             range: 0...1e4, needsSignal: true)
            try checkSamples(imageDyeDensity, field: "spectral.imageDyeDensity",
                             range: 0...100, needsSignal: false)
        case let .measured(layerSensitivity, _):
            try checkSamples(layerSensitivity, field: "spectral.layerSensitivity",
                             range: 0...1e4, needsSignal: true)
        case let .color(peaksNM, widthsNM, _):
            guard peaksNM.count == 3 else {
                throw fail("spectral.peaksNM",
                           "has \(peaksNM.count) entries; expected 3")
            }
            for peak in peaksNM {
                guard peak.isFinite, (300...900).contains(peak) else {
                    throw fail("spectral.peaksNM", "holds \(peak) nm; expected 300...900")
                }
            }
            if let widthsNM {
                guard widthsNM.count == 3 else {
                    throw fail("spectral.widthsNM",
                               "has \(widthsNM.count) entries; expected 3")
                }
                for width in widthsNM {
                    guard width.isFinite, (1...400).contains(width) else {
                        throw fail("spectral.widthsNM",
                                   "holds \(width) nm; expected 1...400")
                    }
                }
            }
        case let .monochrome(rgbWeights):
            guard rgbWeights.count == 3 else {
                throw fail("spectral.rgbWeights",
                           "has \(rgbWeights.count) entries; expected 3")
            }
            for weight in rgbWeights {
                guard weight.isFinite, (0...100).contains(weight) else {
                    throw fail("spectral.rgbWeights", "holds \(weight); expected 0...100")
                }
            }
            guard rgbWeights.reduce(0, +) > 0 else {
                throw fail("spectral.rgbWeights", "sums to zero")
            }
        }
    }
}
