// The photo library's photos and the rules over them, without state or files: which files a folder
// shows, their order, the filters, the subfolder tree, selection and keyboard steps, and what
// opening a photo brings into the strip (web/src/media-types.js).
import 'package:flutter/foundation.dart' show immutable;

import 'catalogue.dart';
import 'photo_captures.dart' show CaptureChoice, CaptureFacet, notRecorded;

/// Camera RAW extensions (media-types.js `RAW_EXTENSIONS`).
const rawExtensions = [
  'dng', 'cr2', 'cr3', 'crw', 'nef', 'nrw', 'arw', 'srf', 'sr2', 'raf', 'orf', 'ori', 'rw2', //
  'raw', 'rwl', 'pef', 'ptx', 'srw', '3fr', 'fff', 'iiq', 'kdc', 'dcr', 'mrw', 'mos', 'erf',
  'mef', 'mdc', 'x3f',
];
const imageExtensions = [
  'jpg', 'jpeg', 'png', 'webp', 'avif', 'gif', 'bmp', 'heic', 'heif', 'tif', 'tiff', 'exr', //
];
const _videoExtensions = ['mp4', 'mov', 'm4v', 'webm', 'mkv'];

/// Every extension a library folder shows, chosen by name alone (`LIBRARY_EXTENSIONS`).
const libraryExtensions = {...rawExtensions, ...imageExtensions, ..._videoExtensions};

/// 'raw', 'image', 'video', or null for a file the library leaves out (`libraryMediaKind`).
String? libraryMediaKind(String name) {
  final extension = name.split('.').last.toLowerCase();
  if (rawExtensions.contains(extension)) return 'raw';
  if (imageExtensions.contains(extension)) return 'image';
  if (_videoExtensions.contains(extension)) return 'video';
  return null;
}

/// A file as a folder lists it: its path inside the folder, size in bytes and modification time
/// in milliseconds.
typedef FileRow = (String path, int size, int modified);

/// A photo in a library folder.
class LibraryPhoto {
  LibraryPhoto({
    required this.folderId,
    required this.root,
    required this.path,
    required this.size,
    required this.modified,
    this.negative = false,
  })  : name = path.substring(path.lastIndexOf('/') + 1),
        key = photoKey(folderId, path) {
    // "Photo.jpg" before "Photo 2.jpg", and a raw beside its JPEG.
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot + 1) : '';
    order = [stem, extension, path].map(naturalKey).join('\u0000');
    kind = libraryMediaKind(name);
  }

  final String folderId;

  /// The library folder's absolute path; the file is at [file].
  final String root;
  final String path, name, key;
  final int size, modified;

  /// A scanned negative, in a folder of them.
  final bool negative;
  late final String order;
  late final String? kind;

  String get file => '$root/$path';

  /// The directory it sits in within its folder: '' at the folder's top (`photoDirectory`).
  String get directory => path.substring(0, path.lastIndexOf('/').clamp(0, path.length));

  LibraryPhoto withNegative(bool value) => LibraryPhoto(
      folderId: folderId, root: root, path: path, size: size, modified: modified, negative: value);
}

String photoKey(String folderId, String path) => '$folderId/$path';

/// Natural, case-insensitive order ("IMG_9" before "IMG_10"), computed once per photo so sorting
/// compares plain strings.
String naturalKey(String text) =>
    text.toLowerCase().replaceAllMapped(RegExp(r'\d+'), (m) => m[0]!.padLeft(12, '0'));

/// The grid's orders (`LIBRARY_SORTS`).
const librarySorts = [
  ('name', 'Name'),
  ('newest', 'Newest first'),
  ('oldest', 'Oldest first'),
  ('rating', 'Rating'),
];

/// The rating filter's choices.
const libraryRatings = [
  (0, 'Any rating'),
  (1, '★ or more'),
  (2, '★★ or more'),
  (3, '★★★ or more'),
  (4, '★★★★ or more'),
  (5, '★★★★★'),
];

/// What was decided of a photo: kept, rejected, or nothing yet.
enum PhotoFlag {
  flagged('Flagged'),
  unflagged('Unflagged'),
  rejected('Rejected');

  const PhotoFlag(this.label);
  final String label;
}

