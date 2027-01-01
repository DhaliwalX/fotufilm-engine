// Draws what lies on the library's desk: a photograph on white paper with its stars and marks,
// and the headings between them.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/library_model.dart' show PhotoFlag;
import '../../theme/theme.dart';
import 'desk_pictures.dart';

/// How one print lies: `lift` runs from flat on the desk at 0 to picked up at 1.
typedef PrintState = ({
  double lift,
  bool selected,
  bool hovered,
  bool focused,
  bool checkHovered,
  int rating,
  PhotoFlag flag,
  bool edited,
  bool video,
  bool raw,
});

class DeskBrush {
  DeskBrush(this.colors, this.accent, this.text);
  final DeskColors colors;
  final Color accent;

  /// The editor's text style, which the desk's sizes and weights are made of.
  final TextStyle text;

  final _texts = <(String, double, FontWeight, Color, double), TextPainter>{};

  void dispose() {
    for (final t in _texts.values) {
      t.dispose();
    }
    _texts.clear();
  }

  TextPainter _written(String words, double size, FontWeight weight, Color color, double width) {
    if (_texts.length > 600) dispose();
    return _texts.putIfAbsent(
        (words, size, weight, color, width),
        () => TextPainter(
              text: TextSpan(
                  text: words, style: text.copyWith(fontSize: size, fontWeight: weight, color: color)),
              textDirection: TextDirection.ltr,
              maxLines: 1,
              ellipsis: '…',
            )..layout(maxWidth: math.max(0, width)));
  }

  // ── Prints ──────────────────────────────────────────────────────────────────────────────

  static Paint _shadow(double opacity, double blur) => Paint()
    ..color = Color.fromRGBO(0, 0, 0, opacity)
    ..maskFilter = blur > .4 ? MaskFilter.blur(BlurStyle.normal, blur) : null;

  /// The part of a picture that fills `place`.
  static Rect _covering(ui.Image image, Size place) {
    final scale = math.max(place.width / image.width, place.height / image.height);
    return Rect.fromCenter(
        center: Offset(image.width / 2, image.height / 2),
        width: place.width / scale,
        height: place.height / scale);
  }

  void _picture(Canvas canvas, Rect place, DeskPicture? picture) {
    final image = picture?.image, shown = picture?.shown ?? 0;
    if (image == null || shown < 1) canvas.drawRect(place, Paint()..color = DeskColors.unprinted);
    if (image == null || place.isEmpty) return;
    canvas.drawImageRect(
        image,
        _covering(image, place.size),
        place,
        Paint()
          ..filterQuality = FilterQuality.medium
          ..color = Color.fromRGBO(0, 0, 0, shown.clamp(0, 1)));
  }

  /// A print at `place`, laid out for `size`; `scale` is how much larger than that it is drawn.
  void print(Canvas canvas, Rect place, DeskSize size, DeskPicture? picture, PrintState state,
      {String name = ''}) {
    final lift = state.lift, unit = size.points / 190;
    final at = place.shift(Offset(0, -6 * math.min(1.2, unit) * lift));
    // Its shadow falls further the higher it is held.
    canvas.drawRect(at.shift(Offset(0, (4 + 9 * lift) * math.min(1, unit))),
        _shadow(.3 + .1 * lift, (size == DeskSize.smallest ? 0 : 4.5 * math.min(1, unit)) + 9 * lift * unit));
    canvas.drawRect(at, Paint()..color = DeskColors.paper);
    final inside = at.deflate(size.border);
    _picture(canvas, inside, picture);
    // A rejected one is faded into its paper, at every size.
    if (state.flag == PhotoFlag.rejected) {
      canvas.drawRect(inside, Paint()..color = DeskColors.paper.withValues(alpha: .66));
    }
    if (picture?.none == true && picture?.image == null && !size.far) {
      final kind = _written(name.split('.').last.toUpperCase(), 11, FontWeight.w700,
          const Color(0xFF6E6E6E), inside.width - 8);
      kind.paint(canvas, inside.center - Offset(kind.width / 2, kind.height / 2));
    }
    if (state.focused) {
      canvas.drawRect(
          at.inflate(3),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = accent);
    }
    if (size.far) {
      // Too small for a mark: the paper itself says it is picked.
      if (state.selected) {
        canvas.drawRect(
            at,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = size.border + 1
              ..color = colors.ink);
      }
      return;
    }
    if (state.flag != PhotoFlag.unflagged) _flagMark(canvas, inside, state.flag);
    if (state.raw) _rawMark(canvas, inside, after: state.flag == PhotoFlag.unflagged ? 0 : 26);
    if (state.rating > 0) _rating(canvas, inside, state.rating);
    var right = inside.right - 8;
    if (state.video) {
      _videoMark(canvas, Offset(right - 7, inside.bottom - 14));
      right -= 22;
    }
    if (state.edited) _editedMark(canvas, Offset(right - 7, inside.bottom - 14));
    if (state.selected || state.hovered) {
      _check(canvas, checkCentre(place, size) + (at.topLeft - place.topLeft), state);
    }
  }

  /// Where a print's check stands, and how far from there a click is on it.
  static const checkReach = 14.0;
  static Offset checkCentre(Rect place, DeskSize size) =>
      place.topRight + Offset(-size.border - 17, size.border + 17);

