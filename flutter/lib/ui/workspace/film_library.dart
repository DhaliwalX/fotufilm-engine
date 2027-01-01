// The film library: Films and Presets, a search field and the film type, and a row for each film
// with the photograph developed on it, or for each preset as it would leave it. It opens under the
// Film & Lab stage's card, or is kept in the sidebar, and the photograph shows the row pointed to;
// in the compact layout it is a dock, with a strip of the films to swipe through.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/negative_document.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'editing_dialogs.dart';
import 'panel_layout.dart';
import 'picture.dart';

/// A row of the library: a film, Normal or a preset.
typedef _Row = ({
  String id,
  String name,
  String kind,
  ui.Image? picture,
  bool Function() selected,

  /// The photograph's edit with it, to try; null where it cannot be.
  Json? Function() edit,
  VoidCallback choose,
});

class FilmLibrary extends StatefulWidget {
  const FilmLibrary({super.key, required this.editor, this.onClose});
  final EditorModel editor;

  /// Closes it where it is a dropdown: a choice closes it, and until then the photograph shows
  /// the row under the pointer, or the one the arrow keys are on.
  final VoidCallback? onClose;

  @override
  State<FilmLibrary> createState() => _FilmLibraryState();
}

/// Normal (null) first, then the films of the chosen type whose names match the search. A
/// negative is read only as a film that has a negative.
List<Json?> libraryFilms(EditorModel editor) {
  final query = editor.search.trim().toLowerCase();
  bool matches(Json? stock) =>
      editor.filmType.holds(stock) &&
      (query.isEmpty || (stock?['name'] as String? ?? 'normal').toLowerCase().contains(query));
  final negative = isNegative(editor.edit);
  return [
    if (matches(null)) null,
    for (final s in editor.stocks)
      if (matches(s) && (negative ? readsNegative(s) : s['negativeOnly'] != true)) s,
  ];
}

class _FilmLibraryState extends State<FilmLibrary> {
  final _scroll = ScrollController(), _presetScroll = ScrollController();
  final _strip = ScrollController();
  late final _search = TextEditingController(
      text: widget.editor.presetsTab ? widget.editor.presets.search : widget.editor.search);

  /// Whether the strip has been brought round to the chosen film since the dock opened.
  bool _stripPlaced = false;

  bool get _dropdown => widget.onClose != null;

  /// Whether it is the compact layout's dock, which has no pointer to try a film with.
  bool get _dock => !_dropdown && widget.editor.layout.compact;

  /// The row the photograph shows, by id, and the wait before it does: a pointer on its way
  /// across the rows develops none of them.
  String? _at;
  final _rowKeys = <String, GlobalKey>{};

  /// The photograph's own edit as rows are tried on it.
  late Json _own = widget.editor.edit;
  Timer? _trying;

  @override
  void initState() {
    super.initState();
    if (!_dock) WidgetsBinding.instance.addPostFrameCallback((_) => _showChosen());
  }