/// Per-photo records, by key: `rating`, `flag` where one is set, `edit` where an edit is kept, and
/// `exported` once the photo was exported.
typedef LibraryRecords = Map<String, Json>;

int ratingOf(LibraryRecords records, String key) =>
    (records[key]?['rating'] as num?)?.toInt() ?? 0;

PhotoFlag flagOf(LibraryRecords records, String key) => switch (records[key]?['flag']) {
      'flagged' => PhotoFlag.flagged,
      'rejected' => PhotoFlag.rejected,
      _ => PhotoFlag.unflagged,
    };

int _compare(String a, String b) => a.compareTo(b);
int _byName(LibraryPhoto a, LibraryPhoto b) =>
    _compare(a.order, b.order) != 0 ? _compare(a.order, b.order) : _compare(a.key, b.key);

/// Folders' photo lists merged in the chosen order (`sortedPhotos`).
List<LibraryPhoto> sortedPhotos(
    Iterable<List<LibraryPhoto>> lists, LibraryRecords records, String sort) {
  int Function(LibraryPhoto, LibraryPhoto) by = switch (sort) {
    'newest' => (a, b) => b.modified != a.modified ? b.modified.compareTo(a.modified) : _byName(a, b),
    'oldest' => (a, b) => a.modified != b.modified ? a.modified.compareTo(b.modified) : _byName(a, b),
    'rating' => (a, b) {
        final r = ratingOf(records, b.key) - ratingOf(records, a.key);
        return r != 0 ? r : _byName(a, b);
      },
    _ => _byName,
  };
  return [for (final list in lists) ...list]..sort(by);
}

/// The filters over the prints.
@immutable
class LibraryFilters {
  const LibraryFilters(
      {this.search = '',
      this.minRating = 0,
      this.editedOnly = false,
      this.rawOnly = false,
      this.flags = const {},
      this.exported,
      this.captures = const {}});

  final String search;
  final int minRating;
  final bool editedOnly, rawOnly;

  /// The flags chosen; none leaves every photo.
  final Set<PhotoFlag> flags;

  /// Only the photos exported, or only those not; null leaves both.
  final bool? exported;

  /// What was chosen of how the photos were taken; no facet is without a value.
  final CaptureChoice captures;

  /// Whether the menu's filters leave any out, and whether these or the search do.
  bool get chosen => byRecord || rawOnly || captures.isNotEmpty;
  bool get any => chosen || search.isNotEmpty;

  /// Whether what they leave depends on the photos' records.
  bool get byRecord => minRating > 0 || editedOnly || flags.isNotEmpty || exported != null;

  LibraryFilters but(
          {String? search,
          int? minRating,
          bool? editedOnly,
          bool? rawOnly,
          Set<PhotoFlag>? flags,
          CaptureChoice? captures}) =>
      LibraryFilters(
          search: search ?? this.search,
          minRating: minRating ?? this.minRating,
          editedOnly: editedOnly ?? this.editedOnly,
          rawOnly: rawOnly ?? this.rawOnly,
          flags: flags ?? this.flags,
          exported: exported,
          captures: captures ?? this.captures);

  /// With only the photos exported, or not; null for both.
  LibraryFilters exportedIs(bool? exported) => LibraryFilters(
      search: search,
      minRating: minRating,
      editedOnly: editedOnly,
      rawOnly: rawOnly,
      flags: flags,
      exported: exported,
      captures: captures);

  /// With a flag chosen, or no longer.
  LibraryFilters flagToggled(PhotoFlag flag) =>
      but(flags: flags.contains(flag) ? flags.difference({flag}) : {...flags, flag});

  /// Each of the menu's filters: its name, short, or null while it is off, and these without it.
  Map<String, (String?, LibraryFilters)> get each => {
        'flag': (
          flags.isEmpty
              ? null
              : [for (final f in PhotoFlag.values) if (flags.contains(f)) f.label].join(', '),
          but(flags: const {}),
        ),
        'rating': (
          minRating == 0 ? null : '${'★' * minRating}${minRating < 5 ? '+' : ''}',
          but(minRating: 0),
        ),
        'edited': (editedOnly ? 'Edited' : null, but(editedOnly: false)),
        'raw': (rawOnly ? 'RAW' : null, but(rawOnly: false)),
        'exported': (
          switch (exported) { null => null, true => 'Exported', false => 'Not exported' },
          exportedIs(null),
        ),
        for (final facet in CaptureFacet.values)
          facet.name: (
            switch (captures[facet]?.toList()) {
              null => null,
              [final value] when value != notRecorded => value,
              [final value] => '${facet.label}: $value',
              final values => '${facet.label}: ${values.length}',
            },
            without(facet),
          ),
      };

