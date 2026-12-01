import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

@main
class AppDelegate: FlutterAppDelegate {
  private var panelActivity: NSObjectProtocol?

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    // A copy serving another app's panel has no Dock icon and no menu bar of its own, and holds an
    // activity assertion so App Nap does not throttle its command polling while hidden.
    if PanelLaunch.request != nil {
      NSApp.setActivationPolicy(.accessory)
      panelActivity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
        reason: "Serving Fotufilm plug-in session"
      )
    }
    NSApp.servicesProvider = self
    super.applicationWillFinishLaunching(notification)
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if let activity = panelActivity {
      ProcessInfo.processInfo.endActivity(activity)
      panelActivity = nil
    }
    super.applicationWillTerminate(notification)
  }

  // Photographs and film packs opened from the Finder, Open With or the Dock icon, and the
  // requests the Lightroom Classic plug-in opens (lib/model/round_trip.dart).
  override func application(_ application: NSApplication, open urls: [URL]) {
    OpenedFiles.shared.add(urls.filter(\.isFileURL).map(\.path))
  }

  /// Finder › Services › Open in Fotufilm (NSServices in Info.plist): several files open together.
  @objc func openInFotufilm(_ pasteboard: NSPasteboard, userData: String?,
                            error: AutoreleasingUnsafeMutablePointer<NSString?>) {
    let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
      .urlReadingFileURLsOnly: true,
      .urlReadingContentsConformToTypes: [UTType.image.identifier, UTType.movie.identifier],
    ]) as? [URL] ?? []
    if urls.isEmpty {
      error.pointee = "Choose a photo or video to open in Fotufilm."
      return
    }
    DispatchQueue.main.async {
      OpenedFiles.shared.add(urls.map(\.path))
      NSApp.activate(ignoringOtherApps: true)
    }
  }
}

/// A copy of the app started to serve another app's panel (lib/model/panel_session.dart): the
/// Lightroom Classic plug-in starts one with `--panel=<request>`, and shows its controls and
/// pictures in Lightroom. Such a copy keeps its window out of sight and quits when the panel
/// closes.
enum PanelLaunch {
  private static let flag = "--panel="

  /// The request's path, or nil for the app a person opened.
  static let request: String? = ProcessInfo.processInfo.arguments
    .first { $0.hasPrefix(flag) }
    .map { String($0.dropFirst(flag.count)) }
}

/// Files the app was asked to open, held until the editor listens, then sent as they arrive.
final class OpenedFiles {
  static let shared = OpenedFiles()
  private var pending: [String] = []
  private var channel: FlutterMethodChannel?

  init() {
    // Paths on the command line, for scripted runs: `open -a … --args <file>`.
    let arguments = ProcessInfo.processInfo.arguments.dropFirst()
    pending = arguments.filter { !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0) }
  }

  func add(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    // Film packs are installed rather than opened, so they are not recent files; nor are the
    // requests of other apps' plug-ins (RecentFiles.note leaves both out).
    RecentFiles.note(paths)
    if let channel {
      channel.invokeMethod("open", arguments: paths)
    } else {
      pending.append(contentsOf: paths)
      // Launched by another app's request: the window starts as the smaller one the request's
      // photographs are edited in, rather than shrinking once the editor has read it.
      if paths.contains(where: { $0.lowercased().hasSuffix(".fotufilmroundtrip") }) {
        NSApp.windows.compactMap { $0 as? MainFlutterWindow }.first?.showSmaller()
      }
    }
  }

  /// The editor is listening: hand over what waited and send the rest as it comes.
  func take(listening channel: FlutterMethodChannel) -> [String] {
    self.channel = channel
    defer { pending = [] }
    return pending
  }
}