  @override
  void dispose() {
    _trying?.cancel();
    if (_at != null) {
      final editor = widget.editor;
      WidgetsBinding.instance.addPostFrameCallback((_) => editor.tryEdit(null));
    }
    _scroll.dispose();
    _presetScroll.dispose();
    _strip.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    if (_dock) return ColoredBox(color: Palette.of(context).panel, child: _content(editor));
    if (!identical(_own, editor.edit)) {
      // Another photograph, or this one edited: it is shown as it now is.
      _own = editor.edit;
      _trying?.cancel();
      if (!_rows().any((row) => row.id == _at && row.selected())) _at = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => editor.tryEdit(null));
    }
    // The arrow keys go through the rows from the search field, and Return takes the one they
    // are on.
    final list = CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _step(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _step(-1),
      },
      child: Padding(
          padding: EdgeInsets.only(top: _dropdown ? 6 : 0), child: _content(editor)),
    );
    if (_dropdown) return list;
    return ColoredBox(
      color: Palette.of(context).panel,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (within) => within ? null : _try(null),
        child: list,
      ),
    );
  }

  Widget _content(EditorModel editor) => Column(
      // A dropdown is as tall as its rows, as far as the window allows.
      mainAxisSize: _dropdown ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: Metrics.libraryHeadingHeight,
          child: Padding(
            padding: Metrics.libraryHeadingPadding,
            child: Row(children: [
              Expanded(
                child: SegmentedControl<bool>(
                  items: const [(false, 'Films'), (true, 'Presets')],
                  selected: editor.presetsTab,
                  onChanged: (presets) {
                    // Each tab keeps its own search.
                    _try(null);
                    _search.text = presets ? editor.presets.search : editor.search;
                    editor.setPresetsTab(presets);
                  },
                ),
              ),
              const SizedBox(width: 6),
              if (_dock)
                FilmSettingsButton(editor: editor)
              else
                QuietButton(
                  icon: 'sidebar',
                  tooltip: _dropdown ? 'Keep in Sidebar' : 'Move to Film & Lab',
                  onPressed: () => editor.setFilmsBeside(_dropdown),
                ),
            ]),
          ),
        ),
        Padding(
          padding: Metrics.searchPadding,
          child: Row(children: [
            Expanded(
              child: SearchField(
                controller: _search,
                placeholder: editor.presetsTab ? 'Search presets' : 'Search films',
                autofocus: _dropdown,
                onSubmitted: _dock ? null : (_) => _chooseAt(),
                onChanged: (search) {
                  _try(null);
                  editor.presetsTab ? editor.presets.setSearch(search) : editor.setSearch(search);
                },
              ),
            ),
            if (editor.presetsTab) ...[
              const SizedBox(width: 4),
              QuietButton(
                icon: 'plus',
                tooltip: 'Save Preset…',
                onPressed: editor.active == null
                    ? null
                    : () {
                        widget.onClose?.call();
                        showSavePresetDialog(context, editor);
                      },
              ),
            ],
            if (!editor.presetsTab && editor.filmTypes.length > 1) ...[
              const SizedBox(width: 6),
              _FilmTypePicker(
                types: editor.filmTypes,
                selected: editor.filmType,
                onChanged: editor.setFilmType,
              ),
            ],
          ]),
        ),
        if (_dropdown) Flexible(child: _list()) else Expanded(child: _list()),
      ]);

  // ── The rows ──────────────────────────────────────────────────────────────────────────────

  List<_Row> _rows() {
    final editor = widget.editor, doc = editor.active;
    if (editor.presetsTab) {
      final presets = editor.presets;
      return [
        for (final preset in presets.visible)
          (
            id: preset.id,
            name: preset.name,
            kind: presets.kind(preset),
            picture: doc?.presetThumbnails[preset.id],
            selected: () => presets.standing(preset),
            edit: () => presets.shownWith(preset, editor.edit),
            choose: () => presets.applyPreset(preset.id),
          ),
      ];
    }
    return [for (final stock in libraryFilms(editor)) _filmRow(stock, doc)];
  }

  _Row _filmRow(Json? stock, PhotoDocument? doc) {
    final editor = widget.editor;
    final id = stock?['id'] as String?;
    return (
      id: id ?? '',
      name: stock?['name'] as String? ?? 'Normal',
      kind: stock == null ? 'No film' : 'Film',
      picture: doc?.filmThumbnails[id ?? ''] ?? doc?.importPicture,
      selected: () => id == editor.edit['stock'],
      edit: () => editor.editOnStock(id),
      choose: () => editor.chooseStock(id),
    );
  }

  void _choose(_Row row) {
    _trying?.cancel();
    row.choose();
    widget.onClose?.call();
  }

  /// Shows the photograph with `row`, or with its own edit again.
  void _try(_Row? row) {
    if (_dock || row?.id == _at) return;
    setState(() => _at = row?.id);
    _trying?.cancel();
    _trying = Timer(const Duration(milliseconds: 50), () {
      // Closed meanwhile, the photograph keeps its own.
      if (widget.editor.filmsShown) widget.editor.tryEdit(row?.edit());
    });
  }

  /// The arrow keys: the next row, from the one shown or the one chosen.
  void _step(int by) {
    final rows = _rows();
    if (rows.isEmpty) return;
    var at = rows.indexWhere((row) => row.id == _at);
    if (at < 0) at = rows.indexWhere((row) => row.selected());
    final next = (at + by).clamp(0, rows.length - 1);
    _try(rows[next]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Only the rows in view are built.
      if (_rowKeys[rows[next].id]?.currentContext == null) _scrollTo(next);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final row = _rowKeys[rows[next].id]?.currentContext;
        if (row == null) return;
        for (final policy in const [
          ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ]) {
          Scrollable.ensureVisible(row, alignmentPolicy: policy);
        }
      });
      WidgetsBinding.instance.scheduleFrame();
    });
  }

  /// Return: the row the arrow keys are on, or the first found by the search.
  void _chooseAt() {
    final rows = _rows();
    final row = rows.where((row) => row.id == _at).firstOrNull ??
        (_search.text.trim().isEmpty ? null : rows.firstOrNull);
    if (row != null && widget.editor.active != null) _choose(row);
  }

  /// Opened, the list has the chosen row in its middle.
  void _showChosen() {
    if (!mounted) return;
    final chosen = _rows().indexWhere((row) => row.selected());
    if (chosen > 0) _scrollTo(chosen);
  }

  void _scrollTo(int index) {
    final scroll = widget.editor.presetsTab ? _presetScroll : _scroll;
    if (!scroll.hasClients) return;
    const extent = Metrics.stockRowMinHeight + Metrics.stockRowGap;
    final position = scroll.position;
    position.jumpTo((index * extent - (position.viewportDimension - extent) / 2)
        .clamp(0, position.maxScrollExtent));
  }

  Widget _list() {
    final editor = widget.editor, presets = editor.presetsTab;
    final rows = _rows();
    if (rows.isEmpty) {
      return LibraryEmpty(!presets
          ? 'No matching films.'
          : editor.presets.list.isEmpty
              ? 'No presets yet.'
              : 'No matching presets.');
    }
    // Beside the picture there is the height for the list.
    if (!presets && editor.layout.compact && !editor.layout.side) {
      return _filmStrip(libraryFilms(editor), editor.edit['stock'] as String?);
    }
    final scroll = presets ? _presetScroll : _scroll;
    final chooses = editor.active != null && !editor.exporting;
    return MouseRegion(
      onExit: (_) => _try(null),
      child: ThinScroll(
        key: ValueKey(presets),
        controller: scroll,
        child: ListView.builder(
          controller: scroll,
          shrinkWrap: _dropdown,
          // Rows are built as they come into view, which is when the films' pictures develop.
          scrollCacheExtent: const ScrollCacheExtent.pixels(0),
          padding: Metrics.stockListPadding,
          itemCount: rows.length,
          itemBuilder: (context, index) {
            final row = rows[index];
            final shown = StockRow(
              key: _rowKeys.putIfAbsent(row.id, GlobalKey.new),
              name: row.name,
              kind: row.kind,
              thumbnail: row.picture,
              selected: row.selected(),
              highlighted: _dock ? null : row.id == _at,
              trailing: _dock
                  ? null
                  : _DevelopingRing(row.id == _at ? editor.renderer?.behind : null),
              onPressed: chooses ? () => _choose(row) : null,
            );
            // The space under a row is the row's too, so no press falls between two. A row is tried
            // as the pointer moves over it, not as it scrolls under one at rest, which the arrow
            // keys do.
            return MouseRegion(
              onHover: chooses ? (_) => _try(row) : null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTap: chooses ? () => _choose(row) : null,
                child: Padding(
                  padding: EdgeInsets.only(
                      bottom: !presets && row.id.isEmpty ? Metrics.normalRowGap : Metrics.stockRowGap),
                  child: presets ? shown : ShownFilmRow(editor: editor, id: row.id, child: shown),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// The phone's strip: a tile for each film, swiped across, opening on the chosen one.
  Widget _filmStrip(List<Json?> films, String? selected) {
    final editor = widget.editor;
    final doc = editor.active;
    const extent = Metrics.filmStripTile + Metrics.filmStripGap;
    if (!_stripPlaced) {
      _stripPlaced = true;
      final index = films.indexWhere((s) => s?['id'] == selected);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_strip.hasClients || index <= 0) return;
        final position = _strip.position;
        _strip.jumpTo((index * extent - (position.viewportDimension - extent) / 2)
            .clamp(0, position.maxScrollExtent));
      });
    }
    return ListView.builder(
      controller: _strip,
      scrollDirection: Axis.horizontal,
      // Tiles are built as they come into view, which is when their pictures develop.
      scrollCacheExtent: const ScrollCacheExtent.pixels(0),
      itemExtent: extent,
      padding: Metrics.filmStripPadding,
      itemCount: films.length,
      itemBuilder: (context, index) {
        final stock = films[index];
        final id = stock?['id'] as String?;
        return Padding(
          padding: const EdgeInsets.only(right: Metrics.filmStripGap),
          child: ShownFilmRow(
            editor: editor,
            id: id ?? '',
            child: StripTile(
              name: stock?['name'] as String? ?? 'Normal',
              thumbnail: doc?.filmThumbnails[id ?? ''] ?? doc?.importPicture,
              selected: id == selected,
              onPressed: doc == null ? null : () => editor.chooseStock(id),
            ),
          ),
        );
      },
    );
  }
}

/// One film in the phone's strip: its picture, ringed while chosen, over its name.
class StripTile extends StatelessWidget {
  const StripTile({
    super.key,
    required this.name,
    required this.thumbnail,
    required this.selected,
    required this.onPressed,
  });

  final String name;
  final ui.Image? thumbnail;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: name,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: Column(children: [
          Container(
            height: Metrics.filmStripThumb,
            decoration: BoxDecoration(
              color: palette.dark ? const Color(0x08FFFFFF) : const Color(0x07000000),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                  color: selected ? palette.accent : const Color(0x00000000), width: 2),
            ),
            padding: const EdgeInsets.all(2),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: SizedBox.expand(
                child: thumbnail != null
                    ? EnginePicture(thumbnail!, fit: BoxFit.cover)
                    : const Center(child: AppIcon('film', size: 18, color: Color(0xFF8D9097))),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(name,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: editorText(context,
                  size: TextSizes.label,
                  weight: selected ? FontWeight.w700 : FontWeight.w500,
                  height: 1.2)),
        ]),
      ),
    );
  }
}

/// The film type the list shows: a compact filled button with the type's name, and a menu of
/// the types under it.
class _FilmTypePicker extends StatefulWidget {
  const _FilmTypePicker({required this.types, required this.selected, required this.onChanged});
  final List<FilmType> types;
  final FilmType selected;
  final ValueChanged<FilmType> onChanged;

  @override
  State<_FilmTypePicker> createState() => _FilmTypePickerState();
}

class _FilmTypePickerState extends State<_FilmTypePicker> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final filtered = widget.selected != FilmType.all;
    return HoverTip(
      message: 'Film type',
      child: Builder(
        builder: (anchor) => tinted(
          opensMenu: true,
          label: 'Film type',
          value: widget.selected.title,
          onTap: () => showMenu(anchor, alignEnd: true, width: 170, [
            for (final type in widget.types)
              MenuItem(
                label: type.title,
                checked: type == widget.selected,
                onSelected: () => widget.onChanged(type),
              ),
          ]),
          child: Container(
            height: Metrics.control,
            constraints: const BoxConstraints(maxWidth: 104),
            padding: const EdgeInsets.only(left: 8, right: 4),
            decoration: BoxDecoration(
              color: filtered ? palette.gray800 : (hovered ? palette.pressed : palette.fieldFill),
              borderRadius: BorderRadius.circular(Metrics.control / 2),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                child: Text(widget.selected.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context,
                        color: filtered ? palette.onSelected : palette.text)),
              ),
              AppIcon('chevronDown',
                  size: 14, color: filtered ? palette.onSelected : palette.text),
            ]),
          ),
        ),
      ),
    );
  }
}

