// The scan session over the library: the folder the rolls go into and the camera across the top,
// the camera's live view, and beside it the sharpness meter, the magnifier and the focus steps.
// The arrow keys step the focus while it is shown, and Space captures the frame, which is saved
// into the folder and joins the strip along the bottom as a positive. A click on a frame of the
// strip shows it in the live view's place on the editor's own canvas, to be magnified, cropped
// and printed on another medium from a floating bar of what can be done to it at once, while
// the live view goes on at the strip's end; the bar's Edit opens the frame in the editor, where
// Back to Scanning comes back here.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show Image;

import 'package:flutter/gestures.dart' show kPrimaryButton, kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/host_window.dart';
import '../../../model/crop.dart' show FrameMove;
import '../../../model/crop_geometry.dart' show validCrop;
import '../../../model/editor.dart';
import '../../../model/negative_document.dart' show isGenericNegativeId;
import '../../../model/scan_session.dart';
import '../../inspector/negative_panel.dart'
    show scanLightOptions, scannedUnderDetail, scannedWithDetail;
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import '../dialogs.dart';
import '../editing_dialogs.dart' show NameField;
import '../library/library_dialogs.dart' show showMenuAt;
import '../library/library_folders.dart' show Spinner;
import '../viewer.dart' show PhotoCanvas;

