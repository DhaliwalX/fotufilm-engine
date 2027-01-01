// The photo strip's photos: the open photographs, and beside them the photos that came with one but
// wait, undecoded, until they are chosen. Opening one file brings its folder; opening a library
// photo brings its roll. Waiting photos show the engine's `thumbnail` picture of the file, drawn
// only once their place in the strip is on screen; only the photo chosen is imported.
//
// The open photographs stay the editor's `documents`; the strip only orders them among the
// waiting ones.
import 'package:flutter/foundation.dart';

import 'editor.dart';
import 'library_files.dart';
import 'library_model.dart';
import 'strip_frames.dart';

/// One place in the strip: an open photograph, or a photo waiting to be chosen.
class StripItem {
  const StripItem(this.path, {this.doc, this.negative = false});
  final String path;
  final PhotoDocument? doc;

  /// A scanned negative: it opens as one.
  final bool negative;

  bool get waiting => doc == null;
  String get name => path.substring(path.lastIndexOf('/') + 1);
}

class _Entry {
  _Entry(this.path, this.negative);
  String path;
  bool negative;

  /// Opened once: closing its photograph takes it out of the strip.
  bool opened = false;
}

class PhotoStripModel extends ChangeNotifier {
  PhotoStripModel(this.editor);
  final EditorModel editor;

  /// The strip's photos in the order they came, opened or waiting.
  final List<_Entry> _entries = [];

  /// The edge of a waiting photo's picture.
  static const thumbnailEdge = 256;

  /// The strip's negatives as they print, and what is known of its waiting photos.
  late final frames = StripFrames(editor);

  /// Whether a photo at `path` waits in the strip, not opened.
  bool waits(String path) =>
      !editor.documents.any((d) => d.path == path) &&
      _entries.any((e) => e.path == path && !e.opened);

  /// Whether a photo at `path` is in the strip, open or waiting, in any folder.
  bool holds(String path) =>
      editor.documents.any((d) => d.path == path) || _entries.any((e) => e.path == path);

  /// A picture of the strip came, or what it knows of a photo did: it is drawn again.
  void pictured() => notifyListeners();

  @override
  void notifyListeners() {
    frames.sync();
    super.notifyListeners();
  }

  /// The strip's photos in the shown photo's folder: each open photograph and the waiting ones,
  /// in the order they came; a photograph opened some other way joins at the end. Photographs
  /// open from other folders stay open, and come back with their folder.
  List<StripItem> get items {
    final shown = editor.active?.path;
    final folder = shown == null ? null : folderOf(shown);
    bool here(String path) => folder == null || folderOf(path) == folder;
    final docs = {for (final d in editor.documents) d.path: d};
    final placed = <String>{};
    final items = <StripItem>[];
    for (final entry in _entries) {
      final doc = docs[entry.path];
      if (doc == null && entry.opened) continue;
      placed.add(entry.path);
      if (here(entry.path)) items.add(StripItem(entry.path, doc: doc, negative: entry.negative));
    }
    for (final doc in editor.documents) {
      if (!placed.contains(doc.path) && here(doc.path)) items.add(StripItem(doc.path, doc: doc));
    }
    return items;
  }

  static String folderOf(String path) => path.substring(0, path.lastIndexOf('/') + 1);

  /// Opens files as Open…, the Finder and the command line do: one file with a path brings the
  /// files beside it in its folder, not those of folders below, in name order (`withOpenedFolder`);
  /// several are put in the strip and only the first is imported, the others waiting until they
  /// are chosen.
  Future<void> open(List<PhotoFile> files) async {
    if (files.isEmpty) return;
    editor.library.setOpen(false);
    if (files.any((f) => f.path == null) || !libraryFilesAvailable) return editor.openFiles(files);
    if (files.length > 1) return openRoll(files, shown: files.first.path!);
    final file = files.single, path = file.path!;
    final paths = await editor.beforeOpening(file.name, () async {
      try {
        return folderItems(path, await listFolder(path.substring(0, path.lastIndexOf('/')), recursive: false));
      } catch (_) {
        // A folder that cannot be read opens the file alone.
        return [path];
      }
    });
    if (paths == null) return;
    await openRoll([
      for (final p in paths)
        p == path ? file : PhotoFile(p.substring(p.lastIndexOf('/') + 1), path: p, negative: file.negative),
    ], shown: path);
  }