class LibraryEmpty extends StatelessWidget {
  const LibraryEmpty(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(12),
        child: Text(text, style: editorText(context, color: Palette.of(context).muted)),
      );
}

/// One film: a quiet toggle the width of the list, its picture, its name and kind.
class StockRow extends StatefulWidget {
  const StockRow({
    super.key,
    required this.name,
    required this.kind,
    required this.thumbnail,
    required this.selected,
    this.highlighted,
    this.trailing,
    required this.onPressed,
  });

  /// At its end, after the name.
  final Widget? trailing;
  final String name, kind;
  final ui.Image? thumbnail;
  final bool selected;

  /// Whether it is the row pointed to, where the list says; null leaves that to the pointer.
  final bool? highlighted;
  final VoidCallback? onPressed;

  @override
  State<StockRow> createState() => _StockRowState();
}

class _StockRowState extends State<StockRow> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final fg = widget.selected ? palette.onSelected : palette.text;
    return tinted(
      onTap: widget.onPressed,
      selected: widget.selected,
      child: Container(
        constraints: const BoxConstraints(minHeight: Metrics.stockRowMinHeight),
        padding: Metrics.stockRowPadding,
        decoration: BoxDecoration(
          color: widget.selected
              ? palette.gray800
              : (widget.highlighted ?? hovered) && widget.onPressed != null
                  ? palette.hover
                  : null,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(children: [
          Container(
            width: Metrics.stockThumb.width,
            height: Metrics.stockThumb.height,
            decoration: BoxDecoration(
              color: palette.dark ? const Color(0x08FFFFFF) : const Color(0x07000000),
              borderRadius: BorderRadius.circular(3),
            ),
            clipBehavior: Clip.antiAlias,
            child: widget.thumbnail != null
                ? EnginePicture(widget.thumbnail!, fit: BoxFit.contain)
                : const Center(child: AppIcon('film', size: 18, color: Color(0xFF8D9097))),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.name,
                  style: editorText(context, weight: FontWeight.w500, color: fg, height: 1.2)),
              const SizedBox(height: 1),
              Text(widget.kind,
                  style: editorText(context,
                      size: TextSizes.caption,
                      color: widget.selected ? fg.withValues(alpha: .55) : palette.muted)),
            ]),
          ),
          ?widget.trailing,
        ]),
      ),
    );
  }
}

