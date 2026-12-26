#if canImport(AppKit)
import AppKit

/// The Mac's release channel: the bundle names its feed (`FotufilmUpdateFeedURL`), its release
/// list (`FotufilmReleaseListURL`) and version; the browser opens a release's notes, and the
/// Installer its package once Fotufilm has quit.
struct BundleUpdateChannel: HostUpdateChannel {
    /// Where the macOS installer places Fotufilm.
    static let installedAppPath = "/Applications/Fotufilm.app"

    /// Where the installer's `preinstall` script stages a replaced `Fotufilm.app` if macOS privacy
    /// restrictions prevent moving it into the user's Trash from `installd`. Both the post-quit
    /// updater helper and the app on launch move any staged `.app` bundles here into the Trash.
    static var pendingTrashURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Fotufilm", isDirectory: true)
            .appendingPathComponent("PendingTrash", isDirectory: true)
    }

    /// `FOTUFILM_UPDATE_FEED` names another feed: a test seam for checking a release's feed,
    /// or a local file feed, before it is published.
    var feedURL: URL? {
        (ProcessInfo.processInfo.environment["FOTUFILM_UPDATE_FEED"]
            ?? Bundle.main.object(forInfoDictionaryKey: "FotufilmUpdateFeedURL") as? String)
            .flatMap(URL.init(string:))
    }
    /// `FOTUFILM_RELEASE_LIST` names another list, as `FOTUFILM_UPDATE_FEED` does the feed.
    var releaseListURL: URL? {
        (ProcessInfo.processInfo.environment["FOTUFILM_RELEASE_LIST"]
            ?? Bundle.main.object(forInfoDictionaryKey: "FotufilmReleaseListURL") as? String)
            .flatMap(URL.init(string:))
    }
    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
    var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    func open(_ url: URL) throws {
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    /// A shell outlives the app: it waits for this process to end, opens the package in the
    /// Installer and waits for that to close, removes the downloaded package, finishes moving any
    /// replaced old app bundle to the user's Trash, and opens the newly installed app. One helper
    /// at a time: a second Install and Relaunch replaces the first.
    func installAfterExit(_ installer: URL) throws {
        cancelInstallAfterExit()
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", Self.installAfterExitScript, "fotufilm-update",
                            String(ProcessInfo.processInfo.processIdentifier),
                            installer.path, Bundle.main.bundleURL.path,
                            Self.installedAppPath, Self.pendingTrashURL?.path ?? ""]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        Self.helper.set(helper)
    }

    func cancelInstallAfterExit() {
        guard let helper = Self.helper.take(), helper.isRunning else { return }
        helper.terminate()
    }

    /// Moves any `.app` bundles staged in `directory` into the user's Trash and removes empty
    /// staging folders. `trash` defaults to `FileManager.default.trashItem(at:resultingItemURL:)`.
    @discardableResult
    static func flushPendingTrash(
        in directory: URL,
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) -> Int {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var moved = 0
        for entry in entries {
            if entry.pathExtension.lowercased() == "app" {
                if (try? trash(entry)) != nil { moved += 1 }
                continue
            }
            guard let nested = try? manager.contentsOfDirectory(
                at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for child in nested where child.pathExtension.lowercased() == "app" {
                if (try? trash(child)) != nil { moved += 1 }
            }
            if (try? manager.contentsOfDirectory(atPath: entry.path))?.isEmpty == true {
                try? manager.removeItem(at: entry)
            }
        }
        if (try? manager.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
            try? manager.removeItem(at: directory)
        }
        return moved
    }

    /// The helper started for this app, so a cancelled quit can stop it.
    private static let helper = HelperSlot()
    private final class HelperSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        func set(_ next: Process) { lock.lock(); process = next; lock.unlock() }
        func take() -> Process? {
            lock.lock(); defer { lock.unlock() }
            let taken = process
            process = nil
            return taken
        }
    }

    /// `$1` the app's process, `$2` the package, `$3` the running app bundle, `$4` the installed
    /// target (`/Applications/Fotufilm.app`), `$5` the installer's pending-trash directory. An app
    /// still running after a minute was kept open, so nothing is installed under it.
    static let installAfterExitScript = #"""
        for _ in $(/usr/bin/jot 300); do
          /bin/kill -0 "$1" 2>/dev/null || break
          /bin/sleep 0.2
        done
        /bin/kill -0 "$1" 2>/dev/null && exit 1

        trash_item() {
          [ -e "$1" ] || return 0
          if [ -x /usr/bin/trash ]; then
            /usr/bin/trash "$1" >/dev/null 2>&1 && return 0
          fi
          /usr/bin/osascript \
            -e 'use framework "Foundation"' \
            -e 'on run argv' \
            -e 'set fm to current application'\''s NSFileManager'\''s defaultManager()' \
            -e 'set u to current application'\''s NSURL'\''s fileURLWithPath:(item 1 of argv)' \
            -e 'set {ok, _} to fm'\''s trashItemAtURL:u resultingItemURL:(missing value) |error|:(reference)' \
            -e 'if ok is false then error "trash failed"' \
            -e 'end run' "$1" >/dev/null 2>&1
        }

        canonical_path() {
          _dir=$(/usr/bin/dirname "$1")
          _base=$(/usr/bin/basename "$1")
          if [ -d "$_dir" ]; then
            _real=$(cd "$_dir" 2>/dev/null && /bin/pwd -P)
            [ -n "$_real" ] && printf '%s/%s\n' "$_real" "$_base" && return 0
          fi
          printf '%s\n' "$1"
        }

        before_inode=$(/usr/bin/stat -f '%i' "$4" 2>/dev/null || true)
        before_plist=$(/usr/bin/stat -f '%i:%m' "$4/Contents/Info.plist" 2>/dev/null || true)

        /usr/bin/open -W "$2"
        /bin/rm -f "$2"

        after_inode=$(/usr/bin/stat -f '%i' "$4" 2>/dev/null || true)
        after_plist=$(/usr/bin/stat -f '%i:%m' "$4/Contents/Info.plist" 2>/dev/null || true)

        if [ -n "$5" ] && [ -d "$5" ]; then
          for _item in "$5"/* "$5"/*/*.app; do
            [ -e "$_item" ] || continue
            case "$_item" in
              *.app) trash_item "$_item" || true ;;
            esac
          done
          for _sub in "$5"/*; do
            [ -d "$_sub" ] && /bin/rmdir "$_sub" 2>/dev/null || true
          done
          /bin/rmdir "$5" 2>/dev/null || true
        fi

        installed=0
        if [ -d "$4" ] && { [ "$after_inode" != "$before_inode" ] || [ "$after_plist" != "$before_plist" ]; }; then
          installed=1
        fi

        if [ "$installed" = 1 ]; then
          old_real=$(canonical_path "$3")
          new_real=$(canonical_path "$4")
          case "$old_real" in
            *.app)
              if [ "$old_real" != "$new_real" ] && [ -d "$old_real" ]; then
                trash_item "$old_real" || true
              fi
              ;;
          esac
          /usr/bin/open "$4"
        elif [ -d "$3" ]; then
          /usr/bin/open "$3"
        elif [ -d "$4" ]; then
          /usr/bin/open "$4"
        fi
        """#
}
#endif
