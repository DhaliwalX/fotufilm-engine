// The editor's toolbar, compact: 40 px in the panels' colour. The brand, the library and Add media
// on the left, zoom and the canvas tools in the middle, the histogram, history, export, More and
// the inspector on the right; over the library, Scan stands there instead. On macOS and
// Windows it is the titlebar: its empty space drags the window.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../app/commands.dart';
import '../../app/editor_shortcuts.dart' show shortcutLabel;
import '../../app/host_window.dart';
import '../../app/touch_scale.dart' show mobilePlatform;
import '../../model/app_dialogs.dart';
import '../../model/editor.dart';
import '../../model/library_files.dart' show libraryFilesAvailable;
import '../../model/negative_document.dart' show isNegative, offersPanel;
import '../../model/presets.dart' show pasteTitle;
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'export_button.dart';
import 'export_progress.dart';
import 'film_pack_notice.dart';
import 'import_menu.dart';
import 'support_dialog.dart';
import 'viewer_status.dart';

class EditorToolbar extends StatelessWidget {
  const EditorToolbar({super.key, required this.commands});

  final EditorCommands commands;
  EditorModel get editor => commands.editor;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final titlebar = HostWindow.toolbarIsTitlebar;
    // As the title bar, the colour is painted behind the controls by the window's drag and zoom
    // surface (below), so a press on empty space reaches it.
    final colour = titlebar ? null : palette.panel;
    final bar = editor.layout.compact ? _compact(colour) : Container(
      height: Metrics.toolbarHeight,
      color: colour,
      padding: const EdgeInsets.symmetric(horizontal: Metrics.toolbarPadding),
      child: Row(children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: Metrics.toolbarLeadingWidth),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            // The traffic lights sit in the toolbar's leading inset.
            if (HostWindow.hasTrafficLights) const SizedBox(width: Metrics.trafficLightInset),
            const SizedBox(width: 7),
            const FotufilmBrand(),
            const SizedBox(width: 8),
            // A browser reads no folders, so it has no library.
            if (libraryFilesAvailable) _LibraryButton(editor: editor),
            SpringSlot(
              child: !editor.library.open &&
                      (isNegative(editor.edit)
                          ? libraryFilesAvailable
                          : editor.filmsBeside && editor.active != null)
                  ? QuietButton(
                      icon: 'sidebar',
                      tooltip: '${editor.sidebarShown ? 'Hide' : 'Show'} '
                          '${isNegative(editor.edit) ? 'Folders' : 'Films'}',
                      expanded: editor.sidebarShown,
                      onPressed: editor.layout.toggleFilms,
                    )
                  : null,
            ),
            ImportMenu(editor: editor, onImage: commands.actions.open),
          ]),
        ),
        // The library hides the photograph's controls.
        Expanded(child: _whileEditing(_ViewGroup(editor: editor))),
        // A scan session waits while one of its frames is looked at in the editor.
        _backToScanning(),
        _overLibrary(_EditGroup(commands: commands)),
        // The window's buttons stand over the toolbar's trailing inset (window_buttons.dart).
        if (HostWindow.drawsWindowButtons) const SizedBox(width: Metrics.windowButtonsInset),
      ]),
    );
    // Under a phone's status bar, the bar's colour runs up behind it.
    final inset = MediaQuery.paddingOf(context).top;
    if (!titlebar) {
      if (inset == 0) return bar;
      return ColoredBox(
          color: palette.panel,
          child: Padding(padding: EdgeInsets.only(top: inset), child: bar));
    }
    // Empty space drags and zooms the window, as a title bar does. The surface sits behind the
    // controls rather than around them: its double-click would otherwise hold every button's
    // press in the gesture arena until a second click could no longer come.
    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          supportedDevices: pressDevices,
          behavior: HitTestBehavior.opaque,
          onPanStart: (_) => HostWindow.startDrag(),
          onDoubleTap: HostWindow.zoom,
          onSecondaryTap: HostWindow.drawsWindowButtons ? HostWindow.systemMenu : null,
          child: ColoredBox(color: palette.panel),
        ),
      ),
      bar,
    ]);
  }

  Widget _whileEditing(Widget child) =>
      SpringSwap(shown: !editor.library.open, child: child);

  Widget _backToScanning() => SpringSlot(
      child: editor.scan.editing && !editor.library.open ? _BackToScanning(editor: editor) : null);

  /// The photograph's controls on the right, and Scan in their place over the library, where
  /// cameras can be tethered.
  Widget _overLibrary(Widget controls) => Stack(alignment: Alignment.centerRight, children: [
        _whileEditing(controls),
        SpringSwap.comes(
            child: editor.library.open && editor.scan.available ? _ScanButton(editor: editor) : null),
      ]);
}

