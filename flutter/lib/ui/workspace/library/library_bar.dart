// The controls that lie on the library's desk: the bar along its top, which shows and hides the
// folders at its side, and searches, sorts, filters and zooms; and the bar at its foot while photos
// are picked, for what is done to them.
import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/library_model.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';

/// The filters over the prints.
typedef LibraryFilters = ({String search, int minRating, bool editedOnly});

const noFilters = (search: '', minRating: 0, editedOnly: false);

class LibraryBar extends StatefulWidget {
  const LibraryBar({
    super.key,
    required this.sidebar,
    required this.onSidebar,
    required this.filters,
    required this.onFilters,
    required this.sort,
    required this.onSort,
    required this.size,
    this.onStep,
  });

  /// Whether the folders show at the side.
  final bool sidebar;
  final VoidCallback onSidebar;
  final LibraryFilters filters;
  final ValueChanged<LibraryFilters> onFilters;
  final String sort;
  final ValueChanged<String> onSort;
  final DeskSize size;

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

  List<MenuItem> _filterMenu() {
    final f = widget.filters;
    void filter({int? minRating, bool? editedOnly}) => widget.onFilters((
          search: f.search,
          minRating: minRating ?? f.minRating,
          editedOnly: editedOnly ?? f.editedOnly,
        ));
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
            onSelected: () => filter(minRating: id)),
      const MenuItem.divider(),
      MenuItem(
          label: 'Edited only',
          selection: MenuSelection.multiple,
          checked: f.editedOnly,
          onSelected: () => filter(editedOnly: !f.editedOnly)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context);
    final f = widget.filters, step = widget.onStep;
    const tall = 28.0;
    Widget group(List<Widget> children) => Container(
          height: tall,
          padding: const EdgeInsets.symmetric(horizontal: 2),
          decoration:
              BoxDecoration(color: colors.bar, borderRadius: BorderRadius.circular(tall / 2)),
          child: Row(mainAxisSize: MainAxisSize.min, children: children),
        );
    return Container(
      height: 48,
      color: colors.surface,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(children: [
        group([
          QuietButton(
              icon: 'sidebar',
              tooltip: widget.sidebar ? 'Hide Folders' : 'Show Folders',
              expanded: widget.sidebar,
              onPressed: widget.onSidebar),
        ]),
        const SizedBox(width: 12),
        Expanded(
          child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          // The search gives way first in a narrow window.
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 176),
              child: Container(
                height: tall,
                decoration:
                    BoxDecoration(color: colors.bar, borderRadius: BorderRadius.circular(tall / 2)),
                alignment: Alignment.center,
                child: SearchField(
                  controller: _search,
                  onChanged: (search) => widget.onFilters(
                      (search: search, minRating: f.minRating, editedOnly: f.editedOnly)),
                ),
              ),
            ),
          ),
          if (step != null) ...[
            const SizedBox(width: 8),
            group([
              QuietButton(
                  icon: 'minus',
                  tooltip: 'Smaller prints',
                  onPressed: widget.size.stepped(larger: false) == null
                      ? null
                      : () => step(larger: false)),
              QuietButton(
                  icon: 'plus',
                  tooltip: 'Larger prints',
                  onPressed: widget.size.stepped(larger: true) == null
                      ? null
                      : () => step(larger: true)),
            ]),
          ],
          const SizedBox(width: 8),
          group([
            Builder(
              builder: (anchor) => QuietButton(
                icon: 'filter',
                tooltip: 'Sort and filter',
                opensMenu: true,
                selected: f.minRating > 0 || f.editedOnly,
                onPressed: () => showMenu(anchor, _filterMenu(), alignEnd: true, width: 190),
              ),
            ),
          ]),
          ]),
        ),
      ]),
    );
  }
}

/// One of the picked photos' actions.
typedef PickedAction = ({String icon, String label, VoidCallback? onPressed});

/// Over the foot of the desk while photos are picked: their stars, what else can be done to them
/// together, and opening them.
class PickedBar extends StatelessWidget {
  const PickedBar({
    super.key,
    required this.title,
    required this.count,
    required this.rating,
    required this.onRate,
    required this.actions,
    required this.onOpen,
  });

  /// The one photo's name, or how many there are.
  final String title;
  final int count;

  /// The stars every one of them has, or 0.
  final int rating;
  final ValueChanged<int> onRate;
  final List<PickedAction> actions;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < 720;
      final line = Container(
          width: 1,
          height: 26,
          margin: const EdgeInsets.symmetric(horizontal: 10),
          color: palette.border);
      return Center(
        child: Container(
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
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 170),
                child: Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, weight: FontWeight.w700)),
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
            for (final action in actions) _ActionButton(action, named: !narrow),
            const SizedBox(width: 10),
            _OpenButton(label: count > 1 ? 'Open ${formatCount(count)}' : 'Open', onPressed: onOpen),
          ]),
        ),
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
