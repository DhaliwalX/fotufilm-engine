// The viewer: the photograph on the canvas colour, fitted or magnified, the original while Space or
// a press on it is held, and the viewer's overlays, with the photo strip under it.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../model/crop_geometry.dart' show developedSize;
import '../../model/editor.dart';
import '../kit/spring.dart';
import '../theme/theme.dart';
import 'crop_overlay.dart';
import 'engine_compare_overlay.dart';
import 'histogram_panel.dart';
import 'library/library_handoff.dart';
import 'orientation_motion.dart';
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
    final renderer = editor.renderer;
    return ColoredBox(
      color: Palette.of(context).canvas,
      // A movie's keys while the viewer has the keyboard (video_controls.dart).
      child: VideoKeys(editor: editor, child: Column(children: [
        Expanded(
          child: LayoutBuilder(key: libraryViewerKey, builder: (context, constraints) {
            final dpr = MediaQuery.devicePixelRatioOf(context);
            final size = constraints.biggest;
            // The view's size places the photograph below and feeds what gets developed.
            if (!looking) editor.layOutViewer(size, dpr);
            return Stack(children: [
              Positioned.fill(
                child: doc != null
                    // Kept back, not taken away, while its picture flies in from the library: the
                    // layers are in place when it lands.
                    ? ListenableBuilder(
                        listenable: editor.library,
                        builder: (context, child) =>
                            Opacity(opacity: editor.library.arriving ? 0 : 1, child: child),
                        child: PhotoCanvas(editor: editor, doc: doc),
                      )
                    // A phone's gallery is what there is with nothing open.
                    : looking || (editor.gallery.available && editor.startupError == null)
                        ? const SizedBox.shrink()
                        : EmptyCanvas(
                            onOpen: onOpen,
                            ready: editor.ready,
                            movies: editor.engine?.capabilities['video'] != false,
                            error: editor.startupError),
              ),
              OriginalBadge(visible: doc != null && editor.comparing),
              if (editor.status != null)
                StatusPill(
                    text: editor.status!,
                    part: editor.importPart,
                    // A picture on its way here says as much.
                    waits: editor.library.handoff != null,
                    onCancel: editor.importing ? editor.cancelImport : null),
              // What Auto Adjust or print timing is doing.
              if (editor.status == null && editor.auto.status != null)
                StatusPill(text: editor.auto.status!),
              if (editor.status == null &&
                  editor.auto.status == null &&
                  editor.printTiming.status != null)
                StatusPill(
                  text: editor.printTiming.status!,
                  working: editor.printTiming.busy,
                  onCancel:
                      editor.printTiming.activeTool ? editor.printTiming.cancel : null,
                ),
              // A photograph's first develop: until it is done there is little or nothing to see.
              if (renderer != null &&
                  doc != null &&
                  editor.status == null &&
                  editor.auto.status == null &&
                  editor.printTiming.status == null &&
                  editor.error == null &&
                  !renderer.hasPicture(doc))
                ValueListenableBuilder(
                  valueListenable: renderer.working,
                  builder: (_, working, _) => working
                      ? StatusPill(
                          key: ValueKey(doc), text: 'Developing ${doc.name}…', waits: true)
                      : const Positioned(top: 0, left: 0, child: SizedBox.shrink()),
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
                  editor: editor,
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
        if (editor.layout.compact)
          // A phone's springs up from the bar under it, and the canvas gives way to it.
          SpringPresence(
            builder: (context, shown, child) => SpringEdge(shown: shown, child: child),
            child: doc != null && doc.isMovie ? VideoControls(editor: editor, doc: doc) : null,
          )
        else if (doc != null && doc.isMovie)
          VideoControls(editor: editor, doc: doc),
        // Shown once it holds more than one photo. A phone's gallery stands in for it.
        if (!editor.gallery.available)
          SpringPresence(
            arriving: Springs.smooth,
            builder: (context, shown, child) => SpringEdge(shown: shown, child: child),
            child: editor.stripShown ? PhotoStrip(editor: editor) : null,
          ),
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

class _PhotoCanvasState extends State<PhotoCanvas>
    with TickerProviderStateMixin
    implements ViewGlide {
  static const _mouseHoldDelay = Duration(milliseconds: 100);
  static const _dragHoldDelay = Duration(milliseconds: 180);
  static final _turnSpring = Spring(period: const Duration(milliseconds: 260), bounce: 0.14);
  static final _scaleSpring = Spring(period: const Duration(milliseconds: 260), bounce: 0.08);

  double? _pinchStart;

  EditorModel get editor => widget.editor;

  late final AnimationController _compare =
      AnimationController.unbounded(vsync: this, value: widget.editor.comparing ? 1 : 0);
  late final Animation<double> _compareMix = _compare.drive(springUnit);
  late final Animation<double> _compareInverse = ReverseAnimation(_compareMix);
  bool _lastComparing = false;

  // ── 120 fps spring orientation motion (Rotate Left/Right, Flip H/V) ───────────────────────
  late final AnimationController _rotAngle = AnimationController.unbounded(vsync: this, value: 0);
  late final AnimationController _flipX = AnimationController.unbounded(vsync: this, value: 0);
  late final AnimationController _flipY = AnimationController.unbounded(vsync: this, value: 0);
  late final AnimationController _orientScale =
      AnimationController.unbounded(vsync: this, value: 1);
  late final Listenable _orientMotion =
      Listenable.merge([_rotAngle, _flipX, _flipY, _orientScale]);

  int _shownRot = 0;
  bool _shownFlip = false;
  int _editRot = 0;
  bool _editFlip = false;
  int _lastMoveSeq = 0;
  double _targetAngle = 0;
  double _targetFlipX = 0;
  double _targetFlipY = 0;
  double _targetScale = 1;
  double _lastShownViewScale = 1;

  // ── Gliding to a zoom ─────────────────────────────────────────────────────────────────────

  static final _glideSpring = Spring(period: const Duration(milliseconds: 260));
  late final AnimationController _glide = AnimationController.unbounded(vsync: this)
    ..addListener(_glided)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) _landGlide();
    });

  /// The magnification and place a glide left from, and the view it is going to.
  double _glideZoom = 1;
  Offset _glidePan = Offset.zero;
  ViewState? _glideEnd;

  @override
  ViewState? get end => _glideEnd;

  @override
  bool to(ViewState end) {
    if (!mounted || (MediaQuery.maybeDisableAnimationsOf(context) ?? false)) return false;
    // Another photograph's canvas may still be leaving.
    if (editor.active != widget.doc || end.viewer.isEmpty) return false;
    _glideZoom = editor.displayZoom;
    _glidePan = editor.view.pan;
    _glideEnd = end;
    _glide.value = 0;
    _glide.springTo(1, spring: _glideSpring, within: .0005);
    return true;
  }

  @override
  void stop() {
    _glideEnd = null;
    _glide.stop();
  }

  /// Magnification grows by equal ratios, and the pan in step with it, which keeps the point the
  /// glide is around where it is on screen.
  void _glided() {
    final end = _glideEnd;
    if (end == null) return;
    final t = _glide.value.clamp(0.0, 1.0);
    final to = end.displayZoom(editor.photoSize);
    final zoom = _glideZoom * math.pow(to / _glideZoom, t);
    final along = (to - _glideZoom).abs() < 1e-9 ? t : (zoom - _glideZoom) / (to - _glideZoom);
    editor.moveView(zoom, Offset.lerp(_glidePan, end.pan, along)!);
  }

  void _landGlide() {
    final end = _glideEnd;
    if (end == null) return;
    _glideEnd = null;
    editor.moveView(end.zoom, end.pan);
  }

  void _viewMoved() {
    if (mounted) setState(() {});
  }

  // ── Press to compare ──────────────────────────────────────────────────────────────────────

  /// Where each pointer on the photograph went down.
  final Map<int, Offset> _pressed = {};
  Timer? _hold;

  @override
  void initState() {
    super.initState();
    _lastComparing = editor.comparing;
    _rotAngle.addStatusListener(_onOrientStatus);
    _flipX.addStatusListener(_onOrientStatus);
    _flipY.addStatusListener(_onOrientStatus);
    _orientScale.addStatusListener(_onOrientStatus);
    widget.editor.addListener(_editorChanged);
    widget.editor.viewMoves.addListener(_viewMoved);
    widget.editor.viewGlide = this;
    widget.editor.presenter?.setComparing(_lastComparing, period: Duration.zero);
    _syncOrientation(reset: true);
  }

  @override
  void didUpdateWidget(PhotoCanvas old) {
    super.didUpdateWidget(old);
    if (old.editor != widget.editor) {
      old.editor.removeListener(_editorChanged);
      old.editor.viewMoves.removeListener(_viewMoved);
      if (old.editor.viewGlide == this) old.editor.viewGlide = null;
      widget.editor.addListener(_editorChanged);
      widget.editor.viewMoves.addListener(_viewMoved);
      widget.editor.viewGlide = this;
    }
    if (old.doc != widget.doc) {
      stop();
      _hold?.cancel();
      _pressed.clear();
      _syncCompare(immediate: true);
      _syncOrientation(reset: true);
    } else {
      _syncCompare();
      _syncOrientation();
    }
  }

  @override
  void dispose() {
    widget.editor.removeListener(_editorChanged);
    widget.editor.viewMoves.removeListener(_viewMoved);
    if (widget.editor.viewGlide == this) widget.editor.viewGlide = null;
    _glide.dispose();
    _hold?.cancel();
    if (_lastComparing) {
      widget.editor.presenter?.setComparing(false, period: Duration.zero);
    }
    _rotAngle.dispose();
    _flipX.dispose();
    _flipY.dispose();
    _orientScale.dispose();
    _compare.dispose();
    super.dispose();
  }

  void _editorChanged() {
    _syncCompare();
    _syncOrientation();
  }

  Size _shownPhotoSize(PhotoDocument doc) =>
      doc.shownSize != null ? editor.photoSize : Size(doc.width.toDouble(), doc.height.toDouble());

  Size _targetPhotoSize(PhotoDocument doc) =>
      editor.printFrame.framed(developedSize(doc, editor.renderOptions(doc)));

  bool get _orientAnimating =>
      _rotAngle.isAnimating ||
      _flipX.isAnimating ||
      _flipY.isAnimating ||
      _orientScale.isAnimating;

  bool get _orientationMatched =>
      widget.doc.shownRotation == _editRot && widget.doc.shownFlip == _editFlip;

  bool get _orientActive =>
      _orientAnimating ||
      !_orientationMatched ||
      !OrientationPose(angle: _rotAngle.value, flipX: _flipX.value, flipY: _flipY.value)
          .isIdentity ||
      (_orientScale.value - 1.0).abs() > 1e-4;

  void _onOrientStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed && status != AnimationStatus.dismissed) return;
    if (_orientAnimating || !_orientationMatched) return;
    // Normalize completed 2π multiples (e.g. double flip or 360° turn) back to 0 cleanly.
    const twoPi = 2 * math.pi;
    double wrap(double v) => v - (v / twoPi).round() * twoPi;
    if (_rotAngle.value.abs() > 1e-3 && wrap(_rotAngle.value).abs() < 1e-3) {
      _rotAngle.value = _targetAngle = 0;
    }
    if (_flipX.value.abs() > 1e-3 && wrap(_flipX.value).abs() < 1e-3) {
      _flipX.value = _targetFlipX = 0;
    }
    if (_flipY.value.abs() > 1e-3 && wrap(_flipY.value).abs() < 1e-3) {
      _flipY.value = _targetFlipY = 0;
    }
    if ((_orientScale.value - 1.0).abs() < 1e-3) {
      _orientScale.value = _targetScale = 1.0;
    }
    if (mounted) setState(() {});
  }

  void _springAxis(AnimationController c, double target, {required Spring spring, required bool still}) {
    if (still || ((c.value - target).abs() < 1e-4 && c.velocity.abs() < 1e-3)) {
      c.value = target;
    } else {
      c.springTo(target, spring: spring, within: 0.0005);
    }
  }

  void _springAxisFrom(
    AnimationController c,
    double start,
    double target, {
    required double velocity,
    required Spring spring,
    required bool still,
  }) {
    if (still || ((start - target).abs() < 1e-4 && velocity.abs() < 1e-3)) {
      c.value = target;
    } else {
      c.animateWith(spring.from(start, target, velocity: velocity, within: 0.0005));
    }
  }

  void _syncOrientation({bool reset = false}) {
    final doc = widget.doc;
    final curShownRot = doc.shownRotation;
    final curShownFlip = doc.shownFlip;
    final curEditRot = (((doc.edit['rotation'] as num?) ?? 0).toInt() % 4 + 4) % 4;
    final curEditFlip = doc.edit['flip'] == true;
    final shownSize = _shownPhotoSize(doc);
    final targetSize = _targetPhotoSize(doc);
    final shownViewScale = editor.view.scale(shownSize);
    final targetViewScale = editor.view.scale(targetSize);
    final wantedScale =
        (shownViewScale > 0 && targetViewScale > 0) ? (targetViewScale / shownViewScale) : 1.0;

    if (reset) {
      final pose = OrientationMotion.relativePose(
        fromRot: curShownRot,
        fromFlip: curShownFlip,
        toRot: curEditRot,
        toFlip: curEditFlip,
      );
      _rotAngle.value = _targetAngle = pose.angle;
      _flipX.value = _targetFlipX = pose.flipX;
      _flipY.value = _targetFlipY = pose.flipY;
      _orientScale.value = _targetScale = wantedScale;
      _shownRot = curShownRot;
      _shownFlip = curShownFlip;
      _editRot = curEditRot;
      _editFlip = curEditFlip;
      _lastMoveSeq = editor.crop.moveSequence;
      _lastShownViewScale = shownViewScale;
      return;
    }

    if (!mounted) return;
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    var changed = false;

    // 1. Atomic rebase when a newly oriented engine buffer replaces the previous buffer on screen.
    if (curShownRot != _shownRot || curShownFlip != _shownFlip) {
      final rebased = OrientationMotion.rebase(
        oldShownRot: _shownRot,
        oldShownFlip: _shownFlip,
        newShownRot: curShownRot,
        newShownFlip: curShownFlip,
        curAngle: _rotAngle.value,
        velAngle: _rotAngle.velocity,
        targetAngle: _targetAngle,
        curFlipX: _flipX.value,
        velFlipX: _flipX.velocity,
        targetFlipX: _targetFlipX,
        curFlipY: _flipY.value,
        velFlipY: _flipY.velocity,
        targetFlipY: _targetFlipY,
      );
      _targetAngle = rebased.targetAngle;
      _targetFlipX = rebased.targetFlipX;
      _targetFlipY = rebased.targetFlipY;
      _springAxisFrom(_rotAngle, rebased.curAngle, _targetAngle,
          velocity: rebased.velAngle, spring: _turnSpring, still: still);
      _springAxisFrom(_flipX, rebased.curFlipX, _targetFlipX,
          velocity: rebased.velFlipX, spring: _turnSpring, still: still);
      _springAxisFrom(_flipY, rebased.curFlipY, _targetFlipY,
          velocity: rebased.velFlipY, spring: _turnSpring, still: still);

      final ratio =
          (_lastShownViewScale > 0 && shownViewScale > 0) ? (_lastShownViewScale / shownViewScale) : 1.0;
      _targetScale = wantedScale;
      _springAxisFrom(_orientScale, _orientScale.value * ratio, _targetScale,
          velocity: _orientScale.velocity * ratio, spring: _scaleSpring, still: still);

      _shownRot = curShownRot;
      _shownFlip = curShownFlip;
      _lastShownViewScale = shownViewScale;
      changed = true;
    }

    // 2. Orientation edit change: direct Rotate/Flip button tap or indirect Undo/Redo/Reset.
    final directMove = editor.crop.moveSequence != _lastMoveSeq &&
        editor.crop.lastMoveHandle == doc.handle &&
        editor.crop.lastMove != null;
    if (directMove || curEditRot != _editRot || curEditFlip != _editFlip) {
      final currentPose = OrientationPose(
        angle: _targetAngle,
        flipX: _targetFlipX,
        flipY: _targetFlipY,
      );
      final nextPose = directMove
          ? OrientationMotion.applyMove(currentPose, editor.crop.lastMove!)
          : OrientationMotion.applyIndirectJump(
              currentPose,
              oldEditRot: _editRot,
              oldEditFlip: _editFlip,
              newEditRot: curEditRot,
              newEditFlip: curEditFlip,
            );
      _targetAngle = nextPose.angle;
      _targetFlipX = nextPose.flipX;
      _targetFlipY = nextPose.flipY;
      _targetScale = wantedScale;
      _springAxis(_rotAngle, _targetAngle, spring: _turnSpring, still: still);
      _springAxis(_flipX, _targetFlipX, spring: _turnSpring, still: still);
      _springAxis(_flipY, _targetFlipY, spring: _turnSpring, still: still);
      _springAxis(_orientScale, _targetScale, spring: _scaleSpring, still: still);
      _editRot = curEditRot;
      _editFlip = curEditFlip;
      _lastMoveSeq = editor.crop.moveSequence;
      changed = true;
    } else if ((wantedScale - _targetScale).abs() > 1e-3 && _orientActive) {
      _targetScale = wantedScale;
      _springAxis(_orientScale, _targetScale, spring: _scaleSpring, still: still);
    }

    _lastShownViewScale = shownViewScale;
    if (changed && mounted) setState(() {});
  }

  void _syncCompare({bool immediate = false}) {
    if (!mounted) return;
    final comparing = editor.comparing;
    if (!immediate && comparing == _lastComparing) return;
    _lastComparing = comparing;
    final still = immediate || (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    // The presenter's own layers go by the same spring.
    editor.presenter
        ?.setComparing(comparing, period: still ? Duration.zero : compareSpring.period);
    final target = comparing ? 1.0 : 0.0;
    if (still) {
      _compare.value = target;
    } else {
      _compare.springTo(target, spring: compareSpring);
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
      editor.glideZoom(null);
    } else {
      editor.glideZoom(1, focal: details.localPosition);
    }
  }

  void _scroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      editor.zoomAround(editor.displayZoom * math.exp(-event.scrollDelta.dy / 300), event.localPosition);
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
    _fingersStart = editor.displayZoom;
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
    final photo = _shownPhotoSize(doc);
    final rect = editor.view.photoRect(photo);
    final orientActive = _orientActive;
    final matched = _orientationMatched;
    final detail = orientActive ? null : _detail(photo);

    final pendingSync = doc.pendingPreviewSyncFrame;
    if (pendingSync != null) {
      doc.pendingPreviewSyncFrame = null;
      final m = orientActive
          ? OrientationMotion.matrix(
              angle: _rotAngle.value,
              flipX: _flipX.value,
              flipY: _flipY.value,
              scale: _orientScale.value,
            )
          : Matrix4.identity();
      editor.presenter?.commitStaged(
        layer: 'preview',
        frame: pendingSync,
        width: rect.width,
        height: rect.height,
        m11: m.storage[0],
        m12: m.storage[1],
        m21: m.storage[4],
        m22: m.storage[5],
      );
    }

    // Always keep the same AnimatedBuilder -> Transform ancestor above `_preview(doc)` so
    // macOS `AppKitView` (`PresentedLayer`) never detaches or blinks when animations start/stop.
    // At rest `_orientMotion` never ticks and `Matrix4.identity()` skips pushing a transform layer.
    Widget oriented(Widget child) => AnimatedBuilder(
          animation: _orientMotion,
          child: child,
          builder: (context, child) {
            final active = _orientActive;
            return Transform(
              alignment: Alignment.center,
              transform: active
                  ? OrientationMotion.matrix(
                      angle: _rotAngle.value,
                      flipX: _flipX.value,
                      flipY: _flipY.value,
                      scale: _orientScale.value,
                    )
                  : Matrix4.identity(),
              child: child,
            );
          },
        );

    return Listener(
      onPointerDown: _pressDown,
      onPointerMove: _pressMove,
      onPointerUp: _pressUp,
      onPointerCancel: _pressUp,
      onPointerSignal: _scroll,
      onPointerPanZoomStart: (_) => _pinchStart = editor.displayZoom,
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
                  child: oriented(FadeTransition(
                    opacity: _compareMix,
                    child: EnginePicture(original),
                  )),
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
                child: oriented(DecoratedBox(
                  decoration: const BoxDecoration(boxShadow: [
                    BoxShadow(color: Color(0x18000000), blurRadius: 12, offset: Offset(0, 2)),
                  ]),
                  child: _preview(doc),
                )),
              ),
              if (detail != null)
                Positioned.fromRect(
                  rect: detail.placedRegion!.shift(rect.topLeft),
                  child: const PresentedLayer('detail'),
                )
              else if (!orientActive)
                if (_detailImage(photo) case final detailImg?)
                  Positioned.fromRect(
                    rect: (doc.detailImageDisplayRegion ?? doc.detailImageRegion!).shift(rect.topLeft),
                    child: IgnorePointer(
                      child: FadeTransition(
                        opacity: _compareInverse,
                        child: EnginePicture(detailImg),
                      ),
                    ),
                  ),
            ],
            if (matched)
              if (!orientActive)
                ...viewerToolOverlays(editor, rect)
              else if (editor.crop.showing || editor.negatives.selectingArea)
                if (doc.shownUncropped)
                  Positioned.fromRect(
                    rect: rect.inflate(CropOverlay.margin),
                    child: IgnorePointer(
                      child: oriented(CropOverlay(
                        key: CropOverlay.surface,
                        editor: editor,
                        photo: rect.size,
                        area: editor.negatives.selectingArea,
                      )),
                    ),
                  ),
          ]),
        ),
        ),
      ),
    );
  }

  /// The detail frame, when it is for the view and the edit on show. The preview under it follows
  /// a slider on every refresh; an older edit's detail left over it would hold the picture still
  /// until the slider was let go.
  PresentedFrame? _detail(Size photo) {
    final detail = widget.doc.detail;
    final renderer = editor.renderer;
    if (detail == null || renderer == null || !editor.view.magnified(photo)) return null;
    if (detail.scale != editor.scale || !renderer.shows('detail', widget.doc)) return null;
    final preview = widget.doc.preview;
    if (preview != null && preview.signature != detail.signature) return null;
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
