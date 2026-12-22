// A movie's timeline on a phone, as a video editor has one: the clip as a strip of its pictures
// that scrolls under a playhead which stays in the middle. A finger draws the strip along and the
// picture follows it frame by frame; let go it coasts, and comes to rest on a frame. Two fingers
// spread it until every frame has room of its own. While the movie plays the strip runs by itself.
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'video_controls.dart' show videoLabel;

class VideoTimeline extends StatefulWidget {
  const VideoTimeline({super.key, required this.editor, required this.doc, required this.clip});
  final EditorModel editor;
  final PhotoDocument doc;
  final VideoClip clip;

  @override
  State<VideoTimeline> createState() => _VideoTimelineState();
}

class _VideoTimelineState extends State<VideoTimeline> with SingleTickerProviderStateMixin {
  /// How far a flung strip coasts, in seconds of the speed it was let go at, and the spring that
  /// slows it as friction would.
  static const _reach = .32;
  static final _coast =
      Spring(period: Duration(milliseconds: (_reach * 2 * math.pi * 1000).round()));

  VideoPlayer get video => widget.editor.video;
  VideoClip get clip => widget.clip;

  /// The time under the playhead, in seconds.
  late final _at = AnimationController.unbounded(vsync: this, value: video.position)
    ..addListener(_moved);

  /// Points a second takes.
  late double _scale = (320 / math.max(.1, clip.duration - clip.start)).clamp(48.0, 160.0);
  double _scaleHeld = 1;

  /// A finger has the strip; it coasts from one. Either way the picture follows the strip, and at
  /// other times the strip follows the movie.
  bool _held = false, _coasting = false;

  /// A finger stopped it as it coasted, and has not moved since.
  bool _caught = false;

  /// The pictures there are, by the time each was asked for.
  final _stills = SplayTreeMap<double, ui.Image>();
  final Set<double> _asked = {};
  final _drawn = ValueNotifier(0);
  double _width = 0;

  @override
  void initState() {
    super.initState();
    video.addListener(_follow);
  }

  @override
  void dispose() {
    video.removeListener(_follow);
    if (_held || _coasting) {
      final player = video;
      SchedulerBinding.instance.addPostFrameCallback((_) => player.endScrub());
    }
    _at.dispose();
    _drawn.dispose();
    super.dispose();
  }

  // ── The strip and the movie ────────────────────────────────────────────────────────────────

  void _follow() {
    if (_held || _coasting) return;
    final position = video.position;
    if (video.playing || MediaQuery.disableAnimationsOf(context)) {
      _at.value = position;
    } else if (_at.isAnimating || (position - _at.value).abs() > .5 / _scale) {
      _at.springTo(position, within: .25 / _scale);
    }
  }

  void _moved() {
    if (_held || _coasting) video.seek(_at.value);
    _ask();
  }

  void _hold() {
    if (video.disabled) return;
    _at.stop();
    if (!_held && !_coasting) video.startScrub();
    _held = true;
    _coasting = false;
  }

  /// Lets go at `velocity`, seconds of the movie a second, to come to rest on the frame it would
  /// have reached or on `target`.
  void _release(double velocity, {double? target, Spring? spring}) {
    if (!_held) return;
    _held = _caught = false;
    _coasting = true;
    final rest = video.frameTime(target ?? _at.value + velocity * _reach);
    if (MediaQuery.disableAnimationsOf(context)) {
      _at.value = rest;
      _rested();
      return;
    }
    // Past either end there is nothing to coast through.
    final (:start, :end) = video.range;
    final beyond = _at.value < start || _at.value > end;
    _at
        .animateWith((spring ?? (beyond ? Springs.smooth : _coast))
            .from(_at.value, rest, velocity: beyond ? 0 : velocity, within: .25 / _scale))
        .orCancel
        .then((_) => _rested(), onError: (_) {});
  }

  void _rested() {
    if (!_coasting) return;
    _coasting = false;
    video.endScrub();
  }

  void _drag(ScaleUpdateDetails d) {
    if (!_held) return;
    _caught = false;
    if (d.pointerCount > 1) {
      _scale = (_scaleHeld * d.scale).clamp(4.0, math.max(1, clip.frameRate) * 16);
      _drawn.value++;
    }
    final (:start, :end) = video.range;
    final beyond = _at.value < start || _at.value > end;
    _at.value -= d.focalPointDelta.dx / _scale * (beyond ? .3 : 1);
  }

