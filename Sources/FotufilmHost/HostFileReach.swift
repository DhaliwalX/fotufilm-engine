import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// How far away a file's contents are, asked without reading any. Browsing leaves alone what would
/// have to come over the network first; opening and exporting a photograph still read it.
enum HostFileReach {
    /// Whether a cloud disk shows the file but has not downloaded it: any read of its contents
    /// downloads all of it.
    static func isAway(_ url: URL) -> Bool {
        #if canImport(Darwin)
        var status = stat()
        guard stat(url.path, &status) == 0 else { return false }
        return UInt32(status.st_flags) & UInt32(SF_DATALESS) != 0
        #else
        return false
        #endif
    }

    /// Whether the file is on a network disk, where reading all of it takes a while.
    static func isOnNetwork(_ url: URL) -> Bool {
        #if canImport(Darwin)
        return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
        #else
        return false
        #endif
    }
}

extension HostService {
    func fileReach(_ parameters: [String: Any]) throws -> Answer {
        guard let path = parameters["path"] as? String, !path.isEmpty else {
            throw HostEngine.Failure(description: "No file was named.")
        }
        let url = URL(fileURLWithPath: path)
        return try answer(["away": HostFileReach.isAway(url), "network": HostFileReach.isOnNetwork(url)])
    }
}