/// Scan: starts a scan session on a folder to be chosen, and ends the one that is open.
class _ScanButton extends StatelessWidget {
  const _ScanButton({required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final scan = editor.scan;
    // A session left for the editor is come back to from the library too.
    if (scan.editing) return _BackToScanning(editor: editor);
    return QuietButton(
      key: scanButtonKey,
      label: scan.open ? 'Scan' : 'Scan…',
      tooltip: scan.open
          ? 'End the scan session'
          : 'Scan film with a camera connected over USB or Wi-Fi',
      selected: scan.open,
      onPressed: editor.exporting ? null : (scan.open ? scan.close : scan.start),
    );
  }
}

/// Back to Scanning: returns to the scan session a captured frame was opened from, which has
/// waited with its camera connected.
class _BackToScanning extends StatelessWidget {
  const _BackToScanning({required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: HoverTip(
          message: 'Return to the scan session and its live view',
          child: PillButton(
            'Back to Scanning',
            key: backToScanningKey,
            variant: ButtonVariant.accent,
            onPressed: editor.exporting ? null : editor.scan.resume,
          ),
        ),
      );
}

/// Back to Scanning, for tests to press.
const backToScanningKey = ValueKey('back to scanning');

/// The Scan button, for tests to press.
const scanButtonKey = ValueKey('scan');

/// The compact layout's toolbar, one row: the library (where folders can be read) and Add media,
/// then history, export and More. Zoom gives way to pinching, the panels to the rail below, and the histogram and Reset go
/// into More.
extension on EditorToolbar {
  Widget _compact(Color? colour) => Container(
        height: Metrics.compactToolbarRow,
        color: colour,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(children: [
          if (HostWindow.hasTrafficLights) const SizedBox(width: Metrics.trafficLightInset),
          if (libraryFilesAvailable) _LibraryButton(editor: editor, size: Metrics.compactTouch),
          ImportMenu(editor: editor, onImage: commands.actions.open, size: Metrics.compactTouch),
          const Spacer(),
          _backToScanning(),
          _overLibrary(_EditGroup(commands: commands, compact: true)),
          if (HostWindow.drawsWindowButtons) const SizedBox(width: Metrics.windowButtonsInset),
        ]),
      );
}

/// The library's toggle.
class _LibraryButton extends StatelessWidget {
  const _LibraryButton({required this.editor, this.size = Metrics.control});
  final EditorModel editor;
  final double size;

