// The editor on a phone: a top bar with Add, Undo and Redo while there is something to undo, a
// movie's Video, More and Export; the picture; a docked sheet of the open group's pages; and the bar
// of groups along the bottom. Where the phone keeps a gallery (phone_gallery.dart) the editor is
// opened from it, and Close, in Add's place, goes back to it.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../app/commands.dart';
import '../../app/editor_shortcuts.dart' show shortcutLabel;
import '../../model/editor.dart';
import '../../model/library_files.dart' show libraryFilesAvailable;
import '../../model/phone_decks.dart';
import '../inspector/controls.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/export_progress.dart';
import '../workspace/import_menu.dart';
import '../workspace/toolbar.dart' show moreOptionsKey, showMoreOptions;
import '../workspace/video_settings.dart';
import '../workspace/viewer.dart';
import 'deck_pages.dart';

class PhoneEditor extends StatefulWidget {
  const PhoneEditor({super.key, required this.commands, required this.dropping});
  final EditorCommands commands;
  final bool dropping;

  @override
  State<PhoneEditor> createState() => _PhoneEditorState();
}

class _PhoneEditorState extends State<PhoneEditor> with TickerProviderStateMixin {
  EditorModel get editor => widget.commands.editor;
  PhoneDecks get decks => editor.layout.decks;

  /// How far in the bars are: out of the window while the gallery covers the editor. The canvas is
  /// attached to them.
  late final _bars = AnimationController.unbounded(vsync: this, value: _covered ? 0 : 1);

  /// How much of the sheet there is, in points, and of one beside the picture, as a part of its
  /// width. The canvas is attached to it.
  late final _height = AnimationController.unbounded(vsync: this);
  late final _beside = AnimationController.unbounded(vsync: this);

  /// The sheet's height as its grabber last left it, and the most the window allows it.
  double _sheet = PhoneMetrics.sheet;
  double _tallest = double.infinity;

  /// The height the sheet had when its grabber was taken hold of.
  double? _held;

  /// The deck and page on the sheet, kept while it goes.
  (PhoneDeck, DeckPage)? _on;
  bool _open = false;

