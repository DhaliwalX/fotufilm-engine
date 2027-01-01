// The photo library: the folders the person chose, read in place, their photos and per-photo
// ratings and flags, and the file actions (rename, show in the Finder, move to the Trash). The grid's own
// state (filters, selection) is the view's. Opening a photo hands it to the editor
// with its roll.
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../app/host_window.dart';
import 'editor.dart';
import 'host_thumbnails.dart';
import 'library_files.dart';
import 'library_model.dart';
import 'photo_captures.dart';
import 'photo_info.dart';
import 'photo_shapes.dart';
import 'edit_settings.dart' show pastedEdit;
import 'saved_edits.dart';

/// A folder in the library and what was read from it.
class LibraryFolder {
  LibraryFolder({
    required this.id,
    required this.path,
    required this.name,
    required this.added,
    this.negative = false,
  });

  factory LibraryFolder.fromJson(Json json) => LibraryFolder(
        id: json['id'] as String,
        path: json['path'] as String,
        name: json['name'] as String,
        added: (json['added'] as num?)?.toInt() ?? 0,
        negative: json['negative'] == true,
      );

  final String id, path, name;
  final int added;

  /// A folder of scanned negatives: its photos open, and show, as negatives.
  bool negative;

  /// 'scanning', 'ready' or 'error'.
  String status = 'scanning';
  String? error;
  List<LibraryPhoto> photos = const [];

  Json toJson() => {'id': id, 'path': path, 'name': name, 'added': added, 'negative': negative};
}

/// What the library shows: one of its places, a folder, or one of its subfolders.
typedef LibraryScope = ({String folderId, String path});

/// The places: every photo, and every scanned negative.
const LibraryScope allPhotos = (folderId: 'all', path: ''),
    allNegatives = (folderId: 'negatives', path: '');

/// The opened photo's picture flying from its tile to the viewer.
class LibraryHandoff {
  const LibraryHandoff(
      {required this.image, required this.rect, required this.path, this.window});
  final ui.Image image;

  /// The tile's picture on screen, in the window's coordinates.
  final ui.Rect rect;
  final String path;

  /// The part of it the tile shows, where a tile crops its picture: the flight opens it out.
  final ui.Rect? window;
}

class PhotoLibrary extends ChangeNotifier {
  PhotoLibrary(this.editor) {
    editor.editListeners.add(_edited);
  }
  final EditorModel editor;

  /// The prints' and the strip's pictures of files, drawn by the engine.
  late final thumbnails = HostThumbnails(() => editor.engine);

  /// The picture edge of the prints at the library's middle size.
  static const thumbnailEdge = 640;

  /// The shapes of the photos seen so far, for their prints to lie in before they are read.
  late final shapes = PhotoShapes(editor.settings);

  /// How they were taken, for the filters.
  late final captures = PhotoCaptures(editor.settings, _readInfo);

  /// Whether files say how they were taken: the browser's engine does not read them for it.
  bool get readsCaptures => editor.engine?.opensPaths == true;

  final _infos = <String, Future<PhotoInfo?>>{};

  /// What a photo's file says of itself; null where the engine cannot say.
  Future<PhotoInfo?> infoOf(LibraryPhoto photo) {
    if (_infos.length > 500) _infos.clear();
    return _infos['${photo.file}|${photo.size}:${photo.modified}'] ??= _readInfo(photo);
  }

  Future<PhotoInfo?> _readInfo(LibraryPhoto photo) async {
    try {
      final reply = await editor.engine?.callAside('photoInfo', {'path': photo.file});
      return reply == null ? null : PhotoInfo.fromJson(reply.json);
    } catch (_) {
      return null;
    }
  }

  static const _foldersKey = 'library.folders', _recordsKey = 'library.records';

  bool open = false;

  /// What is on the desk.
  LibraryScope scope = allPhotos;
  final List<LibraryFolder> folders = [];
  LibraryRecords records = {};
  String? error;
  LibraryHandoff? handoff;

  /// Whether the flying picture has come to rest over the developed photograph.
  bool _landed = false;

  /// Whether the viewer keeps its photograph back: the one on show before, or the opened one not
  /// yet developed, would stand behind the picture flying in.
  bool get arriving => handoff != null && !_landed;
  bool _started = false;

