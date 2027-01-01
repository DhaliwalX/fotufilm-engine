// The controls that lie on the library's desk: the bar along its top, which shows and hides the
// folders at its side, imports, searches, sorts, filters and zooms; and the bar at its foot while photos
// are picked, for what is done to them.
import 'dart:math' show max;

import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/library_model.dart';
import '../../../model/photo_captures.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';

class LibraryBar extends StatefulWidget {
  const LibraryBar({
    super.key,
    required this.sidebar,
    required this.onSidebar,
    required this.imports,
    required this.filters,
    required this.onFilters,
    required this.sort,
    required this.onSort,
    required this.size,
    required this.photos,
    this.captures,
    this.onStep,
  });

  /// Whether the folders show at the side.
  final bool sidebar;
  final VoidCallback onSidebar;

  /// The menu of what can be imported.
  final List<MenuItem> Function() imports;
  final LibraryFilters filters;
  final ValueChanged<LibraryFilters> onFilters;
  final String sort;
  final ValueChanged<String> onSort;
  final DeskSize size;

  /// The photos some filters leave, and how they were taken; null where that is not known.
  final List<LibraryPhoto> Function(LibraryFilters filters) photos;
  final PhotoCaptures? captures;

  /// Zooms the prints one size; null where there are none.
  final void Function({required bool larger})? onStep;

  @override
  State<LibraryBar> createState() => _LibraryBarState();
}

class _LibraryBarState extends State<LibraryBar> {
  late final _search = TextEditingController(text: widget.filters.search);

