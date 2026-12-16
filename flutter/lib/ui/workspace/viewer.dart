// The viewer: the photograph on the canvas colour, fitted or magnified, the original while Space or
// a press on it is held, and the viewer's overlays, with the photo strip under it.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../theme/theme.dart';
import 'engine_compare_overlay.dart';
import 'histogram_panel.dart';
import 'library/library_handoff.dart';
import 'overlays.dart';
import 'photo_strip.dart';
import 'picture.dart';
import 'startup_progress.dart';
import 'video_controls.dart';
import 'viewer_status.dart';
import 'viewer_tools.dart';

class EditorViewer extends StatelessWidget {
  const EditorViewer({
    super.key,
    required this.editor,
    required this.onOpen,
    required this.dropping,
  });

  final EditorModel editor;
  final VoidCallback onOpen;
  final bool dropping;

  @override
  Widget build(BuildContext context) {
    // A scan session looking at a frame shows it on a canvas of its own, which the view's size
    // and the picture's layers are then for: this one rests.
    final looking = editor.scan.looking;
    final doc = looking ? null : editor.active;
    return ColoredBox(
      color: Palette.of(context).canvas,
      // A movie's keys while the viewer has the keyboard (video_controls.dart).
      child: VideoKeys(editor: editor, child: Column(children: [
        Expanded(
          child: LayoutBuilder(key: libraryViewerKey, builder: (context, constraints) {
            final dpr = MediaQuery.devicePixelRatioOf(context);
            final size = constraints.biggest;
            // The view's size feeds what gets developed; layout may not notify, so after it.
            if (!looking) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!editor.scan.looking) editor.updateViewer(size, dpr);
              });
            }
            return Stack(children: [
              Positioned.fill(
                child: doc != null
                    ? PhotoCanvas(editor: editor, doc: doc)
                    // A phone's gallery is what there is with nothing open.
                    : looking || (editor.gallery.available && editor.startupError == null)
                        ? const SizedBox.shrink()
                        : EmptyCanvas(
                            onOpen: onOpen, ready: editor.ready, error: editor.startupError),
              ),
              OriginalBadge(visible: doc != null && editor.comparing),
              if (editor.status != null)
                StatusPill(
                    text: editor.status!, onCancel: editor.importing ? editor.cancelImport : null),
              // What Auto Adjust or print timing is doing.
              if (editor.status == null && editor.auto.status != null)
                StatusPill(text: editor.auto.status!),
              if (editor.status == null &&
                  editor.auto.status == null &&
                  editor.printTiming.status != null)
                StatusPill(
                  text: editor.printTiming.status!,
                  onCancel:
                      editor.printTiming.activeTool ? editor.printTiming.cancel : null,
                ),
              if (editor.error != null)
                ErrorBanner(
                  text: editor.error!,
                  onClose: editor.dismissError,
                  onRetry: editor.canRetry ? editor.retry : null,
                ),
              if (editor.histogramOpen && doc != null)
                HistogramPanel(
                  data: editor.histogram,
                  onClose: editor.toggleHistogram,
                  labels: editor.catalogue.module['HISTOGRAM'] as Json?,
                ),
              if (dropping) const DropOverlay(),
              StartupProgress(
                  key: const ValueKey('startup'),
                  progress: editor.startup,
                  compact: editor.layout.compact),
              ViewerStatus(editor: editor),
            ]);
          }),
        ),
        // A movie's transport.
        if (doc != null && doc.isMovie) VideoControls(editor: editor, doc: doc),
        // Shown once it holds more than one photo. A phone's gallery stands in for it.
        if (!editor.gallery.available) PhotoStrip(editor: editor),
      ])),
    );
  }
}

/// The photograph: the presenter's preview layer (or a decoded picture), and over it, while
/// magnified, the detail layer at the screen's resolution for the part on show.
class PhotoCanvas extends StatefulWidget {
  const PhotoCanvas({super.key, required this.editor, required this.doc});
  final EditorModel editor;
  final PhotoDocument doc;

