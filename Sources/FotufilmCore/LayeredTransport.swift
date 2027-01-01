import Foundation

/// An explicitly conditional launch model. The layer stack determines where returned light
/// lands; independently supplied returned/direct ratios determine its calibrated amount.
/// Neither a cosine-power launch nor the ratios are a measurement of multiple scattering.
public struct LayeredTransport: Codable, Sendable, Equatable {
    public struct Layer: Codable, Sendable, Equatable {
        public var id: String
        public var thicknessMM: Double
        /// Either one constant or a sample on every wavelength in SpectralGrid.
        public var refractiveIndex: [Double]
        public var absorptionPerMM: [Double]

        public init(id: String, thicknessMM: Double, refractiveIndex: [Double],
                    absorptionPerMM: [Double]) {
            self.id = id; self.thicknessMM = thicknessMM
            self.refractiveIndex = refractiveIndex
            self.absorptionPerMM = absorptionPerMM
        }
    }

    public var revision: Int = 1
    public var kind: String = "conditional-launch"
    public var constructionID: String
    public var wavelengthsNM: [Double] = SpectralGrid.wavelengths.map(Double.init)
    /// Ordered from the exposing surface to the rear surface.
    public var layers: [Layer]
    public var frontIndex: [Double]
    public var rearIndex: [Double]
    /// Reflectance of an opaque backing; its complement is absorbed. Nil uses the dielectric boundary.
    public var rearReflectance: [Double]?
    /// Reflectance of a plate pressed against an open rear surface, as a camera's pressure plate
    /// is. Light the rear surface transmits returns from it, re-crossing that surface in place.
    public var rearPlateReflectance: [Double]?
    /// Optional air-gap thickness (mm) between the rear film surface and the camera pressure plate.
    /// Nil keeps the zero-gap in-place pressure plate model.
    public var rearPlateGapMM: Double?
    /// Optional Lambertian diffuse reflection share [0...1] for the camera pressure plate.
    /// Sub-critical transmitted flux re-emits uniformly over the air hemisphere into the rear face.
    public var rearPlateDiffuseShare: Double?
    /// Capture/launch planes measured down from the exposing surface, in R,G,B order.
    public var recordDepthMM: [Double]
    public var angularExponent: [[Double]]
    /// Fraction captured on each subsequent crossing of its receiver plane.
    public var captureProbability: [[Double]]
    public var returnedToDirect: [[Double]]
    /// Independently specified compact no-return response; not added to the old emulsion MTF.
    public var coreSigmaMM: [Double]

    public init(constructionID: String, layers: [Layer],
                frontIndex: [Double] = [1], rearIndex: [Double] = [1],
                rearReflectance: [Double]? = nil, rearPlateReflectance: [Double]? = nil,
                rearPlateGapMM: Double? = nil, rearPlateDiffuseShare: Double? = nil,
                recordDepthMM: [Double],
                angularExponent: [[Double]], captureProbability: [[Double]],
                returnedToDirect: [[Double]], coreSigmaMM: [Double]) {
        self.constructionID = constructionID
        self.layers = layers; self.frontIndex = frontIndex; self.rearIndex = rearIndex
        self.rearReflectance = rearReflectance; self.rearPlateReflectance = rearPlateReflectance
        self.rearPlateGapMM = rearPlateGapMM; self.rearPlateDiffuseShare = rearPlateDiffuseShare
        self.recordDepthMM = recordDepthMM
        self.angularExponent = angularExponent; self.captureProbability = captureProbability
        self.returnedToDirect = returnedToDirect; self.coreSigmaMM = coreSigmaMM
    }