  @override
  void didUpdateWidget(LibraryBar old) {
    super.didUpdateWidget(old);
    // Clear Filters empties the field.
    if (widget.filters.search != _search.text) _search.text = widget.filters.search;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _openFilters(BuildContext anchor) => showAnchored(
        anchor,
        (context, close) => _FilterMenu(
            sort: widget.sort,
            onSort: widget.onSort,
            filters: widget.filters,
            onFilters: widget.onFilters,
            captures: widget.captures,
            photos: widget.photos,
            onClose: close),
        alignEnd: true,
        width: 250,
      );

  static const _tall = 28.0;

  /// The names of the filters that are on, each of which takes its filter off, and how many more
  /// there are than the bar's `width` has room for.
  List<Widget> _named(BuildContext context, double width) {
    final filters = widget.filters.each;
    final room = width < 620 ? 1 : (width < 900 ? 2 : 3);
    final on = [for (final e in filters.entries) if (e.value.$1 != null) e.key];
    final more = on.length - room;
    return [
      for (final MapEntry(key: id, value: (name, without)) in filters.entries)
        SpringSlot(
          key: ValueKey(id),
          child: name == null || on.indexOf(id) >= room
              ? null
              : _FilterName(name, onRemove: () => widget.onFilters(without)),
        ),
      SpringSlot(
        child: more <= 0
            ? null
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Text('+$more',
                    style: editorText(context, color: DeskColors.of(context).faint)),
              ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context);
    final f = widget.filters, step = widget.onStep;
    Widget group(List<Widget> children) => Container(
          height: _tall,
          padding: const EdgeInsets.symmetric(horizontal: 2),
          decoration:
              BoxDecoration(color: colors.bar, borderRadius: BorderRadius.circular(_tall / 2)),
          child: Row(mainAxisSize: MainAxisSize.min, children: children),
        );
    const round = Metrics.control / 2;
    return Container(
      height: 48,
      color: colors.surface,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: LayoutBuilder(
        builder: (context, constraints) => Row(children: [
          group([
            QuietButton(
                icon: 'sidebar',
                radius: round,
                tooltip: widget.sidebar ? 'Hide Folders' : 'Show Folders',
                expanded: widget.sidebar,
                onPressed: widget.onSidebar),
          ]),
          const SizedBox(width: 8),
          group([
            Builder(
              builder: (anchor) => QuietButton(
                  icon: 'import',
                  label: constraints.maxWidth < 560 ? null : 'Import',
                  radius: round,
                  tooltip: constraints.maxWidth < 560 ? 'Import' : null,
                  opensMenu: true,
                  onPressed: () => showMenu(anchor, width: 190, widget.imports())),
            ),
          ]),
          const SizedBox(width: 12),
          Expanded(
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              // The search gives way first in a narrow window.
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 176),
                  child: Container(
                    height: _tall,
                    decoration: BoxDecoration(
                        color: colors.bar, borderRadius: BorderRadius.circular(_tall / 2)),
                    alignment: Alignment.center,
                    child: SearchField(
                      controller: _search,
                      onChanged: (search) => widget.onFilters(f.but(search: search)),
                    ),
                  ),
                ),
              ),
              SpringSlot(
                child: step == null
                    ? null
                    : Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: group([
                          QuietButton(
                              icon: 'minus',
                              radius: round,
                              tooltip: 'Smaller prints',
                              onPressed: widget.size.stepped(larger: false) == null
                                  ? null
                                  : () => step(larger: false)),
                          QuietButton(
                              icon: 'plus',
                              radius: round,
                              tooltip: 'Larger prints',
                              onPressed: widget.size.stepped(larger: true) == null
                                  ? null
                                  : () => step(larger: true)),
                        ]),
                      ),
              ),
              const SizedBox(width: 8),
              // What the other controls leave, which the names pass while the bar is made narrower.
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: max(0, constraints.maxWidth - 152)),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: group([
                    ..._named(context, constraints.maxWidth),
                    Builder(
                      builder: (anchor) => QuietButton(
                        icon: 'filter',
                        radius: round,
                        tooltip: 'Sort and filter',
                        opensMenu: true,
                        selected: f.chosen,
                        onPressed: () => _openFilters(anchor),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// A filter that is on, by name; pressed, it is taken off.
class _FilterName extends StatefulWidget {
  const _FilterName(this.name, {required this.onRemove});
  final String name;
  final VoidCallback onRemove;

  @override
  State<_FilterName> createState() => _FilterNameState();
}

class _FilterNameState extends State<_FilterName> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final ink = DeskColors.of(context).ink;
    return Padding(
      padding: const EdgeInsets.only(right: 3),
      child: HoverTip(
        message: 'Remove ${widget.name}',
        child: tinted(
          onTap: widget.onRemove,
          label: 'Remove ${widget.name}',
          radius: Metrics.control / 2,
          child: SpringColor(
            color: ink.withValues(alpha: pressed ? .2 : (hovered ? .14 : .08)),
            builder: (context, fill, child) => Container(
              height: Metrics.control,
              padding: const EdgeInsets.only(left: 10, right: 7),
              decoration: BoxDecoration(
                  color: fill, borderRadius: BorderRadius.circular(Metrics.control / 2)),
              child: child,
            ),
            child: Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 140),
                child: SpringSize(
                  alignment: Alignment.centerLeft,
                  child: Text(widget.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: editorText(context, color: ink)),
                ),
              ),
              AppIcon('close', size: 11, color: ink.withValues(alpha: .6)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The order the prints lie in and what is left out of them. It follows what is chosen, and how
/// the photos were taken as their files are read.
class _FilterMenu extends StatefulWidget {
  const _FilterMenu({
    required this.sort,
    required this.onSort,
    required this.filters,
    required this.onFilters,
    required this.captures,
    required this.photos,
    required this.onClose,
  });
  final String sort;
  final ValueChanged<String> onSort;
  final LibraryFilters filters;
  final ValueChanged<LibraryFilters> onFilters;
  final PhotoCaptures? captures;
  final List<LibraryPhoto> Function(LibraryFilters filters) photos;
  final VoidCallback onClose;

  @override
  State<_FilterMenu> createState() => _FilterMenuState();
}

class _FilterMenuState extends State<_FilterMenu> {
  late var _filters = widget.filters;
  late final _all = widget.photos(const LibraryFilters());

  @override
  void initState() {
    super.initState();
    widget.captures?.want(_all);
  }

  void _filter(LibraryFilters filters) {
    setState(() => _filters = filters);
    widget.onFilters(filters);
  }

  MenuItem _facet(PhotoCaptures captures, CaptureFacet facet, int unread) {
    final chosen = _filters.captures[facet] ?? const <String>{};
    // Of those the other filters leave.
    final counts = captures.counts(facet, widget.photos(_filters.without(facet)), chosen);
    return MenuItem(
      label: facet.label,
      detail: chosen.isEmpty ? null : '${chosen.length}',
      submenu: [
        for (final (value, count) in counts)
          MenuItem(
              label: value,
              detail: formatCount(count),
              selection: MenuSelection.multiple,
              checked: chosen.contains(value),
              stays: true,
              onSelected: () => _filter(_filters.toggled(facet, value))),
        if (unread > 0) MenuItem(label: 'Reading ${photoCount(unread)}…'),
      ],
    );
  }

  List<MenuItem> _items() {
    final f = _filters, captures = widget.captures;
    final unread =
        captures == null ? 0 : _all.where((p) => captures.of(p) == null).length;
    return [
      for (final (id, label) in librarySorts)
        MenuItem(
            label: label,
            selection: MenuSelection.single,
            checked: widget.sort == id,
            onSelected: () => widget.onSort(id)),
      const MenuItem.divider(),
      for (final (id, label) in libraryRatings)
        MenuItem(
            label: label,
            selection: MenuSelection.single,
            checked: f.minRating == id,
            onSelected: () => _filter(f.but(minRating: id))),
      const MenuItem.divider(),
      for (final flag in PhotoFlag.values)
        MenuItem(
            label: flag.label,
            selection: MenuSelection.multiple,
            checked: f.flags.contains(flag),
            stays: true,
            onSelected: () => _filter(f.flagToggled(flag))),
      const MenuItem.divider(),
      MenuItem(
          label: 'Edited only',
          selection: MenuSelection.multiple,
          checked: f.editedOnly,
          stays: true,
          onSelected: () => _filter(f.but(editedOnly: !f.editedOnly))),
      MenuItem(
          label: 'RAW only',
          selection: MenuSelection.multiple,
          checked: f.rawOnly,
          stays: true,
          onSelected: () => _filter(f.but(rawOnly: !f.rawOnly))),
      for (final (exported, label) in const [(true, 'Exported only'), (false, 'Not exported')])
        MenuItem(
            label: label,
            selection: MenuSelection.multiple,
            checked: f.exported == exported,
            stays: true,
            onSelected: () => _filter(f.exportedIs(f.exported == exported ? null : exported))),
      if (captures != null && _all.isNotEmpty) ...[
        const MenuItem.divider(),
        for (final facet in CaptureFacet.values) _facet(captures, facet, unread),
      ],
      if (f.chosen) ...[
        const MenuItem.divider(),
        MenuItem(
            label: 'Clear Filters',
            onSelected: () => _filter(LibraryFilters(search: f.search))),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.captures ?? const AlwaysStoppedAnimation(0),
        builder: (context, _) => MenuList(items: _items(), onClose: widget.onClose),
      );
}

/// One of the picked photos' actions.
typedef PickedAction = ({String icon, String label, VoidCallback? onPressed});

/// Over the foot of the desk while photos are picked: their stars and flag, what else can be done to them
/// together, and opening them.
class PickedBar extends StatelessWidget {
  const PickedBar({
    super.key,
    required this.title,
    required this.count,
    required this.rating,
    required this.onRate,
    required this.flag,
    required this.onFlag,
    required this.actions,
    required this.onOpen,
  });

  /// The one photo's name, or how many there are.
  final String title;
  final int count;

  /// The stars every one of them has, or 0.
  final int rating;
  final ValueChanged<int> onRate;

  /// The flag every one of them has, or unflagged.
  final PhotoFlag flag;
  final ValueChanged<PhotoFlag> onFlag;
  final List<PickedAction> actions;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < 960;
      final line = Container(
          width: 1,
          height: 26,
          margin: EdgeInsets.symmetric(horizontal: narrow ? 4 : 10),
          color: palette.border);
      return Center(
        // Beside the folders and a photo's information there can be too little room even for the glyphs.
        child: FittedBox(fit: BoxFit.scaleDown, child: Container(
          constraints: narrow ? null : BoxConstraints(maxWidth: constraints.maxWidth),
          height: 54,
          padding: const EdgeInsets.only(left: 18, right: 9),
          decoration: BoxDecoration(
            color: DeskColors.of(context).tray,
            borderRadius: BorderRadius.circular(27),
            boxShadow: const [
              BoxShadow(color: Color(0x47000000), blurRadius: 22, offset: Offset(0, 8)),
              BoxShadow(color: Color(0x1F000000), spreadRadius: .5),
            ],
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (!narrow) ...[
              // The name gives way first.
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 170),
                  child: Text(title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: editorText(context, weight: FontWeight.w700)),
                ),
              ),
              line,
            ],
            for (var stars = 1; stars <= 5; stars++)
              QuietButton(
                icon: stars <= rating ? 'starFilled' : 'star',
                iconSize: 17,
                tooltip: '$stars star${stars > 1 ? 's' : ''} ($stars)',
                // A second click on the stars the photos have takes them away.
                onPressed: () => onRate(stars == rating ? 0 : stars),
              ),
            line,
            for (final (set, icon, label) in const [
              (PhotoFlag.flagged, 'flag', 'Flag (P)'),
              (PhotoFlag.rejected, 'reject', 'Reject (X)'),
            ])
              QuietButton(
                icon: flag == set ? '${icon}Filled' : icon,
                iconSize: 18,
                tooltip: label,
                // As with the stars, a second click takes it away.
                onPressed: () => onFlag(flag == set ? PhotoFlag.unflagged : set),
              ),
            line,
            for (final action in actions) _ActionButton(action, named: !narrow),
            const SizedBox(width: 10),
            _OpenButton(label: count > 1 ? 'Open ${formatCount(count)}' : 'Open', onPressed: onOpen),
          ]),
        )),
      );
    });
  }
}

/// A glyph over its name.
class _ActionButton extends StatefulWidget {
  const _ActionButton(this.action, {required this.named});
  final PickedAction action;
  final bool named;

  @override
  State<_ActionButton> createState() => _ActionButtonState();
}

class _ActionButtonState extends State<_ActionButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final (:icon, :label, :onPressed) = widget.action;
    final enabled = onPressed != null;
    final ink = palette.text.withValues(alpha: enabled ? 1 : .35);
    final button = tinted(
      onTap: onPressed,
      label: label,
      radius: 8,
      child: Container(
        height: 42,
        padding: EdgeInsets.symmetric(horizontal: widget.named ? 10 : 8),
        decoration: BoxDecoration(
          color: !enabled ? null : pressed ? palette.pressed : (hovered ? palette.hover : null),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          AppIcon(icon, size: 18, color: ink),
          if (widget.named) ...[
            const SizedBox(height: 2),
            Text(label,
                style: editorText(context,
                    size: TextSizes.caption, weight: FontWeight.w500, color: ink)),
          ],
        ]),
      ),
    );
    return widget.named ? button : HoverTip(message: label, child: button);
  }
}

/// The bar's main action, filled with the desk's ink.
class _OpenButton extends StatefulWidget {
  const _OpenButton({required this.label, required this.onPressed});
  final String label;
  final VoidCallback onPressed;

  @override
  State<_OpenButton> createState() => _OpenButtonState();
}

class _OpenButtonState extends State<_OpenButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context);
    return tinted(
      onTap: widget.onPressed,
      label: widget.label,
      radius: 18,
      child: Container(
        height: 36,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          color: colors.ink.withValues(alpha: pressed ? .75 : (hovered ? .87 : 1)),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Text(widget.label,
            style: editorText(context,
                size: TextSizes.section, weight: FontWeight.w700, color: colors.onInk)),
      ),
    );
  }
}
