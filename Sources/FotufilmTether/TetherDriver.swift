import Foundation

/// What one make of camera needs said to it for a live view and a focus drive. A driver is
/// called from one thread at a time.
protocol TetherDriver: AnyObject {
    /// How many steps of magnification the camera's live view has beyond the whole picture; 0
    /// when it has none. Known once `start` has returned.
    var magnifications: Int { get }

    /// Whether the magnified area can be moved (`setFocusPoint`). Known once `start` has
    /// returned.
    var movesFocusPoint: Bool { get }

    /// Where the camera's focus area is now, 0 to 1 across and down the whole picture; nil when
    /// the camera does not say.
    var focusPoint: (x: Double, y: Double)? { get }

    /// Names what the newest picture shows, which part of the frame and at what size, so that
    /// the sharpness of one view is not held against another's. Empty when the camera does not
    /// say.
    var view: String { get }

    /// Starts the live view.
    func start() throws

    /// The newest live-view picture as a JPEG, or nil when the camera has none ready yet.
    func frame() throws -> Data?

    /// Drives the lens `steps` of its smallest movement, towards infinity when positive and
    /// towards the camera when negative, and waits for it to stop. Answers whether the lens
    /// reached the end of its travel.
    func focus(steps: Int) throws -> Bool

    /// Shows the whole picture (0) or magnifies it (1 to `magnifications`).
    func setMagnification(_ level: Int) throws

    /// Centres the focus area, and the magnified view, on a point of the whole picture: 0 to 1
    /// across and down.
    func setFocusPoint(x: Double, y: Double) throws

    /// Whether the camera takes pictures when told to (`capture`). Known once `start` has
    /// returned.
    var captures: Bool { get }

    /// Takes a picture as the camera is set, without focusing first, and answers it: the file
    /// as the camera made it, or the files when it makes a raw and a JPEG of each. The picture
    /// goes to the computer, not to the camera's card.
    ///
    /// A camera set to take a series of exposures at one release, a pixel shift series, sends
    /// them one after another. `more` is asked, as each picture comes, what is to come after
    /// the pictures there are, and that is waited for; nil when one picture is all that is
    /// wanted. `told` hears how far along the capture is. The live view shows the whole
    /// picture afterwards.
    func capture(told: ((TetherCaptureStep) -> Void)?,
                 more: (([TetherPicture]) -> TetherSeries)?) throws -> [TetherPicture]

    /// Ends the live view and puts back what `start` changed. Never throws: the camera may
    /// already be gone.
    func stop()
}

/// A picture a camera took, as the camera's own file.
public struct TetherPicture: Equatable {
    /// The file's name as the camera gave it: "DSC_0042.NEF".
    public var name: String
    public var data: Data
    /// Whether the name is one the camera counts its pictures by. A picture a camera keeps in
    /// its memory for the computer has the name every such picture has ("DSC_0000.NEF"), which
    /// tells one frame from the next no better than no name.
    public var counted: Bool

    public init(name: String, data: Data, counted: Bool = true) {
        self.name = name
        self.data = data
        self.counted = counted
    }
}

enum JPEGStream {
    /// The JPEG inside a live-view answer, which cameras lead with a header of their own: from
    /// the first start-of-image marker to the last end-of-image marker.
    static func picture(in data: Data, from start: Int = 0) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        var first: Int?
        var index = max(0, start)
        while index + 2 < bytes.count {
            // A start of image is followed at once by another marker.
            if bytes[index] == 0xFF, bytes[index + 1] == 0xD8, bytes[index + 2] == 0xFF {
                first = index
                break
            }
            index += 1
        }
        guard let first else { return nil }
        var last = bytes.count - 2
        while last > first {
            if bytes[last] == 0xFF, bytes[last + 1] == 0xD9 { break }
            last -= 1
        }
        guard last > first else { return nil }
        return Data(bytes[first..<(last + 2)])
    }
}

extension TetherDriver {
    func capture(more: (([TetherPicture]) -> TetherSeries)?) throws -> [TetherPicture] {
        try capture(told: nil, more: more)
    }
}

/// How far along a capture is.
public enum TetherCaptureStep: Sendable, Equatable {
    /// The camera took the release: it is exposing.
    case exposing
    /// A picture is coming from the camera: which of the release's, from 1, and how much of
    /// it has come, 0 to 1.
    case receiving(picture: Int, fraction: Double)
}

/// What is to come of a capture after the pictures it has brought.
public enum TetherSeries: Sendable {
    /// Nothing: the pictures are all of it.
    case over
    /// The pictures may be a whole series or the beginning of a longer one. The camera is
    /// given a little while, by how its pictures have been coming, to send another.
    case perhaps
    /// The series has frames still to come.
    case more
}