class ScanSessionView extends StatefulWidget {
  const ScanSessionView({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<ScanSessionView> createState() => _ScanSessionViewState();
}

class _ScanSessionViewState extends State<ScanSessionView> {
  ScanSession get scan => widget.editor.scan;
  final _keys = FocusNode(debugLabel: 'scan session');
  bool _wasOpen = false;

  /// The strip is the same one whether it is eased to its height or put there.
  final _strip = GlobalKey(debugLabel: 'scan strip');

  @override
  void initState() {
    super.initState();
    scan.addListener(_changed);
  }

  @override
  void dispose() {
    scan.removeListener(_changed);
    _keys.dispose();
    super.dispose();
  }

  void _changed() {
    setState(() {});
    // Shown, the session takes the keyboard: as it opens, and as it is come back to.
    final shown = scan.open && !scan.editing;
    if (shown && !_wasOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scan.open && !scan.editing) _keys.requestFocus();
      });
    }
    _wasOpen = shown;
  }

  /// Left and Right step the focus nearer and farther, five steps with Shift; minus and plus
  /// change the magnification; Space captures and R takes the last frame again. While a frame
  /// is shown in the live view's place, Left and Right go to the frames beside it, minus and
  /// plus magnify it, 0 fits it and 1 shows its pixels, C opens the crop, Return opens it in
  /// the editor and Escape goes back to the live view.
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final shown = scan.shown;
    final editor = widget.editor;
    // Undo and Redo are the shown frame's while the session has the keyboard.
    if (shown != null &&
        event.logicalKey == LogicalKeyboardKey.keyZ &&
        (keys.isMetaPressed || keys.isControlPressed) &&
        !keys.isAltPressed) {
      if (scan.lookedAt != null) keys.isShiftPressed ? editor.redo() : editor.undo();
      return KeyEventResult.handled;
    }
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (shown != null) {
      final cropping = scan.lookedAt != null && editor.crop.showing;
      switch (event.logicalKey) {
        case LogicalKeyboardKey.escape:
          // Out of the crop first, then back to the live view.
          if (event is KeyDownEvent) cropping ? editor.crop.done() : scan.show(null);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowLeft:
          scan.showBeside(-1);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowRight:
          scan.showBeside(1);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
          if (event is KeyDownEvent) cropping ? editor.crop.done() : scan.edit(shown);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.minus:
          if (scan.lookedAt != null) editor.zoomOut();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.equal || LogicalKeyboardKey.add:
          if (scan.lookedAt != null) editor.zoomIn();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.digit0:
          if (scan.lookedAt != null) editor.setZoom(null);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.digit1:
          if (scan.lookedAt != null) editor.setZoom(1);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyC:
          if (event is KeyDownEvent) scan.toggleCrop();
          return KeyEventResult.handled;
      }
    }
    if (event.logicalKey == LogicalKeyboardKey.keyA) {
      if (event is KeyDownEvent) scan.toggleArea();
      return KeyEventResult.handled;
    }
    if (scan.selectingArea &&
        (event.logicalKey == LogicalKeyboardKey.escape ||
            event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      if (event is KeyDownEvent) scan.toggleArea();
      return KeyEventResult.handled;
    }
    final times = keys.isShiftPressed ? 5 : 1;
    if (event.logicalKey == LogicalKeyboardKey.space) {
      // One press, one frame: a key held down does not fill the folder.
      if (event is KeyDownEvent) scan.capture();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyR) {
      if (event is KeyDownEvent && !keys.isShiftPressed) scan.retake();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyP && scan.canShowPositive) {
      if (event is KeyDownEvent) scan.setLivePositive(!scan.livePositive);
      return KeyEventResult.handled;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        scan.nudge(-1, times: times);
      case LogicalKeyboardKey.arrowRight:
        scan.nudge(1, times: times);
      case LogicalKeyboardKey.minus:
        scan.magnify(scan.magnification - 1);
      case LogicalKeyboardKey.equal || LogicalKeyboardKey.add:
        scan.magnify(scan.magnification + 1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    // Left for the editor, the session waits out of sight.
    if (!scan.open || scan.editing) return const SizedBox.shrink();
    final palette = Palette.of(context);
    final Widget strip = scan.captures.isNotEmpty
        ? _FrameStrip(key: _strip, scan: scan)
        : const SizedBox(width: double.infinity);
    return Focus(
      focusNode: _keys,
      onKeyEvent: _key,
      child: Listener(
        // A click anywhere in the session gives the arrow keys back to the focus.
        onPointerDown: (_) => _keys.requestFocus(),
        child: ColoredBox(
          color: palette.page,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Header(scan: scan),
              Container(height: 1, color: palette.border),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _LiveView(scan: scan)),
                    Container(width: 1, color: palette.border),
                    SizedBox(width: 272, child: _FocusPanel(scan: scan)),
                  ],
                ),
              ),
              // The strip comes up from the bottom with the first frame, and eases to another
              // height; a drag of its edge moves it with the pointer.
              if (scan.stripHeightDragged != null || MediaQuery.disableAnimationsOf(context))
                strip
              else
                AnimatedSize(
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: strip,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// How long a change in the session takes to show, in milliseconds; none where the system
/// asks for less motion.
Duration _motion(BuildContext context, int milliseconds) =>
    MediaQuery.disableAnimationsOf(context) ? Duration.zero : Duration(milliseconds: milliseconds);

/// The folder the rolls are scanned into, the camera, and Done.
class _Header extends StatelessWidget {
  const _Header({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final live = scan.camera == ScanCamera.live;
    final camera = switch (scan.camera) {
      // A camera over the network says so: its live view is the slower of the two.
      ScanCamera.live => '${scan.cameraName ?? 'Camera'}${scan.overNetwork ? ' · Network' : ''}',
      ScanCamera.connecting => 'Connecting…',
      ScanCamera.failed => 'Camera not ready',
      ScanCamera.searching => 'No camera',
    };
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Text(
            'Scan',
            style: editorText(context, size: TextSizes.section, weight: FontWeight.w700),
          ),
          const SizedBox(width: 16),
          // The folder takes the room left, so the camera and Done stay at the right.
          Expanded(
            child: Row(
              children: [
                AppIcon('folder', size: 16, color: palette.muted),
                const SizedBox(width: 6),
                Flexible(
                  child: HoverTip(
                    message: scan.folder,
                    child: Text(
                      _shortPath(scan.folder ?? ''),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: editorText(context, color: palette.muted),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                InlineButton(
                  'Change…',
                  tooltip: 'Scan into another folder',
                  onPressed: scan.chooseFolder,
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: live ? const Color(0xFF2DA55B) : palette.muted.withValues(alpha: .5),
            ),
          ),
          const SizedBox(width: 6),
          Text(camera, style: editorText(context, color: live ? palette.text : palette.muted)),
          const SizedBox(width: 16),
          PillButton('Done', variant: ButtonVariant.accent, onPressed: scan.close),
        ],
      ),
    );
  }

  /// The folder with its parent, which is how a roll's place is told apart: "Scans/2026".
  static String _shortPath(String path) {
    final parts = path.split('/').where((part) => part.isNotEmpty).toList();
    return parts.length <= 2 ? path : '…/${parts.sublist(parts.length - 2).join('/')}';
  }
}

/// The camera's live view, or what stands in for it: how to connect one, the cameras to choose
/// from, or why one is not showing. A frame of the strip that was clicked shows in its place
/// ([_ShownFrame]).
class _LiveView extends StatelessWidget {
  const _LiveView({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final shown = scan.shown;
    return ColoredBox(
      color: palette.canvas,
      child: Stack(
        children: [
          Positioned.fill(
            child: shown != null
                ? _ShownFrame(scan: scan, capture: shown)
                : Padding(padding: const EdgeInsets.all(16), child: _camera(context)),
          ),
          // The bar of the frame showing; it outlasts the frame by the moment it takes to go.
          Positioned(
            left: _ShownFrame._margin,
            right: _ShownFrame._margin,
            bottom: _ShownFrame._margin,
            height: _ShownFrame._bar,
            child: _ShownBarHost(scan: scan),
          ),
        ],
      ),
    );
  }

  Widget _camera(BuildContext context) => switch (scan.camera) {
    ScanCamera.live => ValueListenableBuilder(
      valueListenable: scan.frame,
      builder: (context, frame, _) => frame == null
          ? const _Notice(title: 'Starting the live view…')
          : _Picture(scan: scan, frame: frame),
    ),
    ScanCamera.connecting => _Notice(title: 'Connecting to ${scan.cameraName ?? 'the camera'}…'),
    ScanCamera.failed => _Notice(
      title: scan.problem ?? 'The camera could not be connected.',
      action: PillButton('Try Again', onPressed: scan.retry),
    ),
    ScanCamera.searching =>
      scan.cameras.length > 1
          ? _Notice(
              title: 'Choose a camera',
              action: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final camera in scan.cameras)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: PillButton(
                        // Where each is, when they are not all in one place: the same camera
                        // may be both on its cable and on the network.
                        scan.cameras.any((other) => other.connection != camera.connection)
                            ? '${camera.name} · ${camera.connection == 'network' ? 'Network' : 'USB'}'
                            : camera.name,
                        onPressed: () => scan.connect(camera.id),
                      ),
                    ),
                ],
              ),
            )
          : _Notice(
              title: 'Connect a camera',
              detail:
                  scan.problem ??
                  'Plug the camera in with a USB cable and switch it on, or join it to '
                      'this computer\'s Wi-Fi network. Its live view shows here as soon '
                      'as it is found.',
              action: InlineButton(
                key: cameraAddressButtonKey,
                scan.cameraAddress == null
                    ? 'Camera Address…'
                    : 'Camera Address: ${scan.cameraAddress}',
                tooltip: 'Say where a camera on the network is, if it is not found by itself',
                onPressed: () =>
                    showModal(context, (close) => _AddressDialog(scan: scan, onClose: close)),
              ),
            ),
  };
}

/// The frames captured in this session along the bottom, each as its positive, the newest at
/// the right and in view. A click shows a frame in the live view's place, and a click on the
/// frame showing brings the live view back. The strip's top edge drags to make the frames larger
/// or smaller; a double click puts it back.
class _FrameStrip extends StatefulWidget {
  const _FrameStrip({super.key, required this.scan});
  final ScanSession scan;

  @override
  State<_FrameStrip> createState() => _FrameStripState();
}

class _FrameStripState extends State<_FrameStrip> with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();

  /// The strip going to its end as a frame comes in there, from where it was.
  late final _toEnd = AnimationController(vsync: this, duration: const Duration(milliseconds: 300))
    ..addListener(_followEnd);
  double _from = 0;
  late final _hover = _PreviewHover(widget.scan);
  int _shown = 0;
  bool _overEdge = false;
  double _dragged = 0;

  ScanSession get scan => widget.scan;

  @override
  void initState() {
    super.initState();
    // The large picture stands over its frame: it goes as the frames move under it.
    _scroll.addListener(_hover.away);
  }

  @override
  void dispose() {
    _toEnd.dispose();
    _hover.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// The end moves out as the frame opens, so each step goes to where the end now is.
  void _followEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final end = _scroll.position.maxScrollExtent;
      final along = Curves.easeOutCubic.transform(_toEnd.value);
      _scroll.jumpTo(_from + (end - _from) * along);
    });
  }

  /// The frames the strip has shown, and those that came since it first showed, which come in
  /// with a move; the ones the folder already had are there at once.
  final _seen = <ScanCapture>{};
  final _entering = <ScanCapture>{};
  bool _first = true;

  void _note() {
    final now = scan.captures.toSet();
    _seen.removeWhere((capture) => !now.contains(capture));
    _entering.removeWhere((capture) => !now.contains(capture));
    final came = [
      for (final capture in scan.captures)
        if (_seen.add(capture)) capture,
    ];
    // One frame comes from the camera; many at once are another folder's, there as they are.
    if (!_first && came.length == 1) _entering.add(came.single);
    _first = false;
  }

  /// A frame that has just come is brought into view.
  void _follow() {
    _note();
    if (scan.captures.length == _shown) return;
    final came = scan.captures.length > _shown;
    _shown = scan.captures.length;
    if (!came) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _from = _scroll.position.pixels;
      _toEnd.forward(from: 0);
    });
  }

  @override
  Widget build(BuildContext context) {
    _follow();
    final palette = Palette.of(context);
    // The strip leaves the live view the better half of the window.
    final most = MediaQuery.sizeOf(context).height * .45;
    final height = (scan.stripHeightDragged ?? scan.stripHeight).clamp(
      ScanSession.stripHeightLeast,
      most < ScanSession.stripHeightLeast ? ScanSession.stripHeightLeast : most,
    );
    // What the strip's edge, padding and the name leave a picture; a short strip is all picture.
    final named = height >= 104;
    final pictureHeight = height - 19 - (named ? _StripFrame.nameHeight : 0);
    return SizedBox(
      key: frameStripKey,
      height: height,
      child: Stack(
        children: [
          Positioned.fill(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(height: 1, color: palette.border),
                Expanded(
                  child: ColoredBox(
                    color: palette.panel,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: ListView.separated(
                            controller: _scroll,
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                            itemCount: scan.captures.length,
                            separatorBuilder: (_, _) => const SizedBox(width: 10),
                            itemBuilder: (context, index) {
                              final capture = scan.captures[index];
                              return _StripFrame(
                                scan: scan,
                                hover: _hover,
                                capture: capture,
                                height: pictureHeight,
                                named: named,
                                // Once: a frame scrolled away and back is there at once.
                                enters: _entering.remove(capture),
                              );
                            },
                          ),
                        ),
                        // While a frame has the live view's place, the camera goes on at the
                        // strip's end, after the last frame and always in view. It opens out
                        // from the end and closes back into it.
                        AnimatedSwitcher(
                          duration: _motion(context, 220),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          layoutBuilder: (current, previous) => Stack(
                            alignment: Alignment.centerRight,
                            children: [...previous, ?current],
                          ),
                          transitionBuilder: (child, animation) => SizeTransition(
                            axis: Axis.horizontal,
                            alignment: Alignment.centerLeft,
                            sizeFactor: animation,
                            child: FadeTransition(opacity: animation, child: child),
                          ),
                          child: scan.shown == null
                              ? const SizedBox.shrink(key: ValueKey('no live tile'))
                              : Row(
                                  key: const ValueKey('live tile'),
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Container(width: 1, color: palette.border),
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(10, 10, 12, 8),
                                      child: _LiveTile(
                                        scan: scan,
                                        height: pictureHeight,
                                        named: named,
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          // The edge that resizes the strip, with the accent line while the pointer is on it.
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            height: Metrics.resizerHit,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeUpDown,
              onEnter: (_) => setState(() => _overEdge = true),
              onExit: (_) => setState(() => _overEdge = false),
              child: GestureDetector(
                key: frameStripEdgeKey,
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: (_) {
                  _hover.away();
                  _dragged = height;
                },
                onVerticalDragUpdate: (drag) {
                  _dragged -= drag.delta.dy;
                  scan.setStripHeight(
                    _dragged.clamp(ScanSession.stripHeightLeast, most),
                    keep: false,
                  );
                },
                onVerticalDragEnd: (_) => scan.setStripHeight(scan.stripHeightDragged ?? height),
                onDoubleTap: () => scan.setStripHeight(null),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    height: 2,
                    color: _overEdge ? palette.accent : const Color(0x00000000),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The live view at the end of the strip, for tests to find and press.
final liveTileKey = GlobalKey(debugLabel: 'live view tile');
final liveTileBorderKey = GlobalKey(debugLabel: 'live view tile border');

/// The camera's live view as the strip's last picture, while a frame is shown in its place:
/// the next frame can be set up, or seen to have moved, without leaving the one looked at. A
/// click brings the live view back.
///
/// It is told from the frames by its border: red while the camera's picture is live, breathing
/// slowly, with a red dot before its name.
class _LiveTile extends StatefulWidget {
  const _LiveTile({required this.scan, required this.height, required this.named});
  final ScanSession scan;
  final double height;
  final bool named;

  @override
  State<_LiveTile> createState() => _LiveTileState();
}

class _LiveTileState extends State<_LiveTile> with SingleTickerProviderStateMixin {
  /// The border's breath, in and out.
  late final _breath = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
    value: 1,
  );

  bool get _live => widget.scan.camera == ScanCamera.live;

  void _sync() {
    final breathes = _live && !MediaQuery.disableAnimationsOf(context);
    if (breathes && !_breath.isAnimating) {
      _breath.repeat(reverse: true);
    } else if (!breathes && _breath.isAnimating) {
      _breath.stop();
      _breath.value = 1;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_LiveTile old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final scan = widget.scan, height = widget.height;
    final live = _live;
    final red = palette.systemColors['Red'] ?? palette.accent;
    return HoverTip(
      message: 'Back to the live view (Esc)',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: liveTileKey,
          behavior: HitTestBehavior.opaque,
          onTap: () => scan.show(null),
          child: ValueListenableBuilder(
            valueListenable: scan.frame,
            builder: (context, frame, _) {
              final image = live ? frame?.image : null;
              final width = height * (image == null ? 3 / 2 : image.width / image.height);
              final picture = image != null
                  ? RawImage(image: image, fit: BoxFit.cover, filterQuality: FilterQuality.medium)
                  : Center(
                      child: live || scan.camera == ScanCamera.connecting
                          ? Spinner(color: palette.muted, size: 16)
                          : AppIcon('negatives', size: 20, color: palette.muted),
                    );
              return SizedBox(
                width: width,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: width,
                      height: height,
                      child: AnimatedBuilder(
                        animation: _breath,
                        // A gap inside the red sets it off from the picture.
                        child: Padding(padding: EdgeInsets.all(live ? 3 : 1), child: picture),
                        builder: (context, child) => DecoratedBox(
                          key: liveTileBorderKey,
                          decoration: BoxDecoration(
                            color: palette.canvas,
                            border: live
                                ? Border.all(
                                    color: red.withValues(alpha: .4 + .6 * _breath.value),
                                    width: 2,
                                  )
                                : Border.all(color: palette.border),
                          ),
                          child: child,
                        ),
                      ),
                    ),
                    if (widget.named)
                      SizedBox(
                        height: _StripFrame.nameHeight,
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (live)
                                Container(
                                  width: 5,
                                  height: 5,
                                  margin: const EdgeInsets.only(right: 4, bottom: 3),
                                  decoration: BoxDecoration(color: red, shape: BoxShape.circle),
                                ),
                              Flexible(
                                child: Text(
                                  'Live View',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: editorText(
                                    context,
                                    size: TextSizes.label,
                                    color: palette.muted,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// When the large picture of a strip frame shows: a moment after the pointer rests on the
/// frame, and until a moment after it has left both the frame and the picture, so the pointer
/// can cross from one to the other.
class _PreviewHover {
  _PreviewHover(this.scan);
  final ScanSession scan;
  Timer? _timer;

  static const _rest = Duration(milliseconds: 220), _leave = Duration(milliseconds: 260);

  /// The pointer is on a frame. With a picture already showing, the next shows sooner.
  void over(ScanCapture frame) {
    _timer?.cancel();
    if (identical(scan.previewed, frame)) return;
    _timer = Timer(scan.previewed == null ? _rest : const Duration(milliseconds: 90), () {
      scan.preview(frame);
    });
  }

  /// The pointer is on the picture showing.
  void stay() => _timer?.cancel();

  /// The pointer left a frame or the picture.
  void left() {
    _timer?.cancel();
    _timer = Timer(_leave, () => scan.preview(null));
  }

  /// The picture goes now: its frame moved, or was opened.
  void away() {
    _timer?.cancel();
    scan.preview(null);
  }

  void dispose() => _timer?.cancel();
}

/// A captured frame's positive as it shows: with the turn or flip its next develop brings
/// already made on the picture it has.
class _Positive extends StatefulWidget {
  const _Positive(this.capture, {super.key, this.fit = BoxFit.cover});
  final ScanCapture capture;
  final BoxFit fit;

  /// What tells one picture of a frame from the next: the positive, and how it is turned.
  static Key keyOf(ScanCapture capture) =>
      ValueKey((identityHashCode(capture.positive), capture.turns, capture.mirrored));

  @override
  State<_Positive> createState() => _PositiveState();
}

/// The positive as it was when this was built, held by a handle of its own: the session lets
/// its picture go as soon as the frame has another, and this one fades out after that.
class _PositiveState extends State<_Positive> {
  ui.Image? _image;
  ui.Image? _from;
  late int _turns;
  late bool _mirrored;

  @override
  void initState() {
    super.initState();
    _take();
  }

  void _take() {
    final capture = widget.capture;
    _image?.dispose();
    _from = capture.positive;
    _image = capture.positive?.clone();
    _turns = capture.turns;
    _mirrored = capture.mirrored;
  }

  @override
  void didUpdateWidget(_Positive old) {
    super.didUpdateWidget(old);
    // Under a key of its picture this stays as it is; without one it follows the frame.
    if (widget.key != null) return;
    final capture = widget.capture;
    if (!identical(capture.positive, _from) ||
        capture.turns != _turns ||
        capture.mirrored != _mirrored) {
      _take();
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotatedBox(
    // The frame's turns are to the left; the box turns to the right.
    quarterTurns: (4 - _turns) % 4,
    child: Transform.flip(
      flipX: _mirrored,
      child: RawImage(image: _image, fit: widget.fit, filterQuality: FilterQuality.medium),
    ),
  );
}

/// One captured frame in the strip: its positive as tall as the strip allows, and under it its
/// name where there is room. The pointer resting on it shows it large ([_FramePreview]).
class _StripFrame extends StatefulWidget {
  const _StripFrame({
    required this.scan,
    required this.hover,
    required this.capture,
    required this.height,
    required this.named,
    this.enters = false,
  });
  final ScanSession scan;
  final _PreviewHover hover;
  final ScanCapture capture;

  /// Whether the frame has just come: it opens out of the strip's end and fades in.
  final bool enters;

  /// The picture's height; its width follows from its shape.
  final double height;
  final bool named;

  /// The room the name takes under the picture.
  static const nameHeight = 18.0;

  @override
  State<_StripFrame> createState() => _StripFrameState();
}

class _StripFrameState extends State<_StripFrame> with SingleTickerProviderStateMixin {
  final _portal = OverlayPortalController();
  bool _over = false;

  /// The frame coming into the strip: 0 not there yet, 1 in its place.
  late final _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
    value: widget.enters ? 0 : 1,
  );

  @override
  void initState() {
    super.initState();
    _need();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_enter.value < 1 && !_enter.isAnimating) {
      MediaQuery.disableAnimationsOf(context) ? _enter.value = 1 : _enter.forward();
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_StripFrame old) {
    super.didUpdateWidget(old);
    if (!identical(old.capture, widget.capture)) _need();
  }

  /// The frame is in view: a picture the folder already had is developed now.
  void _need() {
    final capture = widget.capture;
    // After this frame: asking changes nothing on screen, but the session may tell its listeners.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.scan.need(capture);
    });
  }

  /// The large picture shows for the frame the session says, whoever said so.
  void _follow() {
    final wanted = identical(widget.scan.previewed, widget.capture);
    if (wanted == _portal.isShowing) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final wanted = identical(widget.scan.previewed, widget.capture);
      if (wanted == _portal.isShowing) return;
      wanted ? _portal.show() : _portal.hide();
    });
  }

  /// The frame's menu, at the pointer: what its large picture offers, and what is the
  /// frame's alone.
  void _menu(Offset position) {
    final scan = widget.scan, capture = widget.capture;
    widget.hover.away();
    void Function()? move(FrameMove move) =>
        capture.edit == null ? null : () => scan.move(capture, move);
    final last = scan.captures.isNotEmpty && identical(scan.captures.last, capture);
    showMenuAt(context, position, width: 200, [
      identical(scan.shown, capture)
          ? MenuItem(label: 'Live View', onSelected: () => scan.show(null))
          : MenuItem(label: 'Show', onSelected: () => scan.show(capture)),
      MenuItem(label: 'Edit', onSelected: () => scan.edit(capture)),
      const MenuItem.divider(),
      MenuItem(label: 'Turn Left', onSelected: move(FrameMove.left)),
      MenuItem(label: 'Turn Right', onSelected: move(FrameMove.right)),
      MenuItem(label: 'Flip Left for Right', onSelected: move(FrameMove.mirror)),
      MenuItem(label: 'Flip Top for Bottom', onSelected: move(FrameMove.upsideDown)),
      if (last && !capture.earlier) ...[
        const MenuItem.divider(),
        MenuItem(label: 'Retake', detail: 'R', onSelected: scan.canRetake ? scan.retake : null),
      ],
      if (HostWindow.showsFiles) ...[
        const MenuItem.divider(),
        MenuItem(
          label: HostWindow.revealLabel,
          onSelected: () => HostWindow.reveal([capture.path]),
        ),
      ],
    ]);
  }

  /// A press with the secondary button, or with Control held, asks for the menu.
  static bool _asksForMenu(int buttons) {
    final keys = HardwareKeyboard.instance;
    return buttons == kSecondaryButton ||
        (buttons == kPrimaryButton && keys.isControlPressed && !keys.isMetaPressed);
  }

  bool _menuPress = false;

  @override
  Widget build(BuildContext context) {
    _follow();
    final palette = Palette.of(context);
    final capture = widget.capture;
    final positive = capture.positive;
    final shape = capture.shape ?? 3 / 2;
    final lit =
        _over || identical(widget.scan.previewed, capture) || identical(widget.scan.shown, capture);
    // The border takes the accent, and the picture comes and changes, with a fade.
    final picture = AnimatedContainer(
      duration: _motion(context, 140),
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        color: palette.canvas,
        border: Border.all(color: lit ? palette.accent : palette.border, width: lit ? 2 : 1),
      ),
      padding: EdgeInsets.all(lit ? 2 : 1),
      child: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedSwitcher(
            duration: _motion(context, 240),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            layoutBuilder: (current, previous) =>
                Stack(fit: StackFit.expand, children: [...previous, ?current]),
            child: positive != null
                ? _Positive(capture, key: _Positive.keyOf(capture))
                : Center(
                    key: ValueKey(capture.developing),
                    child: capture.developing
                        ? Spinner(color: palette.muted, size: 16)
                        : AppIcon('negatives', size: 20, color: palette.muted),
                  ),
          ),
          // Its edit changed: the picture on show is being developed again.
          Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: AnimatedOpacity(
                duration: _motion(context, 160),
                opacity: positive != null && capture.refreshing ? 1 : 0,
                child: positive != null && capture.refreshing
                    ? Spinner(color: palette.onSelected, size: 12)
                    : const SizedBox(width: 12, height: 12),
              ),
            ),
          ),
        ],
      ),
    );
    final curved = CurvedAnimation(parent: _enter, curve: Curves.easeOutCubic);
    // A frame just taken opens out of the strip's end, its picture fading in.
    return SizeTransition(
      axis: Axis.horizontal,
      alignment: Alignment.centerLeft,
      sizeFactor: curved,
      child: FadeTransition(opacity: curved, child: _frame(context, picture, shape)),
    );
  }

  Widget _frame(BuildContext context, Widget picture, double shape) {
    final palette = Palette.of(context);
    final capture = widget.capture;
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: (overlay) {
        // Where the frame is in the window, which the large picture stands over.
        final box = context.findRenderObject() as RenderBox?;
        final within = Overlay.of(context).context.findRenderObject() as RenderBox?;
        if (box == null || within == null || !box.attached || !box.hasSize) {
          return const SizedBox.shrink();
        }
        final frame = box.localToGlobal(Offset.zero, ancestor: within) & box.size;
        return Positioned.fill(
          child: _FramePreview(
            scan: widget.scan,
            hover: widget.hover,
            capture: capture,
            frame: frame,
          ),
        );
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          setState(() => _over = true);
          widget.hover.over(capture);
        },
        onExit: (_) {
          setState(() => _over = false);
          widget.hover.left();
        },
        child: Listener(
          onPointerDown: (event) {
            _menuPress = _asksForMenu(event.buttons);
            if (_menuPress) _menu(event.position);
          },
          child: GestureDetector(
            key: ValueKey('strip frame ${capture.path}'),
            behavior: HitTestBehavior.opaque,
            onTap: () {
              // A press that asked for the menu is not also a click.
              if (_menuPress) return;
              widget.hover.away();
              // The frame showing gives the live view back.
              widget.scan.show(identical(widget.scan.shown, capture) ? null : capture);
            },
            // A frame turned, cropped or read at last takes its new shape with an ease, and
            // the frames after it move over as it does.
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: shape),
              duration: _motion(context, 240),
              curve: Curves.easeOutCubic,
              builder: (context, shape, _) => SizedBox(
                width: widget.height * shape,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(width: widget.height * shape, height: widget.height, child: picture),
                    if (widget.named)
                      SizedBox(
                        height: _StripFrame.nameHeight,
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: Text(
                            capture.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: editorText(context, size: TextSizes.label, color: palette.muted),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The large picture of a strip frame, for tests to find, and its buttons to press.
final framePreviewKey = GlobalKey(debugLabel: 'frame preview');
final previewEditKey = GlobalKey(debugLabel: 'preview edit');
final previewMoveKeys = {
  for (final move in FrameMove.values) move: GlobalKey(debugLabel: 'preview ${move.name}'),
};

/// A strip frame shown large over the strip while the pointer is on it: along its top what
/// can be done to it at once (turn it left or right, flip it left for right or top for
/// bottom) and Edit, which opens it in the editor; under them its positive, which a click
/// shows in the live view's place.
class _FramePreview extends StatelessWidget {
  const _FramePreview({
    required this.scan,
    required this.hover,
    required this.capture,
    required this.frame,
  });
  final ScanSession scan;
  final _PreviewHover hover;
  final ScanCapture capture;

  /// The strip frame's place in the overlay.
  final Rect frame;

  /// The room its bar takes, the gap to its frame, and the room it leaves at the window's edge.
  static const _bar = 44.0, _gap = 6.0, _margin = 8.0;

  /// The longest its picture is in a small window and in the largest, and the narrowest the
  /// bar can be.
  static const _long = 560.0, _longMost = 1200.0, _narrowest = 320.0;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final muted = editorText(context, color: palette.muted);
    final positive = capture.positive;
    return LayoutBuilder(
      builder: (context, window) {
        // As large as the room over the strip allows, in the picture's own shape.
        final shape = capture.shape ?? 3 / 2;
        // Large for the window it is in: a share of a large window's room.
        final longest = math
            .min(window.maxWidth * .45, window.maxHeight * .6)
            .clamp(_long, _longMost)
            .toDouble();
        final roomHigh = math.max(120.0, frame.top - _gap - _margin - _bar);
        final roomWide = math.max(_narrowest, window.maxWidth - 2 * _margin);
        var high = math.min(roomHigh, shape >= 1 ? longest / shape : longest);
        var wide = high * shape;
        if (wide > roomWide) {
          wide = roomWide;
          high = wide / shape;
        }
        final width = math.max(wide, math.min(_narrowest, roomWide));
        final left = (frame.center.dx - width / 2).clamp(
          _margin,
          math.max(_margin, window.maxWidth - _margin - width),
        );
        final top = math.max(_margin, frame.top - _gap - _bar - high);

        Widget move(FrameMove move, String tip, Widget Function(Widget icon) turned) => HoverTip(
          message: tip,
          child: turned(
            QuietButton(
              key: previewMoveKeys[move],
              icon: move == FrameMove.left || move == FrameMove.right ? 'rotate' : 'flip',
              onPressed: capture.edit == null ? null : () => scan.move(capture, move),
            ),
          ),
        );

        return Stack(
          children: [
            Positioned(
              left: left.toDouble(),
              top: top,
              width: width,
              child: MouseRegion(
                onEnter: (_) => hover.stay(),
                onExit: (_) => hover.left(),
                child: Appear(
                  rise: 4,
                  duration: const Duration(milliseconds: 120),
                  child: PopoverSurface(
                    key: framePreviewKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: _bar,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Row(
                              children: [
                                move(FrameMove.left, 'Turn left', (icon) => icon),
                                move(
                                  FrameMove.right,
                                  'Turn right',
                                  (icon) => Transform.flip(flipX: true, child: icon),
                                ),
                                move(FrameMove.mirror, 'Flip left for right', (icon) => icon),
                                move(
                                  FrameMove.upsideDown,
                                  'Flip top for bottom',
                                  (icon) => RotatedBox(quarterTurns: 1, child: icon),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    capture.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: muted,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                HoverTip(
                                  message: 'Open the frame in the editor',
                                  child: PillButton(
                                    'Edit',
                                    key: previewEditKey,
                                    variant: ButtonVariant.accent,
                                    onPressed: () {
                                      hover.away();
                                      scan.edit(capture);
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            hover.away();
                            scan.show(capture);
                          },
                          child: ColoredBox(
                            color: palette.canvas,
                            child: SizedBox(
                              height: high,
                              child: positive != null
                                  ? Center(
                                      child: SizedBox(
                                        width: wide,
                                        height: high,
                                        child: _Positive(capture, fit: BoxFit.contain),
                                      ),
                                    )
                                  : Center(
                                      child: capture.developing
                                          ? Spinner(color: palette.muted, size: 18)
                                          : Padding(
                                              padding: const EdgeInsets.all(16),
                                              child: Text(
                                                capture.problem ??
                                                    'Its positive could not be developed.',
                                                textAlign: TextAlign.center,
                                                style: muted,
                                              ),
                                            ),
                                    ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The frame shown in the live view's place and its bar, for tests to find, and the bar's
/// buttons to press.
final shownFrameKey = GlobalKey(debugLabel: 'shown frame');
final shownBarKey = GlobalKey(debugLabel: 'shown frame bar');
final shownEditKey = GlobalKey(debugLabel: 'shown edit');
final shownLiveKey = GlobalKey(debugLabel: 'shown live view');
final shownBeforeKey = GlobalKey(debugLabel: 'shown before');
final shownAfterKey = GlobalKey(debugLabel: 'shown after');
final shownRetakeKey = GlobalKey(debugLabel: 'shown retake');
final shownMoveKeys = {
  for (final move in FrameMove.values) move: GlobalKey(debugLabel: 'shown ${move.name}'),
};

final shownCanvasKey = GlobalKey(debugLabel: 'shown canvas');
final shownZoomOutKey = GlobalKey(debugLabel: 'shown zoom out');
final shownZoomKey = GlobalKey(debugLabel: 'shown zoom');
final shownZoomInKey = GlobalKey(debugLabel: 'shown zoom in');
final shownCropKey = GlobalKey(debugLabel: 'shown crop');
final shownCropRatioKey = GlobalKey(debugLabel: 'shown crop ratio');
final shownCropResetKey = GlobalKey(debugLabel: 'shown crop reset');
final shownCropDoneKey = GlobalKey(debugLabel: 'shown crop done');
final shownMediumKey = GlobalKey(debugLabel: 'shown medium');

/// The choice that prints the frame on its film's own medium.
const _matchFilm = '\u0000film';

/// A frame of the strip in the live view's place, on the editor's own canvas once the editor
/// has it open (its positive stands in until then): scrolled and pinched to the scan's pixels,
/// cropped with the crop tool, printed on the output medium chosen. Floating under it, a bar of
/// what can be done to it at once: the frames beside it, the magnification, its turns and
/// flips, the crop, the output medium, Retake where it is the last captured, its file in the
/// Finder, Edit, which opens it in the editor with everything else, and the live view again.
/// With the crop open the bar is the crop's: its shape, the turns, Reset and Done.
class _ShownFrame extends StatelessWidget {
  const _ShownFrame({required this.scan, required this.capture});
  final ScanSession scan;
  final ScanCapture capture;

  /// The room the bar takes under the picture, and the room around both: the canvas ends where
  /// the bar begins, and fits the frame that far inside itself (ViewState.fitInset).
  static const _bar = 44.0, _margin = ViewState.fitInset;

  @override
  Widget build(BuildContext context) =>
      // The editor tells when it has the frame open, and a picture of it.
      ListenableBuilder(listenable: scan.editor, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final editor = scan.editor;
    final doc = scan.lookedAt;
    return Padding(
      padding: const EdgeInsets.only(bottom: _bar + _margin),
      child: LayoutBuilder(
        builder: (context, box) {
          final size = box.biggest;
          final dpr = MediaQuery.devicePixelRatioOf(context);
          // The room the frame has here is what the editor develops it for; layout may
          // not notify, so after it.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (scan.looking) editor.updateViewer(size, dpr);
          });
          // The editor's canvas once it has a picture of the frame to show.
          if (doc != null &&
              (doc.preview != null || doc.previewImage != null || doc.importPicture != null)) {
            return PhotoCanvas(key: shownCanvasKey, editor: editor, doc: doc);
          }
          // Where the canvas will fit it.
          return Padding(padding: const EdgeInsets.all(_margin), child: _standIn(context));
        },
      ),
    );
  }

  /// The frame's positive from the strip, until the editor has the frame open.
  Widget _standIn(BuildContext context) {
    final palette = Palette.of(context);
    if (capture.positive == null) {
      return Center(
        key: shownFrameKey,
        child: capture.developing
            ? Spinner(color: palette.muted, size: 20)
            : Text(
                capture.problem ?? 'Its positive could not be developed.',
                textAlign: TextAlign.center,
                style: editorText(context, color: palette.muted),
              ),
      );
    }
    return Center(
      child: AspectRatio(
        key: shownFrameKey,
        aspectRatio: capture.shape ?? 3 / 2,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _Positive(capture, fit: BoxFit.contain),
            // Its edit changed: the picture on show is being developed again.
            if (capture.refreshing)
              Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Spinner(color: palette.onSelected, size: 16),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Keeps the bar of the frame showing under it: the bar rises into place as a frame comes on
/// show, stays as one frame gives way to another, and sinks away as the live view comes back.
class _ShownBarHost extends StatefulWidget {
  const _ShownBarHost({required this.scan});
  final ScanSession scan;

  @override
  State<_ShownBarHost> createState() => _ShownBarHostState();
}

class _ShownBarHostState extends State<_ShownBarHost> with SingleTickerProviderStateMixin {
  late final _in = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
    reverseDuration: const Duration(milliseconds: 160),
  )..addStatusListener(_settled);
  late final _eased = CurvedAnimation(
    parent: _in,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );
  late final _rise = Tween(begin: const Offset(0, .4), end: Offset.zero).animate(_eased);

  /// The frame the bar is of, kept while the bar goes.
  ScanCapture? _last;
  bool _syncing = false;

  void _settled(AnimationStatus status) {
    // Gone: nothing is left of it.
    if (status == AnimationStatus.dismissed && mounted && !_syncing) setState(() {});
  }

  void _sync() {
    _syncing = true;
    final shown = widget.scan.shown;
    final still = MediaQuery.disableAnimationsOf(context);
    if (shown != null) {
      _last = shown;
      if (still) {
        _in.value = 1;
      } else if (_in.status != AnimationStatus.forward && !_in.isCompleted) {
        _in.forward();
      }
    } else if (still || _last == null) {
      _in.value = 0;
    } else if (_in.status != AnimationStatus.reverse && !_in.isDismissed) {
      _in.reverse();
    }
    _syncing = false;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_ShownBarHost old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _eased.dispose();
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shown = widget.scan.shown;
    final of = shown ?? (_in.isDismissed ? null : _last);
    if (of == null) return const SizedBox.shrink();
    return IgnorePointer(
      // Going, it is no longer pressed.
      ignoring: shown == null,
      child: FadeTransition(
        opacity: _eased,
        child: SlideTransition(
          position: _rise,
          child: _ShownBar(scan: widget.scan, capture: of),
        ),
      ),
    );
  }
}

/// The bar floating under the frame showing: what can be done to the frame at once, or, with
/// the crop open, the crop's shape, the turns, Reset and Done. It eases to the width of what
/// it holds, which fades in.
class _ShownBar extends StatelessWidget {
  const _ShownBar({required this.scan, required this.capture});
  final ScanSession scan;
  final ScanCapture capture;

  @override
  Widget build(BuildContext context) =>
      // The magnification, the crop and the medium are the editor's to tell of.
      ListenableBuilder(listenable: scan.editor, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final palette = Palette.of(context);
    final muted = editorText(context, color: palette.muted);
    final editor = scan.editor;
    final doc = scan.lookedAt;
    final cropping = doc != null && editor.crop.showing;
    final at = scan.captures.indexOf(capture);
    final last = at == scan.captures.length - 1;

    Widget move(FrameMove move, String tip, Widget Function(Widget icon) turned) => HoverTip(
      message: tip,
      child: turned(
        QuietButton(
          key: shownMoveKeys[move],
          icon: move == FrameMove.left || move == FrameMove.right ? 'rotate' : 'flip',
          onPressed: capture.edit == null ? null : () => scan.move(capture, move),
        ),
      ),
    );
    Widget rule() => Container(
      width: 1,
      height: 20,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: palette.border,
    );
    final moves = [
      move(FrameMove.left, 'Turn left', (icon) => icon),
      move(FrameMove.right, 'Turn right', (icon) => Transform.flip(flipX: true, child: icon)),
      move(FrameMove.mirror, 'Flip left for right', (icon) => icon),
      move(
        FrameMove.upsideDown,
        'Flip top for bottom',
        (icon) => RotatedBox(quarterTurns: 1, child: icon),
      ),
    ];

    // On each side of the turns and flips, which both bars have and which stay where they are.
    final List<Widget> before, after;
    if (cropping) {
      before = [
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 8),
          child: Text('Crop', style: muted),
        ),
        HoverTip(
          message: 'The crop\'s shape',
          child: SizedBox(
            width: 116,
            // The field alone, in the bar's middle.
            height: Metrics.control,
            child: PickerField<String>(
              key: shownCropRatioKey,
              value: editor.crop.ratio,
              options: [
                for (final ratio in editor.crop.ratioChoices)
                  PickerOption(ratio, switch (ratio) {
                    'free' => 'Free',
                    'original' => 'Original',
                    _ => ratio,
                  }),
              ],
              onChanged: editor.crop.setRatio,
            ),
          ),
        ),
      ];
      after = [
        QuietButton(
          key: shownCropResetKey,
          icon: 'reset',
          tooltip: 'Reset the crop: the whole frame, unturned',
          onPressed: editor.crop.reset,
        ),
        const SizedBox(width: 6),
        HoverTip(
          message: 'Show the cropped frame (Return)',
          child: PillButton(
            'Done',
            key: shownCropDoneKey,
            variant: ButtonVariant.accent,
            onPressed: editor.crop.done,
          ),
        ),
      ];
    } else {
      final media = scan.media;
      before = [
        QuietButton(
          key: shownBeforeKey,
          icon: 'chevronLeft',
          tooltip: 'The frame before (Left)',
          onPressed: at > 0 ? () => scan.showBeside(-1) : null,
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 96, maxWidth: 220),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              capture.name,
              maxLines: 1,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: muted,
            ),
          ),
        ),
        QuietButton(
          key: shownAfterKey,
          icon: 'chevronRight',
          tooltip: 'The frame after (Right)',
          onPressed: last ? null : () => scan.showBeside(1),
        ),
        rule(),
        QuietButton(
          key: shownZoomOutKey,
          icon: 'minus',
          tooltip: 'Smaller (−)',
          onPressed: doc != null && editor.zoomed ? editor.zoomOut : null,
        ),
        SizedBox(
          width: 54,
          child: QuietButton(
            key: shownZoomKey,
            label: doc != null && editor.zoomed ? '${(editor.scale * 100).round()}%' : 'Fit',
            tooltip: doc != null && editor.zoomed
                ? 'Fit the frame (0)'
                : 'The scan\'s own pixels (1). Scroll to move about, pinch or hold ⌘ and '
                      'scroll to magnify.',
            onPressed: doc == null ? null : () => editor.setZoom(editor.zoomed ? null : 1),
          ),
        ),
        QuietButton(
          key: shownZoomInKey,
          icon: 'plus',
          tooltip: 'Larger (+)',
          onPressed: doc != null && editor.scale < ViewState.maxZoom ? editor.zoomIn : null,
        ),
      ];
      after = [
        QuietButton(
          key: shownCropKey,
          icon: 'crop',
          tooltip: 'Crop (C)',
          onPressed: doc == null ? null : scan.toggleCrop,
        ),
        const SizedBox(width: 4),
        HoverTip(
          message: 'Output medium: what the frame is printed on',
          child: SizedBox(
            width: 176,
            // The field alone, in the bar's middle.
            height: Metrics.control,
            child: PickerField<String>(
              key: shownMediumKey,
              enabled: doc != null,
              value: scan.mediumMatchesFilm ? _matchFilm : scan.medium ?? '',
              placeholder: 'Output medium',
              options: [
                if (scan.canMatchFilm) const PickerOption(_matchFilm, 'Match Film'),
                for (final medium in media) PickerOption(medium.id, medium.name),
              ],
              onChanged: (choice) => scan.setMedium(choice == _matchFilm ? null : choice),
            ),
          ),
        ),
        if ((last && !capture.earlier) || HostWindow.showsFiles) rule(),
        if (last && !capture.earlier)
          QuietButton(
            key: shownRetakeKey,
            icon: 'refresh',
            tooltip: 'Retake: take the picture again in place of this frame (R)',
            onPressed: scan.canRetake ? scan.retake : null,
          ),
        if (HostWindow.showsFiles)
          QuietButton(
            icon: 'locate',
            tooltip: HostWindow.revealLabel,
            onPressed: () => HostWindow.reveal([capture.path]),
          ),
        rule(),
        HoverTip(
          message: 'Open the frame in the editor (Return)',
          child: PillButton(
            'Edit',
            key: shownEditKey,
            variant: ButtonVariant.accent,
            onPressed: () => scan.edit(capture),
          ),
        ),
        const SizedBox(width: 6),
        QuietButton(
          key: shownLiveKey,
          icon: 'close',
          tooltip: 'Back to the live view (Esc)',
          onPressed: () => scan.show(null),
        ),
      ];
    }

    // The crop's bar takes the frame's place around the turns and flips: each side fades to
    // what it now holds and eases to its width, the turns and flips moving over between them.
    Widget side(List<Widget> children, Alignment toward) => _Morph(
      id: cropping,
      toward: toward,
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
    return Center(
      child: PopoverSurface(
        key: shownBarKey,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          // A narrow window scrolls the bar rather than cutting its end off.
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              height: _ShownFrame._bar,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  side(before, Alignment.centerRight),
                  rule(),
                  ...moves,
                  rule(),
                  side(after, Alignment.centerLeft),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// What it holds gives way to what it holds next, told apart by `id`: the old fades out as the
/// new fades in, and its width eases from the one to the other, both kept against the side
/// they are `toward`.
class _Morph extends StatefulWidget {
  const _Morph({required this.id, required this.toward, required this.child});
  final Object id;
  final Alignment toward;
  final Widget child;

  @override
  State<_Morph> createState() => _MorphState();
}

class _MorphState extends State<_Morph> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
    value: 1,
  )..addStatusListener(_settled);
  late final _out = CurvedAnimation(
    parent: ReverseAnimation(_t),
    curve: const Interval(.5, 1, curve: Curves.easeIn),
  );
  late final _in = CurvedAnimation(
    parent: _t,
    curve: const Interval(.35, 1, curve: Curves.easeOut),
  );

  /// What it held, while that goes; only ever the one.
  Widget? _old;
  Object? _oldId;

  void _settled(AnimationStatus status) {
    if (status == AnimationStatus.completed && mounted && _old != null) {
      setState(() => _old = null);
    }
  }

  @override
  void didUpdateWidget(_Morph old) {
    super.didUpdateWidget(old);
    if (old.id == widget.id) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _old = null;
      _t.value = 1;
      return;
    }
    _old = old.child;
    _oldId = old.id;
    _t.forward(from: 0);
  }

  @override
  void dispose() {
    _out.dispose();
    _in.dispose();
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final old = _old;
    final held = Stack(
      clipBehavior: Clip.none,
      alignment: widget.toward,
      children: [
        if (old != null)
          // Out of the layout, at its own width, and no longer pressed.
          Positioned.fill(
            key: ValueKey(_oldId),
            child: IgnorePointer(
              child: FadeTransition(
                opacity: _out,
                child: OverflowBox(
                  minWidth: 0,
                  maxWidth: double.infinity,
                  alignment: widget.toward,
                  child: old,
                ),
              ),
            ),
          ),
        FadeTransition(key: ValueKey(widget.id), opacity: _in, child: widget.child),
      ],
    );
    if (MediaQuery.disableAnimationsOf(context)) return held;
    return AnimatedSize(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeInOutCubic,
      alignment: widget.toward,
      child: held,
    );
  }
}

/// The strip of captured frames and the edge that resizes it, for tests.
final frameStripKey = GlobalKey(debugLabel: 'frame strip');
final frameStripEdgeKey = GlobalKey(debugLabel: 'frame strip edge');

/// Capture, for tests to press.
final captureButtonKey = GlobalKey(debugLabel: 'capture');

const _captureDetail =
    'Capture (Space) takes the picture as the camera is set and saves it into the folder as '
    'the roll\'s next frame. Its positive joins the strip along the bottom, after the pictures '
    'the folder already had.\n\n'
    'Retake (R) takes the last frame captured again in its place; the frame it replaces goes '
    'to the Trash.\n\n'
    'Pixel shift: turn on Pixel shift shooting in the camera\'s photo shooting menu, with 4, 8, '
    '16 or 32 shots. Capture then takes the whole series, keeps its frames in the folder\'s '
    'Pixel Shift Frames, and saves the merged picture as the frame. 8 shots are 4 taken twice, '
    'for less noise; 16 and 32 make a picture twice as wide and as high. Keep the camera and '
    'the film still until the last frame: a series whose frames do not line up is not merged.';

/// How far along a pixel shift series is, for tests to find.
final captureProgressKey = GlobalKey(debugLabel: 'capture progress');

/// The live view as a positive, and the film read again, for tests to press.
final livePositiveKey = GlobalKey(debugLabel: 'live positive');
final readFilmKey = GlobalKey(debugLabel: 'read film again');

/// Retake, for tests to press.
final retakeButtonKey = GlobalKey(debugLabel: 'retake');

/// Where a capture has got to, in a few words.
String _captureStep(ScanSession scan) {
  final picture = scan.receiving, frames = scan.seriesFrames;
  if (scan.merging != null) return 'Merging $frames frames';
  if (picture == 0) return 'Taking the picture';
  // A frame that has all come, while the camera is waited on for the next.
  if (frames >= picture) return 'Frame $frames received';
  if (frames > 0) return 'Receiving frame $picture';
  return picture == 1 ? 'Receiving the picture' : 'Receiving picture $picture';
}

/// Retake and Capture, and under them what became of the newest frame captured. The frames themselves are in
/// the strip along the bottom.
class _CapturePanel extends StatelessWidget {
  const _CapturePanel({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final muted = editorText(context, color: palette.muted, height: 1.4);
    final live = scan.camera == ScanCamera.live;
    // Of the frames captured in this session; the folder's earlier pictures are in the strip.
    final captured = scan.captured;
    final newest = captured.isEmpty ? null : captured.last;
    final count = captured.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            QuietButton(
              key: retakeButtonKey,
              icon: 'refresh',
              tooltip: 'Retake: take the picture again in place of the last frame (R)',
              onPressed: scan.canRetake ? scan.retake : null,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: HoverTip(
                message: 'Take the picture and save it into the folder (Space)',
                child: PillButton(
                  scan.capturing ? 'Capturing…' : 'Capture',
                  key: captureButtonKey,
                  variant: ButtonVariant.accent,
                  expand: true,
                  onPressed: live && scan.canCapture && !scan.capturing ? scan.capture : null,
                ),
              ),
            ),
            const SizedBox(width: 4),
            HelpButton(key: captureHelpKey, detail: _captureDetail),
          ],
        ),
        if (live && !scan.canCapture) ...[
          const SizedBox(height: 6),
          Text('This camera does not take pictures from a computer.', style: muted),
        ],
        // The capture as it goes: the exposure, each picture as it comes from the camera, and of
        // a pixel shift series the merge of its frames.
        if (scan.capturing) ...[
          const SizedBox(height: 10),
          ProgressBar(
            key: captureProgressKey,
            value: scan.merging ?? (scan.receiving > 0 ? scan.received : null),
          ),
          const SizedBox(height: 4),
          Text(_captureStep(scan), style: muted),
        ],
        if (scan.captureProblem != null) ...[
          const SizedBox(height: 10),
          _Problem(message: scan.captureProblem!, onDismiss: scan.dismissCaptureProblem),
        ],
        if (newest != null) ...[
          const SizedBox(height: 8),
          Text(
            newest.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: editorText(context),
          ),
          if (newest.merged > 0) Text('Merged from ${newest.merged} frames', style: muted),
          Text(
            newest.developing
                ? 'Developing the positive…'
                : newest.positive == null
                ? 'Saved. ${newest.problem ?? 'Its positive could not be developed.'}'
                : count == 1
                ? '1 frame captured'
                : '$count frames captured',
            style: muted,
          ),
        ],
      ],
    );
  }
}

/// The film picker, for tests to find.
final scanFilmKey = GlobalKey(debugLabel: 'scan film');

/// The film the session's frames are read as: Automatic, or one of the films that have a
/// negative. Choosing one develops the frames captured again as that film, and reads those to
/// come as it.
class _FilmPicker extends StatelessWidget {
  const _FilmPicker({required this.scan});
  final ScanSession scan;

  /// Automatic, in the picker.
  static const automatic = '';

  @override
  Widget build(BuildContext context) {
    String name(Json film) => film['name'] as String? ?? film['id'] as String;
    final films = scan.films;
    // The stock-agnostic readings first, then the films as the catalogue has them.
    final listed = [
      ...films.where((film) => isGenericNegativeId(film['id'] as String?)),
      ...films.where((film) => !isGenericNegativeId(film['id'] as String?)),
    ];
    final newest = scan.captures.isEmpty ? null : scan.captures.last.film;
    final read = films.where((film) => film['id'] == newest).firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PickerField<String>(
          key: scanFilmKey,
          value: scan.film ?? automatic,
          options: [
            // Automatic says what it read the newest frame as.
            PickerOption(automatic, read == null ? 'Automatic' : 'Automatic: ${name(read)}'),
            for (final film in listed) PickerOption(film['id'] as String, name(film)),
          ],
          onChanged: (id) => scan.setFilm(id == automatic ? null : id),
        ),
      ],
    );
  }
}

/// Scan Setup's two pickers, for tests to find.
final scannedWithKey = GlobalKey(debugLabel: 'scanned with');
final scannedUnderKey = GlobalKey(debugLabel: 'scanned under');

/// How the roll is being scanned: what takes the scan, which here is a camera, and the light
/// behind the film.
class _ScanSetup extends StatelessWidget {
  const _ScanSetup({required this.scan});
  final ScanSession scan;

  /// The camera's own measured colour, in the picker.
  static const auto = '';

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PickerField<String>(
          key: scannedWithKey,
          label: 'Scanned With',
          detail: scannedWithDetail,
          value: scan.scannedWith ?? auto,
          options: const [PickerOption(auto, 'Auto'), PickerOption('generic', 'Generic Camera')],
          onChanged: (camera) => scan.setScannedWith(camera == auto ? null : camera),
        ),
        const SizedBox(height: 8),
        PickerField<String>(
          key: scannedUnderKey,
          label: 'Scanned Under',
          detail: scannedUnderDetail,
          value: scan.scanLight,
          options: scanLightOptions,
          onChanged: scan.setScanLight,
        ),
        const SizedBox(height: 8),
        const FieldLabel('Picture Area', detail: _areaDetail),
        const SizedBox(height: 3),
        Row(
          children: [
            Expanded(
              child: PillButton(
                scan.selectingArea
                    ? 'Done'
                    : scan.area == null
                    ? 'Select'
                    : 'Adjust',
                key: pictureAreaKey,
                variant: scan.selectingArea ? ButtonVariant.accent : ButtonVariant.secondary,
                onPressed: scan.toggleArea,
              ),
            ),
            if (scan.area != null || scan.selectingArea) ...[
              const SizedBox(width: 6),
              QuietButton(
                key: pictureAreaClearKey,
                icon: 'reset',
                tooltip: 'Clear the picture area: frames are measured over their middle again',
                onPressed: scan.clearArea,
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// The picture area's buttons and its corners on the live view, for tests.
final pictureAreaKey = GlobalKey(debugLabel: 'picture area');
final pictureAreaClearKey = GlobalKey(debugLabel: 'picture area clear');
final pictureAreaOverlayKey = GlobalKey(debugLabel: 'picture area overlay');

const _areaDetail =
    'Where the picture is in what the camera sees. Frames and the live view are measured '
    'inside it, so the holder, bare light beside the film or the rebate do not darken or '
    'tint the positives. Drag its corners or sides on the live view, or the whole of it '
    'from inside (A). The holder keeps it for every frame; the frames in the strip follow.';

/// The capture panel's help, for tests to open.
final captureHelpKey = GlobalKey(debugLabel: 'capture help');

/// Camera Address…, for tests to press.
final cameraAddressButtonKey = GlobalKey(debugLabel: 'camera address');

/// Camera Address…: where a camera on the network is, for one that does not announce itself.
class _AddressDialog extends StatefulWidget {
  const _AddressDialog({required this.scan, required this.onClose});
  final ScanSession scan;
  final VoidCallback onClose;

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  late final _address = TextEditingController(text: widget.scan.cameraAddress ?? '');
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _address.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _confirm() {
    widget.scan.setCameraAddress(_address.text);
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onClose},
      child: DialogCard(
        title: 'Camera Address',
        width: 400,
        actions: [
          const Spacer(),
          PillButton('Cancel', onPressed: widget.onClose),
          PillButton('Done', variant: ButtonVariant.accent, onPressed: _confirm),
        ],
        children: [
          Text(
            'A camera on this network is found by itself. If yours is not, enter the IP address '
            'its network menu shows, such as 192.168.1.20. Leave this empty to forget it.',
            style: editorText(context, color: palette.muted, height: 1.4),
          ),
          const SizedBox(height: 12),
          NameField(controller: _address, focusNode: _focus, onSubmitted: (_) => _confirm()),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.title, this.detail, this.action});
  final String title;
  final String? detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Center(
      // A long reason in a short window scrolls.
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                style: editorText(context, size: TextSizes.heading, weight: FontWeight.w500),
              ),
              if (detail != null) ...[
                const SizedBox(height: 8),
                Text(
                  detail!,
                  textAlign: TextAlign.center,
                  style: editorText(context, color: palette.muted, height: 1.4),
                ),
              ],
              if (action != null) ...[const SizedBox(height: 16), action!],
            ],
          ),
        ),
      ),
    );
  }
}

/// The live-view picture, fitted. With the whole picture showing and a camera that takes a
/// focus point, a click chooses where the magnifier looks, marked by a frame.
class _Picture extends StatelessWidget {
  const _Picture({required this.scan, required this.frame});
  final ScanSession scan;
  final ScanFrame frame;

  @override
  Widget build(BuildContext context) {
    final image = frame.image;
    final whole = scan.magnification == 0;
    // The picture area is picked, and shown, on the whole picture.
    final picking = scan.selectingArea && whole;
    final area = whole && !picking ? scan.area : null;
    final places = scan.movesFocusPoint && whole && !picking;
    return Center(
      child: AspectRatio(
        aspectRatio: image.width / image.height,
        child: LayoutBuilder(
          builder: (context, box) {
            final size = box.biggest;
            return MouseRegion(
              cursor: places ? SystemMouseCursors.precise : MouseCursor.defer,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: places
                    ? (tap) => scan.focusOn(
                        tap.localPosition.dx / size.width,
                        tap.localPosition.dy / size.height,
                      )
                    : null,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
                    if (places)
                      Positioned(
                        left: scan.point.x * size.width - _mark / 2,
                        top: scan.point.y * size.height - _mark / 2,
                        width: _mark,
                        height: _mark,
                        // A white frame with a dark edge, which shows on a thin negative and
                        // a dense one, and leaves the picture inside it as it is.
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(color: const Color(0x99000000), width: 2.5),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(.5),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  border: Border.all(color: const Color(0xFFFFFFFF), width: 1.5),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // Where the frames are measured, as a reminder of where the film goes.
                    if (area != null)
                      IgnorePointer(
                        child: CustomPaint(painter: _AreaPainter(area, picking: false)),
                      ),
                    if (picking) _AreaPicker(key: pictureAreaOverlayKey, scan: scan, size: size),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  static const _mark = 44.0;
}

/// The picture area's four corners over the live view, each dragged on its own; a side moves
/// its two corners, and a drag from inside moves the whole of it. Let go, the corners are
/// the session's picture area.
class _AreaPicker extends StatefulWidget {
  const _AreaPicker({super.key, required this.scan, required this.size});
  final ScanSession scan;
  final Size size;

  @override
  State<_AreaPicker> createState() => _AreaPickerState();
}

class _AreaPickerState extends State<_AreaPicker> {
  /// How near the pointer takes a corner, and a side.
  static const _cornerReach = 22.0, _sideReach = 12.0;

  /// The corners while a drag moves them, before the session has them.
  List<Offset>? _draft;

  /// What the drag moves: a corner (0 to 3), a side (4 to 7, from its first corner), the
  /// whole (8); null for a press outside.
  int? _grip;

  List<Offset> get _points => _draft ?? widget.scan.areaPoints;

  Offset _toView(Offset unit) => Offset(unit.dx * widget.size.width, unit.dy * widget.size.height);

  int? _gripAt(Offset at) {
    final corners = [for (final point in _points) _toView(point)];
    var nearest = -1, distance = _cornerReach;
    for (var i = 0; i < 4; i++) {
      final d = (corners[i] - at).distance;
      if (d <= distance) (nearest, distance) = (i, d);
    }
    if (nearest >= 0) return nearest;
    for (var i = 0; i < 4; i++) {
      final a = corners[i], b = corners[(i + 1) % 4];
      final along = b - a, length = along.distance;
      if (length < 1) continue;
      final t = ((at - a).dx * along.dx + (at - a).dy * along.dy) / (length * length);
      if (t < 0 || t > 1) continue;
      if ((a + along * t - at).distance <= _sideReach) return 4 + i;
    }
    return (Path()..addPolygon(corners, true)).contains(at) ? 8 : null;
  }

  void _move(Offset by) {
    final grip = _grip;
    if (grip == null) return;
    final size = widget.size;
    final points = [..._points];
    Offset unit(Offset view) => Offset(view.dx / size.width, view.dy / size.height);
    Offset kept(Offset point) => Offset(point.dx.clamp(0.0, 1.0), point.dy.clamp(0.0, 1.0));
    if (grip < 4) {
      points[grip] = kept(points[grip] + unit(by));
    } else if (grip < 8) {
      // A side moves square to itself.
      final i = grip - 4, j = (i + 1) % 4;
      final along = _toView(points[j]) - _toView(points[i]);
      final normal = Offset(-along.dy, along.dx) / along.distance;
      final across = unit(normal * (by.dx * normal.dx + by.dy * normal.dy));
      points[i] = kept(points[i] + across);
      points[j] = kept(points[j] + across);
    } else {
      // The whole of it stops at the picture's edges, its shape kept.
      var step = unit(by);
      for (final point in points) {
        step = Offset(
          step.dx.clamp(-point.dx, 1 - point.dx),
          step.dy.clamp(-point.dy, 1 - point.dy),
        );
      }
      for (var i = 0; i < 4; i++) {
        points[i] += step;
      }
    }
    if (validCrop(points)) setState(() => _draft = points);
  }

  void _end() {
    final draft = _draft;
    _grip = null;
    if (draft != null) widget.scan.setArea(draft);
    setState(() => _draft = null);
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: SystemMouseCursors.move,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (drag) => _grip = _gripAt(drag.localPosition),
      onPanUpdate: (drag) => _move(drag.delta),
      onPanEnd: (_) => _end(),
      onPanCancel: _end,
      child: CustomPaint(painter: _AreaPainter(_points, picking: true)),
    ),
  );
}

/// The picture area over the live view: its outline, and while it is picked what lies outside
/// it dimmed and a handle at each corner.
class _AreaPainter extends CustomPainter {
  _AreaPainter(this.points, {required this.picking});
  final List<Offset> points;
  final bool picking;

  @override
  void paint(Canvas canvas, Size size) {
    final corners = [for (final p in points) Offset(p.dx * size.width, p.dy * size.height)];
    final area = Path()..addPolygon(corners, true);
    if (picking) {
      canvas.drawPath(
        Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & size), area),
        Paint()..color = const Color(0x8C000000),
      );
    }
    // A light line with a dark edge shows on a thin negative and on a dense one.
    canvas.drawPath(
      area,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = picking ? 3 : 2
        ..color = Color(picking ? 0x99000000 : 0x59000000),
    );
    canvas.drawPath(
      area,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Color(picking ? 0xFFFFFFFF : 0xB3FFFFFF),
    );
    if (!picking) return;
    for (final corner in corners) {
      final handle = Rect.fromCenter(center: corner, width: 13, height: 13);
      canvas.drawRect(handle.inflate(1), Paint()..color = const Color(0x99000000));
      canvas.drawRect(handle, Paint()..color = const Color(0xFFFFFFFF));
    }
  }

  @override
  bool shouldRepaint(_AreaPainter old) => old.picking != picking || !_same(old.points, points);

  static bool _same(List<Offset> a, List<Offset> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Beside the live view: Capture and the newest frame, how sharp the live view is, the focus
/// steps, and the magnifier.
class _FocusPanel extends StatelessWidget {
  const _FocusPanel({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final live = scan.camera == ScanCamera.live;
    final muted = editorText(context, color: palette.muted, height: 1.4);
    // A section's name, with a small "?" that says the rest: the panel itself stays short.
    Widget title(String text, {String? detail}) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Text(text, style: editorText(context, weight: FontWeight.w700)),
          HelpButton(detail: detail),
        ],
      ),
    );
    final position = scan.position == 0
        ? 'At the mark'
        : '${scan.position.abs()} ${scan.position.abs() == 1 ? 'step' : 'steps'} '
              '${scan.position < 0 ? 'nearer' : 'farther'}';
    return ColoredBox(
      color: palette.panel,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _CapturePanel(scan: scan),
              const SizedBox(height: 20),
              title(
                'Film',
                detail:
                    'The film the frames are read as. Automatic reads a roll as the film it is on '
                    'already, else as the first film its clear base looks like. Choosing a film '
                    'develops the frames in the strip again as that film, reads the frames to '
                    'come as it, and is what the editor opens them with.\n\n'
                    'The button beside it shows the live view as a positive (P), read as the '
                    'same film: the film\'s colour is taken from the live view when it starts, so '
                    'have the film in place, or press the button after it to read it again.',
              ),
              Row(
                children: [
                  Expanded(child: _FilmPicker(scan: scan)),
                  if (scan.canShowPositive) ...[
                    const SizedBox(width: 6),
                    QuietButton(
                      key: livePositiveKey,
                      icon: 'negative',
                      selected: scan.livePositive,
                      tooltip: scan.livePositive
                          ? 'The live view is shown as a positive. Click to see the negative (P)'
                          : 'Show the live view as a positive (P)',
                      onPressed: () => scan.setLivePositive(!scan.livePositive),
                    ),
                    QuietButton(
                      key: readFilmKey,
                      icon: 'reset',
                      tooltip: 'Read the film\'s colour again from the live view as it is now',
                      onPressed: live && scan.livePositive ? scan.readFilmAgain : null,
                    ),
                  ],
                ],
              ),
              if (scan.positiveProblem != null) ...[
                const SizedBox(height: 10),
                _Problem(message: scan.positiveProblem!, onDismiss: scan.dismissPositiveProblem),
              ],
              const SizedBox(height: 20),
              title(
                'Scan Setup',
                detail:
                    'What the roll is scanned with and under. The frames to come are read with '
                    'it, the frames in the strip are developed again with it, and the live view '
                    'reads the film again. It is the Scan Setup the editor opens the frames with.',
              ),
              _ScanSetup(scan: scan),
              const SizedBox(height: 20),
              title(
                'Sharpness',
                detail:
                    'The meter reads the detail in the middle of the live view against the '
                    'sharpest it has been, and turns green there: step through focus once to '
                    'find the peak, then step back to it. Reset measures from now on.',
              ),
              ValueListenableBuilder(
                valueListenable: scan.frame,
                builder: (context, frame, _) =>
                    _SharpnessMeter(frame: live ? frame : null, onClear: scan.clearBest),
              ),
              const SizedBox(height: 20),
              title(
                'Focus',
                detail:
                    'One step is the smallest the lens moves: ${FocusStep.medium.label} is '
                    '${FocusStep.medium.steps} of them and ${FocusStep.coarse.label} '
                    '${FocusStep.coarse.steps}. ← and → step the focus, five steps with Shift. '
                    'Mark here counts the steps from where the lens is now.',
              ),
              SegmentedControl<FocusStep>(
                items: [for (final step in FocusStep.values) (step, step.label)],
                selected: scan.step,
                onChanged: scan.setStep,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: HoverTip(
                      message: 'Focus nearer (←)',
                      child: PillButton(
                        '‹ Near',
                        expand: true,
                        onPressed: live && scan.limit >= 0 ? () => scan.nudge(-1) : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: HoverTip(
                      message: 'Focus farther (→)',
                      child: PillButton(
                        'Far ›',
                        expand: true,
                        onPressed: live && scan.limit <= 0 ? () => scan.nudge(1) : null,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: Text(position, style: editorText(context))),
                  InlineButton(
                    'Mark here',
                    tooltip: 'Count the steps from where the lens is now',
                    onPressed: live && scan.position != 0 ? scan.markPosition : null,
                  ),
                ],
              ),
              if (scan.limit != 0) ...[
                const SizedBox(height: 6),
                Text('The lens is at its ${scan.limit < 0 ? 'near' : 'far'} end.', style: muted),
              ],
              if (live && scan.problem != null) ...[
                const SizedBox(height: 10),
                _Problem(message: scan.problem!, onDismiss: scan.dismissProblem),
              ],
              if (scan.magnifications > 0) ...[
                const SizedBox(height: 20),
                title(
                  'Magnify',
                  detail: scan.movesFocusPoint
                      ? 'The camera magnifies its own live view, so the grain shows at full '
                            'detail (+ and −). With the whole picture showing, click it to choose '
                            'where the magnifier looks.'
                      : 'The camera magnifies its own live view, so the grain shows at full '
                            'detail (+ and −).',
                ),
                Row(
                  children: [
                    QuietButton(
                      icon: 'minus',
                      tooltip: 'Magnify less (−)',
                      onPressed: live && scan.magnification > 0
                          ? () => scan.magnify(scan.magnification - 1)
                          : null,
                    ),
                    Expanded(
                      child: Text(
                        scan.magnification == 0
                            ? 'Whole picture'
                            : 'Step ${scan.magnification} of ${scan.magnifications}',
                        textAlign: TextAlign.center,
                        style: editorText(context),
                      ),
                    ),
                    QuietButton(
                      icon: 'plus',
                      tooltip: 'Magnify more (+)',
                      onPressed: live && scan.magnification < scan.magnifications
                          ? () => scan.magnify(scan.magnification + 1)
                          : null,
                    ),
                    QuietButton(
                      icon: 'fit',
                      tooltip: 'Whole picture',
                      onPressed: live && scan.magnification > 0 ? () => scan.magnify(0) : null,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// How sharp the live view is against the sharpest it has been: the bar fills as the focus
/// nears its best and turns green there.
class _SharpnessMeter extends StatelessWidget {
  const _SharpnessMeter({required this.frame, required this.onClear});
  final ScanFrame? frame;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final sharpness = frame?.sharpness, best = frame?.best;
    final part = sharpness == null || best == null || best <= 0
        ? 0.0
        : (sharpness / best).clamp(0.0, 1.0);
    final atBest = part >= .97;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            height: 8,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: palette.gray100),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: part,
                  child: ColoredBox(color: atBest ? const Color(0xFF2DA55B) : palette.accent),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                sharpness == null
                    ? 'No reading'
                    : atBest
                    ? 'Sharpest so far'
                    : '${(part * 100).round()}% of the sharpest',
                style: editorText(context),
              ),
            ),
            InlineButton(
              'Reset',
              tooltip: 'Measure against the sharpest from now on',
              onPressed: sharpness == null ? null : onClear,
            ),
          ],
        ),
      ],
    );
  }
}

/// What a focus drive or the magnifier could not do, until it is dismissed.
class _Problem extends StatelessWidget {
  const _Problem({required this.message, required this.onDismiss});
  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
      decoration: BoxDecoration(
        color: palette.gray100,
        borderRadius: BorderRadius.circular(Metrics.radius),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: Text(message, style: editorText(context, height: 1.4))),
          QuietButton(icon: 'close', tooltip: 'Dismiss', iconSize: 14, onPressed: onDismiss),
        ],
      ),
    );
  }
}
