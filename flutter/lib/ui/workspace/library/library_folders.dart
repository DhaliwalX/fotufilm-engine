// The library's folders at the left of its desk, and of the editor beside a scanned negative: the
// photos and the negatives, then each folder with its newest print, its count or its state, and its
// subfolders under a disclosure. A folder's menu rescans it, opens it as negatives or photos,
// resets all edits in it, or removes it from the library.
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../model/desk.dart' show formatCount;
import '../../../model/editor.dart';
import '../../../model/library_files.dart';
import '../../../model/library_model.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import 'desk_pictures.dart';
import 'desk_print.dart';
import 'library_dialogs.dart';

/// What the folders are drawn with, on the desk or in the editor's own panel.
class FolderColors {
  FolderColors.desk(DeskColors colors)
      : side = colors.side,
        ink = colors.ink,
        faint = colors.faint,
        chosen = colors.chosen,
        hover = colors.hover;
  FolderColors.panel(Palette palette)
      : side = palette.panel,
        ink = palette.text,
        faint = palette.muted,
        chosen = palette.selected,
        hover = palette.dark ? const Color(0x0AFFFFFF) : const Color(0x0A000000);
  final Color side, ink, faint, chosen, hover;
}

/// Asks for a folder to add to the library, and answers its id there.
Future<String?> chooseLibraryFolder(PhotoLibrary library, {required bool negative}) async {
  try {
    final path = await chooseFolder();
    return path == null ? null : library.addFolder(path, negative: negative);
  } catch (e) {
    library.showError(fileProblem(e));
    return null;
  }
}

/// What can be imported from the library: a folder of photos or of scanned negatives, which is
/// then shown by `onAdded`, and scans, which open in the editor.
List<MenuItem> libraryImports(EditorModel editor, ValueChanged<LibraryScope> onAdded) {
  Future<void> add({required bool negative}) async {
    final id = await chooseLibraryFolder(editor.library, negative: negative);
    if (id != null) onAdded((folderId: id, path: ''));
  }

  final scans = editor.negatives;
  return [
    MenuItem(label: 'Photo Folder…', onSelected: () => add(negative: false)),
    MenuItem(label: 'Negatives Folder…', onSelected: () => add(negative: true)),
    const MenuItem.divider(),
    MenuItem(label: 'Negative Files…', onSelected: scans.canImport ? scans.chooseNegatives : null),
  ];
}

class LibraryFolders extends StatefulWidget {
  const LibraryFolders({
    super.key,
    required this.library,
    required this.scope,
    required this.onSelect,
    required this.imports,
    this.inEditor = false,
  });

  final PhotoLibrary library;

  /// The menu of what can be imported.
  final List<MenuItem> Function() imports;

  /// The place or the folder that reads as chosen, none with an empty id.
  final LibraryScope scope;
  final ValueChanged<LibraryScope> onSelect;

  /// Whether they are one of the editor's panels, and not at the side of the desk.
  final bool inEditor;

  @override
  State<LibraryFolders> createState() => _LibraryFoldersState();
}

class _LibraryFoldersState extends State<LibraryFolders> {
  final _expanded = <String>{};
  final _scroll = ScrollController();

  /// The folders' newest prints.
  late final _covers = DeskPictures(library, beside: widget.inEditor);

  PhotoLibrary get library => widget.library;

  static String _node(String folderId, String path) => '$folderId/$path';

  void _expandScope(LibraryScope scope) {
    if (scope == allPhotos || scope == allNegatives || scope.folderId.isEmpty) return;
    _expanded.add(_node(scope.folderId, ''));
    if (scope.path.isEmpty) return;
    final parts = scope.path.split('/');
    var current = '';
    for (final part in parts) {
      current = current.isEmpty ? part : '$current/$part';
      _expanded.add(_node(scope.folderId, current));
    }
  }

  @override
  void initState() {
    super.initState();
    _expandScope(widget.scope);
  }

  @override
  void didUpdateWidget(LibraryFolders old) {
    super.didUpdateWidget(old);
    // The chosen folder opens to show what is inside it.
    if (old.scope != widget.scope) _expandScope(widget.scope);
  }