  void _check(Canvas canvas, Offset centre, PrintState state) {
    const white = Color(0xFFFFFFFF);
    canvas.drawCircle(
        centre, 10,
        Paint()
          ..color = state.selected
              ? const Color(0xFF171717)
              : Color.fromRGBO(0, 0, 0, state.checkHovered ? .45 : .22));
    canvas.drawCircle(
        centre, 10,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = white);
    if (!state.selected) return;
    canvas.drawPath(
        Path()
          ..moveTo(centre.dx - 4.2, centre.dy + .3)
          ..lineTo(centre.dx - 1.2, centre.dy + 3.3)
          ..lineTo(centre.dx + 4.4, centre.dy - 3),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = white);
  }

  void _pill(Canvas canvas, Rect place) => canvas.drawRRect(
      RRect.fromRectAndRadius(place, Radius.circular(place.height / 2)),
      Paint()..color = const Color(0x8C000000));

  /// At the corner across from the check: a flag, or a rejected photo's cross.
  void _flagMark(Canvas canvas, Rect inside, PhotoFlag flag) {
    final pill = Rect.fromLTWH(inside.left + 7, inside.top + 7, 22, 17), at = pill.center;
    _pill(canvas, pill);
    final ink = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    if (flag == PhotoFlag.rejected) {
      canvas
        ..drawLine(at + const Offset(-3.2, -3.2), at + const Offset(3.2, 3.2), ink)
        ..drawLine(at + const Offset(3.2, -3.2), at + const Offset(-3.2, 3.2), ink);
      return;
    }
    canvas
      ..drawLine(at + const Offset(-3.5, -5), at + const Offset(-3.5, 5), ink)
      ..drawPath(
          Path()
            ..moveTo(at.dx - 3.5, at.dy - 5)
            ..lineTo(at.dx + 4.5, at.dy - 5)
            ..lineTo(at.dx + 2.5, at.dy - 2)
            ..lineTo(at.dx + 4.5, at.dy + 1)
            ..lineTo(at.dx - 3.5, at.dy + 1)
            ..close(),
          ink);
  }

  /// At the same corner, `after` a flag.
  void _rawMark(Canvas canvas, Rect inside, {required double after}) {
    final raw = _written('RAW', 9.5, FontWeight.w700, const Color(0xFFFFFFFF), 40);
    final pill = Rect.fromLTWH(inside.left + 7 + after, inside.top + 7, raw.width + 13, 17);
    _pill(canvas, pill);
    raw.paint(canvas, pill.center - Offset(raw.width / 2, raw.height / 2));
  }

  void _rating(Canvas canvas, Rect inside, int rating) {
    final count = _written('$rating', 11, FontWeight.w700, const Color(0xFFFFFFFF), 20);
    final pill = Rect.fromLTWH(inside.left + 7, inside.bottom - 7 - 19, count.width + 26, 19);
    _pill(canvas, pill);
    final star = Path();
    final centre = Offset(pill.left + 12, pill.center.dy + .3);
    for (var i = 0; i < 10; i++) {
      final angle = -math.pi / 2 + i * math.pi / 5, reach = i.isEven ? 5.2 : 2.3;
      final point = centre + Offset(math.cos(angle), math.sin(angle)) * reach;
      i == 0 ? star.moveTo(point.dx, point.dy) : star.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(star..close(), Paint()..color = const Color(0xFFFFFFFF));
    count.paint(canvas, Offset(pill.left + 19, pill.center.dy - count.height / 2));
  }

  /// A mark drawn in white over the picture, with a shadow of its own so it is read on any.
  void _mark(Canvas canvas, void Function(Canvas canvas, Paint paint) draw) {
    draw(canvas, Paint()
      ..color = const Color(0xA6000000)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2));
    draw(canvas, Paint()
      ..color = const Color(0xFFFFFFFF)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round);
  }

  /// Three sliders.
  void _editedMark(Canvas canvas, Offset centre) => _mark(canvas, (canvas, paint) {
        for (final (y, knob) in const [(-4.0, 2.5), (0.0, -2.5), (4.0, 1.0)]) {
          canvas.drawLine(centre + Offset(-6, y), centre + Offset(6, y), paint);
          canvas.drawCircle(centre + Offset(knob, y), 2, paint);
        }
      });

  void _videoMark(Canvas canvas, Offset centre) => _mark(canvas, (canvas, paint) {
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                Rect.fromLTWH(centre.dx - 7, centre.dy - 4.5, 9.5, 9), const Radius.circular(2)),
            paint);
        canvas.drawPath(
            Path()
              ..moveTo(centre.dx + 3.6, centre.dy - .8)
              ..lineTo(centre.dx + 7, centre.dy - 3.6)
              ..lineTo(centre.dx + 7, centre.dy + 3.6)
              ..lineTo(centre.dx + 3.6, centre.dy + .8)
              ..close(),
            paint);
      });

  // ── Headings ────────────────────────────────────────────────────────────────────────────

  void heading(Canvas canvas, DeskHeading heading, {bool far = false}) {
    final place = heading.place;
    if (heading.large) {
      _written(heading.title, 28, FontWeight.w700, colors.ink, place.width)
          .paint(canvas, place.topLeft);
      _written(heading.detail, 12.5, FontWeight.w400, colors.faint, place.width)
          .paint(canvas, place.topLeft + const Offset(0, 40));
      return;
    }
    final title = _written(heading.title, far ? 13 : 16, FontWeight.w700, colors.ink, place.width);
    title.paint(canvas, place.topLeft);
    final detail = _written(heading.detail, far ? 11 : 12, FontWeight.w400, colors.faint,
        place.width - title.width - 10);
    detail.paint(
        canvas,
        place.topLeft +
            Offset(
                title.width + 10,
                title.computeDistanceToActualBaseline(TextBaseline.alphabetic) -
                    detail.computeDistanceToActualBaseline(TextBaseline.alphabetic)));
  }
}