    public func validate() throws {
        func require(_ condition: Bool, _ text: String) throws {
            if !condition { throw TransportError.invalid(text) }
        }
        func spectrum(_ values: [Double], _ range: ClosedRange<Double>, _ name: String) throws {
            try require(values.count == 1 || values.count == SpectralGrid.count,
                        "\(name) must have one or \(SpectralGrid.count) samples")
            try require(values.allSatisfy { $0.isFinite && range.contains($0) },
                        "\(name) contains an invalid value")
        }
        try require(revision == 1 && kind == "conditional-launch", "unsupported transport revision/kind")
        try require(!constructionID.isEmpty && constructionID.utf8.count <= 128,
                    "invalid construction ID")
        try require(wavelengthsNM == SpectralGrid.wavelengths.map(Double.init), "transport wavelength grid mismatch")
        try require(!layers.isEmpty && layers.count <= 16, "expected 1...16 optical layers")
        try require(Set(layers.map(\.id)).count == layers.count, "duplicate optical layer IDs")
        for layer in layers {
            try require(!layer.id.isEmpty && layer.id.utf8.count <= 128, "invalid optical layer ID")
            try require(layer.thicknessMM.isFinite && layer.thicknessMM > 0 && layer.thicknessMM <= 2,
                        "invalid layer thickness")
            try spectrum(layer.refractiveIndex, 1...4, "refractiveIndex")
            try spectrum(layer.absorptionPerMM, 0...100_000, "absorptionPerMM")
        }
        try spectrum(frontIndex, 1...4, "frontIndex")
        try spectrum(rearIndex, 1...4, "rearIndex")
        if let rearReflectance { try spectrum(rearReflectance, 0...1, "rearReflectance") }
        if let rearPlateReflectance {
            try require(rearReflectance == nil, "an opaque backing leaves no rear surface for a plate")
            try spectrum(rearPlateReflectance, 0...1, "rearPlateReflectance")
        }
        if let rearPlateGapMM {
            try require(rearPlateGapMM.isFinite && (0...2.0).contains(rearPlateGapMM),
                        "invalid rearPlateGapMM")
        }
        if let rearPlateDiffuseShare {
            try require(rearPlateDiffuseShare.isFinite && (0...1.0).contains(rearPlateDiffuseShare),
                        "invalid rearPlateDiffuseShare")
        }
        let thickness = layers.reduce(0) { $0 + $1.thicknessMM }
        try require(recordDepthMM.count == 3 && recordDepthMM.allSatisfy {
            $0.isFinite && $0 > 0 && $0 < thickness
        }, "receiver planes must lie inside the stack")
        try require(coreSigmaMM.count == 3 && coreSigmaMM.allSatisfy {
            $0.isFinite && (0...0.5).contains($0)
        }, "invalid core sigma")
        for (rows, range, name) in [(angularExponent, 0.0...32.0, "angularExponent"),
                                  (captureProbability, 0.001...1.0, "captureProbability"),
                                  (returnedToDirect, 0.0...100.0, "returnedToDirect")] {
            try require(rows.count == 3, "\(name) needs three receiver rows")
            for row in rows { try spectrum(row, range, name) }
        }
    }

    static func sample(_ spectrum: [Double], _ band: Int) -> Double {
        spectrum.count == 1 ? spectrum[0] : spectrum[band]
    }
}

public enum TransportError: Error, LocalizedError {
    case invalid(String)
    case convergence(String)
    case unsupported(String)
    case backend(String)
    public var errorDescription: String? {
        switch self {
        case .invalid(let s), .convergence(let s), .unsupported(let s), .backend(let s):
            return "Layered transport: \(s)"
        }
    }
}

/// A rotationally symmetric probability distribution represented by positive radial masses.
/// Ring nodes are quadrature, not a sixteen-direction rendering approximation.
public struct TransportRadialKernel: Sendable, Equatable {
    public let radiusMM: [Double]
    public let mass: [Double]

    public init(radiusMM: [Double], mass: [Double]) throws {
        guard !mass.isEmpty, radiusMM.count == mass.count,
              zip(radiusMM, mass).allSatisfy({ $0.isFinite && $0 >= 0 && $1.isFinite && $1 >= 0 }),
              mass.reduce(0, +).isFinite, mass.reduce(0, +) > 0 else {
            throw TransportError.invalid("invalid radial probability distribution")
        }
        let sum = mass.reduce(0, +)
        let sorted = zip(radiusMM, mass).sorted { $0.0 < $1.0 }
        self.radiusMM = sorted.map(\.0)
        self.mass = sorted.map { $0.1 / sum }
    }

