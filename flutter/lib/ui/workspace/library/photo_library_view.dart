// The photo library over the editor's panels: a desk with the photographs laid out on it as prints
// (desk_view.dart), in rows by month. At its left the photos, the scanned negatives and the
// library's folders are chosen between; at its right is what the photo clicked says of itself. The
// desk's filters, size, selection and keyboard focus are kept here; what lies on it, the folders,
// photos, ratings and flags are the model's (PhotoLibrary).
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/host_window.dart';
import '../../../model/desk.dart';
import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../../model/presets.dart' show pasteTitle;
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import '../export_dialog.dart';
import 'desk_view.dart';
import 'library_bar.dart';
import 'library_dialogs.dart';
import 'library_folders.dart';
import 'library_settings.dart';
import 'photo_info_panel.dart';

class PhotoLibraryView extends StatefulWidget {
  const PhotoLibraryView({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<PhotoLibraryView> createState() => _PhotoLibraryViewState();
}

/// What lies on the desk, and what it was gathered from.
class _Shown {
  _Shown(this.from, this.photos);
  final List<Object?> from;
  final List<LibraryPhoto> photos;
}

class _PhotoLibraryViewState extends State<PhotoLibraryView> {
  /// The height a row of prints aims for (DeskSize).
  static const _tileSizeKey = 'library.tileSize', _sidebarKey = 'library.sidebar';

  PhotoLibrary get library => widget.editor.library;

  /// What is on the desk: the photos, the negatives, or a folder.
  LibraryScope get _scope => library.scope;
  bool get _inFolder => _scope != allPhotos && _scope != allNegatives;
  LibraryFilters _filters = const LibraryFilters();

  /// The desk's prints lie by date, and a folder's in the order they were taken in.
  String _deskSort = 'newest', _folderSort = 'name';
  String get _sort => _inFolder ? _folderSort : _deskSort;

  late DeskSize _size =
      DeskSize.nearest(widget.editor.settings.get<num>(_tileSizeKey) ?? DeskSize.medium.points);

  /// Whether the folders show at the side, where the window has room for them beside the desk, and
  /// where it does not and they lie over it.
  late bool _sidebar = widget.editor.settings.get<bool>(_sidebarKey) ?? true;
  bool _drawer = false;

  /// Whether the picked photos' information shows.
  bool _informs = false;
  Timer? _informing;
  LibrarySelection _selection = const LibrarySelection();
  String? _focusKey;
  final _keys = FocusNode(debugLabel: 'library desk');
  final _desk = GlobalKey<DeskViewState>();

  /// Mounted once first shown, then kept so its place and selection last.
  bool _mounted = false;

  _Shown? _shown;

  @override
  void initState() {
    super.initState();
    library.addListener(_changed);
    library.captures.addListener(_read);
  }

  @override
  void dispose() {
    library.removeListener(_changed);
    library.captures.removeListener(_read);
    _informing?.cancel();
    _keys.dispose();
    super.dispose();
  }

  bool _wasOpen = false;
  late LibraryScope _lay = _scope;

  void _changed() {
    if (library.open && !_mounted) _mounted = true;
    // Another place or folder starts with nothing picked.
    if (_lay != _scope) {
      _lay = _scope;
      _informs = false;
      _selection = const LibrarySelection();
      _focusKey = null;
    }
    setState(() {});
    // Shown, the desk takes the keyboard.
    if (library.open && !_wasOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _keys.requestFocus());
    }
    _wasOpen = library.open;
  }

  /// More is known of how the photos were taken.
  void _read() {
    if (_filters.captures.isNotEmpty) setState(() => _shown = null);
  }

  // ── What is on the desk ───────────────────────────────────────────────────────────────────

  /// The photos of `folders` below `path`, sorted and filtered.
  List<LibraryPhoto> _photosOf(List<LibraryFolder> folders, String path) {
    // The records matter to what is shown only where they sort or filter it.
    final byRecord = _sort == 'rating' || _filters.byRecord;
    final from = [
      path, _sort, _filters, if (byRecord) library.records, //
      for (final f in folders) f.photos,
    ];
    final known = _shown;
    if (known != null && listEquals(known.from, from)) return known.photos;
    if (_filters.captures.isNotEmpty) library.captures.want(_among(folders, path));
    final photos = _chosen(
        sortedPhotos([for (final f in folders) f.photos], library.records, _sort), _filters, path);
    _shown = _Shown(from, photos);
    return photos;
  }

  List<LibraryPhoto> _chosen(List<LibraryPhoto> photos, LibraryFilters filters, [String path = '']) =>
      filteredPhotos(photos, library.records,
          path: path, filters: filters, taken: library.captures.chosen);

  /// The photos the filters choose among.
  List<LibraryPhoto> _among(List<LibraryFolder> folders, String path) =>
      filteredPhotos([for (final f in folders) ...f.photos], const {}, path: path);

  // ── Actions ───────────────────────────────────────────────────────────────────────────────

  Future<void> _addFolder({required bool negative}) async {
    final id = await chooseLibraryFolder(library, negative: negative);
    if (id != null && mounted) _go((folderId: id, path: ''));
  }

  List<MenuItem> _imports() => libraryImports(widget.editor, (scope) {
        if (mounted) _go(scope);
      });

  /// Lays a place's or a folder's photos on the desk.
  void _go(LibraryScope scope) {
    setState(() => _drawer = false);
    if (scope != _scope) library.show(scope);
    _keys.requestFocus();
  }

  /// Out of a folder: to the one it is in, or to all that is of its kind.
  void _up() {
    final (:folderId, :path) = _scope;
    if (path.isEmpty) return _go(library.folderById(folderId)?.negative == true ? allNegatives : allPhotos);
    _go((folderId: folderId, path: path.substring(0, math.max(0, path.lastIndexOf('/')))));
  }

  /// Shows a clicked photo's information. The desk makes room for it, so that waits until the
  /// click is known not to open the photo.
  void _inform() {
    if (_informs) return;
    _informing?.cancel();
    _informing = Timer(kDoubleTapTimeout, () {
      if (mounted && library.open && _selection.selected.isNotEmpty) setState(() => _informs = true);
    });
  }

  void _press(List<LibraryPhoto> photos, String key, {required bool range, required bool toggle}) =>
      setState(() {
        // A click on one of several picked photos keeps them, so they can be opened.
        if (!(!range && !toggle && _selection.selected.contains(key) && _selection.selected.length > 1)) {
          _pick(nextSelection(photos, _selection, key, range: range, toggle: toggle));
        }
        _focusKey = key;
        if (!range && !toggle) _inform();
      });

  void _pick(LibrarySelection selection) {
    _selection = selection;
    if (selection.selected.isEmpty) _informs = false;
  }

  void _clear() {
    if (_selection.selected.isNotEmpty) setState(() => _pick(const LibrarySelection()));
  }

  Future<void> _openPhotos(List<LibraryPhoto> list) async {
    if (list.isEmpty) return;
    _informing?.cancel();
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

  void _copy(LibraryPhoto photo) => copyLibrarySettings(context, widget.editor, photo);

  void _paste(List<LibraryPhoto> list) => pasteLibrarySettings(context, widget.editor, list);

  /// Keeps what the menu bar's commands act on to what is picked, once the desk is built.
  void _tellPicked(List<LibraryPhoto> selected) {
    if (listEquals(library.picked.value, selected)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) library.picked.value = selected;
    });
  }

