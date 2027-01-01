// The opened photo's picture springs from its tile, in the library or the phone's gallery, to where
// the viewer will fit it, and stays there until the developed photograph is on screen under it. The
// viewer keeps its own photograph back until then, and a landing place that moves on the way (the
// bars and the photo strip coming in round the canvas) is come round to, not jumped to.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../../kit/spring.dart';
import '../picture.dart';
import '../viewer_progress.dart';

/// The viewer's canvas area, where the handoff lands.
final libraryViewerKey = GlobalKey(debugLabel: 'viewer canvas');

class LibraryHandoffLayer extends StatefulWidget {
  const LibraryHandoffLayer({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<LibraryHandoffLayer> createState() => _LibraryHandoffLayerState();
}

class _LibraryHandoffLayerState extends State<LibraryHandoffLayer> with TickerProviderStateMixin {
  /// Where the picture is, pulled to its landing place by a spring at each edge.
  late final _picture = SpringRect(this);

  /// How far a cropped tile's picture has opened out to the whole of it, and the picture's way out.
  late final _opened = AnimationController.unbounded(vsync: this);
  late final _gone = AnimationController.unbounded(vsync: this);
  late final _moves = Listenable.merge([_picture, _opened, _gone]);
  LibraryHandoff? _handoff;

  /// How much of each side of the picture its tile leaves out, as a part of its size.
  EdgeInsets _cropped = EdgeInsets.zero;

  /// Where it lands.
  Rect? _target;

  /// The viewer's canvas, as last laid out.
  Rect? _canvas;
  bool _measuring = false;
  Timer? _timeout;

  EditorModel get editor => widget.editor;

  @override
  void initState() {
    super.initState();
    editor.library.addListener(_changed);
    editor.addListener(_changed);
    // The canvas laid out at another size.
    editor.viewMoves.addListener(_changed);
    _picture.addListener(_flew);
  }

  @override
  void dispose() {
    editor.library.removeListener(_changed);
    editor.removeListener(_changed);
    editor.viewMoves.removeListener(_changed);
    _timeout?.cancel();
    _picture.dispose();
    _opened.dispose();
    _gone.dispose();
    super.dispose();
  }

  /// The opened photograph, once the picture on show is of it.
  PhotoDocument? _developed(LibraryHandoff handoff) {
    final doc = editor.active;
    if (doc == null || doc.path != handoff.path) return null;
    return (editor.renderer?.showsDeveloped(doc) ?? false) ? doc : null;
  }

  Rect? _room() {
    final box = libraryViewerKey.currentContext?.findRenderObject() as RenderBox?;
    final layer = context.findRenderObject() as RenderBox?;
    if (box == null || layer == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: layer) & box.size;
  }

  /// Where the viewer has the photograph; until it is developed, where the canvas, less its
  /// inset, will fit the picture.
  Rect _landing(LibraryHandoff handoff, Rect room) {
    if (_developed(handoff) != null) {
      return editor.view.photoRect(editor.photoSize).shift(room.topLeft);
    }
    const inset = ViewState.fitInset;
    final aspect = handoff.image.width / handoff.image.height;
    final fit = math.min((room.width - inset * 2) / aspect, room.height - inset * 2);
    return Rect.fromCenter(center: room.center, width: fit * aspect, height: fit);
  }

  /// Finds the landing place once this frame is laid out. It moves while the picture is on its way:
  /// the bars come in round the canvas, the photograph brings its strip, its film opens a panel.
  void _measure() {
    if (_measuring) return;
    _measuring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measuring = false;
      final handoff = _handoff;
      if (!mounted || handoff == null || _gone.value > 0) return;
      final room = _room();
      // Nowhere to land: the viewer shows its photograph as it is.
      if (room == null) return editor.library.endHandoff();
      if (room != _canvas) setState(() => _canvas = room);
      final landing = _landing(handoff, room);
      if (landing != _target) {
        final near = _target != null && _near(_target!, landing) && !_picture.isAnimating;
        _target = landing;
        if (near || MediaQuery.disableAnimationsOf(context)) {
          // The same place, but for how a small picture's shape rounds.
          _picture.jumpTo(landing);
          _opened.value = 1;
        } else {
          _picture.springTo(landing, spring: Springs.lively);
          if (_opened.value == 0 && !_opened.isAnimating) _opened.springTo(1);
        }
      }
      _land(handoff);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  static bool _near(Rect a, Rect b) =>
      (a.left - b.left).abs() < 2 &&
      (a.top - b.top).abs() < 2 &&
      (a.right - b.right).abs() < 2 &&
      (a.bottom - b.bottom).abs() < 2;

  /// Once it is at rest it gives way to the developed photograph, or to an error.
  void _land(LibraryHandoff handoff) {
    if (_picture.isAnimating || !editor.library.arriving) return;
    if (_developed(handoff) == null && editor.error == null) return;
    editor.library.landHandoff();
    // The viewer's photograph is drawn under it first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _handoff != handoff) return;
      _gone.springTo(1, within: .01).whenComplete(() {
        if (mounted && _handoff == handoff) editor.library.endHandoff();
      });
    });
  }

  void _changed() {
    if (!mounted) return;
    final handoff = editor.library.handoff;
    if (handoff != _handoff) {
      _handoff = handoff;
      _timeout?.cancel();
      _target = null;
      _opened.value = 0;
      _gone.value = 0;
      if (handoff != null) {
        _start(handoff);
        _timeout = Timer(const Duration(seconds: 15), editor.library.endHandoff);
      }
      setState(() {});
    }
    if (handoff != null) _measure();
  }

  void _flew() {
    if (!_picture.isAnimating) _changed();
  }

  /// Puts the picture over its tile.
  void _start(LibraryHandoff handoff) {
    // The window's coordinates in the layer's own, which a phone draws larger.
    final layer = context.findRenderObject() as RenderBox?;
    final inward = layer == null || !layer.attached
        ? Matrix4.identity()
        : Matrix4.inverted(layer.getTransformTo(null));
    final whole = MatrixUtils.transformRect(inward, handoff.rect);
    _picture.jumpTo(whole);
    final window = handoff.window;
    if (window == null || whole.isEmpty) {
      _cropped = EdgeInsets.zero;
      return;
    }
    final shown = MatrixUtils.transformRect(inward, window);
    _cropped = EdgeInsets.fromLTRB(
        (shown.left - whole.left) / whole.width,
        (shown.top - whole.top) / whole.height,
        (whole.right - shown.right) / whole.width,
        (whole.bottom - shown.bottom) / whole.height);
  }

  @override
  Widget build(BuildContext context) {
    final handoff = _handoff;
    // The layer keeps its size with nothing in flight: the next picture starts from its place.
    if (handoff == null) return const SizedBox.expand();
    return Stack(children: [
      Positioned.fill(child: _flight(handoff)),
      if (_canvas case final canvas?)
        Positioned.fromRect(rect: canvas, child: ViewerProgress(editor: editor)),
    ]);
  }

  /// The picture, on its way or landed.
  Widget _flight(LibraryHandoff handoff) => IgnorePointer(
      child: AnimatedBuilder(
        animation: _moves,
        builder: (context, child) {
          final rect = _picture.value;
          final left = 1 - _opened.value.clamp(0.0, 1.0);
          return ClipRect(
            clipper: _Shown(Rect.fromLTRB(
                rect.left + rect.width * _cropped.left * left,
                rect.top + rect.height * _cropped.top * left,
                rect.right - rect.width * _cropped.right * left,
                rect.bottom - rect.height * _cropped.bottom * left)),
            child: Stack(children: [
              Positioned.fromRect(
                rect: rect,
                child: Opacity(opacity: 1 - _gone.value.clamp(0.0, 1.0), child: child),
              ),
            ]),
          );
        },
        // Filled, not stretched, where the photograph's own shape differs from its tile's picture.
        child: EnginePicture(handoff.image, fit: BoxFit.cover),
      ),
    );
}

/// The part of the layer the flying picture shows through.
class _Shown extends CustomClipper<Rect> {
  const _Shown(this.rect);
  final Rect rect;

  @override
  Rect getClip(Size size) => rect;

  @override
  bool shouldReclip(_Shown old) => old.rect != rect;
}