    public func encircledEnergy(radiusMM radius: Double) -> Double {
        zip(radiusMM, mass).reduce(0) { $0 + ($1.0 <= radius ? $1.1 : 0) }
    }

    public func quantile(_ fraction: Double) -> Double {
        var sum = 0.0
        for (r, w) in zip(radiusMM, mass) {
            sum += w
            if sum >= fraction { return r }
        }
        return radiusMM.last ?? 0
    }

    public func edgeSpread(distanceMM x: Double) -> Double {
        if x < 0 { return 1 - edgeSpread(distanceMM: -x) }
        if x == 0 { return 0.5 }
        return zip(radiusMM, mass).reduce(0) { sum, node in
            sum + (node.0 > x ? node.1 * acos(x / node.0) / .pi : 0)
        }
    }

    static func gaussian(sigmaMM: Double, nodes: Int = 128) throws -> Self {
        guard sigmaMM > 0 else { return try Self(radiusMM: [0], mass: [1]) }
        return try Self(radiusMM: (0..<nodes).map {
            sigmaMM * sqrt(-2 * log(1 - (Double($0) + 0.5) / Double(nodes)))
        }, mass: Array(repeating: 1, count: nodes))
    }
}

public struct TransportSolveResult: Sendable {
    public let kernel: TransportRadialKernel?
    /// Power conditional on the declared launch, not incident scene power.
    public let captured: Double
    /// Capture before a rear reflection; excluded from the returned-light kernel.
    public let unreturnedCapture: Double
    public let absorbed: Double
    public let escaped: Double
    public let unresolved: Double
    public let angularSamples: Int
    public var accountingResidual: Double { abs(1 - captured - unreturnedCapture - absorbed - escaped - unresolved) }
}

public enum LayeredTransportSolver {
    /// Fresnel POWER reflectance. Refraction changes solid angle, not packet power.
    public static func fresnel(from n1: Double, to n2: Double, invariant p: Double)
        -> (s: Double, p: Double) {
        guard p < n1 else { return (1, 1) }
        if p >= n2 { return (1, 1) }
        let c1 = sqrt(max(0, 1 - (p / n1) * (p / n1)))
        let c2 = sqrt(max(0, 1 - (p / n2) * (p / n2)))
        let ds = n1 * c1 + n2 * c2, dp = n2 * c1 + n1 * c2
        return (ds > 0 ? pow((n1 * c1 - n2 * c2) / ds, 2) : 1,
                dp > 0 ? pow((n2 * c1 - n1 * c2) / dp, 2) : 1)
    }

