// The library's desk, without state or files: how large its prints lie, the rows they lie in, the
// months or years they are put under.
import 'dart:math' as math;
import 'dart:ui' show Offset, Rect;

import 'library_model.dart';

/// How large the prints lie, by the height a row of them aims for. The desk is zoomed from one of
/// these to the next.
enum DeskSize {
  smallest(32, border: 1.5, gap: 5),
  smaller(64, border: 3, gap: 8),
  small(116, border: 5, gap: 12),
  medium(190, border: 7, gap: 16),
  large(290, border: 10, gap: 22);

  const DeskSize(this.points, {required this.border, required this.gap});

  /// The height a row aims for, the white paper round a photograph, and the desk between two
  /// prints.
  final double points, border, gap;

  /// Too small for more than the picture: no stars and no marks.
  bool get far => index <= smaller.index;

  /// Whether the prints lie by year rather than by month.
  bool get byYear => this == smallest;

  /// The next size up or down; null at the end.
  DeskSize? stepped({required bool larger}) {
    final next = index + (larger ? 1 : -1);
    return next < 0 || next >= values.length ? null : values[next];
  }

  /// The size nearest a row of `points`.
  static DeskSize nearest(num points) =>
      values.reduce((a, b) => (b.points - points).abs() < (a.points - points).abs() ? b : a);
}

/// The shape a picture lies in until its own is known, and the shapes a print keeps to: a longer
/// or taller picture fills what it is given.
const unknownShape = 1.5, _narrowest = .45, _widest = 3.2;

double printShape(double? shape) => shape == null || !shape.isFinite || shape <= 0
    ? unknownShape
    : shape.clamp(_narrowest, _widest);

/// Where each print lies, given each picture's width over its height (printShape) and the paper
/// `border` round it. A row ends where that leaves its pictures nearest `target` tall, and fills
/// the width. The last row keeps that height, unless it nearly fills the width anyway.
List<Rect> arrangePrints(List<double> shapes,
    {required double width, required double target, double border = 0, double gap = 16}) {
  if (width <= 2 * border || target <= 0) return List.filled(shapes.length, Rect.zero);
  final places = <Rect>[];
  var top = 0.0, first = 0, sum = 0.0;

  double tall(int count, double sum) =>
      math.max(1, (width - gap * (count - 1) - 2 * border * count) / sum);
  void lay(int end, double height, {required bool fills}) {
    final whole = (height + 2 * border).roundToDouble();
    var x = 0.0;
    for (var i = first; i < end; i++) {
      final left = x.roundToDouble();
      x += shapes[i] * height + 2 * border;
      final right = fills && i == end - 1 ? width : x.roundToDouble();
      places.add(Rect.fromLTRB(left, top, math.max(left + 1, right), top + whole));
      x += gap;
    }
    top += whole + gap;
    first = end;
    sum = 0;
  }

  for (var i = 0; i < shapes.length; i++) {
    final count = i - first + 1, height = tall(count, sum + shapes[i]);
    if (height > target) {
      sum += shapes[i];
      continue;
    }
    if (count > 1 && tall(count - 1, sum) - target < target - height) {
      lay(i, tall(count - 1, sum), fills: true);
      final alone = tall(1, shapes[i]);
      if (alone <= target) {
        lay(i + 1, alone, fills: true);
      } else {
        sum = shapes[i];
      }
    } else {
      lay(i + 1, height, fills: true);
    }
  }
  if (first < shapes.length) {
    final height = tall(shapes.length - first, sum), fills = height <= target * 1.2;
    lay(shapes.length, fills ? height : target, fills: fills);
  }
  return places;
}

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', //
  'October', 'November', 'December',
];

DateTime _day(LibraryPhoto photo) => DateTime.fromMillisecondsSinceEpoch(photo.modified);

/// The days photos are from: "December 14, 2026", "December 2026", or the first month to the last.
String deskDates(Iterable<LibraryPhoto> photos) {
  LibraryPhoto? first, last;
  for (final p in photos) {
    if (first == null || p.modified < first.modified) first = p;
    if (last == null || p.modified > last.modified) last = p;
  }
  if (first == null || last == null) return '';
  final a = _day(first), b = _day(last);
  if (a.year != b.year) return '${_months[a.month - 1]} ${a.year} – ${_months[b.month - 1]} ${b.year}';
  if (a.month != b.month) return '${_months[a.month - 1]} – ${_months[b.month - 1]} ${b.year}';
  if (a.day != b.day) return '${_months[b.month - 1]} ${b.year}';
  return '${_months[b.month - 1]} ${b.day}, ${b.year}';
}

/// A moment as the desk writes it: "December 14, 2026 at 3:41 PM".
String deskMoment(DateTime at) =>
    '${_months[at.month - 1]} ${at.day}, ${at.year} at ${(at.hour + 11) % 12 + 1}:'
    '${'${at.minute}'.padLeft(2, '0')} ${at.hour < 12 ? 'AM' : 'PM'}';

/// Prints under one heading, which one of them all in one has none of.
class DeskStretch {
  const DeskStretch(this.title, this.photos);
  final String? title;
  final List<LibraryPhoto> photos;
}