  @override
  State<PhotoCanvas> createState() => _PhotoCanvasState();
}

class _PhotoCanvasState extends State<PhotoCanvas> with SingleTickerProviderStateMixin {
  static const _compareIn = Duration(milliseconds: 180);
  static const _compareOut = Duration(milliseconds: 150);
  static const _mouseHoldDelay = Duration(milliseconds: 100);
  static const _dragHoldDelay = Duration(milliseconds: 180);

  double? _pinchStart;

  EditorModel get editor => widget.editor;

  late final AnimationController _compare = AnimationController(
    vsync: this,
    value: widget.editor.comparing ? 1 : 0,
    duration: _compareIn,
    reverseDuration: _compareOut,
  );
  late final CurvedAnimation _compareMix = CurvedAnimation(
    parent: _compare,
    curve: Curves.easeInOutCubic,
  );
  late final Animation<double> _compareInverse = ReverseAnimation(_compareMix);
  bool _lastComparing = false;

  // ── Press to compare ──────────────────────────────────────────────────────────────────────

  /// Where each pointer on the photograph went down.
  final Map<int, Offset> _pressed = {};
  Timer? _hold;

  @override
  void initState() {
    super.initState();
    _lastComparing = editor.comparing;
    widget.editor.addListener(_editorChanged);
    widget.editor.presenter?.setComparing(_lastComparing, duration: Duration.zero);
  }

  @override
  void didUpdateWidget(PhotoCanvas old) {
    super.didUpdateWidget(old);
    if (old.editor != widget.editor) {
      old.editor.removeListener(_editorChanged);
      widget.editor.addListener(_editorChanged);
    }
    if (old.doc != widget.doc) {
      _hold?.cancel();
      _pressed.clear();
      _syncCompare(immediate: true);
    } else {
      _syncCompare();
    }
  }

  @override
  void dispose() {
    widget.editor.removeListener(_editorChanged);
    _hold?.cancel();
    if (_lastComparing) {
      widget.editor.presenter?.setComparing(false, duration: Duration.zero);
    }
    _compareMix.dispose();
    _compare.dispose();
    super.dispose();
  }

  void _editorChanged() => _syncCompare();

  void _syncCompare({bool immediate = false}) {
    if (!mounted) return;
    final comparing = editor.comparing;
    if (!immediate && comparing == _lastComparing) return;
    _lastComparing = comparing;
    final still = immediate || (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    final duration = still ? Duration.zero : (comparing ? _compareIn : _compareOut);
    editor.presenter?.setComparing(comparing, duration: duration);
    if (still) {
      _compare.value = comparing ? 1 : 0;
    } else if (comparing) {
      _compare.forward();
    } else {
      _compare.reverse();
    }
  }

  /// Whether a single-pointer drag moves the photograph (panning while magnified, framing a
  /// cropping film border, or touch scrolling/pinching).
  bool _canDragPointer(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.touch || editor.zoomed || editor.printFrame.framable;

  /// Holding a press shows the original at any zoom; quick clicks and double-clicks do not flash
  /// it, and a drag or a second finger takes over cleanly. The crop and the samplers take the
  /// pointer for themselves.
  void _pressDown(PointerDownEvent event) {
    final touch = event.kind == PointerDeviceKind.touch;
    if (!touch && event.buttons != kPrimaryButton) return;
    if (_tooled) return;
    if (editor.engineCompare) {
      final rect = editor.view.photoRect(editor.photoSize);
      final dividerX = engineCompareDividerX(editor, rect, editor.view.viewer);
      if ((event.localPosition.dx - dividerX).abs() <= EngineCompareOverlay.hitWidth * 0.5) {
        return;
      }
    }
    _pressed[event.pointer] = event.localPosition;
    _hold?.cancel();
    if (_pressed.length > 1) {
      editor.setComparing(false);
    } else {
      final delay = _canDragPointer(event.kind) ? _dragHoldDelay : _mouseHoldDelay;
      _hold = Timer(delay, () {
        if (mounted && _pressed.length == 1) editor.setComparing(true);
      });
    }
  }

  void _pressMove(PointerMoveEvent event) {
    final start = _pressed[event.pointer];
    if (start == null || !_canDragPointer(event.kind)) return;
    if ((event.localPosition - start).distance <= 6) return;
    _hold?.cancel();
    editor.setComparing(false);
  }

  void _pressUp(PointerEvent event) {
    if (_pressed.remove(event.pointer) == null) return;
    _hold?.cancel();
    editor.setComparing(false);
  }

  void _doubleTapDown(TapDownDetails details) {
    _hold?.cancel();
    editor.setComparing(false);
    if (editor.zoomed) {
      editor.setZoom(null);
    } else {
      editor.zoomAround(1, details.localPosition);
    }
  }

  void _scroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      editor.zoomAround(editor.scale * math.exp(-event.scrollDelta.dy / 300), event.localPosition);
    } else {
      editor.panBy(-event.scrollDelta);
    }
  }