  /// With nothing chosen of `facet`.
  LibraryFilters without(CaptureFacet facet) => but(captures: {
        for (final e in captures.entries)
          if (e.key != facet) e.key: e.value,
      });

  /// With a value of `facet` chosen, or no longer.
  LibraryFilters toggled(CaptureFacet facet, String value) {
    final values = {...?captures[facet]};
    if (!values.remove(value)) values.add(value);
    return but(captures: {...without(facet).captures, if (values.isNotEmpty) facet: values});
  }
}

/// The photos the filters leave (`filteredPhotos`). `path` narrows a folder to one of its
/// subfolders and everything below it; `taken` says whether a photo is one of those chosen by
/// how it was taken.
List<LibraryPhoto> filteredPhotos(
  List<LibraryPhoto> photos,
  LibraryRecords records, {
  String path = '',
  LibraryFilters filters = const LibraryFilters(),
  bool Function(LibraryPhoto photo, CaptureChoice choice)? taken,
}) {
  final LibraryFilters(:minRating, :editedOnly, :rawOnly, :flags, :exported, :captures) = filters;
  final query = filters.search.trim().toLowerCase();
  final prefix = path.isEmpty ? '' : '$path/';
  if (prefix.isEmpty && query.isEmpty && !filters.chosen) return photos;
  return [
    for (final photo in photos)
      if ((prefix.isEmpty || photo.path.startsWith(prefix)) &&
          (query.isEmpty || photo.path.toLowerCase().contains(query)) &&
          ratingOf(records, photo.key) >= minRating &&
          (!editedOnly || records[photo.key]?['edit'] != null) &&
          (!rawOnly || photo.kind == 'raw') &&
          (flags.isEmpty || flags.contains(flagOf(records, photo.key))) &&
          (exported == null || (records[photo.key]?['exported'] == true) == exported) &&
          (captures.isEmpty || taken == null || taken(photo, captures)))
        photo,
  ];
}

/// A folder in a library folder's tree: its name, path, how many photos it and its subfolders
/// hold, and the subfolders that hold photos.
class FolderNode {
  FolderNode(this.name, this.path);
  final String name, path;
  int count = 0;
  final List<FolderNode> children = [];
}

/// A folder's subfolders that hold photos, by path; the root is '' (`folderTree`).
Map<String, FolderNode> folderTree(List<LibraryPhoto> photos) {
  final root = FolderNode('', '')..count = photos.length;
  final tree = {'': root};
  for (final photo in photos) {
    var parent = root;
    for (var end = photo.path.indexOf('/'); end >= 0; end = photo.path.indexOf('/', end + 1)) {
      final path = photo.path.substring(0, end);
      final node = tree.putIfAbsent(path, () {
        final node = FolderNode(path.substring(parent.path.isEmpty ? 0 : parent.path.length + 1), path);
        parent.children.add(node);
        return node;
      });
      node.count++;
      parent = node;
    }
  }
  for (final node in tree.values) {
    node.children.sort((a, b) => naturalKey(a.name).compareTo(naturalKey(b.name)));
  }
  return tree;
}

/// The newest photo of each folder of a folderTree, by its path.
Map<String, LibraryPhoto> newestPhotos(List<LibraryPhoto> photos) {
  final newest = <String, LibraryPhoto>{};
  for (final photo in photos) {
    var path = photo.directory;
    while (true) {
      final known = newest[path];
      if (known == null ||
          photo.modified > known.modified ||
          (photo.modified == known.modified && photo.order.compareTo(known.order) < 0)) {
        newest[path] = photo;
      }
      if (path.isEmpty) break;
      final slash = path.lastIndexOf('/');
      path = slash < 0 ? '' : path.substring(0, slash);
    }
  }
  return newest;
}

/// A folder's subfolders and the newest photo in each, known for as long as its photos are the
/// same list.
class LibraryTree {
  LibraryTree._(List<LibraryPhoto> photos)
      : nodes = folderTree(photos),
        newest = newestPhotos(photos);