/// Turns on the row pointed to until the photograph shows it at its full size. What comes at once
/// shows no ring, and a ring that shows stays long enough to be seen.
class _DevelopingRing extends StatefulWidget {
  const _DevelopingRing(this.behind);

  /// Whether the photograph is still on its way there; null for the other rows.
  final ValueNotifier<bool>? behind;

  @override
  State<_DevelopingRing> createState() => _DevelopingRingState();
}

class _DevelopingRingState extends State<_DevelopingRing> {
  static const _soon = Duration(milliseconds: 120), _least = Duration(milliseconds: 350);
  bool _shown = false;

  /// Runs before the ring shows, and then for as long as it is to stay at least.
  Timer? _wait;

  bool get _behind => widget.behind?.value ?? false;

  @override
  void initState() {
    super.initState();
    widget.behind?.addListener(_follow);
    _follow();
  }

  @override
  void didUpdateWidget(_DevelopingRing old) {
    super.didUpdateWidget(old);
    if (old.behind == widget.behind) return;
    old.behind?.removeListener(_follow);
    widget.behind?.addListener(_follow);
    // Another row is pointed to: this one's is over at once.
    _wait?.cancel();
    _wait = null;
    _shown = false;
    _follow();
  }

  @override
  void dispose() {
    widget.behind?.removeListener(_follow);
    _wait?.cancel();
    super.dispose();
  }