/// Sorted photos under their months, or years where the prints are smallest; in one stretch where
/// they are in another order than their dates.
List<DeskStretch> deskStretches(List<LibraryPhoto> photos, String sort, {bool byYear = false}) {
  if (photos.isEmpty) return const [];
  if (sort != 'newest' && sort != 'oldest') return [DeskStretch(null, photos)];
  final stretches = <DeskStretch>[];
  int? shown;
  for (final photo in photos) {
    final day = _day(photo), month = byYear ? 0 : day.month;
    if (day.year * 13 + month != shown) {
      shown = day.year * 13 + month;
      stretches.add(DeskStretch(
          byYear ? '${day.year}' : '${_months[month - 1]} ${day.year}', <LibraryPhoto>[]));
    }
    stretches.last.photos.add(photo);
  }
  return stretches;
}

/// A heading on the desk: a stretch's month beside its count, or the folder's name over its own.
class DeskHeading {
  const DeskHeading(this.title, this.detail, this.place, {this.large = false});
  final String title, detail;
  final Rect place;
  final bool large;
}

/// Everything on the desk and where it lies, down from the desk's top.
class DeskLayout {
  DeskLayout({
    required this.width,
    required this.size,
    this.title,
    this.detail,
    List<DeskStretch> stretches = const [],
    required double? Function(LibraryPhoto photo) shapeOf,
    double bottom = 0,
  }) : photos = [for (final s in stretches) ...s.photos] {
    final margin = width < 640 ? 16.0 : 28.0;
    final inner = math.max(1.0, width - margin * 2);
    var y = topSpace;
    if (title case final title?) {
      headings.add(DeskHeading(title, detail ?? '', Rect.fromLTWH(margin, y, inner, 62), large: true));
      y += 62 + 14;
    }
    for (final stretch in stretches) {
      if (stretch.title case final title?) {
        headings.add(DeskHeading(title, photoCount(stretch.photos.length),
            Rect.fromLTWH(margin, y, inner, size.far ? 18 : 22)));
        y += size.far ? 28 : 36;
      }
      final places = arrangePrints([for (final p in stretch.photos) printShape(shapeOf(p))],
          width: inner, target: size.points, border: size.border, gap: size.gap);
      for (final place in places) {
        prints.add(place.shift(Offset(margin, y)));
      }
      y = prints.last.bottom + (size.far ? 22 : 34);
    }
    height = y + bottom;
  }

  static const topSpace = 16.0;

  final double width;
  final DeskSize size;
  final String? title, detail;

  /// The prints in their order, and where each lies.
  final List<LibraryPhoto> photos;
  final List<Rect> prints = [];
  final List<DeskHeading> headings = [];

  late final double height;

  late final Map<String, int> _index = {for (final (i, p) in photos.indexed) p.key: i};
  int? indexOf(String key) => _index[key];

  /// The prints between `top` and `bottom`: the first, and past the last. Rows follow one another
  /// down the desk, so a print's foot is never above the one before it.
  (int, int) between(double top, double bottom) {
    int search(bool Function(Rect) before) {
      var low = 0, high = prints.length;
      while (low < high) {
        final middle = (low + high) >> 1;
        before(prints[middle]) ? low = middle + 1 : high = middle;
      }
      return low;
    }

    return (search((r) => r.bottom <= top), search((r) => r.top < bottom));
  }

  /// The print at a point.
  String? at(Offset point) {
    final (first, end) = between(point.dy, point.dy + .001);
    for (var i = first; i < end; i++) {
      if (prints[i].contains(point)) return photos[i].key;
    }
    return null;
  }

  Rect? placeOf(String key) {
    final i = _index[key];
    return i == null ? null : prints[i];
  }

  /// The print nearest a point.
  String? nearest(Offset point) {
    double away(Rect r) =>
        (Offset(point.dx.clamp(r.left, r.right), point.dy.clamp(r.top, r.bottom)) - point)
            .distanceSquared;
    String? best;
    var least = double.infinity;
    final (first, end) = between(point.dy - 400, point.dy + 400);
    for (var i = first; i < end; i++) {
      if (away(prints[i]) < least) {
        least = away(prints[i]);
        best = photos[i].key;
      }
    }
    return best;
  }

  /// Where an arrow key goes from `key`: along the order, or to what lies nearest above or below.
  /// `page` steps a view's height at a time.
  String? stepped(String? key, {int along = 0, int down = 0, double page = 0}) {
    if (photos.isEmpty) return null;
    final from = key == null ? null : placeOf(key);
    if (from == null) return photos.first.key;
    if (along != 0) return photos[(_index[key]! + along).clamp(0, photos.length - 1)].key;
    // The row nearest the one wanted, then what is nearest across it.
    final wanted = page > 0 ? from.center.dy + down * page : null;
    double? row;
    for (final place in prints) {
      if (down > 0 ? place.top <= from.top : place.top >= from.top) continue;
      final better = row == null ||
          (wanted != null
              ? (place.center.dy - wanted).abs() < (row - wanted).abs()
              : (place.center.dy - from.center.dy).abs() < (row - from.center.dy).abs());
      if (better) row = place.center.dy;
    }
    if (row == null) return key;
    String? best;
    var least = double.infinity;
    for (final (i, place) in prints.indexed) {
      if ((place.center.dy - row).abs() > .5) continue;
      final away = (place.center.dx - from.center.dx).abs();
      if (away < least) {
        least = away;
        best = photos[i].key;
      }
    }
    return best;
  }
}

/// 1,234: counts with a thousands separator, as Intl.NumberFormat writes them.
String formatCount(int count) =>
    count.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

String photoCount(int count) => '${formatCount(count)} ${count == 1 ? 'photo' : 'photos'}';