  bool get _still => MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
    decks.addListener(_changed);
    editor.gallery.addListener(_galleryChanged);
    if (decks.open case final deck?) {
      _on = (deck, decks.page!);
      _open = true;
      _height.value = _sheet;
      _beside.value = 1;
    }
  }

  @override
  void dispose() {
    decks.removeListener(_changed);
    editor.gallery.removeListener(_galleryChanged);
    _bars.dispose();
    _height.dispose();
    _beside.dispose();
    super.dispose();
  }

  late bool _covered = editor.gallery.shown;

  void _galleryChanged() {
    final covered = editor.gallery.shown;
    if (covered == _covered) return;
    _covered = covered;
    final target = covered ? 0.0 : 1.0;
    if (_still) {
      _bars.value = target;
    } else {
      _bars.springTo(target, spring: covered ? Springs.smooth : Springs.lively);
    }
  }

  void _changed() {
    final deck = decks.open;
    if (deck != null) _on = (deck, decks.page!);
    if ((deck != null) != _open) {
      _open = deck != null;
      _spring();
    }
    setState(() {});
  }

  /// Sends the sheet to where it is wanted, at the speed it has or was let go with.
  void _spring({double? velocity}) {
    final height = _open ? math.min(_sheet, _tallest) : 0.0;
    if (_still) {
      _height.value = height;
      _beside.value = _open ? 1 : 0;
      return _went();
    }
    final spring = _open ? Springs.lively : Springs.smooth;
    _height
        .animateWith(spring.from(_height.value, height,
            velocity: velocity ?? _height.velocity, within: .25))
        .whenComplete(_went);
    _beside.springTo(_open ? 1 : 0, spring: spring);
  }

  /// Gone: nothing is left on the sheet.
  void _went() {
    if (mounted && !_open && !_height.isAnimating && _on != null) setState(() => _on = null);
  }

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.paddingOf(context);
    final viewer = EditorViewer(
        editor: editor, onOpen: widget.commands.actions.open, dropping: widget.dropping);
    return PhoneStyle(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SpringEdge(
          shown: _bars,
          top: true,
          child: Padding(
            padding: EdgeInsets.only(top: insets.top),
            child: _TopBar(commands: widget.commands),
          ),
        ),
        Expanded(child: LayoutBuilder(builder: (context, room) => _canvas(viewer, room))),
        SpringEdge(
          shown: _bars,
          color: _DeckBar.color,
          child: _DeckBar(decks: decks, bottom: insets.bottom),
        ),
      ]),
    );
  }

  /// The viewer with the open deck's sheet under it, or beside it on a phone held sideways. Each
  /// step of the sheet lays the viewer out in what room it leaves.
  Widget _canvas(Widget viewer, BoxConstraints room) {
    final on = _on;
    final side = editor.layout.side;
    // The picture keeps its room above the tallest sheet.
    _tallest = math.max(PhoneMetrics.sheetMin, room.maxHeight - Metrics.compactPictureMin);
    final sheet = on == null
        ? null
        : IgnorePointer(
            ignoring: !_open,
            child: _Sheet(
              decks: decks,
              deck: on.$1,
              page: on.$2,
              onDrag: side ? null : _drag,
              onRelease: side ? null : _release,
            ),
          );
    return AnimatedBuilder(
      animation: Listenable.merge([_height, _beside]),
      builder: (context, _) {
        if (side) {
          final width = (room.maxWidth * .45)
              .clamp(Metrics.compactSideMin, Metrics.compactSideMax)
              .toDouble();
          final shown = math.max(0.0, _beside.value) * width;
          return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: viewer),
            SizedBox(width: shown, child: _revealed(sheet, width: math.max(width, shown))),
          ]);
        }
        final shown = _height.value.clamp(0.0, _tallest);
        // Coming and going it is as tall as it will be, or was; only the grabber makes it smaller.
        final whole = _held != null
            ? math.max(shown, PhoneMetrics.sheetMin * .5)
            : math.max(shown, math.min(_sheet, _tallest));
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: viewer),
          SizedBox(height: shown, child: _revealed(sheet, height: whole)),
        ]);
      },
    );
  }

  /// The sheet at its own size, as much of it as there is room for from its top left corner.
  Widget? _revealed(Widget? sheet, {double? width, double? height}) => sheet == null
      ? null
      : ClipRect(
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: width,
            maxWidth: width,
            minHeight: height,
            maxHeight: height,
            child: sheet,
          ),
        );

  void _drag(double dy) {
    if (!_open) return;
    _held ??= _height.value;
    // It is the finger's until it lets go.
    _height.value = (_height.value - dy).clamp(PhoneMetrics.sheetMin * .5, _tallest).toDouble();
  }

  /// The grabber let go: pulled well below the least height, or flung down, the sheet closes and
  /// comes back at the height it had; flung up, it takes all the room it may.
  void _release(double velocity) {
    final before = _held;
    if (before == null || !_open) return;
    _held = null;
    final height = _height.value;
    if (velocity > 700 || height < PhoneMetrics.sheetMin * .75) {
      _sheet = before;
      // The spring takes the finger's speed.
      _open = false;
      _spring(velocity: -velocity);
      decks.show(null);
      return;
    }
    _sheet = velocity < -700 ? _tallest : math.max(height, PhoneMetrics.sheetMin);
    _spring(velocity: -velocity);
  }
}

/// Add media, or Close where there is a gallery to go back to, Undo and Redo, More and Export.
class _TopBar extends StatelessWidget {
  const _TopBar({required this.commands});
  final EditorCommands commands;

  EditorModel get editor => commands.editor;

