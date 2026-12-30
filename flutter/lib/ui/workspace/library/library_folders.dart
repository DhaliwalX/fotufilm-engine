// The library's folders at the left: its places (All Photos, or on the desk the photos and the
// negatives), each folder with its count or its state, and its subfolders under a disclosure. A
// folder is told by an icon, a strip of film for one of scanned negatives, or on the desk by its
// newest print. A folder's menu rescans it, opens it as negatives or photos, resets all edits in it, or removes it from
// the library.
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../model/desk.dart' show formatCount;
import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import 'desk_pictures.dart';
import 'desk_print.dart';
import 'library_dialogs.dart' show showMenuAt;

/// What the library shows: one of its places, a folder, or one of its subfolders.
typedef LibraryScope = ({String folderId, String path});

/// The places' ids: every photo, and every scanned negative.
const allFolders = 'all', allNegatives = 'negatives';

/// A row above the folders.
typedef LibraryPlace = ({String id, String icon, String name, int count});

/// What the rows are drawn with, in the editor's panel or on the desk.
class _RowStyle {
  _RowStyle.panel(Palette palette)
      : onDesk = false,
        height = 34,
        ink = palette.text,
        faint = palette.muted,
        chosen = palette.selected,
        hover = palette.dark ? const Color(0x0AFFFFFF) : const Color(0x0A000000);
  _RowStyle.desk(DeskColors colors)
      : onDesk = true,
        height = 38,
        ink = colors.ink,
        faint = colors.faint,
        chosen = colors.chosen,
        hover = colors.hover;
  final bool onDesk;
  final double height;
  final Color ink, faint, chosen, hover;
}

class LibraryFolders extends StatefulWidget {
  const LibraryFolders({
    super.key,
    required this.folders,
    required this.scope,
    required this.places,
    required this.onSelect,
    required this.onAdd,
    required this.onRescan,
    required this.onRemove,
    required this.onMarkNegative,
    required this.onResetEdits,
    this.headerTrailing,
    this.desk,
  });

  final List<LibraryFolder> folders;
  final LibraryScope scope;
  final List<LibraryPlace> places;
  final ValueChanged<LibraryScope> onSelect;
  final void Function({required bool negative}) onAdd;
  final ValueChanged<LibraryFolder> onRescan, onRemove;
  final void Function(LibraryFolder folder, bool negative) onMarkNegative;
  final void Function(LibraryFolder folder, String path) onResetEdits;
  final Widget? headerTrailing;

  /// The library whose desk this is beside; without it, it is one of the editor's panels.
  final PhotoLibrary? desk;

  @override
  State<LibraryFolders> createState() => _LibraryFoldersState();
}

class _LibraryFoldersState extends State<LibraryFolders> {
  final _expanded = <String>{};
  final _scroll = ScrollController();

  /// The folders' newest prints.
  late final _covers = widget.desk == null ? null : DeskPictures(widget.desk!);

  static String _node(String folderId, String path) => '$folderId/$path';