  /// Puts `files` in the strip and opens the one at `shown`; the others wait in the strip until
  /// they are chosen. Ones already there keep their places.
  Future<void> openRoll(List<PhotoFile> files, {required String shown}) async {
    final known = {for (final e in _entries) e.path, for (final d in editor.documents) d.path};
    for (final file in files) {
      final path = file.path;
      if (path == null || known.contains(path)) continue;
      _entries.add(_Entry(path, file.negative));
    }
    // A photo opened before and closed since comes back.
    for (final entry in _entries) {
      if (files.any((f) => f.path == entry.path)) entry.opened = false;
    }
    notifyListeners();
    final chosen = files.where((f) => f.path == shown).firstOrNull ?? files.firstOrNull;
    if (chosen != null) await _openFile(chosen);
  }

  Future<void> _openFile(PhotoFile file) async {
    await editor.openFiles([file]);
    for (final entry in _entries) {
      if (editor.documents.any((d) => d.path == entry.path)) entry.opened = true;
    }
    notifyListeners();
  }

  /// The photo at `path` is read as a scanned negative from here on, or as a photograph.
  void readAs(String path, {required bool negative}) {
    for (final entry in _entries) {
      if (entry.path == path) entry.negative = negative;
    }
    notifyListeners();
  }

  /// Shows a photo: an open one at once, a waiting one once it is imported.
  Future<void> choose(StripItem item) async {
    final doc = item.doc;
    if (doc != null) return editor.selectDocument(editor.documents.indexOf(doc));
    await _openFile(PhotoFile(item.name, path: item.path, negative: item.negative));
  }

  /// What the strip's menu on `item` acts on: the photos chosen with the shown one when it is
  /// among them, otherwise it alone.
  List<StripItem> targetsOf(StripItem item) {
    final chosen = editor.selection.chosenItems;
    if (chosen.length < 2 || !chosen.any((i) => i.path == item.path)) return [item];
    return chosen;
  }

  /// Closes a photo: an open one's photograph is released, a waiting one leaves the strip.
  Future<void> close(StripItem item) => closeAll([item]);

  /// Closes photos; when the shown one goes, its neighbour in the strip is shown in its place.
  Future<void> closeAll(List<StripItem> items) async {
    final closing = {for (final i in items) i.path};
    final shown = editor.active;
    if (shown != null && closing.contains(shown.path)) {
      final strip = this.items;
      final at = strip.indexWhere((i) => i.path == shown.path);
      final next = [...strip.skip(at + 1), ...strip.take(at).toList().reversed]
          .where((i) => !closing.contains(i.path))
          .firstOrNull;
      if (next != null) await choose(next);
    }
    final waiting = {for (final i in items) if (i.waiting) i.path};
    _entries.removeWhere((e) => waiting.contains(e.path));
    // One another app sent and is waiting for is not coming.
    waiting.forEach(editor.roundTrips.closed);
    for (final item in items) {
      final doc = item.doc;
      if (doc != null && editor.documents.contains(doc)) {
        await editor.gallery.leaving(doc);
        if (!editor.documents.contains(doc)) continue;
        await editor.closeDocument(editor.documents.indexOf(doc));
      }
    }
    notifyListeners();
  }

  /// Closes every photograph and empties the strip (the gallery takes the editor's place). The
  /// shown one goes last, so no other is developed on the way.
  Future<void> clear() async {
    for (final entry in _entries) {
      editor.roundTrips.closed(entry.path);
    }
    _entries.clear();
    while (editor.documents.isNotEmpty) {
      final last = editor.documents.length - 1;
      await editor.closeDocument(last == editor.activeIndex && last > 0 ? last - 1 : last);
    }
    notifyListeners();
  }

  /// A file renamed in the library keeps its place under its new path.
  void renamed(String from, String to) {
    for (final entry in _entries) {
      if (entry.path == from) entry.path = to;
    }
    notifyListeners();
  }

  /// Files moved to the Trash leave the strip, and their photographs close.
  Future<void> trashed(Set<String> paths) async {
    _entries.removeWhere((e) => paths.contains(e.path));
    paths.forEach(editor.roundTrips.closed);
    for (final doc in [...editor.documents]) {
      if (paths.contains(doc.path)) await editor.closeDocument(editor.documents.indexOf(doc));
    }
    notifyListeners();
  }
}