  /// Shows or hides the library; nothing is read until it is first shown.
  void setOpen(bool value) {
    if (value == open || (value && editor.exporting)) return;
    open = value;
    if (value) {
      refresh();
    } else {
      shapes.keep();
      captures.keep();
    }
    notifyListeners();
    // The film rows come back into view.
    if (!open) editor.renderer?.developShown();
  }

  void toggle() => setOpen(!open);

  /// Shows the library at `where`.
  void show(LibraryScope where) {
    if (editor.exporting) return;
    scope = where;
    open ? notifyListeners() : setOpen(true);
  }

  /// The folders a place gathers. One inside another of its kind is gathered with that one.
  List<LibraryFolder> foldersOf(LibraryScope place) {
    final own = [for (final f in folders) if (f.negative == (place == allNegatives)) f];
    return [for (final f in own) if (!own.any((o) => f.path.startsWith('${o.path}/'))) f];
  }

  /// How many photos a place holds.
  int countOf(LibraryScope place) => foldersOf(place).fold(0, (sum, f) => sum + f.photos.length);

  /// Loads and scans saved folders if they have not been read yet, without opening the full grid.
  void ensureLoaded() => _start();
  void dismissError() => _set(() => error = null);
  void showError(String problem) => _set(() => error = problem);

  void _set(VoidCallback change) {
    change();
    notifyListeners();
  }

  /// Reads the folders again, for files that came or went since: as the library opens, and as
  /// the window comes back to it.
  void refresh() {
    if (!_started) return _start();
    if (kIsWeb) return;
    for (final folder in folders) {
      if (folder.status != 'scanning') scan(folder, quiet: true);
    }
  }

  /// Saved folders show at once and are read again for changes.
  void _start() {
    if (_started) return;
    _started = true;
    _loadRecords();
    for (final item in _savedFolders()) {
      try {
        folders.add(LibraryFolder.fromJson(Map<String, dynamic>.from(item as Map)));
      } catch (_) {
        // A record this version cannot read is left out.
      }
    }
    folders.sort((a, b) => a.added.compareTo(b.added));
    for (final folder in folders) {
      scan(folder);
    }
  }

  bool _recordsLoaded = false;

  void _loadRecords() {
    if (_recordsLoaded) return;
    _recordsLoaded = true;
    records = {
      for (final MapEntry(:key, :value)
          in (editor.settings.get<Map>(_recordsKey) ?? const {}).entries)
        key as String: Map<String, dynamic>.from(value as Map),
    };
  }

  List _savedFolders() => editor.settings.get<List>(_foldersKey) ?? const [];

  /// An edit to a library folder's photo marks it edited, for the print's mark and its Edited
  /// filter, whether or not the library has been shown yet. A negative is edited while its edit
  /// says more than its roll shares (strip_frames.dart): its film and Scan Setup alone do not
  /// mark it, and an edit taken back clears the mark.
  void _edited(EditChange change) {
    final doc = change.doc;
    if (doc.history.group != null) {
      final key = keyOf(doc.path);
      if (key == null || records[key]?['edit'] == true) return;
    }
    noteEdited(doc.path,
        edited: doc.edit['negative'] == null || editor.strip.frames.editedAt(doc.path) != false);
  }

  /// Whether the record of the photo at `file` says it was edited.
  bool recordedEdited(String file) {
    final key = keyOf(file);
    if (key == null) return false;
    _loadRecords();
    return records[key]?['edit'] == true;
  }

  /// The photo at `file` was opened, so it is on this computer: what could not be read of it
  /// before is asked again.
  void arrived(String file) {
    thumbnails.arrived(file);
    _infos.removeWhere((key, _) => key.startsWith('$file|'));
  }

  /// Whether the photo at `file` was edited is known: its record follows.
  void noteEdited(String file, {required bool edited}) {
    final key = keyOf(file);
    if (key == null) return;
    _loadRecords();
    if ((records[key]?['edit'] == true) == edited) return;
    final record = {...?records[key]};
    edited ? record['edit'] = true : record.remove('edit');
    records = {...records};
    record.isEmpty ? records.remove(key) : records[key] = record;
    _saveRecords();
    notifyListeners();
  }