  void _expandScope(LibraryScope scope) {
    if (widget.places.any((p) => p.id == scope.folderId) || scope.folderId.isEmpty) return;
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
    _covers?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _toggle(String id) => setState(() => _expanded.contains(id) ? _expanded.remove(id) : _expanded.add(id));

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context), onDesk = widget.desk != null;
    final style = onDesk ? _RowStyle.desk(DeskColors.of(context)) : _RowStyle.panel(palette);
    final nested = widget.folders.any((f) => LibraryTree.of(f.photos).nodes['']!.children.isNotEmpty);
    final scope = widget.scope;
    final covers = <LibraryPhoto>[];
    final rows = <Widget>[
      for (final place in widget.places)
        _FolderRow(
          style: style,
          icon: place.icon,
          name: place.name,
          trailing: _Count(place.count, style),
          current: scope.folderId == place.id,
          nested: nested,
          onTap: () => widget.onSelect((folderId: place.id, path: '')),
        ),
      if (onDesk)
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 14, 0, 2),
          child: Row(children: [
            Expanded(
              child: Text('Folders',
                  style: editorText(context, weight: FontWeight.w700, color: style.faint)),
            ),
            _addButton(style.faint),
          ]),
        ),
    ];
    Widget? cover(LibraryFolder folder, String path) {
      final photo = onDesk ? LibraryTree.of(folder.photos).newest[path] : null;
      if (photo == null) return null;
      covers.add(photo);
      return DeskPrint(photo, _covers!, within: const Size(34, 28), border: 2);
    }

    for (final folder in widget.folders) {
      final root = LibraryTree.of(folder.photos).nodes[''];
      final id = _node(folder.id, '');
      final open = _expanded.contains(id);
      rows.add(_FolderRow(
        style: style,
        icon: folder.negative ? 'negatives' : 'folder',
        cover: cover(folder, ''),
        marked: onDesk && folder.negative,
        name: folder.name,
        tooltip: [stripPath(folder.path), if (folder.negative) 'scanned negatives'].join(' · '),
        trailing: _FolderStatus(folder, style),
        current: scope.folderId == folder.id && scope.path.isEmpty,
        nested: nested,
        expanded: root!.children.isEmpty ? null : open,
        onToggle: () => _toggle(id),
        onTap: () => widget.onSelect((folderId: folder.id, path: '')),
        menu: [
          MenuItem(label: 'Rescan', onSelected: () => widget.onRescan(folder)),
          MenuItem(
            label: folder.negative ? 'Open as Photos' : 'Open as Negatives',
            onSelected: () => widget.onMarkNegative(folder, !folder.negative),
          ),
          const MenuItem.divider(),
          MenuItem(
            label: 'Reset All Edits…',
            onSelected: () => widget.onResetEdits(folder, ''),
          ),
          const MenuItem.divider(),
          MenuItem(label: 'Remove from Library…', onSelected: () => widget.onRemove(folder)),
        ],
      ));
      if (open) _subfolders(rows, folder, root, 1, nested, style, cover);
    }
    _want(covers);
    return ColoredBox(
      color: onDesk ? DeskColors.of(context).side : palette.panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!onDesk) Container(
          height: 39,
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
          child: Row(children: [
            Expanded(
              child: Text('Library',
                  style: editorText(context, size: TextSizes.body, weight: FontWeight.w700)),
            ),
            _addButton(null),
            if (widget.headerTrailing != null) widget.headerTrailing!,
          ]),
        ),
        Expanded(
          child: ThinScroll(
            controller: _scroll,
            child: ListView(
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(8, onDesk ? 8 : 0, 8, 12),
              children: rows,
            ),
          ),
        ),
      ]),
    );
  }

  /// A folder of scanned negatives is added as one.
  Widget _addButton(Color? color) => Builder(
        builder: (anchor) => QuietButton(
          icon: widget.desk == null ? 'addFolder' : 'plus',
          color: color,
          tooltip: 'Add Folder',
          opensMenu: true,
          onPressed: () => showMenu(anchor, alignEnd: widget.desk == null, width: 210, [
            MenuItem(label: 'Add Folder…', onSelected: () => widget.onAdd(negative: false)),
            MenuItem(label: 'Add Negatives Folder…', onSelected: () => widget.onAdd(negative: true)),
          ]),
        ),
      );

  /// Asks for the covers once the rows are laid out.
  void _want(List<LibraryPhoto> photos) {
    if (_covers == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _covers.want([for (final photo in photos) (photo, DeskPictures.edges.first)]);
    });
  }

  /// A folder's open subfolders, depth first, as flat rows.
  void _subfolders(List<Widget> rows, LibraryFolder folder, FolderNode node, int depth, bool nested,
      _RowStyle style, Widget? Function(LibraryFolder folder, String path) cover) {
    for (final child in node.children) {
      final id = _node(folder.id, child.path);
      final open = _expanded.contains(id);
      rows.add(_FolderRow(
        style: style,
        icon: folder.negative ? 'negatives' : 'folder',
        cover: cover(folder, child.path),
        name: child.name,
        tooltip: '${folder.name}/${child.path}',
        trailing: _Count(child.count, style),
        current: widget.scope.folderId == folder.id && widget.scope.path == child.path,
        nested: nested,
        depth: depth,
        expanded: child.children.isEmpty ? null : open,
        onToggle: () => _toggle(id),
        onTap: () => widget.onSelect((folderId: folder.id, path: child.path)),
        menu: [
          MenuItem(
            label: 'Reset All Edits…',
            onSelected: () => widget.onResetEdits(folder, child.path),
          ),
        ],
      ));
      if (open) _subfolders(rows, folder, child, depth + 1, nested, style, cover);
    }
  }
}

class _FolderRow extends StatefulWidget {
  const _FolderRow({
    required this.style,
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

  final _RowStyle style;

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
    final style = widget.style, onDesk = style.onDesk;
    final indent = widget.depth * 14.0;
    // With subfolders, every row leaves room for the disclosure so the icons line up.
    final left = widget.nested ? (onDesk ? 26 : 30) + indent : 10.0;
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
            ? style.chosen
            : _hovered
                ? style.hover
                : const Color(0x00000000),
        builder: (context, color, child) => Container(
          height: style.height,
          padding: EdgeInsets.only(left: left, right: 10),
          decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(6)),
          child: child,
        ),
        child: Row(children: [
          SizedBox(
            width: onDesk ? 34 : 18,
            child: Center(child: widget.cover ?? AppIcon(widget.icon, size: 18, color: style.faint)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(widget.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context,
                    size: onDesk ? TextSizes.section : TextSizes.body, color: style.ink)),
          ),
          if (widget.marked && widget.cover != null)
            Padding(
              padding: const EdgeInsets.only(left: 6, right: 6),
              child: AppIcon(widget.icon, size: 14, color: style.faint),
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
            left: (onDesk ? 3 : 6) + indent,
            top: (style.height - 20) / 2,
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
                  child: Center(child: AppIcon('chevronRight', size: 16, color: style.faint)),
                ),
              ),
            ),
            ),
          ),
        if (widget.menu != null && _hovered)
          Positioned(
            right: 4,
            top: (style.height - 20) / 2,
            child: Builder(
              builder: (anchor) => QuietButton(
                icon: 'more',
                size: 20,
                iconSize: 16,
                color: style.faint,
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
  const _Count(this.count, this.style);
  final int count;
  final _RowStyle style;

  @override
  Widget build(BuildContext context) => Text(formatCount(count),
      style: editorText(context, size: TextSizes.label, color: style.faint));
}

/// A folder's count, with a spinner while it is read, or a warning when it cannot be.
class _FolderStatus extends StatelessWidget {
  const _FolderStatus(this.folder, this.style);
  final LibraryFolder folder;
  final _RowStyle style;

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
        Spinner(color: style.faint),
        const SizedBox(width: 6),
      ],
      _Count(folder.photos.length, style),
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