  double _timeAt(double dx) => _at.value + (dx - _width / 2) / _scale;

  void _nudge(int frames) => video.seek(video.position + frames / math.max(1, clip.frameRate));

  // ── Its pictures ───────────────────────────────────────────────────────────────────────────

  double get _aspect {
    final doc = widget.doc;
    return doc.height > 0 ? doc.width / doc.height : 1;
  }

  /// Seconds a picture stands for: a power of two, so that spreading the strip a little keeps the
  /// pictures it has.
  double get _step {
    final wide = (_StripPainter.strip * _aspect).clamp(28.0, 96.0);
    return math.pow(2, (math.log(wide / _scale) / math.ln2).round()).toDouble();
  }

  /// Asks for the pictures on show and those about to be.
  void _ask() {
    final path = widget.doc.path;
    if (path.isEmpty || _width <= 0) return;
    final thumbnails = widget.editor.library.thumbnails;
    final step = _step;
    bool near(double time) =>
        mounted && (time - _at.value).abs() * _scale < _width && _step == step;
    final first = math.max(0, ((_at.value - clip.start - _width / _scale) / step).floor());
    final last = ((math.min(clip.duration, _at.value + _width / _scale) - clip.start) / step).ceil();
    for (var i = first; i < last; i++) {
      final time = clip.start + i * step;
      if (!near(time) || !_asked.add(time)) continue;
      thumbnails
          .request(path,
              maxEdge: 224, stamp: '$time s', time: time, wanted: () => near(time))
          .then((image) {
        if (!mounted) return;
        if (image == null) {
          // Scrolled away before its turn: asked for again when it comes back.
          if (!thumbnails.failed(path, 224, '$time s')) _asked.remove(time);
          return;
        }
        _stills[time] = image;
        while (_stills.length > 240) {
          final ends = (_stills.firstKey()!, _stills.lastKey()!);
          final gone = _at.value - ends.$1 > ends.$2 - _at.value ? ends.$1 : ends.$2;
          _stills.remove(gone);
          _asked.remove(gone);
        }
        _drawn.value++;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      if (constraints.maxWidth != _width) {
        _width = constraints.maxWidth;
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (mounted) _ask();
        });
      }
      final range = video.range;
      return Semantics(
        slider: true,
        label: videoLabel(widget.editor, 'position'),
        value: videoTimeLabel(video.position),
        increasedValue: videoTimeLabel(video.position + 1 / math.max(1, clip.frameRate)),
        decreasedValue: videoTimeLabel(video.position - 1 / math.max(1, clip.frameRate)),
        onIncrease: video.disabled ? null : () => _nudge(1),
        onDecrease: video.disabled ? null : () => _nudge(-1),
        child: Opacity(
          opacity: video.disabled ? .45 : 1,
          child: Listener(
            onPointerDown: (_) {
              if (!_coasting) return;
              _hold();
              _caught = true;
            },
            onPointerUp: (_) {
              if (_caught) _release(0);
            },
            onPointerCancel: (_) {
              if (_caught) _release(0);
            },
            child: GestureDetector(
              key: const ValueKey('video-timeline'),
              behavior: HitTestBehavior.opaque,
              onScaleStart: (_) {
                _scaleHeld = _scale;
                _hold();
              },
              onScaleUpdate: _drag,
              onScaleEnd: (d) => _release(-d.velocity.pixelsPerSecond.dx / _scale),
              onTapUp: (d) {
                if (video.disabled || _held || _coasting) return;
                final target = _timeAt(d.localPosition.dx);
                _hold();
                _release(0, target: target, spring: Springs.smooth);
              },
              child: RepaintBoundary(
                child: CustomPaint(
                  size: Size(constraints.maxWidth, _StripPainter.height),
                  painter: _StripPainter(this, palette, range),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}

class _StripPainter extends CustomPainter {
  _StripPainter(this.state, this.palette, this.range)
      : super(repaint: Listenable.merge([state._at, state._drawn]));

  final _VideoTimelineState state;
  final Palette palette;
  final ({double start, double end}) range;

  static const ruler = 16.0, strip = 46.0, height = ruler + strip + 4;

  /// Seconds between the times written over the strip.
  static const _marks = [.1, .2, .5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600];

  @override
  void paint(Canvas canvas, Size size) {
    final clip = state.clip, scale = state._scale, now = state._at.value;
    final middle = size.width / 2;
    double x(double time) => middle + (time - now) * scale;
    canvas
      ..save()
      ..clipRect(Offset.zero & size);
    final from = math.max(clip.start, now - middle / scale);
    final to = math.min(clip.duration, now + middle / scale);

    _ruler(canvas, clip, x, from, to, scale);

    // The clip, its pictures and what the trim leaves out.
    const top = ruler, bottom = ruler + strip;
    canvas
      ..save()
      ..clipRRect(RRect.fromLTRBR(
          x(clip.start), top, x(clip.duration), bottom, const Radius.circular(8)))
      ..drawRect(Rect.fromLTRB(0, top, size.width, bottom), Paint()..color = palette.gray100);
    final step = state._step;
    final paint = Paint()..filterQuality = FilterQuality.low;
    for (var i = math.max(0, ((from - clip.start) / step).floor()); clip.start + i * step < to; i++) {
      final time = clip.start + i * step;
      // Until its own picture comes, a place shows the nearest there is.
      final image = state._stills[time] ??
          state._stills[state._stills.lastKeyBefore(time) ?? state._stills.firstKeyAfter(time)];
      if (image == null) continue;
      final place = Rect.fromLTWH(x(time), top, step * scale + .5, strip);
      final whole = Size(image.width.toDouble(), image.height.toDouble());
      final fit = applyBoxFit(BoxFit.cover, whole, place.size);
      canvas.drawImageRect(
          image, Alignment.center.inscribe(fit.source, Offset.zero & whole), place, paint);
    }
    final out = Paint()..color = palette.panel.withValues(alpha: .72);
    if (range.start > clip.start) {
      canvas.drawRect(Rect.fromLTRB(x(clip.start), top, x(range.start), bottom), out);
    }
    if (range.end < clip.duration) {
      canvas.drawRect(Rect.fromLTRB(x(range.end), top, x(clip.duration), bottom), out);
    }
    canvas.restore();

    // The playhead.
    final head = RRect.fromLTRBR(
        middle - 1.25, top - 4, middle + 1.25, bottom + 4, const Radius.circular(1.25));
    canvas
      ..drawRRect(
          head.inflate(1),
          Paint()
            ..color = const Color(0x66000000)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5))
      ..drawRRect(head, Paint()..color = palette.text)
      ..restore();
  }

  /// The times over the strip, and between them the frames once they are far enough apart to see.
  void _ruler(Canvas canvas, VideoClip clip, double Function(double) x, double from, double to,
      double scale) {
    final mark = _marks.firstWhere((m) => m * scale >= 58, orElse: () => _marks.last).toDouble();
    final frame = 1 / math.max(1, clip.frameRate);
    final tick = frame * scale >= 5 ? frame : mark / 5;
    final paint = Paint()
      ..color = palette.muted.withValues(alpha: .55)
      ..strokeWidth = 1;
    for (var i = math.max(0, ((from - clip.start) / tick).floor()); clip.start + i * tick <= to; i++) {
      final at = x(clip.start + i * tick);
      canvas.drawLine(Offset(at, ruler - 5), Offset(at, ruler - 2), paint);
    }
    for (var i = math.max(0, ((from - clip.start) / mark).floor() - 1); clip.start + i * mark <= to; i++) {
      final seconds = i * mark;
      final text = TextPainter(
        text: TextSpan(
          text: _label(seconds, mark),
          style: TextStyle(
            fontFamily: 'Satoshi',
            fontSize: 9,
            fontWeight: FontWeight.w500,
            color: palette.muted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text
        ..paint(canvas, Offset(x(clip.start + seconds) + 3, -1))
        ..dispose();
    }
  }

  static String _label(double seconds, double mark) {
    final whole = seconds.floor(), minutes = whole ~/ 60;
    final rest = (whole % 60).toString().padLeft(2, '0');
    return mark < 1 ? '$minutes:$rest.${((seconds - whole) * 10).round()}' : '$minutes:$rest';
  }

  @override
  bool shouldRepaint(_StripPainter old) =>
      old.state != state || old.palette != palette || old.range != range;
}