  @override
  Widget build(BuildContext context) => QuietButton(
        icon: 'library',
        tooltip: 'Library (L)',
        selected: editor.library.open,
        size: size,
        onPressed: editor.exporting ? null : editor.library.toggle,
      );
}

/// Zoom, the canvas tools and the photograph's size.
class _ViewGroup extends StatelessWidget {
  const _ViewGroup({required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final doc = editor.active;
    final photo = doc != null;
    // Where the view stands between fit and the largest zoom.
    final fit = !editor.zoomed;
    final max = editor.zoomReach == 'max';
    final cropMode = editor.framing;
    // Each tool opens in the inspector.
    void open(Panel panel) => editor.layout.choosePanel(panel);
    final showCompare = kDebugMode && editor.canCompareEngines;
    return LayoutBuilder(builder: (context, constraints) {
      final avail = constraints.maxWidth;
      final extraCompare = showCompare ? 102.0 : 0.0;
      final showFrameDebug = kDebugMode &&
          editor.negatives.negative != null &&
          !editor.scan.editing &&
          avail >= 395 + extraCompare;
      final extraDebug = showFrameDebug ? 96.0 : 0.0;
      final showReadout = !editor.scan.editing &&
          !_crowded(editor.layout.window) &&
          avail >= 395 + extraCompare + extraDebug;
      // On the way to another width of the bar, there may be less room than its controls take.
      return FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
        QuietButton(
            icon: 'minus',
            tooltip: 'Zoom out',
            onPressed: !photo || fit || cropMode ? null : editor.zoomOut),
        SizedBox(
          width: 40,
          // The one part of the toolbar that follows a pinch.
          child: ListenableBuilder(
            listenable: editor.viewMoves,
            builder: (context, _) => Text(
                editor.zoomed ? '${(editor.displayZoom * 100).round()}%' : 'Fit',
                textAlign: TextAlign.center,
                style: editorText(context,
                    color: doc == null ? palette.text.withValues(alpha: .4) : palette.text)),
          ),
        ),
        QuietButton(
            icon: 'plus',
            tooltip: 'Zoom in',
            onPressed: !photo || max || cropMode ? null : editor.zoomIn),
        const SizedBox(width: Metrics.toolbarGap),
        QuietButton(
            icon: 'fit',
            tooltip: 'Zoom to fit (0)',
            onPressed: !photo || fit ? null : () => editor.glideZoom(null)),
        Container(
          width: 1,
          height: 16,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: palette.border,
        ),
        _SpringOrientationButton(
          key: const ValueKey('toolbar-rotate-left'),
          icon: 'rotateLeft',
          tooltip: 'Rotate Left',
          kick: _OrientationKick.rotateLeft,
          onPressed: !photo || editor.exporting ? null : editor.crop.rotateLeft,
        ),
        const SizedBox(width: Metrics.toolbarGap),
        _SpringOrientationButton(
          key: const ValueKey('toolbar-rotate-right'),
          icon: 'rotateRight',
          tooltip: 'Rotate Right',
          kick: _OrientationKick.rotateRight,
          onPressed: !photo || editor.exporting ? null : editor.crop.rotateRight,
        ),
        const SizedBox(width: Metrics.toolbarGap),
        _SpringOrientationButton(
          key: const ValueKey('toolbar-flip-horizontal'),
          icon: 'flipHorizontal',
          tooltip: 'Flip Horizontal',
          kick: _OrientationKick.flipHorizontal,
          onPressed: !photo || editor.exporting ? null : editor.crop.flipHorizontal,
        ),
        const SizedBox(width: Metrics.toolbarGap),
        _SpringOrientationButton(
          key: const ValueKey('toolbar-flip-vertical'),
          icon: 'flipVertical',
          tooltip: 'Flip Vertical',
          kick: _OrientationKick.flipVertical,
          onPressed: !photo || editor.exporting ? null : editor.crop.flipVertical,
        ),
        Container(
          width: 1,
          height: 16,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: palette.border,
        ),
        QuietButton(
          icon: 'selective',
          tooltip: 'Selective',
          selected: editor.panel == Panel.selective && editor.inspectorOpen,
          onPressed: !photo ||
                  editor.exporting ||
                  doc.isMovie ||
                  !offersPanel(editor.edit, Panel.selective.id)
              ? null
              : () => open(Panel.selective),
        ),
        const SizedBox(width: Metrics.toolbarGap),
        if (editor.portrait.available) ...[
          QuietButton(
            key: const ValueKey('toolbar-portrait'),
            icon: 'portrait',
            tooltip: 'Portrait',
            selected: editor.panel == Panel.portrait && editor.inspectorOpen,
            onPressed: editor.exporting || !editor.portrait.canUse ? null : () => open(Panel.portrait),
          ),
          const SizedBox(width: Metrics.toolbarGap),
        ],
        QuietButton(
          icon: 'crop',
          tooltip: 'Crop',
          selected: editor.panel == Panel.crop && editor.inspectorOpen,
          onPressed: !photo || editor.exporting ? null : () => open(Panel.crop),
        ),
        if (showFrameDebug) ...[
          const SizedBox(width: Metrics.toolbarGap),
          QuietButton(
            label: 'Frame Debug',
            tooltip: 'Debug-only: inspect detected negative frame boundaries and film base',
            selected: editor.panel == Panel.frameDebug && editor.inspectorOpen,
            onPressed: !photo || editor.exporting ? null : () => open(Panel.frameDebug),
          ),
        ],
        if (showCompare) ...[
          const SizedBox(width: Metrics.toolbarGap),
          QuietButton(
            label: 'Halide | Vogel',
            tooltip: 'Temporary side-by-side Halide vs Vogel swipe compare',
            selected: editor.engineCompare,
            onPressed: !photo || editor.exporting ? null : editor.toggleEngineCompare,
          ),
        ],
        // A middling window gives the readout's room to the tools.
        SpringSize(child: showReadout ? PixelReadout(doc: doc) : null),
      ]));
    });
  }
}