  /// The record key of a file in a library folder, whether or not the library has been shown
  /// yet; null for a file outside them.
  String? keyOf(String file) {
    final roots = _started
        ? [for (final f in folders) (f.id, f.path)]
        : [
            for (final item in _savedFolders())
              if (item is Map) (item['id'] as String, item['path'] as String),
          ];
    for (final (id, root) in roots) {
      if (file.startsWith('$root/')) return photoKey(id, file.substring(root.length + 1));
    }
    return null;
  }

  /// A photo's stars, 0 for none.
  int ratingOf(String key) {
    _loadRecords();
    return (records[key]?['rating'] as num?)?.toInt() ?? 0;
  }

  /// A photo's flag.
  PhotoFlag flagAt(String key) {
    _loadRecords();
    return flagOf(records, key);
  }

  /// The photo at `file` was exported: its record says so from now on.
  void noteExported(String file) {
    final key = keyOf(file);
    if (key == null) return;
    _loadRecords();
    if (records[key]?['exported'] == true) return;
    records = {...records, key: {...?records[key], 'exported': true}};
    _saveRecords();
    notifyListeners();
  }

  void _saveFolders() =>
      editor.settings.set(_foldersKey, [for (final f in folders) f.toJson()]);
  void _saveRecords() => editor.settings.set(_recordsKey, records);

  LibraryFolder? folderById(String id) => folders.where((f) => f.id == id).firstOrNull;

  /// Reads a folder's photos again. A refresh keeps the photos that did not change. A `quiet`
  /// one says nothing until something did.
  Future<void> scan(LibraryFolder folder, {bool quiet = false}) async {
    final shown = (folder.status, folder.photos);
    if (!quiet) {
      _set(() {
        folder.status = 'scanning';
        folder.error = null;
      });
    }
    try {
      final rows = await listFolder(folder.path);
      final photos = [
        for (final (path, size, modified) in rows)
          LibraryPhoto(
              folderId: folder.id,
              root: folder.path,
              path: path,
              size: size,
              modified: modified,
              negative: folder.negative),
      ];
      final known = {for (final p in folder.photos) p.key: p};
      folder.photos = [
        for (final photo in photos)
          if (known[photo.key] case final old?
              when old.size == photo.size &&
                  old.modified == photo.modified &&
                  old.negative == photo.negative)
            old
          else
            photo,
      ];
      folder
        ..status = 'ready'
        ..error = null;
    } catch (e) {
      folder
        ..status = 'error'
        ..photos = const []
        ..error = folderProblem(folder.path, e);
    }
    if (quiet && folder.status == shown.$1 && listEquals(folder.photos, shown.$2)) return;
    if (folders.contains(folder)) notifyListeners();
  }

