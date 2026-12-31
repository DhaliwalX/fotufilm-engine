// The film library: Films and Presets, a search field and the film type, and a row for each film
// with the photograph developed on it. It is the Film & Lab stage's while a film is chosen, and on
// a phone a dock with a strip of them to swipe through.
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/negative_document.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'editing_dialogs.dart';
import 'panel_layout.dart';
import 'picture.dart';
import 'preset_list.dart';

class FilmLibrary extends StatefulWidget {
  const FilmLibrary({super.key, required this.editor});
  final EditorModel editor;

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
  final _scroll = ScrollController();
  final _strip = ScrollController();
  late final _search = TextEditingController(
      text: widget.editor.presetsTab ? widget.editor.presets.search : widget.editor.search);

  /// Whether the strip has been brought round to the chosen film since the dock opened.
  bool _stripPlaced = false;

  @override
  void dispose() {
    _scroll.dispose();
    _strip.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    return ColoredBox(
      color: Palette.of(context).panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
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
                    _search.text = presets ? editor.presets.search : editor.search;
                    editor.setPresetsTab(presets);
                  },
                ),
              ),
              const SizedBox(width: 6),
              if (editor.layout.compact)
                FilmSettingsButton(editor: editor)
              // Without a film there are no settings to go back to.
              else if (editor.edit['stock'] != null)
                PillButton('Done', variant: ButtonVariant.accent, onPressed: editor.layout.toggleFilms),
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
                onChanged: editor.presetsTab ? editor.presets.setSearch : editor.setSearch,
              ),
            ),
            if (editor.presetsTab) ...[
              const SizedBox(width: 4),
              QuietButton(
                icon: 'plus',
                tooltip: 'Save Preset…',
                onPressed:
                    editor.active == null ? null : () => showSavePresetDialog(context, editor),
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
        Expanded(
          child: editor.presetsTab ? PresetList(editor: editor, onApply: _choose) : _list(),
        ),
      ]),
    );
  }

  /// Loads a film or applies a preset, with the list kept open to try the next.
  void _choose(VoidCallback load) {
    if (!widget.editor.filmOpen) widget.editor.toggleFilm();
    load();
  }

  Widget _list() {
    final editor = widget.editor;
    final films = libraryFilms(widget.editor);
    if (films.isEmpty) return const LibraryEmpty('No matching films.');
    final selected = editor.edit['stock'] as String?;
    final doc = editor.active;
    // Beside the picture there is the height for the list.
    if (editor.layout.compact && !editor.layout.side) return _filmStrip(films, selected);
    return ThinScroll(
      controller: _scroll,
      child: ListView.builder(
        controller: _scroll,
        // Rows are built as they come into view, which is when their pictures develop.
        scrollCacheExtent: const ScrollCacheExtent.pixels(0),
        padding: Metrics.stockListPadding,
        itemCount: films.length,
        itemBuilder: (context, index) {
          final stock = films[index];
          final id = stock?['id'] as String?;
          return Padding(
            padding: EdgeInsets.only(
                bottom: stock == null ? Metrics.normalRowGap : Metrics.stockRowGap),
            child: ShownFilmRow(
              editor: editor,
              id: id ?? '',
              child: StockRow(
              name: stock?['name'] as String? ?? 'Normal',
              kind: stock == null ? 'No film' : 'Film',
              thumbnail: doc?.filmThumbnails[id ?? ''] ?? doc?.importPicture,
              selected: id == selected,
              onPressed: doc == null || editor.exporting
                  ? null
                  : () => _choose(() => editor.chooseStock(id)),
            ),
            ),
          );
        },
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
    required this.onPressed,
  });

  final String name, kind;
  final ui.Image? thumbnail;
  final bool selected;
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
              : hovered && widget.onPressed != null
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
        ]),
      ),
    );
  }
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