  @override
  Widget build(BuildContext context) {
    final doc = editor.active;
    final exporting = editor.exporting;
    return SizedBox(
      height: PhoneMetrics.topBar,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: PhoneMetrics.barPadding),
        child: Row(children: [
          if (editor.gallery.available)
            PhoneButton(
              icon: 'fotu.ui.close',
              label: 'Close editor',
              onPressed: exporting ? null : editor.gallery.closeEditor,
            )
          else
            Builder(
              builder: (anchor) => PhoneButton(
                icon: 'fotu.ui.add',
                label: 'Add media',
                onPressed: exporting
                    ? null
                    : () => showImportMenu(anchor, editor, commands.actions.open),
              ),
            ),
          // A browser reads no folders, so it has no library; a gallery stands in for one.
          if (libraryFilesAvailable && !editor.gallery.available) ...[
            const SizedBox(width: PhoneMetrics.buttonGap),
            PhoneButton(
              icon: 'fotu.ui.photos',
              label: 'Library',
              onPressed: exporting ? null : editor.library.toggle,
            ),
          ],
          _History(editor: editor),
          const Spacer(),
          if (editor.exporter.busy) ...[
            DecoratedBox(
              decoration: ShapeDecoration(
                color: Palette.of(context).selected,
                shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(PhoneMetrics.button * Metrics.squircle)),
              ),
              child: ExportProgressButton(editor: editor, size: PhoneMetrics.button),
            ),
            const SizedBox(width: PhoneMetrics.buttonGap),
          ],
          // How the open movie plays, its trim and its colour.
          if (doc != null && doc.isMovie) ...[
            Builder(
              builder: (anchor) => PhoneButton(
                key: const ValueKey('video-menu'),
                icon: 'fotu.ui.video',
                label: 'Video settings',
                opensMenu: true,
                onPressed: editor.video.disabled
                    ? null
                    : () => showVideoSettings(anchor, editor, phone: true),
              ),
            ),
            const SizedBox(width: PhoneMetrics.buttonGap),
          ],
          Builder(
            key: moreOptionsKey,
            builder: (anchor) => PhoneButton(
              icon: 'fotu.ui.more',
              label: 'More options',
              opensMenu: true,
              onPressed: () => showMoreOptions(anchor, commands),
            ),
          ),
          const SizedBox(width: PhoneMetrics.buttonGap),
          PhoneButton(
            icon: 'fotu.ui.share',
            label: 'Export (${shortcutLabel('⌘E')})',
            onPressed: doc != null && editor.stocks.isNotEmpty && !exporting
                ? commands.actions.export
                : null,
          ),
        ]),
      ),
    );
  }
}

/// Undo and Redo, while either has something to do.
class _History extends StatelessWidget {
  const _History({required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final history = editor.active?.history;
    final undo = (history?.past.isNotEmpty ?? false) && !editor.exporting;
    final redo = (history?.future.isNotEmpty ?? false) && !editor.exporting;
    if (!undo && !redo) return const SizedBox.shrink();
    return Row(mainAxisSize: MainAxisSize.min, children: [
      const SizedBox(width: PhoneMetrics.buttonGap),
      PhoneButton(
        icon: 'fotu.ui.undo',
        label: editor.history.undo,
        onPressed: undo ? editor.undo : null,
      ),
      const SizedBox(width: PhoneMetrics.buttonGap),
      PhoneButton(
        icon: 'fotu.ui.redo',
        label: editor.history.redo,
        onPressed: redo ? editor.redo : null,
      ),
    ]);
  }
}

/// The open group's pages: the grabber, the pages' tabs, and the page.
class _Sheet extends StatelessWidget {
  const _Sheet(
      {required this.decks, required this.deck, required this.page, this.onDrag, this.onRelease});
  final PhoneDecks decks;
  final PhoneDeck deck;
  final DeckPage page;

  /// The grabber's drag; a sheet beside the picture has none.
  final ValueChanged<double>? onDrag;
  final ValueChanged<double>? onRelease;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final editor = decks.editor;
    final alone = decks.pages(deck).length == 1;
    final children = [
      ...deckPage(page, InspectorControls(editor)),
      // With no tabs to hold it, a tool's Done ends its page.
      if (alone && deck.tool != null)
        PillButton('Done',
            expand: true, variant: ButtonVariant.accent, onPressed: () => decks.show(null)),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.panel,
        border: Border(top: BorderSide(color: palette.border, width: .5)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Semantics(
          button: true,
          label: 'Close ${deck.title}',
          child: GestureDetector(
            supportedDevices: pressDevices,
            behavior: HitTestBehavior.opaque,
            onVerticalDragUpdate: onDrag == null ? null : (d) => onDrag!(d.delta.dy),
            onVerticalDragEnd:
                onRelease == null ? null : (d) => onRelease!(d.velocity.pixelsPerSecond.dy),
            onTap: () => decks.show(null),
            child: SizedBox(
              height: PhoneMetrics.grabber,
              child: Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0x4DFFFFFF),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
          ),
        ),
        // The one page of a group is named by the group's own button.
        if (!alone) _Tabs(decks: decks, deck: deck, page: page),
        Expanded(
          child: SingleChildScrollView(
            key: PageStorageKey(page),
            padding: PhoneMetrics.sheetPadding,
            // The controls wait for a photograph.
            child: AbsorbPointer(
              absorbing: editor.active == null || editor.exporting,
              child: FlatSections(
                flat: flatPage(page),
                child: Column(
                  // A new page or film is a new set of controls, not the old ones updated.
                  key: ValueKey('$page:${editor.edit['stock']}'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < children.length; i++) ...[
                      if (i > 0) const SizedBox(height: PhoneMetrics.controlGap),
                      children[i],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// The open group's pages, where it has more than one, each its glyph and its name in caps, the chosen one underlined in
/// the accent. The Picture Area page has Done at the end.
class _Tabs extends StatelessWidget {
  const _Tabs({required this.decks, required this.deck, required this.page});
  final PhoneDecks decks;
  final PhoneDeck deck;
  final DeckPage page;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final pages = decks.pages(deck);
    return Container(
      height: PhoneMetrics.tabs,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: palette.border, width: .5)),
      ),
      child: Row(children: [
        Expanded(
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              for (final p in pages)
                _Tab(page: p, selected: p == page, onPressed: () => decks.choosePage(p)),
            ],
          ),
        ),
        if (page == DeckPage.pictureArea)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: decks.areaDone,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Center(
                child: Text('Done',
                    style: editorText(context,
                        size: TextSizes.section, weight: FontWeight.w700, color: palette.accent)),
              ),
            ),
          ),
      ]),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({required this.page, required this.selected, required this.onPressed});
  final DeckPage page;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final fg = selected ? palette.text : palette.text.withValues(alpha: .5);
    return Semantics(
      button: true,
      selected: selected,
      label: page.title,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                  color: selected ? palette.accent : const Color(0x00000000), width: 2),
            ),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Glyph(page.glyph, size: PhoneMetrics.tabIcon, color: fg),
            const SizedBox(width: 5),
            Text(page.title.toUpperCase(), style: capsText(context, color: fg)),
          ]),
        ),
      ),
    );
  }
}

