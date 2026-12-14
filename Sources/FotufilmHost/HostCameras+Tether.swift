#if os(macOS)
import Foundation
#if canImport(FotufilmTether)
import FotufilmTether
#endif

/// Cameras tethered over USB, or over the network when none is on USB (`FotufilmTether`).
struct USBCameraTether: HostCameraTether {
    func cameras(address: String?) -> [(id: String, name: String, connection: String)] {
        TetherCameras.list(address: address).map { ($0.id, $0.name, $0.connection.rawValue) }
    }

    func connect(_ id: String) throws -> HostCamera {
        try TetherCameras.open(id)
    }
}

extension TetherCamera: HostCamera {
    var connectionName: String { connection.rawValue }

    func capture(told: ((HostCameraStep) -> Void)?,
                 more: (([HostCameraPicture]) -> HostCameraSeries)?) throws -> [HostCameraPicture] {
        let host = { (pictures: [TetherPicture]) in
            pictures.map { HostCameraPicture(name: $0.name, data: $0.data, counted: $0.counted) }
        }
        let step = told.map { told in
            { (step: TetherCaptureStep) in
                switch step {
                case .exposing: told(.exposing)
                case let .receiving(picture, fraction): told(.receiving(picture: picture, fraction: fraction))
                }
            }
        }
        let pictures: [TetherPicture] = try self.capture(told: step, more: more.map { more in
            { pictures -> TetherSeries in
                switch more(host(pictures)) {
                case .over: return .over
                case .perhaps: return .perhaps
                case .more: return .more
                }
            }
        })
        return host(pictures)
    }

    func frame(after sequence: Int, timeout: TimeInterval) throws -> HostCameraFrame? {
        let frame: TetherFrame? = try self.frame(after: sequence, timeout: timeout)
        return frame.map {
            HostCameraFrame(sequence: $0.sequence, jpeg: $0.jpeg, width: $0.width, height: $0.height,
                            sharpness: $0.sharpness, view: $0.view)
        }
    }
}
#endif