  /// Fingers on the screen: two pinch the photograph around them and move it with them, and one
  /// drags it while it is magnified. A trackpad's pinch comes as pan-zoom events instead (_pinch).
  double? _fingersStart;

  /// One finger, or the mouse, on a fitted film border that crops the photograph moves the part
  /// of it the aperture shows.
  bool _framing = false;

  void _fingersBegin(ScaleStartDetails details) {
    _fingersStart = editor.scale;
    _framing = details.pointerCount == 1 && !editor.zoomed && !_tooled && editor.printFrame.framable;
    if (_framing) editor.printFrame.beginFraming();
  }

  void _fingers(ScaleUpdateDetails details) {
    final start = _fingersStart;
    if (details.pointerCount > 1) {
      _hold?.cancel();
      editor.setComparing(false);
    } else if (details.focalPointDelta != Offset.zero) {
      // Once comparing on a zoomed or framable photo, tiny mouse jitter does not pan or reframe;
      // dragging past 6 px cancels comparing in `_pressMove` and hands off to pan/framing.
      if (editor.comparing) return;
      _hold?.cancel();
    }
    if (_framing && details.pointerCount == 1) {
      editor.printFrame
          .dragFraming(details.focalPointDelta, editor.view.photoRect(editor.photoSize).size);
      return;
    }
    if (details.pointerCount > 1 && start != null) {
      editor.zoomAround(start * details.scale, details.localFocalPoint);
    }
    editor.panBy(details.focalPointDelta);
  }

  void _fingersEnd(ScaleEndDetails details) {
    _fingersStart = null;
    if (_framing) editor.printFrame.endFraming();
    _framing = false;
  }

  void _pinch(PointerPanZoomUpdateEvent event) {
    if ((event.scale - 1).abs() > 0.01 && _pinchStart != null) {
      editor.zoomAround(_pinchStart! * event.scale, event.localPosition);
    } else {
      editor.panBy(event.panDelta);
    }
  }

  bool get _tooled =>
      editor.framing ||
      editor.selective.sampling ||
      editor.negatives.sampling ||
      editor.printTiming.activeTool;