    /// Integrates specular branches after a declared forward scattering launch at one receiver.
    /// Each receiver is a separate conditional experiment, not three claims on the same photon.
    public static func solve(_ model: LayeredTransport, receiver: Int, band: Int,
                             angularSamples: Int = 512, residualTolerance: Double = 1e-7)
        throws -> TransportSolveResult {
        try model.validate()
        guard (0..<3).contains(receiver), (0..<SpectralGrid.count).contains(band),
              (32...8192).contains(angularSamples), residualTolerance.isFinite,
              residualTolerance > 0 && residualTolerance <= 1e-3 else {
            throw TransportError.invalid("invalid solve request")
        }
        let source = model.recordDepthMM[receiver]
        var positions = [0.0]
        for layer in model.layers { positions.append(positions.last! + layer.thicknessMM) }
        // Insert an index-matched virtual capture plane; it neither refracts nor reflects.
        var edges = positions
        if !edges.contains(source) { edges.append(source) }
        edges.sort()
        let sourceEdge = edges.firstIndex(of: source)!
        let count = edges.count - 1
        var indices = [Double](), absorption = [Double]()
        for j in 0..<count {
            let center = (edges[j] + edges[j+1]) / 2
            let l = (0..<model.layers.count).first { center < positions[$0+1] }!
            indices.append(LayeredTransport.sample(model.layers[l].refractiveIndex, band))
            absorption.append(LayeredTransport.sample(model.layers[l].absorptionPerMM, band))
        }
        let n0 = indices[sourceEdge]
        let q = LayeredTransport.sample(model.angularExponent[receiver], band)
        let capture = LayeredTransport.sample(model.captureProbability[receiver], band)
        // Each segment's traversal count, a lane per segment (16 layers and the virtual plane at
        // most), with an additive hash of them kept as they grow: a branch copies no storage
        // and a merge hashes one word, then compares the counts themselves.
        typealias Visits = SIMD32<UInt16>
        let segmentHashes = (0..<count).map { j -> UInt64 in
            var z = UInt64(j + 1) &* 0x9e3779b97f4a7c15
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        struct Packet {
            var layer: Int; var down: Bool; var r: Double; var s: Double; var p: Double
            var returned: Bool; var events: Int; var visits: Visits; var visited: UInt64
        }
        struct PathKey: Hashable {
            let layer: Int; let down: Bool; let returned: Bool; let visits: Visits; let visited: UInt64
            func hash(into hasher: inout Hasher) {
                hasher.combine(visited &+ UInt64(layer) << 2 &+ (down ? 2 : 0) &+ (returned ? 1 : 0))
            }
        }
        struct SolveAcc {
            var radii = [Double]()
            var masses = [Double]()
            var captured = 0.0
            var unreturnedCapture = 0.0
            var absorbed = 0.0
            var escaped = 0.0
            var unresolved = 0.0
            var diffusePlatePower = 0.0
            var diffusePlateR2Num = 0.0
        }
        var acc = SolveAcc()
        let plateGapMM = max(0.0, model.rearPlateGapMM ?? 0.0)
        let plateDiffuseShare = (model.rearPlateReflectance != nil)
            ? min(max(model.rearPlateDiffuseShare ?? 0.0, 0.0), 1.0) : 0.0
        let useExtendedPlate = (model.rearPlateReflectance != nil) && (plateGapMM > 0 || plateDiffuseShare > 0)

        func runQueue(_ initial: [Packet], invariant: Double, allowDiffuseLaunch: Bool,
                      acc: inout SolveAcc) throws {
            var queue = initial
            var nextQueue = [Packet](), lookup = [PathKey: Int]()
            while !queue.isEmpty {
                nextQueue.removeAll(keepingCapacity: true); lookup.removeAll(keepingCapacity: true)
                // Paths with the same segment traversal counts have exactly the same lateral
                // displacement. Combine their power before further branching, without radial bins.
                func enqueue(_ packet: Packet) {
                    let key = PathKey(layer: packet.layer, down: packet.down,
                                      returned: packet.returned, visits: packet.visits,
                                      visited: packet.visited)
                    if let i = lookup[key] {
                        nextQueue[i].s += packet.s; nextQueue[i].p += packet.p
                    } else { lookup[key] = nextQueue.count; nextQueue.append(packet) }
                }
                for var packet in queue {
                    let power = packet.s + packet.p
                    if power < residualTolerance * 1e-4 / Double(angularSamples) || packet.events >= 512 {
                        acc.unresolved += power; continue
                    }
                    guard queue.count < 200_000 else { throw TransportError.convergence("too many optical branches") }
                    let j = packet.layer, n = indices[j]
                    packet.visits[j] += 1; packet.visited &+= segmentHashes[j]
                    let cosine = sqrt(max(0, 1 - pow(invariant / n, 2)))
                    guard cosine > 0 else { throw TransportError.convergence("invalid transmitted angle") }
                    let depth = edges[j+1] - edges[j]
                    packet.r += depth * invariant / n / cosine
                    let survival = exp(-absorption[j] * depth / cosine)
                    acc.absorbed += power * (1 - survival)
                    packet.s *= survival; packet.p *= survival
                    packet.events += 1
                    let edge = packet.down ? j + 1 : j
                    if edge == sourceEdge {
                        let scored = (packet.s + packet.p) * capture
                        if packet.returned && scored > 0 {
                            acc.radii.append(packet.r); acc.masses.append(scored); acc.captured += scored
                        } else { acc.unreturnedCapture += scored }
                        packet.s *= 1 - capture; packet.p *= 1 - capture
                    }
                    let next = packet.down ? j + 1 : j - 1
                    let exterior = next < 0 || next >= count
                    let nextIndex = next < 0 ? LayeredTransport.sample(model.frontIndex, band)
                        : (next >= count ? LayeredTransport.sample(model.rearIndex, band) : indices[next])
                    let fresnelR = fresnel(from: n, to: nextIndex, invariant: invariant)
                    var reflectance = fresnelR
                    var extraSpecGapShift = 0.0
                    if next >= count, let override = model.rearReflectance {
                        let value = LayeredTransport.sample(override, band)
                        reflectance = (value, value)
                    } else if next >= count, let plate = model.rearPlateReflectance {
                        let plated = LayeredTransport.sample(plate, band)
                        if !useExtendedPlate {
                            // The plate returns what the surface transmits, and the surface
                            // reflects part of that back again: the incoherent sum of the bounces.
                            func behind(_ r: Double) -> Double {
                                r >= 1 ? 1 : r + (1 - r) * (1 - r) * plated / (1 - r * plated)
                            }
                            reflectance = (behind(fresnelR.s), behind(fresnelR.p))
                        } else {
                            let specPlate = plated * (1.0 - plateDiffuseShare)
                            let diffPlate = plated * plateDiffuseShare
                            func behindSpec(_ r: Double) -> Double {
                                r >= 1 ? 1 : r + (1 - r) * (1 - r) * specPlate / (1 - r * specPlate)
                            }
                            let effSpecS = behindSpec(fresnelR.s)
                            let effSpecP = behindSpec(fresnelR.p)
                            let transS = packet.s * max(0.0, 1.0 - fresnelR.s)
                            let transP = packet.p * max(0.0, 1.0 - fresnelR.p)
                            if allowDiffuseLaunch && diffPlate > 0 && invariant < nextIndex {
                                let diffOut = (transS + transP) * diffPlate
                                acc.diffusePlatePower += diffOut
                                let gapCos = sqrt(max(1e-8, 1.0 - pow(invariant / nextIndex, 2)))
                                let gapShift = plateGapMM * (invariant / nextIndex) / gapCos
                                let rAtPlate = packet.r + gapShift
                                acc.diffusePlateR2Num += diffOut * (rAtPlate * rAtPlate)
                            }
                            if plateGapMM > 0 && invariant < nextIndex {
                                let gapCos = sqrt(max(1e-8, 1.0 - pow(invariant / nextIndex, 2)))
                                let specAdded = max(0.0, effSpecS - fresnelR.s) + max(0.0, effSpecP - fresnelR.p)
                                let totalRefl = max(1e-12, effSpecS + effSpecP)
                                extraSpecGapShift = 2.0 * plateGapMM * (invariant / nextIndex) / gapCos * (specAdded / totalRefl)
                            }
                            reflectance = (effSpecS, effSpecP)
                        }
                    }
                    let reflectedS = packet.s * reflectance.s, reflectedP = packet.p * reflectance.p
                    let transmittedS = packet.s - reflectedS, transmittedP = packet.p - reflectedP
                    if next >= count && (model.rearReflectance != nil || model.rearPlateReflectance != nil) {
                        if useExtendedPlate && allowDiffuseLaunch && model.rearPlateReflectance != nil {
                            let plated = LayeredTransport.sample(model.rearPlateReflectance!, band)
                            let diffPlate = plated * plateDiffuseShare
                            let diffOut = (invariant < nextIndex)
                                ? (packet.s * max(0.0, 1.0 - fresnelR.s) + packet.p * max(0.0, 1.0 - fresnelR.p)) * diffPlate
                                : 0.0
                            acc.absorbed += max(0.0, transmittedS + transmittedP - diffOut)
                        } else {
                            // An effective opaque backing, or the plate, reflects this fraction and
                            // absorbs the rest.
                            acc.absorbed += transmittedS + transmittedP
                        }
                    } else if exterior { acc.escaped += transmittedS + transmittedP }
                    else if transmittedS + transmittedP > 0 {
                        enqueue(Packet(layer: next, down: packet.down, r: packet.r,
                                            s: transmittedS, p: transmittedP, returned: packet.returned,
                                            events: packet.events, visits: packet.visits,
                                            visited: packet.visited))
                    }
                    if reflectedS + reflectedP > 0 {
                        enqueue(Packet(layer: j, down: !packet.down, r: packet.r + extraSpecGapShift,
                                            s: reflectedS, p: reflectedP,
                                            returned: packet.returned || next >= count,
                                            events: packet.events, visits: packet.visits,
                                            visited: packet.visited))
                    }
                }
                swap(&queue, &nextQueue)
            }
        }

        // Equal probability strata in u=cos(theta) avoid noisy normalization of the launch.
        for angle in 0..<angularSamples {
            let u = pow((Double(angle) + 0.5) / Double(angularSamples), 1 / (q + 1))
            let invariant = n0 * sqrt(max(0, 1 - u * u))
            let weight = 0.5 / Double(angularSamples)
            try runQueue([Packet(layer: sourceEdge, down: true, r: 0, s: weight, p: weight,
                                 returned: false, events: 0, visits: .zero, visited: 0)],
                         invariant: invariant, allowDiffuseLaunch: true, acc: &acc)
        }

        // Sub-critical Lambertian diffuse pressure-plate re-emission back across the rear surface.
        if acc.diffusePlatePower > 0 {
            let nRear = LayeredTransport.sample(model.rearIndex, band)
            let nBot = indices[count - 1]
            let diffSamples = max(32, angularSamples / 4)
            let rStart = sqrt(max(0.0, acc.diffusePlateR2Num / acc.diffusePlatePower))
            for k in 0..<diffSamples {
                // Lambertian hemisphere in the rear medium: uniform in sin^2(theta_air)
                let sin2Air = (Double(k) + 0.5) / Double(diffSamples)
                let sinAir = sqrt(sin2Air)
                let cosAir = sqrt(max(1e-8, 1.0 - sin2Air))
                let inv = nRear * sinAir
                if inv >= nBot * (1.0 - 1e-9) {
                    acc.absorbed += acc.diffusePlatePower / Double(diffSamples)
                    continue
                }
                let f = fresnel(from: nRear, to: nBot, invariant: inv)
                let wHalf = 0.5 * acc.diffusePlatePower / Double(diffSamples)
                let enterS = wHalf * (1.0 - f.s), enterP = wHalf * (1.0 - f.p)
                acc.absorbed += (wHalf - enterS) + (wHalf - enterP)
                let rEnter = hypot(rStart, plateGapMM * sinAir / cosAir)
                try runQueue([Packet(layer: count - 1, down: false, r: rEnter, s: enterS, p: enterP,
                                     returned: true, events: 0, visits: .zero, visited: 0)],
                             invariant: inv, allowDiffuseLaunch: false, acc: &acc)
            }
        }
        guard acc.unresolved <= residualTolerance else {
            throw TransportError.convergence("unresolved conditional launch power \(acc.unresolved)")
        }
        let kernel = acc.captured > 0 ? try TransportRadialKernel(radiusMM: acc.radii, mass: acc.masses) : nil
        return TransportSolveResult(kernel: kernel, captured: acc.captured,
                                    unreturnedCapture: acc.unreturnedCapture, absorbed: acc.absorbed,
                                    escaped: acc.escaped, unresolved: acc.unresolved,
                                    angularSamples: angularSamples)
    }
}