  @override
  void dispose() {
    _covers.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _toggle(String id) => setState(() => _expanded.contains(id) ? _expanded.remove(id) : _expanded.add(id));

  void _remove(LibraryFolder folder) => showConfirmDialog(
        context,
        title: 'Remove “${folder.name}”?',
        body: 'Fotufilm forgets this folder with its ratings, flags and saved edits. '
            'The files themselves are not changed.',
        action: 'Remove',
        onConfirm: () => library.removeFolder(folder.id),
      );

  void _resetEdits(LibraryFolder folder, String path) => showResetDirectoryEditsDialog(
        context,
        name: path.isEmpty ? folder.name : path.split('/').last,
        onConfirm: () => library.resetDirectoryEdits(folder.id, path: path),
      );

  @override
  Widget build(BuildContext context) {
    final colors = widget.inEditor
        ? FolderColors.panel(Palette.of(context))
        : FolderColors.desk(DeskColors.of(context));
    final folders = library.folders;
    final nested = folders.any((f) => LibraryTree.of(f.photos).nodes['']!.children.isNotEmpty);
    final scope = widget.scope;
    final covers = <LibraryPhoto>[];
    Widget place(LibraryScope place, String icon, String name) => _FolderRow(
          colors: colors,
          icon: icon,
          name: name,
          trailing: _Count(library.countOf(place), colors),
          current: scope == place,
          nested: nested,
          onTap: () => widget.onSelect(place),
        );
    final rows = <Widget>[
      place(allPhotos, 'library', 'Photos'),
      place(allNegatives, 'negatives', 'Negatives'),
      Padding(
        padding: const EdgeInsets.fromLTRB(10, 14, 0, 2),
        child: Row(children: [
          Expanded(
            child: Text('Folders',
                style: editorText(context, weight: FontWeight.w700, color: colors.faint)),
          ),
          _addButton(colors.faint),
        ]),
      ),
    ];
    Widget? cover(LibraryFolder folder, String path) {
      final photo = LibraryTree.of(folder.photos).newest[path];
      if (photo == null) return null;
      covers.add(photo);
      return DeskPrint(photo, _covers, within: const Size(34, 28), border: 2);
    }

    for (final folder in folders) {
      final root = LibraryTree.of(folder.photos).nodes[''];
      final id = _node(folder.id, '');
      final open = _expanded.contains(id);
      rows.add(_FolderRow(
        colors: colors,
        icon: folder.negative ? 'negatives' : 'folder',
        cover: cover(folder, ''),
        marked: folder.negative,
        name: folder.name,
        tooltip: [stripPath(folder.path), if (folder.negative) 'scanned negatives'].join(' · '),
        trailing: _FolderStatus(folder, colors),
        current: scope.folderId == folder.id && scope.path.isEmpty,
        nested: nested,
        expanded: root!.children.isEmpty ? null : open,
        onToggle: () => _toggle(id),
        onTap: () => widget.onSelect((folderId: folder.id, path: '')),
        menu: [
          MenuItem(label: 'Rescan', onSelected: () => library.scan(folder)),
          MenuItem(
            label: folder.negative ? 'Open as Photos' : 'Open as Negatives',
            onSelected: () => library.markNegative(folder.id, !folder.negative),
          ),
          const MenuItem.divider(),
          MenuItem(
            label: 'Reset All Edits…',
            onSelected: () => _resetEdits(folder, ''),
          ),
          const MenuItem.divider(),
          MenuItem(label: 'Remove from Library…', onSelected: () => _remove(folder)),
        ],
      ));
      if (open) _subfolders(rows, folder, root, 1, nested, colors, cover);
    }
    _want(covers);
    return ColoredBox(
      color: colors.side,
      child: ThinScroll(
        controller: _scroll,
        child: ListView(
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
          children: rows,
        ),
      ),
    );
  }

  Widget _addButton(Color color) => Builder(
        builder: (anchor) => QuietButton(
          icon: 'plus',
          color: color,
          tooltip: 'Import',
          opensMenu: true,
          onPressed: () => showMenu(anchor, width: 190, widget.imports()),
        ),
      );

  /// Asks for the covers once the rows are laid out.
  void _want(List<LibraryPhoto> photos) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _covers.want([for (final photo in photos) (photo, DeskPictures.edges.first)]);
    });
  }

  /// A folder's open subfolders, depth first, as flat rows.
  void _subfolders(List<Widget> rows, LibraryFolder folder, FolderNode node, int depth, bool nested,
      FolderColors colors, Widget? Function(LibraryFolder folder, String path) cover) {
    for (final child in node.children) {
      final id = _node(folder.id, child.path);
      final open = _expanded.contains(id);
      rows.add(_FolderRow(
        colors: colors,
        icon: folder.negative ? 'negatives' : 'folder',
        cover: cover(folder, child.path),
        name: child.name,
        tooltip: '${folder.name}/${child.path}',
        trailing: _Count(child.count, colors),
        current: widget.scope.folderId == folder.id && widget.scope.path == child.path,
        nested: nested,
        depth: depth,
        expanded: child.children.isEmpty ? null : open,
        onToggle: () => _toggle(id),
        onTap: () => widget.onSelect((folderId: folder.id, path: child.path)),
        menu: [
          MenuItem(
            label: 'Reset All Edits…',
            onSelected: () => _resetEdits(folder, child.path),
          ),
        ],
      ));
      if (open) _subfolders(rows, folder, child, depth + 1, nested, colors, cover);
    }
  }
}

class _FolderRow extends StatefulWidget {
  const _FolderRow({
    required this.colors,
    required this.icon,
    required this.name,
    required this.trailing,
    required this.current,
    required this.nested,
    required this.onTap,
    this.tooltip,
    this.depth = 0,
    this.expanded,
    this.onToggle,
    this.menu,
    this.cover,
    this.marked = false,
  });

  final FolderColors colors;

  /// Its newest print, in place of the icon.
  final Widget? cover;

  /// Whether a small icon still says what kind of folder it is.
  final bool marked;
  final String icon, name;
  final String? tooltip;
  final Widget trailing;
  final bool current, nested;
  final int depth;