bool _crowded(double? window) => window != null && window > 833 && window < 1140;

enum _OrientationKick { rotateLeft, rotateRight, flipHorizontal, flipVertical }

/// Lightweight quiet toolbar button with a tactile 120 fps spring micro-animation on the glyph
/// whenever the user rotates or flips the photo.
class _SpringOrientationButton extends StatefulWidget {
  const _SpringOrientationButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.kick,
    required this.onPressed,
  });

  final String icon;
  final String tooltip;
  final _OrientationKick kick;
  final VoidCallback? onPressed;

  @override
  State<_SpringOrientationButton> createState() => _SpringOrientationButtonState();
}

class _SpringOrientationButtonState extends State<_SpringOrientationButton>
    with SingleTickerProviderStateMixin, PointerTint {
  static final _kickSpring = Spring(period: const Duration(milliseconds: 340), bounce: 0.30);
  late final AnimationController _motion = AnimationController.unbounded(vsync: this, value: 0);

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  void _trigger() {
    final cb = widget.onPressed;
    if (cb == null) return;
    cb();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return;
    switch (widget.kick) {
      case _OrientationKick.rotateLeft:
        _motion.animateWith(_kickSpring.from(-0.62, 0, velocity: -1.8, within: 0.002));
      case _OrientationKick.rotateRight:
        _motion.animateWith(_kickSpring.from(0.62, 0, velocity: 1.8, within: 0.002));
      case _OrientationKick.flipHorizontal:
      case _OrientationKick.flipVertical:
        _motion.animateWith(_kickSpring.from(-math.pi, 0, velocity: 2.0, within: 0.002));
    }
  }

  Matrix4 _glyphTransform(double value) {
    switch (widget.kick) {
      case _OrientationKick.rotateLeft:
      case _OrientationKick.rotateRight:
        final pop = 1.0 - 0.10 * (value.abs() / 0.62).clamp(0.0, 1.0);
        return Matrix4.diagonal3Values(pop, pop, 1.0)..rotateZ(value);
      case _OrientationKick.flipHorizontal:
        final c = math.cos(value);
        final sx = c.abs() < 0.08 ? (c < 0 ? -0.08 : 0.08) : c;
        final sy = 1.0 - 0.08 * math.sin(value).abs();
        return Matrix4.diagonal3Values(sx, sy, 1.0);
      case _OrientationKick.flipVertical:
        final c = math.cos(value);
        final sy = c.abs() < 0.08 ? (c < 0 ? -0.08 : 0.08) : c;
        final sx = 1.0 - 0.08 * math.sin(value).abs();
        return Matrix4.diagonal3Values(sx, sy, 1.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final enabled = widget.onPressed != null;
    final fg = !enabled ? palette.text.withValues(alpha: .3) : palette.text;
    final bg = pressed && enabled
        ? palette.pressed
        : hovered && enabled
            ? palette.hover
            : null;
    return HoverTip(
      message: widget.tooltip,
      child: tinted(
        onTap: enabled ? _trigger : null,
        label: widget.tooltip,
        child: Container(
          height: Metrics.control,
          width: Metrics.control,
          decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(Metrics.radius)),
          child: Center(
            child: AnimatedBuilder(
              animation: _motion,
              child: AppIcon(widget.icon, size: Metrics.icon, color: fg),
              builder: (context, child) {
                if (!_motion.isAnimating && _motion.value == 0) return child!;
                return Transform(
                  alignment: Alignment.center,
                  transform: _glyphTransform(_motion.value),
                  child: child,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// The histogram, history, reset, export, More and the inspector.
class _EditGroup extends StatelessWidget {
  const _EditGroup({required this.commands, this.compact = false});
  final EditorCommands commands;

  /// The compact toolbar's buttons, at touch size.
  final bool compact;

  EditorModel get editor => commands.editor;

  @override
  Widget build(BuildContext context) {
    final doc = editor.active;
    final exporting = editor.exporting;
    final history = doc?.history;
    final size = compact ? Metrics.compactTouch : Metrics.control;
    final gap = SizedBox(width: compact ? 0 : Metrics.toolbarGap);
    final histogram = QuietButton(
      icon: 'histogram',
      tooltip: 'Histogram (H)',
      selected: doc != null && editor.histogramOpen,
      onPressed: doc != null ? editor.toggleHistogram : null,
    );
    // What Undo and Redo will change, as the Edit menu names it.
    final undo = QuietButton(
        icon: 'undo',
        tooltip: '${editor.history.undo} (${shortcutLabel('⌘Z')})',
        size: size,
        onPressed: (history?.past.isNotEmpty ?? false) && !exporting ? editor.undo : null);
    final redo = QuietButton(
        icon: 'redo',
        tooltip: '${editor.history.redo} (${shortcutLabel('⇧⌘Z')})',
        size: size,
        onPressed: (history?.future.isNotEmpty ?? false) && !exporting ? editor.redo : null);
    final reset = QuietButton(
        icon: 'reset',
        tooltip: 'Reset all edits',
        onPressed: doc != null && !exporting ? editor.resetEdit : null);
    // Exports running in the background (export_progress.dart).
    final progress = SpringSlot(
      child: editor.exporter.busy
          ? Row(mainAxisSize: MainAxisSize.min, children: [
              ExportProgressButton(editor: editor, size: size),
              gap,
            ])
          : null,
    );
    // A photograph another app sent goes back from the Export dialog (round_trip.dart), so
    // its Export is always spelled out.
    final sentBy = editor.roundTrips.of(doc)?.sender;
    final named = sentBy != null || (!compact && !_crowded(editor.layout.window));
    final export = ExportButton(
        editor: editor,
        label: named ? 'Export' : null,
        tooltip: sentBy != null
            ? 'Export to $sentBy or a file (${shortcutLabel('⌘E')})'
            : 'Export (${shortcutLabel('⌘E')})',
        size: size,
        onPressed: doc != null && editor.stocks.isNotEmpty && !exporting
            ? commands.actions.export
            : null);
    final more = Builder(
      key: moreOptionsKey,
      builder: (anchor) => QuietButton(
        icon: 'more',
        tooltip: 'More options',
        opensMenu: true,
        size: size,
        onPressed: () => showMoreOptions(anchor, commands),
      ),
    );
    // The compact row keeps what a phone reaches for; More holds the histogram and Reset, and
    // the rail below opens the panels.
    final loader = _EngineActivityIndicator(editor: editor, size: size, reserveSpace: !compact);
    if (compact) {
      return Row(mainAxisSize: MainAxisSize.min, children: [loader, undo, redo, progress, export, more]);
    }
    return Row(children: [
      loader,
      gap,
      histogram,
      Container(
        width: 1,
        height: 16,
        margin: const EdgeInsets.symmetric(horizontal: 3),
        color: Palette.of(context).border,
      ),
      undo,
      gap,
      redo,
      gap,
      reset,
      gap,
      progress,
      const SizedBox(width: 4),
      SpringSize(child: export),
      const SizedBox(width: 4),
      more,
      gap,
      QuietButton(
        icon: 'inspector',
        tooltip: 'Toggle adjustments',
        selected: editor.inspectorShown,
        onPressed: editor.layout.toggleInspector,
      ),
    ]);
  }
}

/// Small spinning loader on the right side of the top bar whenever the engine is working
/// (rendering, importing, negative calibration, auto timing, or exporting). Reserving a fixed
/// slot on desktop avoids horizontal button jitter while unmounting the ring when idle keeps
/// animation overhead at zero.
class _EngineActivityIndicator extends StatelessWidget {
  const _EngineActivityIndicator({
    required this.editor,
    required this.size,
    required this.reserveSpace,
  });

  final EditorModel editor;
  final double size;
  final bool reserveSpace;

  @override
  Widget build(BuildContext context) {
    final renderer = editor.renderer;
    final listenable = Listenable.merge([
      editor,
      if (renderer != null) renderer.working,
    ]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final active = (renderer?.working.value ?? false) ||
            editor.status != null ||
            editor.exporting ||
            editor.auto.busy ||
            editor.printTiming.busy ||
            editor.crop.autoCropping;
        final ring = SpringPresence(
          arriving: Springs.smooth,
          builder: (context, shown, child) =>
              FadeTransition(opacity: shown.drive(springUnit), child: child),
          child: !active
              ? null
              : HoverTip(
                  message: editor.status ?? 'Engine working…',
                  child: SizedBox(
                    width: size,
                    height: size,
                    child: const Center(
                      child: ProgressRing(
                        key: ValueKey('engine-activity-loader'),
                        size: 14,
                      ),
                    ),
                  ),
                ),
        );
        return reserveSpace ? SizedBox(width: size, height: size, child: ring) : ring;
      },
    );
  }
}

/// The More button, for the driver to open its menu.
final moreOptionsKey = GlobalKey(debugLabel: 'moreOptions');

/// The More menu: its sections in order, each closed by a divider.
void showMoreOptions(BuildContext anchor, EditorCommands commands) {
  final editor = commands.editor;
  final exporting = editor.exporting;
  final doc = editor.active;
  final noPhoto = doc == null || exporting;
  final imageOnlyDisabled = noPhoto || doc.isMovie;
  final auto = editor.auto;
  final presets = editor.presets;
  final steps = editor.history.timeline;
  void open(Panel panel) => editor.layout.choosePanel(panel);
  final sections = <List<MenuItem>>[
    // The compact toolbar's histogram and Reset.
    if (editor.layout.compact)
      [
        MenuItem(
          label: 'Histogram',
          icon: 'histogram',
          selection: MenuSelection.multiple,
          checked: editor.histogramOpen,
          onSelected: doc != null ? editor.toggleHistogram : null,
        ),
        MenuItem(
          label: 'Reset All Edits',
          icon: 'reset',
          onSelected: noPhoto ? null : editor.resetEdit,
        ),
      ],
    [
      MenuItem(
        label: 'Import Scanned Negative…',
        icon: 'negative',
        onSelected: editor.negatives.canImport ? editor.negatives.chooseNegatives : null,
      ),
      // The shown photograph, opened as the other kind (a scan another app sent, say).
      MenuItem(
        label: 'Read as Scanned Negative',
        icon: 'negative',
        selection: MenuSelection.multiple,
        checked: isNegative(editor.edit),
        onSelected: editor.canReadAsNegative
            ? () => editor.readAsNegative(!isNegative(editor.edit))
            : null,
      ),
      if (editor.engine?.opensPaths ?? true)
        MenuItem(
          label: 'Import Trichromatic Scan…',
          icon: 'negative',
          onSelected: editor.negatives.canMerge ? editor.negatives.chooseExposures : null,
        ),
      if (editor.filmPacks.available)
        MenuItem(
          label: 'Import Film Pack…',
          icon: 'film',
          onSelected: exporting ? null : () => chooseFilmPacks(editor),
        ),
    ],
    // Automatic adjustments: a mode, ticked while it is on.
    [
      MenuItem(
        label: auto.busy
            ? 'Cancel Auto Adjust'
            : editor.catalogue.control('autoAdjustment')['title'] as String,
        icon: auto.busy ? 'close' : 'autoAdjust',
        selection: MenuSelection.multiple,
        checked: auto.active,
        onSelected: auto.available ? auto.toggle : null,
      ),
    ],
    // Every step of the shown photograph's history, the one standing ticked.
    [
      MenuItem(
        label: 'Edit History',
        icon: 'undo',
        submenu: noPhoto
            ? const []
            : [
                for (final (i, title) in steps.titles.indexed)
                  MenuItem(
                    label: title,
                    selection: MenuSelection.single,
                    checked: i == steps.index,
                    onSelected: () => editor.history.goTo(i),
                  ),
              ],
      ),
    ],
    // Paste Settings and presets go onto every photo chosen in the strip.
    [
      MenuItem(
        label: 'Copy Settings…',
        icon: 'copySettings',
        description: mobilePlatform ? null : shortcutLabel('⌥⌘C'),
        onSelected: noPhoto ? null : commands.actions.copySettings,
      ),
      MenuItem(
        label: pasteTitle(editor.selection.chosen.length),
        icon: 'pasteSettings',
        description: mobilePlatform ? null : shortcutLabel('⌥⌘V'),
        onSelected: noPhoto || presets.copied == null ? null : presets.paste,
      ),
      MenuItem(label: 'Presets', icon: 'presets', submenu: [
        for (final preset in presets.list)
          MenuItem(
              label: preset.name,
              onSelected: noPhoto ? null : () => presets.applyPreset(preset.id)),
        if (presets.list.isNotEmpty) const MenuItem.divider(),
        MenuItem(label: 'Save Preset…', onSelected: noPhoto ? null : commands.actions.savePreset),
        MenuItem(
            label: 'Manage Presets…',
            onSelected: presets.list.isEmpty ? null : commands.actions.managePresets),
        MenuItem(label: 'Import Looks…', onSelected: exporting ? null : commands.actions.importLooks),
      ]),
    ],
    [
      MenuItem(
          label: 'Save edits…',
          icon: 'saveEdits',
          onSelected: noPhoto ? null : editor.keptEdits.saveFile),
      MenuItem(
          label: 'Load edits…',
          icon: 'loadEdits',
          onSelected: noPhoto ? null : editor.keptEdits.loadFile),
    ],
    [
      MenuItem(
        label: 'Selective',
        icon: 'selective',
        onSelected: imageOnlyDisabled || !offersPanel(editor.edit, Panel.selective.id)
            ? null
            : () => open(Panel.selective),
      ),
      if (editor.portrait.available)
        MenuItem(
          label: 'Portrait',
          icon: 'portrait',
          onSelected:
              exporting || !editor.portrait.canUse ? null : () => open(Panel.portrait),
        ),
      MenuItem(
        label: 'Crop',
        icon: 'crop',
        onSelected: imageOnlyDisabled ? null : () => open(Panel.crop),
      ),
      if (editor.negatives.canShowNegativeNow)
        MenuItem(
          label: 'Show Negative',
          icon: 'negative',
          selection: MenuSelection.multiple,
          checked: editor.negatives.showNegative,
          onSelected: noPhoto ? null : editor.negatives.toggleShowNegative,
        ),
      if (!mobilePlatform && !editor.gallery.phone) ...[
        MenuItem(
          label: 'Photo Strip',
          icon: 'photoStrip',
          selection: MenuSelection.multiple,
          checked: editor.stripShown,
          description: shortcutLabel('⌥⌘P'),
          onSelected: noPhoto ? null : editor.toggleStrip,
        ),
        MenuItem(
          label: editor.panelsHidden ? 'Show Panels' : 'Hide Panels',
          icon: 'sidebar',
          description: 'Tab',
          onSelected: exporting || !editor.canHidePanels
              ? null
              : () => editor.setPanelsHidden(!editor.panelsHidden),
        ),
      ],
      if (editor.supportsPipelineStages)
        MenuItem(label: 'Inspect pipeline', icon: 'pipeline', onSelected: () => open(Panel.pipeline)),
      if (kDebugMode && editor.negatives.negative != null)
        MenuItem(
          label: 'Frame Boundary Debug',
          icon: 'crop',
          onSelected: noPhoto ? null : () => open(Panel.frameDebug),
        ),
    ],
    [
      MenuItem(
        label: 'Settings…',
        icon: 'adjustments',
        onSelected: () => editor.dialogs.request(AppDialog.settings),
      ),
      if (editor.plugins.available)
        MenuItem(
          label: 'Plug-ins…',
          icon: 'export',
          onSelected: exporting ? null : () => editor.dialogs.request(AppDialog.plugins),
        ),
      if (!mobilePlatform)
        MenuItem(
          label: 'Keyboard shortcuts',
          icon: 'shortcuts',
          onSelected: () => editor.dialogs.request(AppDialog.shortcuts),
        ),
      if (kIsWeb)
        MenuItem(
          label: 'Browser support',
          icon: 'help',
          onSelected: () => editor.dialogs.request(AppDialog.support),
        )
      else
        MenuItem(
          label: 'What’s New',
          icon: 'info',
          onSelected: () => editor.dialogs.request(AppDialog.whatsNew),
        ),
    ],
    legalMenuItems(editor.catalogue),
  ];
  showMenu(anchor, alignEnd: true, width: 240, [
    for (final (i, section) in sections.where((s) => s.isNotEmpty).indexed) ...[
      if (i > 0) const MenuItem.divider(),
      ...section,
    ],
  ]);
}

/// The app's icon and wordmark, compact.
class FotufilmBrand extends StatelessWidget {
  const FotufilmBrand({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: Image.asset('assets/generated/app-icon.png',
            width: 24, height: 24, filterQuality: FilterQuality.medium),
      ),
      const SizedBox(width: 8),
      SvgPicture.asset(
        'assets/generated/fotufilm-wordmark.svg',
        width: 80,
        height: 16,
        colorFilter: ColorFilter.mode(
            palette.dark ? const Color(0xFFFFFFFF) : const Color(0xD9000000), BlendMode.srcIn),
      ),
    ]);
  }
}