/// The groups along the bottom, each its glyph over its name; the open one in the accent. They
/// scroll sideways when there are more than fit.
class _DeckBar extends StatelessWidget {
  const _DeckBar({required this.decks, required this.bottom});
  final PhoneDecks decks;
  final double bottom;

  static const color = Color(0xFF0D0D0D);

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final editor = decks.editor;
    final all = decks.decks;
    final enabled = editor.active != null && !editor.exporting;
    Widget button(PhoneDeck d) => _DeckButton(
          deck: d,
          selected: decks.open == d,
          onPressed: enabled ? () => decks.pressed(d) : null,
        );
    return Container(
      height: PhoneMetrics.deckBar + bottom,
      padding: EdgeInsets.only(bottom: bottom),
      decoration: BoxDecoration(
        color: color,
        border: Border(top: BorderSide(color: palette.border, width: .5)),
      ),
      child: LayoutBuilder(builder: (context, constraints) {
        if (all.length * PhoneMetrics.deckButton <= constraints.maxWidth) {
          return Row(children: [for (final d in all) Expanded(child: button(d))]);
        }
        return ListView(
          scrollDirection: Axis.horizontal,
          itemExtent: PhoneMetrics.deckButton,
          children: [for (final d in all) button(d)],
        );
      }),
    );
  }
}

class _DeckButton extends StatelessWidget {
  const _DeckButton({required this.deck, required this.selected, required this.onPressed});
  final PhoneDeck deck;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final fg = onPressed == null
        ? palette.text.withValues(alpha: .3)
        : selected
            ? palette.accent
            : palette.text;
    return Semantics(
      button: true,
      selected: selected,
      enabled: onPressed != null,
      label: deck.title,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(
            width: 34,
            height: 26,
            decoration: BoxDecoration(
              color: selected ? const Color(0xFF333333) : null,
              borderRadius: BorderRadius.circular(9),
            ),
            alignment: Alignment.center,
            child: Glyph(deck.glyph, size: PhoneMetrics.deckIcon, color: fg),
          ),
          const SizedBox(height: 3),
          Text(deck.title,
              maxLines: 1,
              overflow: TextOverflow.visible,
              softWrap: false,
              style: editorText(context, size: 9, weight: FontWeight.w500, color: fg)),
        ]),
      ),
    );
  }
}

/// A button of the phone's bars: the toolbar's button at a finger's size, on a grey squircle.
class PhoneButton extends StatelessWidget {
  const PhoneButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.opensMenu = false,
  });

  final String icon, label;
  final VoidCallback? onPressed;

  /// It opens a menu, so a mouse's press opens it as it starts.
  final bool opensMenu;

  @override
  Widget build(BuildContext context) => QuietButton(
        icon: icon,
        tooltip: label,
        size: PhoneMetrics.button,
        iconSize: PhoneMetrics.buttonIcon,
        fill: Palette.of(context).selected,
        opensMenu: opensMenu,
        onPressed: onPressed,
      );
}