  /// Rates or flags `targets`. Where the filters leave none of the picked photos then, the next of
  /// `photos` is picked, so a folder can be gone through with the keys.
  void _mark(List<LibraryPhoto> photos, List<LibraryPhoto> targets,
      void Function(Iterable<String> keys) mark) {
    if (targets.isEmpty) return;
    mark([for (final p in targets) p.key]);
    final left = {for (final p in _chosen(photos, _filters)) p.key};
    final focus = nextLeft(photos, left, _focusKey ?? targets.last.key);
    final gone = _selection.selected.isNotEmpty && !_selection.selected.any(left.contains);
    if (focus == _focusKey && !gone) return;
    setState(() {
      _focusKey = focus;
      if (gone) _pick(focus == null ? const LibrarySelection() : LibrarySelection({focus}, focus));
    });
  }

  void _flag(List<LibraryPhoto> photos, List<LibraryPhoto> targets, PhotoFlag flag) =>
      _mark(photos, targets, (keys) => library.flag(keys, flag));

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
        setState(() => _pick(LibrarySelection(
            {for (final k in _selection.selected) if (!removed.contains(k)) k},
            removed.contains(_selection.anchor) ? null : _selection.anchor)));
      },
    );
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
      if (single)
        MenuItem(
            label: 'Copy Settings…',
            onSelected: stills == 0 ? null : () => _copy(targets.single)),
      MenuItem(
          label: pasteTitle(stills),
          onSelected: widget.editor.presets.copied == null || stills == 0
              ? null
              : () => _paste(targets)),
      flagMenu({for (final p in targets) flagOf(library.records, p.key)},
          (flag) => _flag(photos, targets, flag), keys: true),
      if (HostWindow.showsFiles) ...[
        MenuItem(label: HostWindow.revealLabel, onSelected: () => library.reveal(targets)),
        const MenuItem.divider(),
      ],
      MenuItem(
        label: _selection.selected.contains(key) ? 'Deselect' : 'Select',
        onSelected: () =>
            setState(() => _pick(nextSelection(photos, _selection, key, toggle: true))),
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

  KeyEventResult _key(List<LibraryPhoto> photos, KeyEvent event) {
    final desk = _desk.currentState;
    if (event is KeyUpEvent || desk == null) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final command = keys.isMetaPressed || keys.isControlPressed;
    final key = event.logicalKey;
    final selected = [for (final p in photos) if (_selection.selected.contains(p.key)) p];
    if (command && key == LogicalKeyboardKey.arrowUp && _inFolder) {
      _up();
      return KeyEventResult.handled;
    }
    final next = switch (key) {
      LogicalKeyboardKey.arrowLeft => () => desk.stepped(along: -1),
      LogicalKeyboardKey.arrowRight => () => desk.stepped(along: 1),
      LogicalKeyboardKey.arrowUp => () => desk.stepped(down: -1),
      LogicalKeyboardKey.arrowDown => () => desk.stepped(down: 1),
      LogicalKeyboardKey.pageUp => () => desk.stepped(down: -1, page: true),
      LogicalKeyboardKey.pageDown => () => desk.stepped(down: 1, page: true),
      LogicalKeyboardKey.home => () => photos.firstOrNull?.key,
      LogicalKeyboardKey.end => () => photos.lastOrNull?.key,
      _ => null,
    };
    if (next != null) {
      final to = next();
      if (to != null) {
        setState(() {
          _focusKey = to;
          _selection = nextSelection(photos, _selection, to, range: keys.isShiftPressed);
        });
      }
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyA) {
      setState(() => _selection = LibrarySelection({for (final p in photos) p.key}, _focusKey));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      _openPhotos(selected);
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
    if (!command && digit != null && digit <= 5 && selected.isNotEmpty) {
      _mark(photos, selected, (keys) => library.rate(keys, digit));
      return KeyEventResult.handled;
    }
    final flag = switch (key) {
      LogicalKeyboardKey.keyP => PhotoFlag.flagged,
      LogicalKeyboardKey.keyX => PhotoFlag.rejected,
      LogicalKeyboardKey.keyU => PhotoFlag.unflagged,
      _ => null,
    };
    if (!command && !keys.isAltPressed && flag != null && selected.isNotEmpty) {
      // Held down, a key marks the one photo and not those after it.
      if (event is KeyDownEvent) _flag(photos, selected, flag);
      return KeyEventResult.handled;
    }
    if (!command && key == LogicalKeyboardKey.keyL) {
      library.setOpen(false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_selection.selected.isNotEmpty) {
        _clear();
      } else if (_drawer) {
        setState(() => _drawer = false);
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

  /// How wide the folders are, the narrowest window they lie beside the desk in, and the least
  /// desk a photo's information leaves beside it.
  static const _sidebarWidth = 250.0, _besideFrom = 740.0, _leastDesk = 440.0;

  Widget _content(BuildContext context) {
    final colors = DeskColors.of(context);
    // A folder or subfolder that disappears, removed or emptied on a rescan, leaves its parent
    // on show.
    final folder = _inFolder ? library.folderById(_scope.folderId) : null;
    if (_inFolder && folder == null) {
      library.scope = allPhotos;
    } else if (folder != null && !LibraryTree.of(folder.photos).nodes.containsKey(_scope.path)) {
      library.scope = (folderId: folder.id, path: '');
    }
    final path = _scope.path, negatives = folder?.negative ?? _scope == allNegatives;
    final folders = folder != null
        ? [folder]
        : library.foldersOf(_scope);
    final photos = _photosOf(folders, path);
    final selected = [for (final p in photos) if (_selection.selected.contains(p.key)) p];
    _tellPicked(selected);
    final scanning = folders.any((f) => f.status == 'scanning');
    final total = folders.fold<int>(0, (sum, f) => sum + f.photos.length);

    return ColoredBox(
      color: colors.surface,
      child: LayoutBuilder(builder: (context, constraints) {
        final width = constraints.maxWidth, roomy = width >= _besideFrom;
        final sidebar = roomy ? _sidebar : _drawer;
        final left = roomy && _sidebar ? _sidebarWidth : 0.0;
        final informs = _informs && selected.isNotEmpty;
        final beside = width - left - PhotoInfoPanel.width >= _leastDesk;
        final right = informs && beside ? PhotoInfoPanel.width : 0.0;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          LibraryBar(
            sidebar: sidebar,
            onSidebar: () => setState(() {
              if (!roomy) {
                _drawer = !_drawer;
              } else {
                widget.editor.settings.set(_sidebarKey, _sidebar = !_sidebar);
              }
            }),
            imports: _imports,
            filters: _filters,
            onFilters: (f) => setState(() => _filters = f),
            sort: _sort,
            onSort: (sort) => setState(() => _inFolder ? _folderSort = sort : _deskSort = sort),
            size: _size,
            photos: (filters) => _chosen(_among(folders, path), filters),
            captures: library.readsCaptures ? library.captures : null,
            onStep: photos.isEmpty
                ? null
                : ({required larger}) => _desk.currentState?.step(larger: larger),
          ),
          if (library.error != null) _Notice(text: library.error!, onDismiss: library.dismissError),
          Expanded(
            child: ClipRect(
              child: Stack(children: [
                // The desk's edges move with the sidebars'.
                SpringBuilder(
                  value: left,
                  within: .25,
                  builder: (context, left, desk) => SpringBuilder(
                    value: right,
                    within: .25,
                    builder: (context, right, desk) =>
                        Positioned(left: left, right: right, top: 0, bottom: 0, child: desk!),
                    child: desk,
                  ),
                  child: DeskView(
                    key: _desk,
                    library: library,
                    place: '${_scope.folderId}/$path',
                    width: width - left - right,
                    sides: (left, right),
                    title: folder == null ? null : (path.isEmpty ? folder.name : path.split('/').last),
                    detail: folder == null || photos.isEmpty
                        ? null
                        : '${photoCount(photos.length)} · ${deskDates(photos)}',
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
                    onKey: (event) => _key(photos, event),
                    // Clear of the bar at its foot.
                    bottom: 84,
                    empty: photos.isNotEmpty || scanning
                        ? null
                        : _Empty(
                            problem: folder?.error,
                            negatives: negatives,
                            folders: folders.isNotEmpty,
                            filtered: _filters.any && total > 0,
                            reading: _filters.captures.isNotEmpty &&
                                _among(folders, path).any((p) => library.captures.of(p) == null),
                            onAdd: () => _addFolder(negative: negatives),
                            onClear: () => setState(() => _filters = const LibraryFilters()),
                          ),
                  ),
                ),
                // The picked photos' bar keeps to the desk that is left.
                SpringBuilder(
                  value: left,
                  within: .25,
                  builder: (context, left, bar) => SpringBuilder(
                    value: right,
                    within: .25,
                    builder: (context, right, bar) =>
                        Positioned(left: left + 12, right: right + 12, bottom: 16, child: bar!),
                    child: bar,
                  ),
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
                    child: selected.isEmpty ? null : _pickedBar(photos, selected),
                  ),
                ),
                if (!roomy && _drawer)
                  Positioned.fill(
                    child: GestureDetector(
                        behavior: HitTestBehavior.opaque, onTap: () => setState(() => _drawer = false)),
                  ),
                _side(left: true, width: _sidebarWidth, child: sidebar ? LibraryFolders(library: library, scope: _scope, onSelect: _go, imports: _imports) : null),
                _side(
                  left: false,
                  width: PhotoInfoPanel.width,
                  // Over the desk, it leaves the bar at its foot clear.
                  bottom: beside ? 0 : 86,
                  child: !informs
                      ? null
                      : PhotoInfoPanel(
                          library: library,
                          photos: selected,
                          onClose: () => setState(() => _informs = false),
                        ),
                ),
              ]),
            ),
          ),
        ]);
      }),
    );
  }

  /// Something at a side of the desk, which slides in from beyond it.
  Widget _side(
          {required bool left, required double width, double bottom = 0, required Widget? child}) =>
      Positioned(
        left: left ? 0 : null,
        right: left ? null : 0,
        top: 0,
        bottom: bottom,
        width: width,
        child: SpringPresence(
          arriving: Springs.smooth,
          builder: (context, shown, child) => AnimatedBuilder(
            animation: shown,
            builder: (context, child) => Transform.translate(
                offset: Offset((left ? -width : width) * (1 - shown.value), 0), child: child),
            child: child,
          ),
          child: child,
        ),
      );

  Widget _pickedBar(List<LibraryPhoto> photos, List<LibraryPhoto> selected) {
    final ratings = {for (final p in selected) ratingOf(library.records, p.key)};
    final flags = {for (final p in selected) flagOf(library.records, p.key)};
    final single = selected.length == 1;
    return PickedBar(
      title: single ? selected.single.name : '${formatCount(selected.length)} selected',
      count: selected.length,
      rating: ratings.length == 1 ? ratings.single : 0,
      onRate: (stars) => _mark(photos, selected, (keys) => library.rate(keys, stars)),
      flag: flags.length == 1 ? flags.single : PhotoFlag.unflagged,
      onFlag: (flag) => _flag(photos, selected, flag),
      actions: [
        (
          icon: 'copySettings',
          label: 'Copy Settings…',
          onPressed: !single || selected.single.kind == 'video' ? null : () => _copy(selected.single),
        ),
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
    required this.negatives,
    required this.folders,
    required this.filtered,
    required this.reading,
    required this.onAdd,
    required this.onClear,
  });

  /// Why the open folder could not be read.
  final String? problem;
  final bool negatives, folders, filtered;

  /// How the photos were taken is still being read.
  final bool reading;
  final VoidCallback onAdd, onClear;

  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context);
    final text = editorText(context, size: TextSizes.section, color: colors.faint);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (problem case final problem?)
            Text(problem, style: text)
          else if (filtered) ...[
            Text(reading ? 'Reading how the photos were taken…' : 'No photos match.', style: text),
            const SizedBox(height: 12),
            Row(mainAxisSize: MainAxisSize.min, children: [PillButton('Clear Filters', onPressed: onClear)]),
          ] else if (folders)
            Text('No photos in this folder.', style: text)
          else ...[
            AppIcon(negatives ? 'negatives' : 'library', size: 36, color: colors.faint),
            const SizedBox(height: 12),
            Text(
                negatives
                    ? 'Import a folder of scanned negatives to see them as prints.'
                    : 'Import a folder to browse, rate and open its photos.',
                style: text),
            const SizedBox(height: 12),
            Row(mainAxisSize: MainAxisSize.min, children: [
              PillButton(negatives ? 'Import Negatives Folder' : 'Import Photo Folder', variant: ButtonVariant.accent, onPressed: onAdd),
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
