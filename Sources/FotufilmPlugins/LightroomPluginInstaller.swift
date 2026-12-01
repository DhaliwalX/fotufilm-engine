#if os(macOS)
import Foundation

/// Installs the Lightroom Classic plug-in the app carries (`lightroom/Fotufilm.lrplugin`) among
/// this user's Lightroom modules, which Lightroom Classic loads as it starts. The plug-in is
/// Lua source, so there is nothing to sign or register: it is copied, and told which Fotufilm
/// installed it so its photos open in that one.
public struct LightroomPluginInstaller {
    public static let pluginName = "Fotufilm.lrplugin"
    public static let hostIdentifier = "com.adobe.LightroomClassicCC7"

    public var locations: PluginLocations
    /// The app the installed plug-in opens photos in: this one.
    public var application: (identifier: String?, path: String)

    public init(locations: PluginLocations = .standard,
                application: (identifier: String?, path: String) =
                    (Bundle.main.bundleIdentifier, Bundle.main.bundlePath)) {
        self.locations = locations
        self.application = application
    }

    public var bundledURL: URL? {
        guard let resources = locations.bundled else { return nil }
        let url = resources.appendingPathComponent(Self.pluginName, isDirectory: true)
        return Self.version(of: url) == nil ? nil : url
    }

    public var installedURL: URL {
        locations.lightroomModules.appendingPathComponent(Self.pluginName, isDirectory: true)
    }

    public var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedURL.path)
    }

    public var bundledVersion: String? {
        bundledURL.flatMap(Self.version)
    }

    public var installedVersion: String? {
        Self.version(of: installedURL)
    }

    public var needsInstall: Bool {
        PluginVersion.needsInstall(bundled: bundledVersion, installed: installedVersion)
    }

    /// The build number `lightroom/build.sh` writes into the plug-in's `Info.lua` from
    /// `version.env`, as the other plug-ins carry it in their `CFBundleVersion`. Nil where there
    /// is no plug-in, or none with a version to read.
    public static func version(of plugin: URL) -> String? {
        guard let info = try? String(
                contentsOf: plugin.appendingPathComponent("Info.lua"), encoding: .utf8),
              let line = info.range(of: #"VERSION\s*=\s*\{[^}]*\}"#, options: .regularExpression),
              let build = info[line].range(
                of: #"build\s*=\s*['"]?\d+"#, options: .regularExpression)
        else { return nil }
        return String(info[build].drop { !$0.isNumber })
    }

    /// Whether Lightroom Classic is on this Mac. It installs into a folder of its own under
    /// `/Applications`, so the path is checked as well as Launch Services.
    public static var hasHost: Bool {
        PluginSystem.hasApplication(identifiers: [hostIdentifier])
            || FileManager.default.fileExists(
                atPath: "/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app")
    }

    public func install() throws {
        guard let bundledURL else { throw Failure.bundledPluginMissing }
        try PluginBundleCopy.install(from: bundledURL, to: installedURL)
        guard installedVersion == bundledVersion else { throw Failure.installationMissing }
        // Not part of what was copied, so the plug-in in the app stays as it was built.
        try applicationRecord.write(
            to: installedURL.appendingPathComponent("Application.lua"),
            atomically: true, encoding: .utf8)
    }

    /// `Application.lua`: the table the plug-in reads to find the app that installed it.
    public var applicationRecord: String {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n") + "\""
        }
        let identifier = application.identifier.map { "identifier = \(quoted($0)), " } ?? ""
        return """
        -- Written when Fotufilm installed this plug-in: the app its photos are opened in.
        return { \(identifier)path = \(quoted(application.path)) }

        """
    }

    public enum Failure: LocalizedError {
        case bundledPluginMissing
        case installationMissing

        public var errorDescription: String? {
            switch self {
            case .bundledPluginMissing:
                return "This copy of Fotufilm does not contain the Lightroom Classic plug-in."
            case .installationMissing:
                return "The plug-in was copied but could not be verified."
            }
        }
    }
}
#endif
