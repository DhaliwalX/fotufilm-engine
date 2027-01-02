import Foundation

/// Portrait mode's calls: the depth models, and the point a click on the picture focuses on.
extension HostService {
    /// Whether the depth model of an edit's portrait is here. Until it is, the editor shows the photograph
    /// without the lens; a finished picture fails instead, as it would not be the one asked for.
    func canTake(_ portrait: SceneGeometry.Portrait) -> Bool {
        #if FOTUFILM_VOGEL_ENABLED
        guard let models = HostPortraits.shared.models, let model = models.model(portrait.model) else { return true }
        return models.isReady(model)
        #else
        return true
        #endif
    }

    /// The photograph taken through the edit's lens, or the distances it is taken with.
    func takePortrait(_ image: HostImage, _ portrait: SceneGeometry.Portrait, turns: Int, depth: Bool, colors: String?,
                      draft: Bool, finished: Bool) throws -> HostImage {
        #if FOTUFILM_VOGEL_ENABLED
        guard HostPortraits.shared.available else {
            throw HostEngine.Failure(description: "Portrait is not available on this computer.")
        }
        if depth { return try HostPortraits.shared.depthPicture(of: image, portrait, turns: turns, colors: colors) }
        return HostPortraits.shared.picture(of: image, portrait, turns: turns,
                                            quality: finished ? .finished : draft ? .draft : .preview,
                                            continuing: { [engine] in engine.continuation() })
        #else
        throw HostEngine.Failure(description: "Portrait is not available on this computer.")
        #endif
    }

    /// `portrait` in a render's answer: where the picture is focused, in the framed picture and on the
    /// photograph, and how far away that is.
    func portraitReport(_ prepared: Prepared) throws -> [String: Any]? {
        #if FOTUFILM_VOGEL_ENABLED
        guard let source = prepared.portraitOf, let portrait = prepared.request.edit.portrait else { return nil }
        let geometry = prepared.geometry
        let report = try HostPortraits.shared.report(source, portrait, turns: geometry.rotation)
        var answer: [String: Any] = [
            "point": [report.focus.x, report.focus.y], "found": report.foundFocus, "metres": report.metres,
            "focalLength": report.focalLength, "focalLengthStated": report.statedFocalLength,
        ]
        if let (x, y) = geometry.mapSourcePoint(report.focus.x, report.focus.y,
                                                orientedSize: Self.oriented(source, geometry)) {
            answer["framed"] = [x, y]
        }
        return answer
        #else
        return nil
        #endif
    }

    /// Runs `body` with `hear` told when it renders a lens blur for an export (`HostPortraits.Finish`),
    /// and nil when that is done. It hears nothing where there is none.
    static func hearingLensBlur<T>(_ hear: @escaping (String?) -> Void, _ body: () throws -> T) rethrows -> T {
        #if FOTUFILM_VOGEL_ENABLED
        return try HostPortraits.$finishing.withValue({ hear($0?.rawValue) }, operation: body)
        #else
        return try body()
        #endif
    }

    func trimPortraits(all: Bool) {
        #if FOTUFILM_VOGEL_ENABLED
        HostPortraits.shared.trim(all: all)
        #endif
    }

    private static func oriented(_ image: HostImage, _ geometry: SceneGeometry) -> (Int, Int) {
        geometry.rotation % 2 == 0 ? (image.width, image.height) : (image.height, image.width)
    }

    func portrait(_ method: String, _ parameters: [String: Any]) throws -> Answer {
        #if FOTUFILM_VOGEL_ENABLED
        // The photograph's own point under one of the framed picture.
        if method == "portraitPoint" {
            guard let render = parameters["render"] as? [String: Any], let edit = render["edit"],
                  let point = parameters["point"] as? [Double], point.count == 2 else {
                throw HostEngine.Failure(description: "No point was chosen.")
            }
            let image = try self.image(render["handle"])
            var geometry = try JSONDecoder().decode(SceneGeometry.self, from: JSONSerialization.data(withJSONObject: edit))
            if render["cropMode"] as? Bool == true { geometry = geometry.uncropped() }
            geometry = geometry.snapped(width: image.width, height: image.height)
            let (u, v) = SceneGeometry.map(SceneGeometry.homography(geometry.crop), point[0], point[1])
            let source = geometry.uprightPoint(SIMD2(u, v), orientedSize: Self.oriented(image, geometry))
            return try answer(["point": [min(max(source.x, 0), 1), min(max(source.y, 0), 1)]])
        }
        guard let models = HostPortraits.shared.models else {
            throw HostEngine.Failure(description: "Portrait is not available on this computer.")
        }
        let id = parameters["model"] as? String ?? ""
        switch method {
        case "installDepthModel": try models.install(id)
        case "cancelDepthModel": models.cancel(id)
        case "removeDepthModel": try models.remove(id)
        default:
            // A panel that is open will want the model soon.
            if let model = models.model(id), let tall = parameters["tall"] as? Bool {
                let effort = model.effort((parameters["effort"] as? String).flatMap(HostDepthEffort.init))
                try? models.reader(model).warm(tall: tall, effort: effort)
            }
        }
        return try answer(["models": models.status()])
        #else
        throw HostEngine.Failure(description: "Portrait is not available on this computer.")
        #endif
    }
}
