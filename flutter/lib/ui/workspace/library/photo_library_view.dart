// The photo library over the editor's panels: a desk with the photographs laid out on it as prints
// (desk_view.dart), in rows by month, under the library's folders as piles. The bar along its top
// switches between the photos, the scanned negatives and the folders; a pile opened shows what is
// in it, its own subfolders as piles and the others it lay among at the side. The desk's place,
// filters, size, selection and keyboard focus are kept here; the folders, photos and ratings are
// the model's (PhotoLibrary).
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/host_window.dart';
import '../../../model/desk.dart';
import '../../../model/editor.dart';
import '../../../model/library_files.dart';
import '../../../model/library_model.dart';
import '../../../model/presets.dart' show pasteTitle;
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import '../export_dialog.dart';
import 'desk_view.dart';
import 'library_bar.dart';
import 'library_dialogs.dart';

class PhotoLibraryView extends StatefulWidget {
  const PhotoLibraryView({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<PhotoLibraryView> createState() => _PhotoLibraryViewState();
}

/// An open pile: a folder of the library, or a subfolder in it.
typedef _Pile = ({String folderId, String path});

/// What is known of a folder's photos, until they change.
class _Tree {
  _Tree(this.photos) : nodes = folderTree(photos), newest = newestPhotos(photos);
  final List<LibraryPhoto> photos;
  final Map<String, FolderNode> nodes;
  final Map<String, LibraryPhoto> newest;
}

/// What lies on the desk, and what it was gathered from.
class _Shown {
  _Shown(this.from, this.photos);
  final List<Object?> from;
  final List<LibraryPhoto> photos;
}

class _PhotoLibraryViewState extends State<PhotoLibraryView> {
  /// The height a row of prints aims for (DeskSize).
  static const _tileSizeKey = 'library.tileSize';

  PhotoLibrary get library => widget.editor.library;

  LibrarySide _side = LibrarySide.photos;

  /// The pile that is open; null on the desk itself.
  _Pile? _open;
  LibraryFilters _filters = noFilters;

  /// The desk's prints lie by date, and a folder's in the order they were taken in.
  String _deskSort = 'newest', _folderSort = 'name';
  String get _sort => _open == null ? _deskSort : _folderSort;

  late DeskSize _size =
      DeskSize.nearest(widget.editor.settings.get<num>(_tileSizeKey) ?? DeskSize.medium.points);
  bool _allPiles = false;
  LibrarySelection _selection = const LibrarySelection();
  String? _focusKey;
  final _keys = FocusNode(debugLabel: 'library desk');
  final _desk = GlobalKey<DeskViewState>();

  /// Mounted once first shown, then kept so its place and selection last.
  bool _mounted = false;

  final Map<String, _Tree> _trees = {};
  _Shown? _shown;

  /// The piles last shown, kept while they are the same so the desk is not laid out again.
  final Map<String, List<DeskPile>> _piles = {};

  @override
  void initState() {
    super.initState();
    library.addListener(_changed);
  }

  @override
  void dispose() {
    library.removeListener(_changed);
    _keys.dispose();
    super.dispose();
  }

  bool _wasOpen = false;

  void _changed() {
    if (library.open && !_mounted) _mounted = true;
    setState(() {});
    // Shown, the desk takes the keyboard.
    if (library.open && !_wasOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _keys.requestFocus());
    }
    _wasOpen = library.open;
  }

  // ── What is on the desk ───────────────────────────────────────────────────────────────────

  _Tree _treeOf(LibraryFolder folder) {
    final known = _trees[folder.id];
    if (known != null && identical(known.photos, folder.photos)) return known;
    return _trees[folder.id] = _Tree(folder.photos);
  }

  /// The library's folders on a side of it, as piles.
  List<DeskPile> _folderPiles(LibrarySide side) => [
        for (final folder in library.folders)
          if (side == LibrarySide.folders || folder.negative == (side == LibrarySide.negatives))
            DeskPile(
              folderId: folder.id,
              path: '',
              name: folder.name,
              count: folder.photos.length,
              cover: _treeOf(folder).newest[''],
              negative: folder.negative,
              note: switch (folder.status) {
                'error' => 'Not found',
                'scanning' when folder.photos.isEmpty => 'Reading…',
                _ => null,
              },
            ),
      ];

  /// The subfolders right in one.
  List<DeskPile> _pilesIn(LibraryFolder folder, String path) {
    final tree = _treeOf(folder);
    return [
      for (final node in tree.nodes[path]?.children ?? const <FolderNode>[])
        DeskPile(
          folderId: folder.id,
          path: node.path,
          name: node.name,
          count: node.count,
          cover: tree.newest[node.path],
          negative: folder.negative,
        ),
    ];
  }

  List<DeskPile> _kept(String name, List<DeskPile> piles) {
    final known = _piles[name];
    bool same(DeskPile a, DeskPile b) =>
        a.key == b.key && a.name == b.name && a.count == b.count &&
        identical(a.cover, b.cover) && a.note == b.note;
    if (known != null &&
        known.length == piles.length &&
        [for (var i = 0; i < piles.length; i++) same(known[i], piles[i])].every((s) => s)) {
      return known;
    }
    return _piles[name] = piles;
  }

  /// The photos of `folders` below `path`, sorted and filtered.
  List<LibraryPhoto> _photosOf(List<LibraryFolder> folders, String path) {
    // The records matter to what is shown only where they sort or filter it.
    final byRecord = _sort == 'rating' || _filters.minRating > 0 || _filters.editedOnly;
    final from = [
      path, _sort, _filters, if (byRecord) library.records, //
      for (final f in folders) f.photos,
    ];
    final known = _shown;
    if (known != null && listEquals(known.from, from)) return known.photos;
    final photos = filteredPhotos(
        sortedPhotos([for (final f in folders) f.photos], library.records, _sort), library.records,
        path: path,
        search: _filters.search,
        minRating: _filters.minRating,
        editedOnly: _filters.editedOnly);
    _shown = _Shown(from, photos);
    return photos;
  }

  // ── Actions ───────────────────────────────────────────────────────────────────────────────

  Future<void> _addFolder({required bool negative}) async {
    final String? path;
    try {
      path = await chooseFolder();
    } catch (e) {
      library.showError(fileProblem(e));
      return;
    }
    if (path == null || !mounted) return;
    final id = library.addFolder(path, negative: negative);
    if (id == null) return;
    _go(
        side: _side == LibrarySide.folders
            ? null
            : (library.folderById(id)!.negative ? LibrarySide.negatives : LibrarySide.photos),
        open: (folderId: id, path: ''));
  }

  /// Shows a side of the library, or a pile of it.
  void _go({LibrarySide? side, _Pile? open}) => setState(() {
        _side = side ?? _side;
        _open = open;
        _allPiles = false;
        _selection = const LibrarySelection();
        _focusKey = null;
      });

  /// Out of the open pile: to the folder it is in, or back to the desk.
  void _back() {
    final open = _open;
    if (open == null) return;
    final slash = open.path.lastIndexOf('/');
    _go(
        open: open.path.isEmpty
            ? null
            : (folderId: open.folderId, path: slash < 0 ? '' : open.path.substring(0, slash)));
    // The keyboard is where it came from.
    _focusKey = pileKey(open.folderId, open.path);
  }

  void _press(List<LibraryPhoto> photos, String key, {required bool range, required bool toggle}) =>
      setState(() {
        // A click on one of several picked photos keeps them, so they can be opened.
        if (!(!range && !toggle && _selection.selected.contains(key) && _selection.selected.length > 1)) {
          _selection = nextSelection(photos, _selection, key, range: range, toggle: toggle);
        }
        _focusKey = key;
      });

  void _clear() {
    if (_selection.selected.isNotEmpty) setState(() => _selection = const LibrarySelection());
  }

  Future<void> _openPhotos(List<LibraryPhoto> list) async {
    if (list.isEmpty) return;
    // A roll is stepped through in its folder's order, whichever way the desk lies.
    await library.openPhotos(list,
        sort: _folderSort, handoff: _desk.currentState?.handoff(list.first.key));
  }

  /// What an export of `list` writes: its stills, where the engine exports photos that are not
  /// open.
  List<PhotoFile> _exportable(List<LibraryPhoto> list) {
    final files = [
      for (final p in list) PhotoFile(p.name, path: p.file, negative: p.negative),
    ];
    return widget.editor.exporter.filesCount(files) == 0 ? const [] : files;
  }

  /// Export…: the picked photos as they would open, each with its own edit, without opening
  /// them.
  void _export(List<LibraryPhoto> list) {
    final files = _exportable(list);
    if (files.isNotEmpty) showExportDialog(context, widget.editor, files: files);
  }

  /// Paste Settings onto the picked photos. One that is not open has no Undo to take it back
  /// with, so edits it would replace are asked about.
  void _paste(List<LibraryPhoto> list) {
    final open = {for (final doc in widget.editor.documents) doc.path};
    final stills = [for (final p in list) if (p.kind != 'video') p];
    final edited = [
      for (final p in stills)
        if (!open.contains(p.file) && library.records[p.key]?['edit'] == true) p,
    ];
    if (edited.isEmpty) {
      library.pasteSettings(stills);
      return;
    }
    final one = edited.length == 1;
    showConfirmDialog(
      context,
      title: 'Paste settings onto ${stills.length == 1 ? '“${stills.single.name}”' : '${stills.length} photos'}?',
      body: '${one ? '“${edited.single.name}” has' : '${edited.length} of them have'} edits already. '
          'The settings pasted replace theirs, and this can’t be undone.',
      action: 'Paste',
      onConfirm: () => library.pasteSettings(stills),
    );
  }

  Future<void> _rename(LibraryPhoto photo, String name) async {
    final renamed = await library.renamePhoto(photo, name);
    if (renamed == null || !mounted) return;
    String swap(String? key) => key == photo.key ? renamed : key!;
    setState(() {
      _selection = LibrarySelection(
          {for (final k in _selection.selected) swap(k)},
          _selection.anchor == null ? null : swap(_selection.anchor));
      if (_focusKey != null) _focusKey = swap(_focusKey);
    });
  }

  void _confirmTrash(List<LibraryPhoto> list) {
    if (list.isEmpty) return;
    showConfirmDialog(
      context,
      title: list.length == 1
          ? 'Move “${list.single.name}” to the Trash?'
          : 'Move ${list.length} photos to the Trash?',
      action: 'Move to Trash',
      onConfirm: () async {
        final removed = await library.trashPhotos(list);
        if (!mounted || removed.isEmpty) return;
        setState(() => _selection = LibrarySelection(
            {for (final k in _selection.selected) if (!removed.contains(k)) k},
            removed.contains(_selection.anchor) ? null : _selection.anchor));
      },
    );
  }

  void _confirmRemove(LibraryFolder folder) => showConfirmDialog(
        context,
        title: 'Remove “${folder.name}”?',
        body: 'Fotufilm forgets this folder with its ratings and saved edits. '
            'The files themselves are not changed.',
        action: 'Remove',
        onConfirm: () => library.removeFolder(folder.id),
      );

  void _confirmResetEdits(LibraryFolder folder, String path) {
    final name = path.isEmpty ? folder.name : path.split('/').last;
    showResetDirectoryEditsDialog(
      context,
      name: name,
      onConfirm: () => library.resetDirectoryEdits(folder.id, path: path),
    );
  }

  /// What can be done to a folder; its subfolders are read, marked and removed with it.
  List<MenuItem> _folderMenu(LibraryFolder folder, String path) => [
        if (path.isEmpty) ...[
          MenuItem(label: 'Rescan', onSelected: () => library.scan(folder)),
          MenuItem(
            label: folder.negative ? 'Open as Photos' : 'Open as Negatives',
            onSelected: () {
              library.markNegative(folder.id, !folder.negative);
              // The switch follows an open folder to its new side.
              if (_open?.folderId == folder.id && _side != LibrarySide.folders) {
                setState(() =>
                    _side = folder.negative ? LibrarySide.negatives : LibrarySide.photos);
              }
            },
          ),
          const MenuItem.divider(),
        ],
        MenuItem(label: 'Reset All Edits…', onSelected: () => _confirmResetEdits(folder, path)),
        if (path.isEmpty) ...[
          const MenuItem.divider(),
          MenuItem(label: 'Remove from Library…', onSelected: () => _confirmRemove(folder)),
        ],
      ];

  void _pileMenu(DeskPile pile, Offset position) {
    final folder = library.folderById(pile.folderId);
    if (folder == null) return;
    showMenuAt(context, position, width: 200, [
      MenuItem(
          label: 'Open', onSelected: () => _go(open: (folderId: pile.folderId, path: pile.path))),
      const MenuItem.divider(),
      ..._folderMenu(folder, pile.path),
    ]);
  }

  void _menu(List<LibraryPhoto> photos, String key, Offset position) {
    setState(() => _focusKey = key);
    final targets = menuTargets(photos, _selection.selected, key);
    final single = targets.length == 1;
    final stills = targets.where((p) => p.kind != 'video').length;
    showMenuAt(context, position, width: 200, [
      MenuItem(
          label: single ? 'Open' : 'Open ${targets.length} Photos',
          onSelected: () => _openPhotos(targets)),
      if (_exportable(targets).isNotEmpty)
        MenuItem(
            label: single ? 'Export…' : 'Export ${targets.length} Photos…',
            onSelected: () => _export(targets)),
      MenuItem(
          label: pasteTitle(stills),
          onSelected: widget.editor.presets.copied == null || stills == 0
              ? null
              : () => _paste(targets)),
      if (HostWindow.showsFiles) ...[
        MenuItem(label: HostWindow.revealLabel, onSelected: () => library.reveal(targets)),
        const MenuItem.divider(),
      ],
      MenuItem(
        label: _selection.selected.contains(key) ? 'Deselect' : 'Select',
        onSelected: () =>
            setState(() => _selection = nextSelection(photos, _selection, key, toggle: true)),
      ),
      if (HostWindow.showsFiles) ...[
        const MenuItem.divider(),
        if (single)
          MenuItem(
            label: 'Rename…',
            onSelected: () => showRenameDialog(context, targets.single.name, (name) => _rename(targets.single, name)),
          ),
        MenuItem(label: 'Move to Trash…', onSelected: () => _confirmTrash(targets)),
      ],
    ]);
  }

  // ── Keyboard ──────────────────────────────────────────────────────────────────────────────

  KeyEventResult _key(List<LibraryPhoto> photos, List<DeskPile> piles, KeyEvent event) {
    final desk = _desk.currentState;
    if (event is KeyUpEvent || desk == null) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final command = keys.isMetaPressed || keys.isControlPressed;
    final key = event.logicalKey;
    final selected = [for (final p in photos) if (_selection.selected.contains(p.key)) p];
    if (command && key == LogicalKeyboardKey.arrowUp && _open != null) {
      _back();
      return KeyEventResult.handled;
    }
    final next = switch (key) {
      LogicalKeyboardKey.arrowLeft => () => desk.stepped(along: -1),
      LogicalKeyboardKey.arrowRight => () => desk.stepped(along: 1),
      LogicalKeyboardKey.arrowUp => () => desk.stepped(down: -1),
      LogicalKeyboardKey.arrowDown => () => desk.stepped(down: 1),
      LogicalKeyboardKey.pageUp => () => desk.stepped(down: -1, page: true),
      LogicalKeyboardKey.pageDown => () => desk.stepped(down: 1, page: true),
      LogicalKeyboardKey.home => () => photos.firstOrNull?.key ?? piles.firstOrNull?.key,
      LogicalKeyboardKey.end => () => photos.lastOrNull?.key ?? piles.lastOrNull?.key,
      _ => null,
    };
    if (next != null) {
      final to = next();
      if (to != null) {
        setState(() {
          _focusKey = to;
          // A pile is reached by the keys, but only photos are picked.
          _selection = to.startsWith('pile:')
              ? const LibrarySelection()
              : nextSelection(photos, _selection, to, range: keys.isShiftPressed);
        });
      }
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyA) {
      setState(() => _selection = LibrarySelection({for (final p in photos) p.key}, _focusKey));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      final pile = piles.where((p) => p.key == _focusKey).firstOrNull;
      if (pile != null) {
        _go(open: (folderId: pile.folderId, path: pile.path));
      } else {
        _openPhotos(selected);
      }
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.backspace && HostWindow.showsFiles) {
      _confirmTrash(selected);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add ||
        key == LogicalKeyboardKey.numpadAdd) {
      desk.step(larger: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.minus || key == LogicalKeyboardKey.numpadSubtract) {
      desk.step(larger: false);
      return KeyEventResult.handled;
    }
    final digit = event.character == null ? null : int.tryParse(event.character!);
    if (!command && digit != null && digit <= 5 && _selection.selected.isNotEmpty) {
      library.rate(_selection.selected, digit);
      return KeyEventResult.handled;
    }
    if (!command && key == LogicalKeyboardKey.keyL) {
      library.setOpen(false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_selection.selected.isNotEmpty) {
        _clear();
      } else if (_open != null) {
        _back();
      } else {
        library.setOpen(false);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // ── Layout ────────────────────────────────────────────────────────────────────────────────

  /// The library as it was last built open.
  Widget? _held;

  @override
  Widget build(BuildContext context) {
    final open = library.open;
    if (!_mounted) return const SizedBox.shrink();
    // Closed, it is kept as it was: the window around it is built again at every step of a
    // slider, which a desk out of sight would hold up.
    final content = open ? _held = _content(context) : _held ??= _content(context);
    return IgnorePointer(
      ignoring: !open,
      child: ExcludeFocus(
        excluding: !open,
        child: SpringOpacity(
          opacity: open ? 1 : 0,
          from: 0,
          spring: Springs.smooth,
          child: TickerMode(enabled: open, child: content),
        ),
      ),
    );
  }

  /// The room at the side for the piles beside the open one, and how wide each is.
  static const _asideWidth = 178.0, _asidePile = 118.0;

  Widget _content(BuildContext context) {
    final colors = DeskColors.of(context);
    // A folder or subfolder that disappears, removed or emptied on a rescan, leaves its parent
    // on show.
    var folder = _open == null ? null : library.folderById(_open!.folderId);
    if (_open != null && folder == null) {
      _open = null;
    } else if (folder != null && !_treeOf(folder).nodes.containsKey(_open!.path)) {
      _open = (folderId: folder.id, path: '');
    }
    final open = _open, path = open?.path ?? '';
    final filtered = _filters.search.isNotEmpty || _filters.minRating > 0 || _filters.editedOnly;
    // The folders' own page lays out nothing but piles, unless something is looked for in them.
    final onlyPiles = open == null && _side == LibrarySide.folders && !filtered;
    final folders = folder != null
        ? [folder]
        : [
            for (final f in library.folders)
              if (_side == LibrarySide.folders || f.negative == (_side == LibrarySide.negatives)) f,
          ];
    final photos = onlyPiles ? const <LibraryPhoto>[] : _photosOf(folders, path);
    // What is looked for is a photo: the piles make room for what was found.
    final piles = filtered
        ? const <DeskPile>[]
        : _kept('desk', folder != null ? _pilesIn(folder, path) : _folderPiles(_side));
    final key = open == null ? null : pileKey(open.folderId, open.path);
    final parent = path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';
    final aside = folder == null
        ? const <DeskPile>[]
        : _kept('aside', [
            for (final p in path.isEmpty ? _folderPiles(_side) : _pilesIn(folder, parent))
              if (p.key != key) p,
          ]);
    final selected = [for (final p in photos) if (_selection.selected.contains(p.key)) p];
    final scanning = folders.any((f) => f.status == 'scanning');
    final total = folders.fold<int>(0, (sum, f) => sum + f.photos.length);

    void openPile(DeskPile pile) => _go(open: (folderId: pile.folderId, path: pile.path));

    return ColoredBox(
      color: colors.surface,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        LibraryBar(
          side: _side,
          onSide: (side) => _go(side: side),
          onBack: open == null ? null : _back,
          filters: _filters,
          onFilters: (f) => setState(() => _filters = f),
          sort: _sort,
          onSort: (sort) =>
              setState(() => open == null ? _deskSort = sort : _folderSort = sort),
          size: _size,
          onStep: photos.isEmpty
              ? null
              : ({required larger}) => _desk.currentState?.step(larger: larger),
          pile: folder == null ? null : _folderMenu(folder, path),
          onAdd: _addFolder,
        ),
        if (library.error != null) _Notice(text: library.error!, onDismiss: library.dismissError),
        Expanded(
          child: LayoutBuilder(builder: (context, constraints) {
            final beside = aside.isNotEmpty && constraints.maxWidth >= 900;
            return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Expanded(
                child: Stack(children: [
                  Positioned.fill(
                    child: DeskView(
                      key: _desk,
                      library: library,
                      place: key ?? _side.name,
                      title: folder == null ? null : (path.isEmpty ? folder.name : path.split('/').last),
                      detail: folder == null || photos.isEmpty
                          ? null
                          : '${photoCount(photos.length)} · ${deskDates(photos)}',
                      piles: piles,
                      allPiles: onlyPiles || _allPiles,
                      onAllPiles: () => setState(() => _allPiles = !_allPiles),
                      pileWidth: onlyPiles ? DeskSize.medium.pile : null,
                      photos: photos,
                      sort: _sort,
                      size: _size,
                      onSize: (size) {
                        setState(() => _size = size);
                        widget.editor.settings.set(_tileSizeKey, size.points);
                      },
                      selected: _selection.selected,
                      focusKey: _focusKey,
                      focusNode: _keys,
                      onPress: (key, {required range, required toggle}) =>
                          _press(photos, key, range: range, toggle: toggle),
                      onOpen: (key) => _openPhotos([for (final p in photos) if (p.key == key) p]),
                      onClear: _clear,
                      onMenu: (key, position) => _menu(photos, key, position),
                      onPile: openPile,
                      onPileMenu: _pileMenu,
                      onKey: (event) => _key(photos, piles, event),
                      // Clear of the bar at its foot.
                      bottom: 84,
                      empty: photos.isNotEmpty || piles.isNotEmpty || scanning
                          ? null
                          : _Empty(
                              problem: folder?.error,
                              side: _side,
                              folders: folders.isNotEmpty,
                              filtered: filtered && total > 0,
                              onAdd: () => _addFolder(negative: _side == LibrarySide.negatives),
                              onClear: () => setState(() => _filters = noFilters),
                            ),
                    ),
                  ),
                  Positioned(
                    left: 12,
                    right: 12,
                    bottom: 16,
                    child: SpringPresence(
                      arriving: Springs.smooth,
                      builder: (context, shown, child) => FadeTransition(
                        opacity: shown.drive(springUnit),
                        child: AnimatedBuilder(
                          animation: shown,
                          builder: (context, child) => Transform.translate(
                              offset: Offset(0, 24 * (1 - shown.value)), child: child),
                          child: child,
                        ),
                      ),
                      child: selected.isEmpty ? null : _pickedBar(selected),
                    ),
                  ),
                ]),
              ),
              if (beside)
                Container(
                  width: _asideWidth,
                  decoration: BoxDecoration(
                      border: Border(left: BorderSide(color: colors.line))),
                  child: DeskView(
                    library: library,
                    place: 'aside',
                    piles: aside,
                    allPiles: true,
                    pileWidth: _asidePile,
                    onPile: openPile,
                    onPileMenu: _pileMenu,
                  ),
                ),
            ]);
          }),
        ),
      ]),
    );
  }

  Widget _pickedBar(List<LibraryPhoto> selected) {
    final ratings = {for (final p in selected) ratingOf(library.records, p.key)};
    final single = selected.length == 1;
    return PickedBar(
      title: single ? selected.single.name : '${formatCount(selected.length)} selected',
      count: selected.length,
      rating: ratings.length == 1 ? ratings.single : 0,
      onRate: (stars) => library.rate(_selection.selected, stars),
      actions: [
        (
          icon: 'pasteSettings',
          label: 'Paste Settings',
          onPressed: widget.editor.presets.copied == null || selected.every((p) => p.kind == 'video')
              ? null
              : () => _paste(selected),
        ),
        (
          icon: 'export',
          label: 'Export…',
          onPressed: _exportable(selected).isEmpty ? null : () => _export(selected),
        ),
        if (HostWindow.showsFiles) ...[
          (icon: 'folder', label: HostWindow.revealLabel, onPressed: () => library.reveal(selected)),
          (icon: 'delete', label: 'Move to Trash…', onPressed: () => _confirmTrash(selected)),
        ],
      ],
      onOpen: () => _openPhotos(selected),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({
    required this.problem,
    required this.side,
    required this.folders,
    required this.filtered,
    required this.onAdd,
    required this.onClear,
  });

  /// Why the open folder could not be read.
  final String? problem;
  final LibrarySide side;
  final bool folders, filtered;
  final VoidCallback onAdd, onClear;

  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context);
    final text = editorText(context, size: TextSizes.section, color: colors.faint);
    final negatives = side == LibrarySide.negatives;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (problem case final problem?)
            Text(problem, style: text)
          else if (filtered) ...[
            Text('No photos match.', style: text),
            const SizedBox(height: 12),
            Row(mainAxisSize: MainAxisSize.min, children: [PillButton('Clear Filters', onPressed: onClear)]),
          ] else if (folders)
            Text('No photos in this folder.', style: text)
          else ...[
            AppIcon(negatives ? 'negatives' : 'library', size: 36, color: colors.faint),
            const SizedBox(height: 12),
            Text(
                negatives
                    ? 'Add a folder of scanned negatives to see them as prints.'
                    : 'Add a folder to browse, rate and open its photos.',
                style: text),
            const SizedBox(height: 12),
            Row(mainAxisSize: MainAxisSize.min, children: [
              PillButton(negatives ? 'Add Negatives Folder' : 'Add Folder', variant: ButtonVariant.accent, onPressed: onAdd),
            ]),
          ],
        ]),
      ),
    );
  }
}

/// A problem with the library, over the desk until dismissed (`.library-notice`).
class _Notice extends StatelessWidget {
  const _Notice({required this.text, required this.onDismiss});
  final String text;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final dark = Palette.of(context).dark;
    final ink = dark ? const Color(0xFFF0C6B9) : const Color(0xFF7A3520);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF402D2A) : const Color(0xFFFFF4EF),
        border: Border.all(color: dark ? const Color(0xFF765045) : const Color(0xFFEFC2B3)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(children: [
        Expanded(child: Text(text, style: editorText(context, color: ink))),
        const SizedBox(width: 12),
        GestureDetector(
          onTap: onDismiss,
          child: Text('Dismiss',
              style: editorText(context, color: ink).copyWith(decoration: TextDecoration.underline)),
        ),
      ]),
    );
  }
}
