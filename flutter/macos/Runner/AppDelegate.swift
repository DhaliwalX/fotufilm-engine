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

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    if PanelLaunch.request == nil {
      DispatchQueue.global(qos: .utility).async {
        Self.flushPendingInstallerTrash()
      }
    }
  }

  /// Moves any previous `Fotufilm.app` bundle staged by the macOS installer's `preinstall` script
  /// (when `installd` could not move it directly into the user's Trash) into the user's Trash.
  private static func flushPendingInstallerTrash() {
    let manager = FileManager.default
    guard let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return }
    let pending = support
      .appendingPathComponent("Fotufilm", isDirectory: true)
      .appendingPathComponent("PendingTrash", isDirectory: true)
    guard let entries = try? manager.contentsOfDirectory(
      at: pending, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    ) else { return }
    for entry in entries {
      if entry.pathExtension.lowercased() == "app" {
        try? manager.trashItem(at: entry, resultingItemURL: nil)
        continue
      }
      if let nested = try? manager.contentsOfDirectory(
        at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
      ) {
        for child in nested where child.pathExtension.lowercased() == "app" {
          try? manager.trashItem(at: child, resultingItemURL: nil)
        }
      }
      if (try? manager.contentsOfDirectory(atPath: entry.path))?.isEmpty == true {
        try? manager.removeItem(at: entry)
      }
    }
    if (try? manager.contentsOfDirectory(atPath: pending.path))?.isEmpty == true {
      try? manager.removeItem(at: pending)
    }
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
/// Lightroom Classic plug-in starts one with `--panel=<request>`, and shows its controls in
/// Lightroom. Such a copy keeps its editor window out of sight, shows the photograph in a small
/// floating window when asked to (`PanelPicture`), and quits when the panel closes.
enum PanelLaunch {
  private static let flag = "--panel="

  /// The request's path, or nil for the app a person opened.
  static let request: String? = ProcessInfo.processInfo.arguments
    .first { $0.hasPrefix(flag) }
    .map { String($0.dropFirst(flag.count)) }
}

/// The photograph a copy serving another app's panel shows in a window of its own, floating
/// beside that panel (lib/model/panel_session.dart). Lightroom Classic keeps every picture a
/// plug-in's dialog has shown until it quits, so the plug-in's panel shows none and this copy
/// shows the photograph instead. The window never takes the keyboard from the other app, is in
/// sight only while that app is in front, keeps the photograph's shape as it is resized, and
/// comes back where it was left.
final class PanelPicture {
  static let shared = PanelPicture()

  private static let autosaveName = "FotufilmPanelPicture"

  private var panel: NSPanel?
  private var view: NSImageView?
  private var host: NSRunningApplication?
  private var activation: NSObjectProtocol?
  private var shape = CGSize.zero

  /// Shows the developed photograph at `path`, read whole so the file can go. `sender` names the
  /// app whose panel it sits beside. Answers whether it is shown.
  func show(path: String, title: String, sender: String) -> Bool {
    let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, options),
          image.width > 0, image.height > 0
    else { return false }
    let size = CGSize(width: image.width, height: image.height)
    let panel = self.panel ?? open(for: size, sender: sender)
    if shape.width == 0 || abs(shape.width * size.height - shape.height * size.width) > 0.5 {
      shape = size
      reshape(panel)
    }
    view?.image = NSImage(cgImage: image, size: size)
    panel.title = title
    place(panel)
    note(panel, pixels: size)
    return true
  }

  private func open(for size: CGSize, sender: String) -> NSPanel {
    let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
      ?? NSScreen.main
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let scale = screen?.backingScaleFactor ?? 2
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: size.width / scale, height: size.height / scale),
      styleMask: [.titled, .resizable, .utilityWindow, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.isReleasedWhenClosed = false
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces, .ignoresCycle]
    panel.contentMinSize = NSSize(width: 240, height: 160)
    panel.backgroundColor = .black
    let view = NSImageView(frame: panel.contentLayoutRect)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.imageFrameStyle = .none
    view.autoresizingMask = [.width, .height]
    panel.contentView = view
    self.panel = panel
    self.view = view

    if !panel.setFrameUsingName(Self.autosaveName) {
      // The other app's panel opens in the middle of the screen, about 500 points wide: the
      // photograph goes to its left, as large as fits there.
      let room = max(240, visible.midX - 260 - visible.minX - 20)
      let width = min(size.width / scale, room, visible.width - 40)
      let height = min(width * size.height / size.width, visible.height - 80)
      let frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height))
      let x = max(visible.minX + 20, visible.midX - 260 - frame.width)
      panel.setFrame(
        NSRect(x: x, y: visible.midY - frame.height / 2, width: frame.width, height: frame.height),
        display: false)
    }
    panel.setFrameAutosaveName(Self.autosaveName)

    // The app the panel belongs to: Lightroom Classic for its plug-in, else whichever app is
    // in front as the photograph first shows.
    let own = ProcessInfo.processInfo.processIdentifier
    let running = NSWorkspace.shared.runningApplications
    if sender.localizedCaseInsensitiveContains("Lightroom") {
      host = running.first { ($0.bundleIdentifier ?? "").hasPrefix("com.adobe.LightroomClassic") }
    }
    if host == nil, let front = NSWorkspace.shared.frontmostApplication,
       front.processIdentifier != own {
      host = front
    }
    activation = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, let panel = self.panel else { return }
      self.place(panel)
    }
    return panel
  }

  /// Gives the window the photograph's shape, keeping its width and its top-left corner.
  private func reshape(_ panel: NSPanel) {
    panel.contentAspectRatio = shape
    let content = panel.contentRect(forFrameRect: panel.frame)
    let limit = (panel.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
    let height = min((content.width * shape.height / shape.width).rounded(), limit - 60)
    let width = (height * shape.width / shape.height).rounded()
    let reshaped = NSRect(x: content.minX, y: content.maxY - height, width: width, height: height)
    panel.setFrame(panel.frameRect(forContentRect: reshaped), display: true)
  }

  /// In sight while the panel's app, or this one, is in front.
  private func place(_ panel: NSPanel) {
    let own = ProcessInfo.processInfo.processIdentifier
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let shown = host == nil || host?.isTerminated == true
      || front == host?.processIdentifier || front == own
    if shown {
      panel.orderFrontRegardless()
    } else {
      panel.orderOut(nil)
    }
  }

  /// For scripted checks (FOTUFILM_DRIVER_DIR): where the window is, and what it shows.
  private func note(_ panel: NSPanel, pixels: CGSize) {
    guard let folder = ProcessInfo.processInfo.environment["FOTUFILM_DRIVER_DIR"], !folder.isEmpty,
          let view
    else { return }
    let frame = panel.frame
    let state: [String: Any] = [
      "frame": [frame.minX, frame.minY, frame.width, frame.height],
      "content": [view.bounds.width, view.bounds.height],
      "pixels": [pixels.width, pixels.height],
      "visible": panel.isVisible,
      "title": panel.title,
      "host": host?.bundleIdentifier ?? "",
    ]
    if let data = try? JSONSerialization.data(withJSONObject: state) {
      try? data.write(to: URL(fileURLWithPath: folder + "/panel-picture.json"), options: .atomic)
    }
    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
      view.cacheDisplay(in: view.bounds, to: bitmap)
      try? bitmap.representation(using: .png, properties: [:])?
        .write(to: URL(fileURLWithPath: folder + "/panel-picture.png"), options: .atomic)
    }
  }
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