  /// Whether its subfolders show; null without subfolders.
  final bool? expanded;
  final VoidCallback onTap;
  final VoidCallback? onToggle;
  final List<MenuItem>? menu;

  @override
  State<_FolderRow> createState() => _FolderRowState();
}

class _FolderRowState extends State<_FolderRow> {
  static const _height = 38.0;
  bool _hovered = false;

  void _pointerDown(PointerDownEvent event) {
    final menu = widget.menu;
    if (menu == null) return;
    final keys = HardwareKeyboard.instance;
    if (event.buttons == kSecondaryButton ||
        (event.buttons == kPrimaryButton && keys.isControlPressed && !keys.isMetaPressed)) {
      showMenuAt(context, event.position, menu, width: 200);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    final indent = widget.depth * 14.0;
    // With subfolders, every row leaves room for the disclosure so the icons line up.
    final left = widget.nested ? 26 + indent : 10.0;
    final row = KeyTarget(
      onActivate: widget.onTap,
      label: widget.name,
      selected: widget.current,
      expanded: widget.expanded,
      radius: 6,
      child: Listener(
        onPointerDown: _pointerDown,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            final keys = HardwareKeyboard.instance;
            if (widget.menu != null && keys.isControlPressed && !keys.isMetaPressed) return;
            widget.onTap();
          },
          child: SpringColor(
        color: widget.current
            ? colors.chosen
            : _hovered
                ? colors.hover
                : const Color(0x00000000),
        builder: (context, color, child) => Container(
          height: _height,
          padding: EdgeInsets.only(left: left, right: 10),
          decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(6)),
          child: child,
        ),
        child: Row(children: [
          SizedBox(
            width: 34,
            child: Center(child: widget.cover ?? AppIcon(widget.icon, size: 18, color: colors.faint)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(widget.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context,
                    size: TextSizes.section, color: colors.ink)),
          ),
          if (widget.marked && widget.cover != null)
            Padding(
              padding: const EdgeInsets.only(left: 6, right: 6),
              child: AppIcon(widget.icon, size: 14, color: colors.faint),
            ),
          // The count gives way to the folder's menu on hover.
          SpringOpacity(
            opacity: _hovered && widget.menu != null ? 0 : 1,
            child: widget.trailing,
          ),
        ]),
          ),
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Stack(children: [
        widget.tooltip == null ? row : HoverTip(message: widget.tooltip, child: row),
        if (widget.expanded != null)
          Positioned(
            left: 3 + indent,
            top: (_height - 20) / 2,
            child: KeyTarget(
              onActivate: widget.onToggle,
              label: widget.expanded! ? 'Hide subfolders' : 'Show subfolders',
              child: GestureDetector(
              onTap: widget.onToggle,
              child: SpringBuilder(
                value: widget.expanded! ? 1 : 0,
                spring: Springs.lively,
                builder: (context, open, child) =>
                    Transform.rotate(angle: open * math.pi / 2, child: child),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: Center(child: AppIcon('chevronRight', size: 16, color: colors.faint)),
                ),
              ),
            ),
            ),
          ),
        if (widget.menu != null && _hovered)
          Positioned(
            right: 4,
            top: (_height - 20) / 2,
            child: Builder(
              builder: (anchor) => QuietButton(
                icon: 'more',
                size: 20,
                iconSize: 16,
                color: colors.faint,
                tooltip: '${widget.name} options',
                opensMenu: true,
                onPressed: () => showMenu(anchor, alignEnd: true, width: 200, widget.menu!),
              ),
            ),
          ),
      ]),
    );
  }
}

class _Count extends StatelessWidget {
  const _Count(this.count, this.colors);
  final int count;
  final FolderColors colors;

  @override
  Widget build(BuildContext context) => Text(formatCount(count),
      style: editorText(context, size: TextSizes.label, color: colors.faint));
}

/// A folder's count, with a spinner while it is read, or a warning when it cannot be.
class _FolderStatus extends StatelessWidget {
  const _FolderStatus(this.folder, this.colors);
  final LibraryFolder folder;
  final FolderColors colors;

  @override
  Widget build(BuildContext context) {
    if (folder.status == 'error') {
      return HoverTip(
        message: folder.error,
        child: const AppIcon('warning', size: 14, color: Color(0xFFC2410C)),
      );
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (folder.status == 'scanning') ...[
        Spinner(color: colors.faint),
        const SizedBox(width: 6),
      ],
      _Count(folder.photos.length, colors),
    ]);
  }
}

/// Spectrum's small indeterminate progress circle.
class Spinner extends StatelessWidget {
  const Spinner({super.key, required this.color, this.size = 12});
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => SpringLoop(
        builder: (context, turns, child) =>
            Transform.rotate(angle: turns * 2 * math.pi, child: child),
        child: CustomPaint(size: Size.square(size), painter: _Arc(color)),
      );
}

class _Arc extends CustomPainter {
  _Arc(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(Offset.zero & size, 0, 4.2, false, paint);
  }

  @override
  bool shouldRepaint(_Arc old) => old.color != color;
}
