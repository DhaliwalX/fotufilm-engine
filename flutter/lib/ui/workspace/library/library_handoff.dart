// The opened photo's picture flies from its tile, in the library or the phone's gallery, to where
// the viewer will fit it, and stays there until the developed photograph is on screen under it. The
// viewer keeps its own photograph back until then, and a landing place that moves on the way (the
// photo strip coming in under the canvas) is come round to, not jumped to.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../picture.dart';

/// The viewer's canvas area, where the handoff lands.
final libraryViewerKey = GlobalKey(debugLabel: 'viewer canvas');

class LibraryHandoffLayer extends StatefulWidget {
  const LibraryHandoffLayer({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<LibraryHandoffLayer> createState() => _LibraryHandoffLayerState();
}

class _LibraryHandoffLayerState extends State<LibraryHandoffLayer> with TickerProviderStateMixin {
  static const _ease = Cubic(.2, .8, .2, 1);
  late final _flight =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 420));
  late final _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 240));

  /// How far the picture has come round to a landing place that moved.
  late final _turn =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 260), value: 1);
  LibraryHandoff? _handoff;

  /// Where it lands, and how far from there it was when that last moved.
  Rect? _target;
  RelativeRect _off = RelativeRect.fill;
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
    _flight.addStatusListener((_) => _changed());
    _turn.addStatusListener((_) => _changed());
    _fade.addStatusListener((status) {
      if (status == AnimationStatus.completed) editor.library.endHandoff();
    });
  }

  @override
  void dispose() {
    editor.library.removeListener(_changed);
    editor.removeListener(_changed);
    editor.viewMoves.removeListener(_changed);
    _timeout?.cancel();
    _flight.dispose();
    _fade.dispose();
    _turn.dispose();
    super.dispose();
  }

  /// The opened photograph, once the picture on show is of it.
  PhotoDocument? _developed(LibraryHandoff handoff) {
    final doc = editor.active;
    if (doc == null || doc.path != handoff.path) return null;
    return (editor.renderer?.showsDeveloped(doc) ?? false) ? doc : null;
  }

  /// Where the viewer has the photograph; until it is developed, where the canvas, less its
  /// inset, will fit the picture.
  Rect? _landing(LibraryHandoff handoff) {
    final box = libraryViewerKey.currentContext?.findRenderObject() as RenderBox?;
    final layer = context.findRenderObject() as RenderBox?;
    if (box == null || layer == null || !box.attached || !box.hasSize) return null;
    final room = box.localToGlobal(Offset.zero, ancestor: layer) & box.size;
    if (_developed(handoff) != null) {
      return editor.view.photoRect(editor.photoSize).shift(room.topLeft);
    }
    const inset = ViewState.fitInset;
    final aspect = handoff.image.width / handoff.image.height;
    final fit = math.min((room.width - inset * 2) / aspect, room.height - inset * 2);
    return Rect.fromCenter(center: room.center, width: fit * aspect, height: fit);
  }

  /// Finds the landing place once this frame is laid out. The strip the photograph brings, or the
  /// panels its film opens, take room from the canvas after the flight has begun.
  void _measure() {
    if (_measuring) return;
    _measuring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measuring = false;
      final handoff = _handoff;
      if (!mounted || handoff == null || _fade.isAnimating || _fade.isCompleted) return;
      final landing = _landing(handoff);
      // Nowhere to land: the viewer shows its photograph as it is.
      if (landing == null) return editor.library.endHandoff();
      final target = _target;
      if (target == null) {
        setState(() => _target = landing);
        _flight.forward(from: 0);
      } else if (_near(target, landing)) {
        // The same place, but for how a small picture's shape rounds.
        if (target != landing) setState(() => _target = landing);
      } else {
        // It keeps to where it is and comes round to the new place on its way.
        final off = _turned(target);
        setState(() {
          _off = RelativeRect.fromLTRB(off.left - landing.left, off.top - landing.top,
              off.right - landing.right, off.bottom - landing.bottom);
          _target = landing;
        });
        _turn.forward(from: 0);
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

  /// `target` as the flight heads for it now.
  Rect _turned(Rect target) {
    final left = 1 - Curves.easeInOutCubic.transform(_turn.value);
    return Rect.fromLTRB(target.left + _off.left * left, target.top + _off.top * left,
        target.right + _off.right * left, target.bottom + _off.bottom * left);
  }

  /// Once it is at rest it gives way to the developed photograph, or to an error.
  void _land(LibraryHandoff handoff) {
    if (!_flight.isCompleted || _turn.isAnimating || !editor.library.arriving) return;
    if (_developed(handoff) == null && editor.error == null) return;
    editor.library.landHandoff();
    // The viewer's photograph is drawn under it first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _handoff == handoff) _fade.forward();
    });
  }

  void _changed() {
    if (!mounted) return;
    final handoff = editor.library.handoff;
    if (handoff != _handoff) {
      _handoff = handoff;
      _timeout?.cancel();
      _flight.value = 0;
      _fade.value = 0;
      _turn.value = 1;
      _target = null;
      if (handoff != null) {
        _timeout = Timer(const Duration(seconds: 15), editor.library.endHandoff);
      }
      setState(() {});
    }
    if (handoff != null) _measure();
  }

  @override
  Widget build(BuildContext context) {
    final handoff = _handoff;
    if (handoff == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: Listenable.merge([_flight, _fade, _turn]),
        builder: (context, child) {
          final layer = context.findRenderObject() as RenderBox?;
          // The window's coordinates in the layer's own, which a phone draws larger.
          final inward = layer == null || !layer.attached
              ? Matrix4.identity()
              : Matrix4.inverted(layer.getTransformTo(null));
          final flown = _ease.transform(_flight.value);
          final start = MatrixUtils.transformRect(inward, handoff.rect);
          // Over its tile until the landing place is known.
          final target = _target == null ? start : _turned(_target!);
          final rect = Rect.lerp(start, target, flown)!;
          final window = handoff.window;
          final flight = Stack(children: [
            Positioned.fromRect(
              rect: rect,
              child: Opacity(opacity: 1 - Curves.easeOut.transform(_fade.value), child: child),
            ),
          ]);
          if (window == null) return flight;
          // A cropped tile's picture opens out to the whole of it as it flies.
          return ClipRect(
            clipper: _Shown(Rect.lerp(MatrixUtils.transformRect(inward, window), target, flown)!),
            child: flight,
          );
        },
        // Filled, not stretched, where the photograph's own shape differs from its tile's picture.
        child: EnginePicture(handoff.image, fit: BoxFit.cover),
      ),
    );
  }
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