  /// Adds the folder at `path` (`chooseFolder`) and answers its id. A folder
  /// already in the library is read again, or becomes a negatives folder when added as one.
  String? addFolder(String path, {bool negative = false}) {
    final normal = path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    if (!isFolder(normal)) {
      _set(() => error = 'The folder could not be opened.');
      return null;
    }
    final existing = folders.where((f) => f.path == normal).firstOrNull;
    if (existing != null) {
      if (negative && !existing.negative) {
        markNegative(existing.id, true);
      } else {
        scan(existing);
      }
      return existing.id;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final folder = LibraryFolder(
      id: '${now.toRadixString(36)}-${normal.hashCode.toUnsigned(32).toRadixString(36)}',
      path: normal,
      name: normal.substring(normal.lastIndexOf('/') + 1),
      added: now,
      negative: negative,
    );
    folders.add(folder);
    _saveFolders();
    scan(folder);
    return folder.id;
  }

  /// Marks a folder as holding scanned negatives, or not.
  void markNegative(String id, bool negative) {
    final folder = folderById(id);
    if (folder == null || folder.negative == negative) return;
    folder
      ..negative = negative
      ..photos = [for (final p in folder.photos) p.withNegative(negative)];
    _saveFolders();
    notifyListeners();
  }

  /// Forgets a folder with its ratings and flags; its files are not changed.
  void removeFolder(String id) {
    final folder = folderById(id);
    if (folder != null) forgetFolder(folder.path);
    folders.removeWhere((f) => f.id == id);
    records.removeWhere((key, _) => key.startsWith('$id/'));
    shapes.forgetFolder(id);
    captures.forgetFolder(id);
    _saveFolders();
    _saveRecords();
    notifyListeners();
  }

  /// Resets every saved and open edit inside `folderId` (or its subfolder `path` when non-empty):
  /// clears kept edits, negative roll leadership, library edited markers (keeping ratings and flags), cached
  /// waiting frames, and resets any open photographs from that directory back to fresh defaults.
  Future<void> resetDirectoryEdits(String folderId, {String path = ''}) async {
    if (editor.exporting) return;
    final folder = folderById(folderId);
    if (folder == null) return;
    final clean = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    final prefix = clean.isEmpty ? '' : '$clean/';
    final dirRoot = clean.isEmpty ? folder.path : '${folder.path}/$clean';
    final filePrefix = '$dirRoot/';
    bool inDir(String file) => file.startsWith(filePrefix);

    // Flush any debounced edit writes first so a pending timer cannot overwrite the reset.
    editor.keptEdits.flush();

    final photos = [
      for (final p in folder.photos)
        if (prefix.isEmpty || p.path.startsWith(prefix)) p,
    ];
    final openByPath = {
      for (final doc in editor.documents)
        if (inDir(doc.path)) doc.path: doc,
    };

    // Gather file identities from open docs, cached strip frames, and parallel host hashing.
    final identities = <String>{
      for (final doc in openByPath.values)
        if (doc.identity != null) doc.identity!,
    };
    final missing = <String>[];
    for (final photo in photos) {
      final id = openByPath[photo.file]?.identity ?? editor.strip.frames.identityOf(photo.file);
      if (id != null) {
        identities.add(id);
      } else {
        missing.add(photo.file);
      }
    }
    final engine = editor.engine;
    if (missing.isNotEmpty && engine != null && engine.opensPaths) {
      const chunkSize = 500;
      for (var i = 0; i < missing.length; i += chunkSize) {
        final end = i + chunkSize > missing.length ? missing.length : i + chunkSize;
        try {
          final answer =
              await engine.callAside('fileIdentities', {'paths': missing.sublist(i, end)});
          final list = (answer.json['identities'] as List?) ?? const [];
          for (final item in list) {
            if (item is String && item.isNotEmpty) identities.add(item);
          }
        } catch (_) {
          // Best effort: open documents, cached frames, and records still reset below.
        }
      }
    }

    editor.keptEdits.flush();
    for (final doc in editor.documents) {
      if (inDir(doc.path) && doc.identity != null) identities.add(doc.identity!);
    }
    for (final identity in identities) {
      editor.keptEdits.forget(identity);
    }

    // Clear negative roll leadership and pending roll-wide changes for this directory tree.
    editor.negatives.resetRollsUnder(dirRoot);

    // Clear library 'edit' flags while preserving star ratings (across overlapping library roots).
    _loadRecords();
    final recordPrefixes = <String>[];
    for (final f in folders) {
      if (f.id == folder.id) {
        recordPrefixes.add('${f.id}/$prefix');
      } else if (f.path == dirRoot || f.path.startsWith(filePrefix)) {
        recordPrefixes.add('${f.id}/');
      } else if (dirRoot.startsWith('${f.path}/')) {
        recordPrefixes.add('${f.id}/${dirRoot.substring(f.path.length + 1)}/');
      }
    }
    var recordsChanged = false;
    final nextRecords = {...records};
    for (final key in records.keys) {
      if (!recordPrefixes.any(key.startsWith)) continue;
      final existing = nextRecords[key];
      if (existing == null || !existing.containsKey('edit')) continue;
      final updated = {...existing}..remove('edit');
      updated.isEmpty ? nextRecords.remove(key) : nextRecords[key] = updated;
      recordsChanged = true;
    }
    if (recordsChanged) {
      records = nextRecords;
      _saveRecords();
    }

    // Drop cached waiting frames/pictures so the library grid and strip re-develop cleanly.
    editor.strip.frames.forgetUnder(dirRoot);

    // Reset any currently open photographs from this directory back to fresh defaults.
    var activeReset = false;
    var anyOpenReset = false;
    for (final doc in editor.documents) {
      if (!inDir(doc.path)) continue;
      final base = newPhotoEdit(editor.catalogue, editor.settings, null, editor.stocks);
      final fresh = doc.edit['negative'] != null
          ? editor.negatives.startingEdit(base, doc.negativeScan, null)
          : base;
      doc.history
        ..past.clear()
        ..future.clear()
        ..present = fresh
        ..group = null;
      doc.clearThumbnails();
      editor.keptEdits.opened(doc, saved: false);
      anyOpenReset = true;
      if (doc == editor.active) {
        activeReset = true;
        editor.auto.cancel(notify: false);
        editor.comparing = false;
      }
    }
    if (anyOpenReset) {
      editor.notify();
      if (activeReset) editor.renderer?.schedule();
    }

    notifyListeners();
  }

  /// Ratings change at once and are kept.
  void rate(Iterable<String> keys, int rating) {
    _loadRecords();
    // A new map, so views sorted by rating see the change.
    records = {...records};
    for (final key in keys) {
      records[key] = {...?records[key], 'rating': rating};
    }
    _saveRecords();
    notifyListeners();
  }

  /// Flags or rejects photos, or takes that back.
  void flag(Iterable<String> keys, PhotoFlag flag) {
    _loadRecords();
    records = {...records};
    for (final key in keys) {
      final record = {...?records[key]}..remove('flag');
      if (flag != PhotoFlag.unflagged) record['flag'] = flag.name;
      record.isEmpty ? records.remove(key) : records[key] = record;
    }
    _saveRecords();
    notifyListeners();
  }

  /// Renames a photo in its folder; its rating follows it, and an open photograph or a waiting
  /// one in the strip keeps its place. Answers its new key, or null when the name was refused.
  Future<String?> renamePhoto(LibraryPhoto photo, String name) async {
    final path = await renameAt(photo.file, name);
    return path == null ? null : keyOf(path);
  }

  /// Renames a file, in a library folder or not; its rating follows it, and an open photograph
  /// or a waiting one in the strip keeps its place. Answers its new path, or null when the name
  /// was refused (the library's notice, or the editor's outside it, says why).
  Future<String?> renameAt(String file, String name) async {
    error = null;
    // Without its extension the library would not know the file for a photo.
    final dot = file.lastIndexOf('.');
    if (name.isNotEmpty && libraryMediaKind(name) == null && libraryMediaKind(file) != null) name += file.substring(dot);
    final String path;
    try {
      path = renameFile(file, name);
    } catch (e) {
      final problem = e is UnsupportedError ? '${file.split('/').last} could not be renamed.' : fileProblem(e);
      open ? _set(() => error = problem) : editor.showError(problem);
      return null;
    }
    final from = keyOf(file), to = keyOf(path);
    for (final folder in folders) {
      if (!file.startsWith('${folder.path}/')) continue;
      folder.photos = [
        for (final p in folder.photos)
          p.file == file
              ? LibraryPhoto(
                  folderId: folder.id,
                  root: folder.path,
                  path: path.substring(folder.path.length + 1),
                  size: p.size,
                  modified: p.modified,
                  negative: p.negative)
              : p,
      ];
    }
    if (from != null && to != null) {
      _loadRecords();
      final record = records.remove(from);
      if (record != null) {
        records[to] = record;
        _saveRecords();
      }
    }
    thumbnails.forget(file);
    editor.strip.frames.forget(file);
    for (final doc in editor.documents) {
      if (doc.path == file) doc.path = path;
    }
    editor.strip.renamed(file, path);
    notifyListeners();
    return path;
  }

  /// Moves photos to the Trash; they leave the library with their records, and the strip with
  /// their photographs. Answers the keys of those that went.
  Future<Set<String>> trashPhotos(List<LibraryPhoto> photos) async {
    final gone = await trashFiles([for (final p in photos) p.file]);
    return {for (final p in photos) if (gone.contains(p.file)) p.key};
  }

  /// Moves files to the Trash, in library folders or not; answers the paths that went.
  Future<Set<String>> trashFiles(List<String> files) async {
    final gone = (await HostWindow.trash(files)).toSet();
    for (final folder in folders) {
      if (gone.any((f) => f.startsWith('${folder.path}/'))) {
        folder.photos = [for (final p in folder.photos) if (!gone.contains(p.file)) p];
      }
    }
    final removed = {for (final f in gone) ?keyOf(f)};
    _loadRecords();
    if (records.keys.any(removed.contains)) {
      records.removeWhere((key, _) => removed.contains(key));
      _saveRecords();
    }
    gone.forEach(thumbnails.forget);
    gone.forEach(editor.strip.frames.forget);
    final failed = [for (final f in files) if (!gone.contains(f)) f.split('/').last];
    if (failed.isNotEmpty) {
      final problem =
          '${failed.join(', ')}: ${failed.length == 1 ? 'It' : 'They'} could not be moved to the Trash.';
      open ? error = problem : editor.showError(problem);
    }
    await editor.strip.trashed(gone);
    notifyListeners();
    return gone;
  }

  /// The photos picked in the library, in its order: what the Edit menu's Copy Settings and Paste
  /// Settings act on while it is open.
  final picked = ValueNotifier<List<LibraryPhoto>>(const []);

  /// The edit of a photo, open or not, as it would open; null, and a notice, where it cannot be
  /// read.
  Future<Json?> editOf(LibraryPhoto photo) async {
    final doc = editor.documents.where((d) => d.path == photo.file).firstOrNull;
    final edit = doc?.edit ??
        await editor.strip.frames.exportEdit(StripItem(photo.file, negative: photo.negative));
    if (edit == null) _set(() => error = 'Settings not copied. ${photo.name} could not be read.');
    return edit;
  }

  /// Pastes the copied settings onto photos, open or not: an open one's is a step Undo reverses,
  /// and one that is not open is kept with its new edit. Movies are left out.
  Future<void> pasteSettings(List<LibraryPhoto> photos) async {
    final settings = editor.presets.copied;
    if (settings == null || editor.exporting) return;
    final failed = <String>[];
    for (final photo in photos) {
      if (photo.kind == 'video') continue;
      Json pasted(Json edit) => pastedEdit(editor.catalogue, edit, settings, editor.stocks);
      try {
        final doc = editor.documents.where((d) => d.path == photo.file).firstOrNull;
        if (doc != null) {
          editor.presets.put(doc, pasted(doc.edit));
        } else if (!await editor.strip.frames
            .change(StripItem(photo.file, negative: photo.negative), pasted)) {
          failed.add('${photo.name} could not be read.');
        }
      } on EditProblem catch (e) {
        failed.add('${photo.name}: ${e.message}');
      }
    }
    editor.notify();
    _set(() => error = failed.isEmpty ? error : 'Settings not pasted. ${failed.join(' ')}');
  }

  /// Shows photos in the Finder.
  Future<void> reveal(List<LibraryPhoto> photos) =>
      HostWindow.reveal([for (final p in photos) p.file]);

  /// Opens photos in the editor: one photo with its roll, the photos of its directory, shown first;
  /// several as chosen. A photo of a negatives folder opens as a negative.
  Future<void> openPhotos(List<LibraryPhoto> list,
      {String sort = 'name', LibraryHandoff? handoff}) async {
    if (list.isEmpty || editor.exporting) return;
    final folder = folderById(list.first.folderId);
    final (photos, shown) = openedPhotos(list, folder?.photos ?? const [], records, sort);
    final present = [for (final p in photos) isFile(p.file)];
    final missing = <String>[];
    final files = <PhotoFile>[];
    String? shownFile;
    for (final (index, photo) in photos.indexed) {
      if (!present[index]) {
        if (photo.key == shown || list.contains(photo)) missing.add(photo.name);
        continue;
      }
      if (photo.key == shown) shownFile = photo.file;
      files.add(PhotoFile(photo.name, path: photo.file, negative: photo.negative));
    }
    final gone = [for (final name in missing) '$name is no longer in its folder.'].join(' ');
    error = null;
    // With none of those chosen left there is nothing to open, and the folder is read again.
    if (shownFile == null && !files.any((f) => list.any((p) => p.file == f.path))) {
      open ? error = gone : editor.showError(gone);
      notifyListeners();
      if (folder != null) scan(folder);
      return;
    }
    this.handoff = shownFile == null ? null : handoff;
    _landed = false;
    setOpen(false);
    await editor.strip.openRoll(files, shown: shownFile ?? files.first.path!);
    if (missing.isNotEmpty) editor.showError([?editor.error, gone].join(' '));
  }

  /// Flies a picture from somewhere else (the gallery's tile) to the viewer.
  void beginHandoff(LibraryHandoff value) => _set(() {
        handoff = value;
        _landed = false;
      });

  /// The viewer shows its photograph again, under the picture that landed on it.
  void landHandoff() {
    if (arriving) _set(() => _landed = true);
  }

  void endHandoff() {
    if (handoff == null) return;
    _set(() => handoff = null);
  }
}
