// The last exports, newest first, kept on this device so that the arrow beside Export can list
// them and find their files (ui/workspace/recent_exports.dart). A batch is one entry. What is
// written for another app (ExportTool.exportTo) is that app's, and is left out.
import '../app/host_window.dart';
import 'catalogue.dart' show Json;
import 'file_paths.dart';
import 'library_files.dart' show isThere;
import 'settings.dart';

/// One export: a file, or `count` files with the first at `path`.
class RecentExport {
  const RecentExport({required this.path, required this.at, this.count});

  final String path;
  final DateTime at;
  final int? count;

  bool get isBatch => count != null;
  String get filename => path.split('/').last;
  String get folder => path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';

  /// What to show in the file manager: the export, or a batch's folder once its first file has
  /// gone. Null when there is nothing left to find.
  Future<String?> find() async {
    if (await isThere(path)) return path;
    return isBatch && await isThere(folder) ? folder : null;
  }

  Json toJson() => {'path': path, 'at': at.millisecondsSinceEpoch, 'count': ?count};

  static RecentExport? fromJson(Object? json) => switch (json) {
        {'path': final String path, 'at': final num at} => RecentExport(
            path: path,
            at: DateTime.fromMillisecondsSinceEpoch(at.toInt()),
            count: (json['count'] as num?)?.toInt()),
        _ => null,
      };
}

class RecentExports {
  RecentExports(this._settings);
  final AppSettings _settings;

  static const _key = 'recentExports';

  /// How many are kept.
  static const most = 10;

  late List<RecentExport> list = [
    for (final json in _settings.get<List>(_key) ?? const []) ?RecentExport.fromJson(json),
  ];

  /// Puts an export first. One written over an earlier export takes its place.
  void add(String path, {int? count}) {
    // In a browser or on Android there is no file to show again.
    if (!HostWindow.showsFiles) return;
    final added = RecentExport(
        path: editorPath(path), at: DateTime.now(), count: count == null || count < 2 ? null : count);
    list = [
      added,
      ...list.where((e) => e.path != added.path || e.isBatch != added.isBatch),
    ].take(most).toList();
    _settings.set(_key, [for (final e in list) e.toJson()]);
  }
}