  void _follow() {
    if (_shown) {
      if (!_behind && _wait == null) setState(() => _shown = false);
    } else if (!_behind) {
      _wait?.cancel();
      _wait = null;
    } else {
      _wait ??= Timer(_soon, () {
        setState(() => _shown = true);
        _wait = Timer(_least, () {
          _wait = null;
          _follow();
        });
      });
    }
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: 22,
        child: SpringPresence(
          arriving: Springs.quick,
          leaving: Springs.quick,
          builder: (context, shown, child) =>
              FadeTransition(opacity: shown.drive(springUnit), child: child),
          child: _shown
              ? const Center(child: ProgressRing(key: ValueKey('film developing'), size: 14))
              : null,
        ),
      );
}

/// Tells the editor while a film row is on screen, so only shown rows develop their pictures.
class ShownFilmRow extends StatefulWidget {
  const ShownFilmRow({super.key, required this.editor, required this.id, required this.child})
      : _medium = false;

  /// The same for an output medium's picture.
  const ShownFilmRow.medium(
      {super.key, required this.editor, required this.id, required this.child})
      : _medium = true;
  final EditorModel editor;
  final String id;
  final bool _medium;

  void _show(bool shown) =>
      _medium ? editor.showMediumRow(id, shown) : editor.showFilmRow(id, shown);
  final Widget child;

  @override
  State<ShownFilmRow> createState() => _ShownFilmRowState();
}

class _ShownFilmRowState extends State<ShownFilmRow> {
  @override
  void initState() {
    super.initState();
    widget._show(true);
  }

  @override
  void didUpdateWidget(ShownFilmRow old) {
    super.didUpdateWidget(old);
    if (old.id == widget.id) return;
    old._show(false);
    widget._show(true);
  }

  @override
  void dispose() {
    widget._show(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