  static final _known = Expando<LibraryTree>();
  static LibraryTree of(List<LibraryPhoto> photos) => _known[photos] ??= LibraryTree._(photos);

  final Map<String, FolderNode> nodes;
  final Map<String, LibraryPhoto> newest;
}

/// The grid's chosen photos, and where the next Shift range starts.
class LibrarySelection {
  const LibrarySelection([this.selected = const {}, this.anchor]);
  final Set<String> selected;
  final String? anchor;
}

/// Click, Shift-click and Command-click over the visible order (`nextSelection`).
LibrarySelection nextSelection(List<LibraryPhoto> photos, LibrarySelection current, String key,
    {bool range = false, bool toggle = false}) {
  if (range && current.anchor != null) {
    final keys = [for (final p in photos) p.key];
    final from = keys.indexOf(current.anchor!), to = keys.indexOf(key);
    if (from >= 0 && to >= 0) {
      final span = keys.sublist(from < to ? from : to, (from < to ? to : from) + 1);
      return LibrarySelection(toggle ? {...current.selected, ...span} : span.toSet(), current.anchor);
    }
  }
  if (toggle) {
    final next = {...current.selected};
    if (!next.remove(key)) next.add(key);
    return LibrarySelection(next, key);
  }
  return LibrarySelection({key}, key);
}

/// Where the keyboard goes on from `key` once only `left` of `photos` are still shown: to the next
/// one left after it, or the last before it.
String? nextLeft(List<LibraryPhoto> photos, Set<String> left, String? key) {
  final at = photos.indexWhere((p) => p.key == key);
  if (at < 0 || left.contains(key)) return key;
  return [...photos.skip(at), ...photos.take(at).toList().reversed]
      .where((p) => left.contains(p.key))
      .firstOrNull
      ?.key;
}

/// What a context menu acts on: the selection when the photo is in it, else the photo alone.
List<LibraryPhoto> menuTargets(List<LibraryPhoto> photos, Set<String> selected, String key) =>
    selected.contains(key)
        ? [for (final p in photos) if (selected.contains(p.key)) p]
        : [for (final p in photos) if (p.key == key) p];

/// What opening `list` brings into the strip, and the photo shown first (`openedPhotos`). One
/// photo opens with its roll: the photos of its directory, not of subfolders below. Several
/// chosen photos open as chosen.
(List<LibraryPhoto>, String?) openedPhotos(List<LibraryPhoto> list, List<LibraryPhoto> folder,
    LibraryRecords records, String sort) {
  if (list.length != 1) return (list, list.firstOrNull?.key);
  final photo = list.single;
  final roll = [for (final p in folder) if (p.directory == photo.directory) p];
  if (!roll.any((p) => p.key == photo.key)) return (list, photo.key);
  return (sortedPhotos([roll], records, sort), photo.key);
}

/// A name the folder can hold and the library will list.
String? nameProblem(String name) {
  if (name.isEmpty) return 'Enter a name.';
  if (RegExp(r'[/\\:]').hasMatch(name)) return 'A name can’t contain “/” or “:”.';
  if (name.startsWith('.')) return 'A name starting with a dot is hidden.';
  return null;
}

/// The strip's files for `path` among `rows`, its folder's files, in the library's name order: the
/// folder's paths, or `path` alone when it is not among them.
List<String> folderItems(String path, List<FileRow> rows) {
  final slash = path.lastIndexOf('/');
  final folder = path.substring(0, slash), name = path.substring(slash + 1);
  final entries = [
    for (final (file, size, modified) in rows)
      LibraryPhoto(folderId: 'opened', root: folder, path: file, size: size, modified: modified),
  ];
  if (!entries.any((e) => e.path == name)) return [path];
  return [for (final e in sortedPhotos([entries], const {}, 'name')) e.file];
}

/// Where a photo came from, for the strip's caption, with a home folder written as "~" and a
/// browser's library folder by its name alone (library_files_web.dart).
String stripPath(String path) => path
    .replaceFirst(RegExp(r'^/(?:Users|home)/[^/]+(?=/)'), '~')
    .replaceFirst(RegExp(r'^/folders/[^/]+/'), '');