  @override
  Widget build(BuildContext context) {
    final doc = widget.doc;
    final photo = editor.photoSize;
    final rect = editor.view.photoRect(photo);
    final detail = _detail(photo);
    return Listener(
      onPointerDown: _pressDown,
      onPointerMove: _pressMove,
      onPointerUp: _pressUp,
      onPointerCancel: _pressUp,
      onPointerSignal: _scroll,
      onPointerPanZoomStart: (_) => _pinchStart = editor.scale,
      onPointerPanZoomUpdate: _pinch,
      onPointerPanZoomEnd: (_) => _pinchStart = null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
        },
        // The crop and the samplers keep a single finger on a fitted photograph.
        onScaleStart: editor.zoomed || !_tooled ? _fingersBegin : null,
        onScaleUpdate: editor.zoomed || !_tooled ? _fingers : null,
        onScaleEnd: _fingersEnd,
        onDoubleTapDown: _doubleTapDown,
        onDoubleTap: () {},
        child: MouseRegion(
          cursor: !editor.zoomed && !_tooled && editor.printFrame.framable
              ? SystemMouseCursors.grab
              : MouseCursor.defer,
          child: ClipRect(
          child: Stack(children: [
            if (editor.engineCompare) ...[
              Positioned.fill(
                child: EngineCompareCanvas(
                  editor: editor,
                  doc: doc,
                  photoRect: rect,
                  viewerSize: editor.view.viewer,
                ),
              ),
              if ((doc.originalImage ??
                      (doc.compareHalideImage == null && doc.compareVogelImage == null
                          ? doc.importPicture
                          : null))
                  case final original?)
                Positioned.fromRect(
                  rect: rect,
                  child: FadeTransition(
                    opacity: _compareMix,
                    child: EnginePicture(original),
                  ),
                ),
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: editor.comparing,
                  child: FadeTransition(
                    opacity: _compareInverse,
                    child: EngineCompareOverlay(
                      editor: editor,
                      doc: doc,
                      photoRect: rect,
                      viewerSize: editor.view.viewer,
                    ),
                  ),
                ),
              ),
            ] else ...[
              Positioned.fromRect(
                rect: rect,
                child: DecoratedBox(
                  decoration: const BoxDecoration(boxShadow: [
                    BoxShadow(color: Color(0x18000000), blurRadius: 12, offset: Offset(0, 2)),
                  ]),
                  child: _preview(doc),
                ),
              ),
              if (detail != null)
                Positioned.fromRect(
                  rect: detail.region!.shift(rect.topLeft),
                  child: const PresentedLayer('detail'),
                )
              else if (_detailImage(photo) case final detailImg?)
                Positioned.fromRect(
                  rect: doc.detailImageRegion!.shift(rect.topLeft),
                  child: IgnorePointer(
                    child: FadeTransition(
                      opacity: _compareInverse,
                      child: EnginePicture(detailImg),
                    ),
                  ),
                ),
            ],
            ...viewerToolOverlays(editor, rect),
          ]),
        ),
        ),
      ),
    );
  }

  /// The detail frame, when it is for the view on show.
  PresentedFrame? _detail(Size photo) {
    final detail = widget.doc.detail;
    final renderer = editor.renderer;
    if (detail == null || renderer == null || !editor.view.magnified(photo)) return null;
    if (detail.scale != editor.scale || !renderer.shows('detail', widget.doc)) return null;
    return detail;
  }

  /// Decoded viewport-ROI detail image for non-presenter hosts (Web), when magnified and current.
  ui.Image? _detailImage(Size photo) {
    final doc = widget.doc;
    if (doc.detailImage == null ||
        doc.detailImageRegion == null ||
        !editor.view.magnified(photo) ||
        doc.detailImageScale != editor.scale) {
      return null;
    }
    return doc.detailImage;
  }

  Widget _preview(PhotoDocument doc) {
    final renderer = editor.renderer;
    if (doc.preview != null && renderer != null && renderer.shows('preview', doc)) {
      return const PresentedLayer('preview');
    }
    final preview = doc.previewImage ?? doc.importPicture;
    // Never fall back to the uncropped/unframed import picture once a developed preview exists,
    // or comparing would stretch the wrong geometry over a cropped or framed photograph.
    final original = doc.originalImage ?? (doc.previewImage == null ? doc.importPicture : null);
    if (preview == null && original == null) {
      return ColoredBox(color: Palette.of(context).panel);
    }
    if (preview == null) return EnginePicture(original!);
    if (original == null || identical(preview, original)) {
      return EnginePicture(preview);
    }
    return ColourConversion.apply(
      Stack(fit: StackFit.expand, children: [
        RawImage(image: preview, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
        FadeTransition(
          opacity: _compareMix,
          child: RawImage(image: original, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
        ),
      ]),
    );
  }
}
