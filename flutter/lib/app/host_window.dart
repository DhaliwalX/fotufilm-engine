// The window the editor runs in. On macOS the toolbar shares the titlebar, so the toolbar drags
// and zooms the window and leaves room for the traffic lights; photographs opened from the Finder
// arrive here. On Windows the toolbar is the titlebar too, and the editor draws the window's
// buttons (window_buttons.dart). On Linux the system draws the titlebar, and in a browser the page
// is the window; there these are no-ops.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../model/file_paths.dart';

abstract final class HostWindow {
  static const _channel = MethodChannel('fotufilm/window');

  static bool get _macApp => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static bool get _windowsApp => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// The toolbar is the titlebar (macOS's full-size content view, and Windows' window without a
  /// title bar of its own).
  static bool get toolbarIsTitlebar => _macApp || _windowsApp;

  /// The traffic lights sit at the toolbar's left end.
  static bool get hasTrafficLights => _macApp;

  /// The editor draws minimise, maximise and close at the toolbar's right end.
  static bool get drawsWindowButtons => _windowsApp;

  /// Whether the window fills the screen, for the maximise button; kept on Windows alone.
  static final maximized = ValueNotifier<bool>(false);

  /// Whether macOS asks for less motion, which Flutter does not say there; elsewhere false.
  static final reducesMotion = ValueNotifier<bool>(false);

  /// Commands are the system's menu bar.
  static bool get usesMenuBar => _macApp;

  /// Shortcuts use ⌘ rather than Ctrl: on a Mac, in the app or in a browser.
  static bool get commandKeyIsMeta => defaultTargetPlatform == TargetPlatform.macOS;

  static Future<void> startDrag() => _call('startDrag');
  static Future<void> zoom() => _call('zoom');
  static Future<void> minimize() => _call('minimize');
  static Future<void> close() => _call('close');

  /// The menu a right click on a title bar shows, where the toolbar stands for one.
  static Future<void> systemMenu() => _call('systemMenu');

  /// Names the window (Window menu, Mission Control, the Dock).
  static Future<void> setTitle(String title) => _call('setTitle', title);

  /// The smaller window photographs another app sent are edited in (round_trip.dart), beside
  /// that app; the window's usual size and place are kept for [usualWindow]. Answers whether
  /// the window is the smaller one now: a full-screen window stays as it is.
  static Future<bool> smallerWindow() async => await _call('smallerWindow') == true;

  /// The window as it was before [smallerWindow].
  static Future<void> usualWindow() => _call('usualWindow');

  /// The request this copy of the app was started hidden to serve (`--panel=<request>`), for
  /// another app's panel (panel_session.dart); null for the app a person opened.
  static Future<String?> panelRequest() async => await _call('panelRequest') as String?;

  /// Whether this app can show a panel's photograph in a window of its own ([panelPicture]).
  static bool get showsPanelPicture => _macApp;

  /// Shows the developed photograph at `path` in the small floating window a copy serving
  /// another app's panel keeps beside it (panel_session.dart), named `title`. `sender` is the
  /// app the panel belongs to: the window is in sight while that app is in front. The file is
  /// read whole before this answers whether the photograph is shown.
  static Future<bool> panelPicture(String path, String title, String sender) async =>
      await _call('panelPicture', {'path': path, 'title': title, 'sender': sender}) == true;

  /// Photographs the system asked the app to open, and from then on calls `open` as more come.
  /// `arguments` are main's: Linux and Windows runners pass the command line there.
  static Future<List<String>> takeOpenedFiles(Future<void> Function(List<String>) open,
      {List<String> arguments = const []}) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'maximized') maximized.value = call.arguments == true;
      if (call.method == 'reducesMotion') reducesMotion.value = call.arguments == true;
      if (call.method == 'open') {
        await open([for (final p in call.arguments as List) editorPath(p as String)]);
      }
    });
    if (_macApp) reducesMotion.value = await _call('reducesMotion') == true;
    final paths = [...arguments.where((a) => !a.startsWith('-'))];
    try {
      paths.addAll(await _channel.invokeListMethod<String>('takeOpenedFiles') ?? const []);
    } on MissingPluginException {
      // No native side on this platform.
    }
    return [for (final path in paths) editorPath(path)];
  }

  /// Files are on a disk the system can open and show; in a browser an export is a download,
  /// and on Android a document in the folder the person chose.
  static bool get showsFiles => !kIsWeb && defaultTargetPlatform != TargetPlatform.android;

  /// What showing a file in the system's file manager is called.
  static String get revealLabel =>
      defaultTargetPlatform == TargetPlatform.macOS ? 'Show in Finder' : 'Show in Folder';

  /// Where the file manager is, for a plug-in's Show… command.
  static String get fileManager =>
      defaultTargetPlatform == TargetPlatform.macOS ? 'in Finder' : 'in Folder';

  /// Shows files in the Finder.
  static Future<void> reveal(List<String> paths) => _call('reveal', paths);

  /// Opens a file in the app the system chooses for it.
  static Future<bool> openFile(String path) async => await _call('openFile', path) == true;

  /// How much of the file at `path` iCloud has downloaded, 0 to 1. Null where the system does not
  /// say: for a file already here, one another service keeps, and on other systems.
  static Future<double?> downloadedPart(String path) async =>
      _macApp ? (await _call('downloadedPart', path) as num?)?.toDouble() : null;

  /// Opens a web address in the browser.
  static Future<bool> openUrl(String url) async => await _call('openURL', url) == true;

  /// File › Use Sample Photo's picture, the generated chart in the app's resources.
  static Future<String?> samplePhoto() async {
    final path = await _call('samplePhoto') as String?;
    return path == null ? null : editorPath(path);
  }

  /// Photographs opened from the Open panel join File › Open Recent.
  static Future<void> noteRecent(List<String> paths) => _call('noteRecent', paths);

  /// Moves files to the Trash; answers the paths that went.
  static Future<List<String>> trash(List<String> paths) async =>
      ((await _call('trash', paths)) as List?)?.cast<String>() ?? const [];

  static Future<Object?> _call(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod(method, arguments);
    } on MissingPluginException {
      // No native side on this platform.
      return null;
    }
  }
}
