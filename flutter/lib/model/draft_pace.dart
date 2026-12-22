// How large a slider's develops may be while the photograph is magnified. Fitted, a small draft
// looks much like the picture; magnified it is plainly soft, so a drag takes the largest size
// that still reaches every refresh of the screen, going by what the drafts before it took.
import 'dart:math' as math;

class DraftPace {
  DraftPace(this.smallest);

  /// What a drag takes until a draft has been timed, and at the least.
  final int smallest;

  /// A larger draft than the last would need the photograph read again at its full size.
  static const edges = [1800, 1500, 1200, 1000];

  /// What a develop may take for one to reach every refresh of a 120 Hz screen, with the rest of
  /// the frame's work; and what one takes however small it is.
  static const _budget = 6.0, _overhead = 2.0;

  /// Milliseconds a million pixels take, over the last several drafts.
  double? _cost;
  (int, int)? _timed;
  int? _drag;

  /// Notes a draft's size and time. The first of a size is not the size's own time: its scene is
  /// made for it.
  void note(int width, int height, double milliseconds) {
    final first = _timed != (width, height);
    _timed = (width, height);
    if (first) return;
    final cost = math.max(0.0, milliseconds - _overhead) / (width * height / 1e6);
    final before = _cost;
    _cost = before == null ? cost : before + (cost - before) * .2;
  }

  /// The edge a drag's next draft takes, of a picture `width` by `height`. Within a drag it only
  /// ever goes down, so the picture does not waver between two sizes.
  int edge(double width, double height) {
    final shape = math.min(width, height) / math.max(width, height);
    final cost = _cost;
    var next = smallest;
    if (cost != null) {
      next = edges.firstWhere(
          (e) => _overhead + cost * e * e * shape / 1e6 <= _budget,
          orElse: () => smallest);
    }
    final held = _drag;
    return _drag = held == null ? next : math.min(held, next);
  }

  /// The drag is over; the next starts from what this one took.
  void settle() => _drag = null;
}
